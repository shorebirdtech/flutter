// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io' show pid;

import 'package:meta/meta.dart';

import '../base/file_system.dart';
import '../base/platform.dart';
import 'native_shell_manifest.dart';

const int kDefaultNativeShellCacheMaxBytes = 5 * 1024 * 1024 * 1024;
const Duration kDefaultOrphanTmpAge = Duration(hours: 1);
const String _kLocksDirName = '.locks';
const String _kGcLockFileName = '.gc.lock';
const String _kTmpPrefix = '.tmp-';
final RegExp _kSafeKeyPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');
final RegExp _kTmpKeyPattern = RegExp(r'^\.tmp-(.+)-\d+(?:-old)?$');

enum NativeShellCacheLookupStatus { hit, miss, corrupted }

class NativeShellCacheLookup {
  const NativeShellCacheLookup.hit({required this.entryDir, required this.manifest})
    : status = NativeShellCacheLookupStatus.hit,
      failure = null,
      detail = null;

  const NativeShellCacheLookup.miss()
    : status = NativeShellCacheLookupStatus.miss,
      entryDir = null,
      manifest = null,
      failure = null,
      detail = null;

  const NativeShellCacheLookup.corrupted(this.failure, this.detail)
    : status = NativeShellCacheLookupStatus.corrupted,
      entryDir = null,
      manifest = null;

  final NativeShellCacheLookupStatus status;
  final Directory? entryDir;
  final NativeShellManifest? manifest;
  final NativeShellManifestFailure? failure;
  final String? detail;

  bool get isHit => status == NativeShellCacheLookupStatus.hit;
}

enum NativeShellCachePutStatus { stored, readOnlyFallback }

class NativeShellCacheStore {
  NativeShellCacheStore({
    required FileSystem fileSystem,
    required Platform platform,
    @visibleForTesting Directory? shorebirdRootOverride,
    this.maxBytes = kDefaultNativeShellCacheMaxBytes,
    this.orphanTmpAge = kDefaultOrphanTmpAge,
    DateTime Function()? clock,
  }) : _fs = fileSystem,
       _rootDir = _resolveRootDir(fileSystem, platform, shorebirdRootOverride),
       _clock = clock ?? DateTime.now;

  final FileSystem _fs;
  final Directory? _rootDir;
  final int maxBytes;
  final Duration orphanTmpAge;
  final DateTime Function() _clock;

  Directory? get cacheRoot => _rootDir?.childDirectory('cache').childDirectory('native_shells');
  File? get saltFile => _rootDir?.childFile(kNativeCacheMachineSaltFileName);

  /// Looks up [key], verifies its manifest, touches its LRU timestamp on hit,
  /// and optionally runs [onHit] while holding the per-key lock.
  NativeShellCacheLookup lookup(
    String key, {
    void Function(Directory entryDir, NativeShellManifest manifest)? onHit,
  }) {
    _validateKey(key);
    final Directory? root = cacheRoot;
    final File? salt = saltFile;
    if (root == null || salt == null || !root.existsSync()) {
      return const NativeShellCacheLookup.miss();
    }
    return _withKeyLockOrReadOnly<NativeShellCacheLookup>(
      root,
      key,
      (bool readOnly) => _lookupUnlocked(root, salt, key, readOnly: readOnly, onHit: onHit),
    );
  }

  /// Stages [key] in `.tmp-<key>-<pid>`, writes its manifest, atomically commits
  /// it into [cacheRoot], and runs best-effort orphan recovery and LRU trim.
  NativeShellCachePutStatus put(String key, void Function(Directory stagingDir) populate) {
    _validateKey(key);
    final Directory? root = cacheRoot;
    final File? salt = saltFile;
    if (root == null || salt == null) {
      return NativeShellCachePutStatus.readOnlyFallback;
    }
    try {
      root.createSync(recursive: true);
    } on FileSystemException {
      return NativeShellCachePutStatus.readOnlyFallback;
    }
    final NativeShellCachePutStatus status =
        _withLock<NativeShellCachePutStatus>(
          _keyLockFile(root, key),
          blocking: true,
          () => _putUnderLock(root, salt, key, populate),
        ) ??
        NativeShellCachePutStatus.readOnlyFallback;

    if (status == NativeShellCachePutStatus.stored) {
      recoverOrphans();
      trimToBudget(protectedKey: key);
    }
    return status;
  }

  /// Removes orphaned `.tmp-*` entries older than [orphanTmpAge] whose key lock
  /// is not held by another process.
  int recoverOrphans() {
    final Directory? root = cacheRoot;
    if (root == null || !root.existsSync()) {
      return 0;
    }
    final DateTime now = _clock();
    var removed = 0;
    final List<FileSystemEntity> children;
    try {
      children = root.listSync(followLinks: false);
    } on FileSystemException {
      return 0;
    }
    for (final entity in children) {
      final String name = _fs.path.basename(entity.path);
      if (!name.startsWith(_kTmpPrefix)) {
        continue;
      }
      if (entity is Link) {
        if (_tryDelete(entity)) {
          removed++;
        }
        continue;
      }
      final DateTime modified;
      try {
        modified = entity.statSync().modified;
      } on FileSystemException {
        continue;
      }
      if (now.difference(modified) < orphanTmpAge) {
        continue;
      }
      final String? ownerKey = _parseTmpOwnerKey(name);
      if (ownerKey != null) {
        final bool? deleted = _withLock<bool>(
          _keyLockFile(root, ownerKey),
          blocking: false,
          () => _tryDelete(entity),
        );
        if (deleted ?? false) {
          removed++;
        }
      } else if (_tryDelete(entity)) {
        removed++;
      }
    }
    return removed;
  }

  /// Soft-trims the oldest entries until total size is at or below [maxBytes],
  /// never evicting [protectedKey] or entries locked by another process.
  int trimToBudget({String? protectedKey}) {
    final Directory? root = cacheRoot;
    if (root == null || !root.existsSync() || maxBytes < 0) {
      return 0;
    }
    return _withLock<int>(
          root.childDirectory(_kLocksDirName).childFile(_kGcLockFileName),
          blocking: false,
          () => _trimUnderGcLock(root, protectedKey: protectedKey),
        ) ??
        0;
  }

  NativeShellCacheLookup _lookupUnlocked(
    Directory root,
    File saltFile,
    String key, {
    required bool readOnly,
    void Function(Directory entryDir, NativeShellManifest manifest)? onHit,
  }) {
    final Directory entryDir = root.childDirectory(key);
    final FileSystemEntityType type = _fs.typeSync(entryDir.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return const NativeShellCacheLookup.miss();
    }
    if (type == FileSystemEntityType.link) {
      if (!readOnly) {
        _tryDelete(_fs.link(entryDir.path));
      }
      return const NativeShellCacheLookup.corrupted(
        NativeShellManifestFailure.symlinkDetected,
        'Cache entry root is a symlink.',
      );
    }
    if (type != FileSystemEntityType.directory) {
      return const NativeShellCacheLookup.miss();
    }
    final String? machineSalt = NativeShellManifest.readMachineSalt(saltFile);
    if (machineSalt == null) {
      return const NativeShellCacheLookup.corrupted(
        NativeShellManifestFailure.bindingMismatch,
        'Machine salt is missing or invalid.',
      );
    }
    final NativeShellManifestVerification verification = NativeShellManifest.verify(
      entryDir: entryDir,
      cacheRoot: root,
      machineSalt: machineSalt,
      key: key,
    );
    if (!verification.isValid) {
      if (!readOnly) {
        _tryDelete(entryDir);
      }
      return NativeShellCacheLookup.corrupted(verification.failure, verification.detail);
    }
    if (!readOnly) {
      try {
        entryDir.childFile(kNativeShellManifestFileName).setLastModifiedSync(_clock());
      } on FileSystemException {
        // Read-only or restricted filesystem; entry is still valid.
      }
    }
    final NativeShellManifest manifest = verification.manifest!;
    onHit?.call(entryDir, manifest);
    return NativeShellCacheLookup.hit(entryDir: entryDir, manifest: manifest);
  }

  NativeShellCachePutStatus _putUnderLock(
    Directory root,
    File saltFile,
    String key,
    void Function(Directory stagingDir) populate,
  ) {
    final String machineSalt;
    try {
      machineSalt = NativeShellManifest.loadOrCreateMachineSalt(saltFile);
    } on FileSystemException {
      return NativeShellCachePutStatus.readOnlyFallback;
    }
    final Directory stagingDir = root.childDirectory('$_kTmpPrefix$key-$pid');
    final Directory backupDir = root.childDirectory('$_kTmpPrefix$key-$pid-old');
    final Directory targetDir = root.childDirectory(key);
    try {
      _deleteIfExists(stagingDir);
      stagingDir.createSync(recursive: true);
      populate(stagingDir);
      final NativeShellManifest manifest = NativeShellManifest.generate(
        entryDir: stagingDir,
        cacheRoot: root,
        machineSalt: machineSalt,
        key: key,
      );
      manifest.writeTo(stagingDir);
      try {
        stagingDir.childFile(kNativeShellManifestFileName).setLastModifiedSync(_clock());
      } on FileSystemException {
        // Best-effort LRU timestamp alignment with injected clock.
      }
      _replaceDirectory(stagingDir, targetDir, backupDir);
      return NativeShellCachePutStatus.stored;
    } on FileSystemException {
      _tryDelete(stagingDir);
      return NativeShellCachePutStatus.readOnlyFallback;
    } catch (_) {
      _tryDelete(stagingDir);
      rethrow;
    }
  }

  void _replaceDirectory(Directory stagingDir, Directory targetDir, Directory backupDir) {
    final FileSystemEntityType targetType = _fs.typeSync(targetDir.path, followLinks: false);
    if (targetType == FileSystemEntityType.notFound) {
      stagingDir.renameSync(targetDir.path);
      return;
    }
    if (targetType == FileSystemEntityType.link) {
      _fs.link(targetDir.path).deleteSync();
      stagingDir.renameSync(targetDir.path);
      return;
    }
    if (targetType == FileSystemEntityType.file) {
      _fs.file(targetDir.path).deleteSync();
      stagingDir.renameSync(targetDir.path);
      return;
    }
    // Windows rejects Directory.renameSync when target exists, and POSIX rejects
    // it for non-empty directories, so swap via a sibling backup directory.
    _deleteIfExists(backupDir);
    targetDir.renameSync(backupDir.path);
    try {
      stagingDir.renameSync(targetDir.path);
    } on FileSystemException {
      if (!targetDir.existsSync() && backupDir.existsSync()) {
        try {
          backupDir.renameSync(targetDir.path);
        } on FileSystemException {
          // Best-effort rollback; orphan recovery cleans up leftover .tmp-*.
        }
      }
      rethrow;
    }
    _tryDelete(backupDir);
  }

  int _trimUnderGcLock(Directory root, {String? protectedKey}) {
    final List<FileSystemEntity> children;
    try {
      children = root.listSync(followLinks: false);
    } on FileSystemException {
      return 0;
    }
    final entries = <_CacheEntryStat>[];
    var totalBytes = 0;
    for (final entity in children) {
      final String name = _fs.path.basename(entity.path);
      if (name == _kLocksDirName || name.startsWith(_kTmpPrefix) || entity is! Directory) {
        continue;
      }
      final _CacheEntryStat? stat = _statEntry(entity, name);
      if (stat != null) {
        entries.add(stat);
        totalBytes += stat.sizeBytes;
      }
    }
    if (totalBytes <= maxBytes) {
      return 0;
    }
    entries.sort((_CacheEntryStat a, _CacheEntryStat b) {
      final int cmp = a.lastUsed.compareTo(b.lastUsed);
      return cmp != 0 ? cmp : a.key.compareTo(b.key);
    });
    var evicted = 0;
    for (final entry in entries) {
      if (totalBytes <= maxBytes) {
        break;
      }
      if (entry.key == protectedKey) {
        continue;
      }
      final bool? deleted = _withLock<bool>(
        _keyLockFile(root, entry.key),
        blocking: false,
        () => _tryDelete(entry.dir),
      );
      if (deleted ?? false) {
        totalBytes -= entry.sizeBytes;
        evicted++;
      }
    }
    return evicted;
  }

  _CacheEntryStat? _statEntry(Directory dir, String key) {
    try {
      final File manifest = dir.childFile(kNativeShellManifestFileName);
      final DateTime lastUsed = manifest.existsSync()
          ? manifest.statSync().modified
          : dir.statSync().modified;
      var sizeBytes = 0;
      for (final FileSystemEntity entity in dir.listSync(recursive: true, followLinks: false)) {
        if (entity is File) {
          sizeBytes += entity.lengthSync();
        }
      }
      return _CacheEntryStat(key: key, dir: dir, lastUsed: lastUsed, sizeBytes: sizeBytes);
    } on FileSystemException {
      return null;
    }
  }

  File _keyLockFile(Directory root, String key) =>
      root.childDirectory(_kLocksDirName).childFile('$key.lock');

  T _withKeyLockOrReadOnly<T>(Directory root, String key, T Function(bool readOnly) action) =>
      _withLock<T>(_keyLockFile(root, key), blocking: true, () => action(false)) ?? action(true);

  T? _withLock<T>(File lockFile, T Function() action, {required bool blocking}) {
    final RandomAccessFile? raf = _openLock(lockFile, blocking: blocking);
    if (raf == null) {
      return null;
    }
    try {
      return action();
    } finally {
      _closeLock(raf);
    }
  }

  RandomAccessFile? _openLock(File lockFile, {required bool blocking}) {
    RandomAccessFile? raf;
    try {
      lockFile.parent.createSync(recursive: true);
      raf = lockFile.openSync(mode: FileMode.append);
      raf.lockSync(blocking ? FileLock.blockingExclusive : FileLock.exclusive);
      return raf;
    } on FileSystemException {
      if (raf != null) {
        try {
          raf.closeSync();
        } on FileSystemException {
          // Ignore close error during lock failure cleanup.
        }
      }
      return null;
    }
  }

  void _closeLock(RandomAccessFile raf) {
    try {
      raf.unlockSync();
    } on FileSystemException {
      // Closing the handle releases the lock even if unlockSync fails.
    } finally {
      try {
        raf.closeSync();
      } on FileSystemException {
        // Ignore close error on teardown.
      }
    }
  }

  void _deleteIfExists(FileSystemEntity entity) {
    final FileSystemEntityType type = _fs.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return;
    }
    if (type == FileSystemEntityType.link) {
      _fs.link(entity.path).deleteSync();
    } else if (type == FileSystemEntityType.directory) {
      _fs.directory(entity.path).deleteSync(recursive: true);
    } else {
      _fs.file(entity.path).deleteSync();
    }
  }

  bool _tryDelete(FileSystemEntity entity) {
    try {
      _deleteIfExists(entity);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static Directory? _resolveRootDir(FileSystem fs, Platform platform, Directory? override) {
    if (override != null) {
      return override;
    }
    final String? home = FileSystemUtils(fileSystem: fs, platform: platform).homeDirPath;
    if (home == null || home.isEmpty) {
      return null;
    }
    return fs.directory(fs.path.join(home, '.shorebird'));
  }

  static void _validateKey(String key) {
    if (key.isEmpty || !_kSafeKeyPattern.hasMatch(key) || key.contains('..')) {
      throw ArgumentError.value(key, 'key', 'must be a safe single path segment');
    }
  }

  static String? _parseTmpOwnerKey(String name) {
    final RegExpMatch? match = _kTmpKeyPattern.firstMatch(name);
    final String? candidate = match?.group(1);
    if (candidate == null || !_kSafeKeyPattern.hasMatch(candidate) || candidate.contains('..')) {
      return null;
    }
    return candidate;
  }
}

class _CacheEntryStat {
  const _CacheEntryStat({
    required this.key,
    required this.dir,
    required this.lastUsed,
    required this.sizeBytes,
  });

  final String key;
  final Directory dir;
  final DateTime lastUsed;
  final int sizeBytes;
}
