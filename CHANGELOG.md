## 2.2.1

* Saving no longer truncates the store file and refills it. If the app was killed
  between the two, the file was left empty or half-written. The new contents are
  now written to a temporary file next to the store and renamed over it, so the
  file on disk is always either the old version or the new one.
  * A failed write, for example on a full disk, leaves the old file untouched
    and rethrows.
  * Concurrent saves (un-awaited calls, isolates, processes) each use their
    own temporary file, so they can no longer mix their contents. Saves through
    one store are applied in call order.
  * A symlinked store file stays a symlink, and on Linux and macOS the file's
    permissions are kept.
  * If the safe way is not allowed, the file is written in place as before:
    when creating a temporary file next to the store is denied, or when the
    rename is still denied after a few retries (Windows, when another process
    holds the file open). Only permission and locking errors take this path;
    any other error (full disk, quota, I/O) is rethrown with the old file
    untouched.
  * `delete()` waits for saves in flight, which could otherwise recreate the
    file right after it was deleted.
  * Temporary files left behind by a killed process are deleted when the store
    is next opened, once they are more than an hour old.

## 2.2.0

* Initial support for package:web (wasm)

## 2.1.0+2

* Mark `name` and `customName` as `@NonNls` from (string_literal_finder)[https://pub.dev/packages/string_literal_finder].

## 2.1.0+1

* Make `name` constructor required. If you forget this, your data might be lost
  if you rename your class file.

## 2.0.1+1

* Overload `update` in `SimpleJsonPersistenceWithDefault` to have non-nullable parameter.

## 2.0.1

* Allow passing of `name` to constructor.
  On JavaScript it would take the minified name otherwise.

## 2.0.0

* Stable Null safety release.

## 2.0.0-nullsafety.4

* Support for null safety.

## [1.0.3]

* Fixed bug where `SimpleJsonPersistence.delete()` did not correctly update cached value.

## [1.0.2]

* Use [getLibraryDirectory] on windows instead of [getApplicationDocumentsDirectory].
* Allow customizing base directory via [StoreBackend.defaultBaseDirectoryBuilder].

## [1.0.1]

* Make sure only one call to [update] runs at a time.
  (ie. fix race condition when two calls to update happens at the same time, 
  one would be overwritten by the other)

## [1.0.0+1]

* Fixed possible race condition with creating folders not being `await`ed.

## [1.0.0]

* Added .update() convenience method.

## [1.0.0-dev.2]

* make sure directories are created during initialization.

## [1.0.0-dev.1]  - 2020-04-21

* Refactored api, made it more simple
* Support for flutter web by using local s torage.

## [0.2.0] - 2019-01-07

* Upgrade to rxdart 0.23

## [0.1.1+2] - 2019-09-16

* Possible bug fix not correctly caching loaded files.

## [0.1.1+1] - 2019-08-19

* Added LICENSE file and more documentation.

## [0.1.1] - 2019-08-09

* Allow custom names for storage.
* Added simple example application.
* More test coverage.

## [0.1.0+1] - dartfmt

## [0.1.0] - 2019-08-09

* Initial Release
