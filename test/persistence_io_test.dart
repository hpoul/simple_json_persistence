import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:simple_json_persistence/src/persistence_io.dart';

/// How [StoreIo] puts bytes on disk.
///
/// **The property under test is what a *reader* can ever see.** A store holding
/// the only copy of something cannot afford a moment where the file on disk is
/// half a document: `writeAsString` truncates and then fills, so a crash
/// between those two leaves a perfectly valid file with a prefix in it, which
/// reads back as corruption rather than as the previous version.
///
/// A real crash cannot be staged here, so these test the mechanism that makes
/// the window impossible — a write beside the target, renamed over it — rather
/// than the crash itself. Failures that need a full disk or a locked file are
/// staged through [StoreIo.writeData] and [StoreIo.renameFile].
void main() {
  late Directory dir;
  late List<Duration> savedRetryDelays;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('sjp_io_test');
    savedRetryDelays = StoreIo.renameRetryDelays;
    StoreIo.renameRetryDelays = const [Duration.zero, Duration.zero];
  });
  tearDown(() {
    StoreIo.renameRetryDelays = savedRetryDelays;
    dir.deleteSync(recursive: true);
  });

  File target() => File(p.join(dir.path, 'store.json'));
  List<String> names(Directory d) =>
      d.listSync().map((e) => p.basename(e.path)).toList()..sort();

  // Staged OS errors, with the code each platform reports for them.
  FileSystemException osFailure(String message, int posix, int windows) =>
      FileSystemException(
          message, 'x', OSError(message, Platform.isWindows ? windows : posix));
  // EACCES, ERROR_ACCESS_DENIED.
  FileSystemException accessDenied() => osFailure('Access denied', 13, 5);
  // ENOSPC, ERROR_DISK_FULL.
  FileSystemException diskFull() => osFailure('No space', 28, 112);
  // EDQUOT (122 on Linux and Android, 69 on macOS), ERROR_DISK_QUOTA_EXCEEDED.
  FileSystemException quotaExceeded() =>
      osFailure('Quota exceeded', Platform.isMacOS ? 69 : 122, 1295);

  test('saves what it was given', () async {
    await StoreIo(target()).save('{"a":1}');
    expect(target().readAsStringSync(), '{"a":1}');
  });

  test('replaces an existing file rather than refusing', () async {
    // The rename is over a file that already exists, which is the ordinary case
    // for a store and the one that behaves differently across platforms.
    final store = StoreIo(target());
    await store.save('{"a":1}');
    await store.save('{"a":2}');
    expect(target().readAsStringSync(), '{"a":2}');
  });

  test('leaves no temporary behind', () async {
    await StoreIo(target()).save('{"a":1}');
    expect(
      names(dir),
      ['store.json'],
      reason: 'a leftover .writing would accumulate one per save',
    );
  });

  test('writes beside the target, so the rename cannot cross filesystems',
      () async {
    // **The load-bearing detail, asserted because it is invisible otherwise.**
    // `rename` is atomic only within one filesystem and fails across two, so a
    // temporary anywhere else breaks saves — and the obvious repair, copying,
    // is the very non-atomic write this replaces.
    final renamed = <String>[];
    final store = StoreIo(target())
      ..renameFile = (pending, to) async {
        renamed.add(pending.path);
        await pending.rename(to);
      };
    await store.save('{"a":1}');
    expect(renamed, hasLength(1));
    expect(p.dirname(renamed.single), dir.path,
        reason: 'the temporary must share a directory with the target');
    expect(p.basename(renamed.single), matches(r'^store\.json\..+\.writing$'));
  });

  test('the old file is intact until the new one is complete', () async {
    // The closest a test gets to the crash: after the temporary is complete and
    // before the rename, a reader of the target still sees the previous
    // document in full.
    final store = StoreIo(target());
    await store.save('{"a":1}');

    String? seenBeforeRename;
    store.renameFile = (pending, to) async {
      seenBeforeRename = target().readAsStringSync();
      expect(pending.readAsStringSync(), '{"a":2}');
      await pending.rename(to);
    };
    await store.save('{"a":2}');
    expect(seenBeforeRename, '{"a":1}',
        reason: 'a half-finished save must not be visible at the target path');
    expect(target().readAsStringSync(), '{"a":2}');
  });

  group('concurrent saves', () {
    // With one fixed temporary name, two saves in flight write into the same
    // file and the first rename publishes the mix: the long document's tail
    // behind the short one's head — a corrupt store from two valid saves.
    final long = '{"a":"${'x' * 100000}"}';
    const short = '{"a":1}';

    test('through one store, the last call wins', () async {
      final store = StoreIo(target());
      for (var i = 0; i < 20; i++) {
        await Future.wait([store.save(long), store.save(short)]);
        expect(target().readAsStringSync(), short);
      }
      expect(names(dir), ['store.json']);
    });

    test('through two stores on one file, one whole document wins', () async {
      // Two isolates or processes: nothing orders them, so either may win,
      // but whichever does must be a complete document.
      final a = StoreIo(target());
      final b = StoreIo(target());
      for (var i = 0; i < 20; i++) {
        await Future.wait([a.save(long), b.save(short)]);
        expect(target().readAsStringSync(), anyOf(long, short));
      }
      expect(names(dir), ['store.json']);
    });
  });

  group('a failed write', () {
    test('leaves the target untouched, cleans up and rethrows', () async {
      final store = StoreIo(target());
      await store.save('{"a":1}');

      store.writeData = (out, data) async {
        await out.writeString(data.substring(0, 3));
        throw diskFull();
      };
      await expectLater(
          store.save('{"a":2}'), throwsA(isA<FileSystemException>()));

      expect(target().readAsStringSync(), '{"a":1}',
          reason: 'a full disk must never cost the previous version');
      expect(names(dir), ['store.json'], reason: 'the partial temporary');
    });
  });

  group('a failed rename', () {
    test('is retried, for files that are only briefly held open', () async {
      var attempts = 0;
      final store = StoreIo(target())
        ..renameFile = (pending, to) async {
          if (++attempts == 1) {
            throw accessDenied();
          }
          await pending.rename(to);
        };
      await store.save('{"a":1}');
      expect(attempts, 2);
      expect(target().readAsStringSync(), '{"a":1}');
      expect(names(dir), ['store.json']);
    });

    test('falls back to writing in place once retries run out', () async {
      // What Windows does when another process holds the target open without
      // sharing delete access: the save still lands, just not atomically.
      final store = StoreIo(target());
      await store.save('{"a":1}');

      var attempts = 0;
      store.renameFile = (pending, to) async {
        attempts++;
        throw accessDenied();
      };
      await store.save('{"a":2}');

      expect(attempts, StoreIo.renameRetryDelays.length + 1);
      expect(target().readAsStringSync(), '{"a":2}');
      expect(names(dir), ['store.json']);
    });

    // Writing in place truncates first, so it is only tried for errors known
    // to be about permission or locking. For anything else the refill may be
    // what fails, and the old file must survive.
    for (final (name, error) in [
      ('a full disk', diskFull),
      ('an exhausted quota', quotaExceeded),
      (
        'an error without an OS code',
        () => const FileSystemException('Something broke', 'x')
      ),
    ]) {
      test('on $name is not followed by a write in place', () async {
        final store = StoreIo(target());
        await store.save('{"a":1}');

        var attempts = 0;
        store.renameFile = (pending, to) async {
          attempts++;
          throw error();
        };
        await expectLater(
            store.save('{"a":2}'), throwsA(isA<FileSystemException>()));

        expect(attempts, StoreIo.renameRetryDelays.length + 1);
        expect(target().readAsStringSync(), '{"a":1}');
        expect(names(dir), ['store.json'], reason: 'the complete temporary');
      });
    }
  });

  test('delete waits for a save in flight', () async {
    // Otherwise the save's rename brings the file back right after the delete.
    final store = StoreIo(target());
    await store.save('{"a":1}');

    final saving = store.save('{"a":2}');
    final deleting = store.delete();
    await Future.wait([saving, deleting]);

    expect(target().existsSync(), isFalse);
    expect(names(dir), isEmpty);
  });

  group('on POSIX', skip: Platform.isWindows ? 'POSIX only' : null, () {
    test('keeps the mode of the file it replaces', () async {
      await StoreIo(target()).save('{"a":1}');
      Process.runSync('chmod', ['600', target().path]);

      await StoreIo(target()).save('{"a":2}');
      expect(target().statSync().mode & 0x1ff, 0x180 /* 0600 */);
      expect(target().readAsStringSync(), '{"a":2}');
    });

    test('a symlinked store file stays a link to the file it names', () async {
      final elsewhere = Directory(p.join(dir.path, 'elsewhere'))..createSync();
      final real = File(p.join(elsewhere.path, 'real.json'))
        ..writeAsStringSync('{"a":1}');
      final link = Link(p.join(dir.path, 'store.json'))..createSync(real.path);

      await StoreIo(target()).save('{"a":2}');

      expect(FileSystemEntity.isLinkSync(link.path), isTrue,
          reason: 'replacing the link would leave the real file behind');
      expect(real.readAsStringSync(), '{"a":2}');
      expect(names(elsewhere), ['real.json']);
      expect(names(dir), ['elsewhere', 'store.json']);
    });

    test('writes in place when no temporary can be created', () async {
      // A read-only directory holding a writable file: the atomic way is
      // impossible, but the save that worked before 2.2.1 must still work.
      await StoreIo(target()).save('{"a":1}');
      Process.runSync('chmod', ['555', dir.path]);
      addTearDown(() => Process.runSync('chmod', ['755', dir.path]));

      await StoreIo(target()).save('{"a":2}');
      expect(target().readAsStringSync(), '{"a":2}');
    });
  });

  group('removeStaleTemporaries', () {
    test('deletes old temporaries of this store and nothing else', () async {
      final old = DateTime.now().subtract(const Duration(hours: 2));
      File touch(String name, {DateTime? modified}) {
        final f = File(p.join(dir.path, name))..writeAsStringSync('half a doc');
        if (modified != null) {
          f.setLastModifiedSync(modified);
        }
        return f;
      }

      touch('store.json', modified: old);
      touch('store.json.k3x9.writing', modified: old);
      touch('store.json.writing', modified: old); // name before 2.2.1
      touch('store.json.fresh1.writing'); // another save in flight
      touch('other.json.k3x9.writing', modified: old);
      touch('store.json.bak', modified: old);

      await StoreIo.removeStaleTemporaries(target());

      expect(names(dir), [
        'other.json.k3x9.writing',
        'store.json',
        'store.json.bak',
        'store.json.fresh1.writing',
      ]);
    });

    test('runs when the backend opens a store', () async {
      // The cleanup is only worth anything if opening a store triggers it.
      final orphan = File(p.join(dir.path, 'store.json.k3x9.writing'))
        ..writeAsStringSync('half a doc')
        ..setLastModifiedSync(
            DateTime.now().subtract(const Duration(hours: 2)));
      File(p.join(dir.path, 'store.json')).writeAsStringSync('{"a":1}');

      final store =
          await createStoreBackend(() async => dir.path).storeForFile('store');

      expect(orphan.existsSync(), isFalse);
      expect(await store.load(), '{"a":1}');
    });

    test('is quiet about a directory that does not exist', () async {
      await StoreIo.removeStaleTemporaries(
          File(p.join(dir.path, 'missing', 'store.json')));
    });
  });
}
