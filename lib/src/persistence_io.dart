import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:simple_json_persistence/src/persistence_base.dart';
import 'package:synchronized/synchronized.dart';

final _logger = Logger('persistence_io');

const _subDirName = 'json';

//typedef BaseDirectoryBuilder = Future<String> Function();

class StoreBackendIo extends StoreBackend {
  StoreBackendIo._({
    required this.documentsDirBuilder,
  });

  @visibleForTesting
  static BaseDirectoryBuilder defaultBaseDirectoryBuilder = () =>
      // TODO we should probably also use getLibraryDirectory on iOS?
      (Platform.isWindows
              ? getLibraryDirectory()
              : getApplicationDocumentsDirectory())
          .then((dir) => p.join(dir.path, _subDirName));

  final BaseDirectoryBuilder documentsDirBuilder;

  Future<File> _init(String name) async {
    final file = File(p.join(await documentsDirBuilder(), '$name.json'));
    await file.parent.create(recursive: true);
    await StoreIo.removeStaleTemporaries(file);
    return file;
  }

  @override
  Future<Store> storeForFile(String name) async => StoreIo(await _init(name));
}

StoreBackend createStoreBackend([BaseDirectoryBuilder? baseDirectoryBuilder]) =>
    StoreBackendIo._(
        documentsDirBuilder: baseDirectoryBuilder ??
            StoreBackend.defaultBaseDirectoryBuilder ??
            StoreBackendIo.defaultBaseDirectoryBuilder);

class StoreIo extends Store {
  StoreIo(this._file) {
    _logger.fine('Writing into $_file');
  }

  final File _file;

  /// Queued behind saves in flight, whose rename would otherwise bring the file
  /// back right after it was deleted.
  @override
  Future<void> delete() => _saveLock.synchronized(() async {
        if (!_file.existsSync()) {
          return;
        }
        await _file.delete();
      });

  @override
  Future<bool> exists() async {
    return _file.existsSync();
  }

  @override
  Future<String> load() async {
    return _file.readAsString();
  }

  /// Replaces the file, and is never observable half-written.
  ///
  /// **Writing in place is the failure this avoids.** `writeAsString` truncates
  /// the file and then fills it, so a crash, a kill or a flat battery between
  /// those two leaves a perfectly valid file containing half a document — which
  /// reads back as corruption rather than as the previous version. For a store
  /// holding the only copy of something the window is small and the consequence
  /// is total.
  ///
  /// Writing beside and renaming over closes it: `rename` is atomic on a single
  /// filesystem, so a reader sees either the whole old file or the whole new
  /// one and never a prefix of either.
  ///
  /// **The temporary sits next to the target rather than in a temp directory**,
  /// and that is the load-bearing detail: `rename` is atomic only within one
  /// filesystem, and across two it fails outright — EXDEV on Linux and macOS,
  /// and on Windows `MoveFileEx` is not allowed to copy. A temporary in the
  /// system temp directory would make every save on another volume fail, and
  /// the obvious repair, copying instead, is the non-atomic write this
  /// replaces.
  ///
  /// **Every save gets its own temporary**, named
  /// `<file>.<random>.writing`. Two saves sharing one name — two isolates, two
  /// processes, or two un-awaited `save` calls in one isolate — would write
  /// into the same file at once, and the first rename would publish whatever
  /// mix of the two was there at the time. Saves through one [StoreIo] are
  /// additionally queued, so the last call is the one that ends up on disk.
  ///
  /// A temporary left behind by a killed process is harmless: nothing loads
  /// it, and [removeStaleTemporaries] deletes it the next time the store is
  /// opened.
  ///
  /// The rest are edge cases kept as cheap as possible:
  ///
  /// * **A failed write leaves the target untouched** and rethrows. The
  ///   temporary is deleted. A full disk must never cost the previous version.
  /// * **A symlinked store file stays a symlink.** The link is resolved and the
  ///   temporary renamed over the file it points to, so the link keeps working
  ///   and the temporary still shares a filesystem with its target.
  /// * **Permissions survive on Linux and macOS**: the temporary starts as a
  ///   copy of the old file, because `File.copy` keeps the mode, and is then
  ///   truncated and filled. Otherwise a file somebody restricted to `0600`
  ///   would come back with the umask default after the first save. On Linux
  ///   and Android the copy is itself created under the umask, so a restricted
  ///   mode survives, but bits the umask masks (a file widened to `0666`) do
  ///   not.
  /// * **When the safe way is not allowed, the file is written in place**, as
  ///   it was before 2.2.1: when no temporary may be created next to the
  ///   target (a read-only directory holding a writable file), or when
  ///   `rename` is still refused after a few short retries. The retries are for
  ///   Windows, where `MoveFileEx` refuses to replace a file that another
  ///   process — a virus scanner, an indexer, a second instance reading the
  ///   store — has open. Only permission and locking errors qualify, see
  ///   [_mayWriteInPlace]; anything else is rethrown with the target untouched.
  @override
  Future<void> save(String data) => _saveLock.synchronized(() => _save(data));

  final _saveLock = Lock();

  static final _random = Random();

  /// Writes and flushes the temporary; swapped out by tests to stage a full
  /// disk.
  @visibleForTesting
  Future<void> Function(RandomAccessFile out, String data) writeData =
      (out, data) async {
    await out.writeString(data);
    await out.flush();
  };

  /// Replaces [pending] with [target]; swapped out by tests to stage a rename
  /// that fails.
  @visibleForTesting
  Future<void> Function(File pending, String target) renameFile =
      (pending, target) => pending.rename(target);

  /// Delays between attempts at the rename, see [save].
  @visibleForTesting
  static List<Duration> renameRetryDelays = const [
    Duration(milliseconds: 20),
    Duration(milliseconds: 100),
  ];

  Future<void> _save(String data) async {
    final target = await _resolveTarget();
    final pending = File(
      '${target.path}.${_random.nextInt(1 << 32).toRadixString(36)}.writing',
    );

    final RandomAccessFile out;
    try {
      out = await _createPending(target, pending);
    } on FileSystemException catch (e) {
      await _deleteQuietly(pending);
      if (!_mayWriteInPlace(e)) {
        rethrow;
      }
      _logger.warning(
          'Cannot create $pending, writing $target in place instead.', e);
      await target.writeAsString(data, flush: true);
      return;
    }

    try {
      await writeData(out, data);
      // Inside the try: some filesystems report a failed write only on close.
      await out.close();
    } catch (_) {
      await _closeQuietly(out);
      await _deleteQuietly(pending);
      rethrow;
    }

    try {
      await _renameWithRetries(pending, target.path);
    } on FileSystemException catch (e) {
      if (!_mayWriteInPlace(e)) {
        await _deleteQuietly(pending);
        rethrow;
      }
      _logger.warning(
          'Cannot rename $pending over $target, writing in place instead.', e);
      try {
        await target.writeAsString(data, flush: true);
      } finally {
        await _deleteQuietly(pending);
      }
    }
  }

  /// The file to replace: the store file itself, or what it links to.
  Future<File> _resolveTarget() async {
    if (!await FileSystemEntity.isLink(_file.path)) {
      return _file;
    }
    try {
      return File(await _file.resolveSymbolicLinks());
    } on FileSystemException catch (e) {
      // A dangling link: there is no file behind it to keep, so replacing the
      // link with a regular file is the most useful thing left to do.
      _logger.warning('Cannot resolve link $_file, replacing it.', e);
      return _file;
    }
  }

  /// Creates [pending] and opens it for writing, empty.
  ///
  /// On Linux and macOS it starts as a copy of [target] so that it inherits the
  /// mode; truncating an existing file keeps its mode. The copy is best-effort:
  /// if it fails the temporary is created with the umask default, which is no
  /// worse than not copying at all.
  static Future<RandomAccessFile> _createPending(
      File target, File pending) async {
    if (!Platform.isWindows && await target.exists()) {
      try {
        await target.copy(pending.path);
      } on FileSystemException catch (e) {
        _logger.fine('Cannot copy $target to keep its mode.', e);
        await _deleteQuietly(pending);
      }
    }
    return pending.open(mode: FileMode.write);
  }

  Future<void> _renameWithRetries(File pending, String target) async {
    for (final delay in renameRetryDelays) {
      try {
        await renameFile(pending, target);
        return;
      } on FileSystemException catch (e) {
        _logger.fine('Rename of $pending failed, retrying in $delay.', e);
        await Future<void>.delayed(delay);
      }
    }
    await renameFile(pending, target);
  }

  /// Whether [e] means "not allowed here" rather than "this write cannot
  /// succeed", so that writing the target in place is worth a try.
  ///
  /// **An allowlist, because the in-place write truncates first.** On a full
  /// disk, an exhausted quota or a failing device it would empty the target and
  /// then fail to refill it, the one outcome [save] exists to prevent — so
  /// every error not known to be about permission or locking is rethrown with
  /// the target untouched. Both `rename` and creating the temporary can fail
  /// for those reasons, since each needs room for a directory entry.
  ///
  /// EPERM and EACCES on Linux and macOS (the numbers agree on both);
  /// ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION and ERROR_LOCK_VIOLATION on
  /// Windows.
  static bool _mayWriteInPlace(FileSystemException e) {
    final code = e.osError?.errorCode;
    return Platform.isWindows
        ? const {5, 32, 33}.contains(code)
        : const {1, 13}.contains(code);
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      await file.delete();
    } on FileSystemException catch (_) {
      // Already gone, or never created.
    }
  }

  static Future<void> _closeQuietly(RandomAccessFile file) async {
    try {
      await file.close();
    } on FileSystemException catch (_) {
      // The write already failed; that is the error worth reporting.
    }
  }

  /// Deletes temporaries of [file] that a killed process left behind.
  ///
  /// Only those older than [staleAfter], so that a save another process is in
  /// the middle of keeps its temporary. Failures are ignored: a leftover file
  /// is untidy, not harmful.
  static Future<void> removeStaleTemporaries(
    File file, {
    Duration staleAfter = const Duration(hours: 1),
  }) async {
    final pattern = RegExp('^${RegExp.escape(p.basename(file.path))}'
        r'\.([0-9a-z]+\.)?writing$');
    final cutoff = DateTime.now().subtract(staleAfter);
    try {
      await for (final entity in file.parent.list(followLinks: false)) {
        if (entity is! File || !pattern.hasMatch(p.basename(entity.path))) {
          continue;
        }
        try {
          if ((await entity.lastModified()).isBefore(cutoff)) {
            await entity.delete();
          }
        } on FileSystemException catch (_) {
          // Gone already, or not ours to delete.
        }
      }
    } on FileSystemException catch (e) {
      _logger.fine('Cannot look for stale temporaries of $file.', e);
    }
  }
}
