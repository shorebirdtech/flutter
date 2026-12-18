// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart';

import '../base/file_system.dart';
import '../base/logger.dart';
import '../base/platform.dart';
import '../build_info.dart';
import '../cache.dart';
import 'native_build_cache.dart';
import 'native_fingerprint.dart';
import 'native_shell_cache_store.dart';
import 'native_shell_manifest.dart';

/// Shared native build cache session with lock-held snapshot restore.
///
/// Copies cached entries into an isolated temporary directory while
/// [ShorebirdNativeBuildCache.tryRestore] holds the store's per-key lock so
/// asynchronous swap work never reads from a live entry that another process
/// may evict or replace.
class NativeBuildCacheSession<T extends FileSystemEntity> {
  NativeBuildCacheSession({
    required this._cache,
    required this.cacheKey,
    required this._fileSystem,
    required this._tempPrefix,
    required this._snapshot,
    required this._swap,
    required this._stageForPopulate,
  });

  final ShorebirdNativeBuildCache _cache;

  /// Cache store key backing this build session.
  final String cacheKey;

  final FileSystem _fileSystem;
  final String _tempPrefix;
  final T? Function(Directory entryDir, Directory tempDir) _snapshot;
  final Future<NativeBuildCacheSwapResult<T>> Function(T snapped) _swap;
  final void Function(T artifact, Directory stagingDir) _stageForPopulate;

  /// Attempts to restore and swap a cached entry for [cacheKey].
  ///
  /// Returns the swapped artifact on a hit, or null on miss, corruption, or
  /// fallback. Always removes the temporary snapshot directory before returning.
  Future<T?> tryRestore() async {
    Directory? snapshotDir;
    T? snapped;
    try {
      final NativeBuildCacheSwapResult<T>? result = await _cache.tryRestore<T>(
        key: cacheKey,
        onHit: (Directory entryDir, NativeShellManifest _) {
          snapshotDir = _fileSystem.systemTempDirectory.createTempSync(_tempPrefix);
          snapped = _snapshot(entryDir, snapshotDir!);
        },
        restore: (_) async {
          final target = snapped;
          if (target == null) {
            return NativeBuildCacheSwapResult<T>.fallback('missing_cached_shell');
          }
          return _swap(target);
        },
      );
      return result != null && result.isHit ? result.value : null;
    } finally {
      final dir = snapshotDir;
      if (dir != null) {
        try {
          if (dir.existsSync()) {
            dir.deleteSync(recursive: true);
          }
        } on FileSystemException {
          // Best-effort cleanup of snapshot staging directory.
        }
      }
    }
  }

  /// Stores [artifact] under [cacheKey] when caching is active and [artifact]
  /// exists on disk.
  ///
  /// Best-effort: swallows existence-check and staging errors so cache
  /// population never fails a build.
  void populate(T? artifact) {
    if (artifact == null) {
      return;
    }
    try {
      if (!artifact.existsSync()) {
        return;
      }
    } on FileSystemException {
      return;
    }
    _cache.populateEntry(
      cacheKey,
      (Directory stagingDir) => _stageForPopulate(artifact, stagingDir),
    );
  }
}

/// Opens a [ShorebirdNativeBuildCache] coordinator for a build when eligible.
///
/// Returns null without recording trace args when [BuildInfo.nativeCache] is
/// false. Returns null after recording CI bypass or the first applicable
/// fallback reason when the build cannot use the local cache.
({ShorebirdNativeBuildCache cache, String flutterRoot})? openNativeBuildCache({
  required BuildInfo buildInfo,
  required FileSystem fileSystem,
  required Platform platform,
  required Logger logger,
  required bool hasOutput,
  String? fallbackReason,
  void Function(Map<String, Object?> nativeCacheArgs)? onTraceArgs,
  @visibleForTesting NativeShellCacheStore? store,
  @visibleForTesting String? flutterRootOverride,
}) {
  if (!buildInfo.nativeCache) {
    return null;
  }
  final cache = ShorebirdNativeBuildCache(
    enabled: true,
    platform: platform,
    logger: logger,
    store: store ?? NativeShellCacheStore(fileSystem: fileSystem, platform: platform),
    onTraceArgs: onTraceArgs,
  );
  if (!cache.isEnabled) {
    cache.recordBypassForCi();
    return null;
  }
  final String? flutterRoot = flutterRootOverride ?? Cache.flutterRoot;
  final String? reason =
      fallbackReason ??
      (buildInfo.codeSizeDirectory != null ? 'code_size_analysis' : null) ??
      (buildInfo.mode != BuildMode.release && buildInfo.mode != BuildMode.profile
          ? 'unsupported_build_mode'
          : null) ??
      (flutterRoot == null || flutterRoot.trim().isEmpty || !hasOutput ? 'invalid_request' : null);
  if (reason != null) {
    cache.recordFallback(reason);
    return null;
  }
  return (cache: cache, flutterRoot: flutterRoot!);
}

/// Computes `<prefix>_<fingerprint.hash>`, recording `fingerprint_error` and
/// returning null if [computeFingerprint] throws.
String? computeNativeCacheKey({
  required ShorebirdNativeBuildCache cache,
  required String prefix,
  required NativeFingerprint Function() computeFingerprint,
}) {
  try {
    return '${prefix}_${computeFingerprint().hash}';
  } on Object {
    cache.recordFallback('fingerprint_error');
    return null;
  }
}

/// Converts a nullable swap output and optional failure reason into a
/// [NativeBuildCacheSwapResult].
NativeBuildCacheSwapResult<T> toNativeBuildCacheSwapResult<T>({
  required T? value,
  String? failureReason,
  int? swapMs,
  int? signMs,
  int? assembleMs,
}) {
  if (value != null) {
    return NativeBuildCacheSwapResult<T>.hit(
      value,
      swapMs: swapMs,
      signMs: signMs,
      assembleMs: assembleMs,
    );
  }
  return NativeBuildCacheSwapResult<T>.fallback(
    failureReason ?? 'swap_failed',
    swapMs: swapMs,
    signMs: signMs,
    assembleMs: assembleMs,
  );
}

/// Reads the trimmed Flutter engine revision from
/// `<flutterRoot>/bin/internal/engine.version`, or `'unknown'` when absent.
String readFlutterEngineRevision(FileSystem fileSystem, String flutterRoot) {
  final File versionFile = fileSystem.file(
    fileSystem.path.join(flutterRoot, 'bin', 'internal', 'engine.version'),
  );
  if (!versionFile.existsSync()) {
    return 'unknown';
  }
  return versionFile.readAsStringSync().trim();
}
