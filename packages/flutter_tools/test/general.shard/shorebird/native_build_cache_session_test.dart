// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/shorebird/native_build_cache.dart';
import 'package:flutter_tools/src/shorebird/native_build_cache_session.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';

import '../../src/common.dart';
import '../../src/shorebird_no_sync_file_system.dart';

void main() {
  group('NativeBuildCacheSession', () {
    const FileSystem fs = NoSyncLocalFileSystem();
    late Directory tempDir;
    late BufferLogger logger;
    late NativeShellCacheStore store;

    setUp(() {
      tempDir = fs.systemTempDirectory.createTempSync('native_build_cache_session_test_');
      logger = BufferLogger.test();
      store = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(),
        shorebirdRootOverride: tempDir.childDirectory('shorebird'),
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    ShorebirdNativeBuildCache makeCache({
      bool enabled = true,
      Map<String, String> environment = const <String, String>{},
      void Function(Map<String, Object?>)? onTraceArgs,
    }) => ShorebirdNativeBuildCache(
      enabled: enabled,
      platform: FakePlatform(environment: environment),
      logger: logger,
      store: store,
      onTraceArgs: onTraceArgs,
    );

    testWithoutContext(
      'snapshots inside onHit, isolates swap from entry deletion, and cleans up',
      () async {
        const key = 'android_apk_abc123';
        store.put(key, (Directory staging) {
          staging.childFile('shell.apk').writeAsStringSync('cached-shell-bytes');
        });

        final File output = tempDir.childFile('out.apk');
        Directory? seenSnapshotDir;
        var lockHeldDuringSnapshot = false;
        final events = <String>[];
        final traceArgs = <Map<String, Object?>>[];
        final ShorebirdNativeBuildCache cache = makeCache(onTraceArgs: traceArgs.add);

        final session = NativeBuildCacheSession<File>(
          cache: cache,
          cacheKey: key,
          fileSystem: fs,
          tempPrefix: 'nbcs_test_hit_',
          snapshot: (Directory entryDir, Directory snapDir) {
            events.add('snapshot');
            seenSnapshotDir = snapDir;
            final File lockFile = store.cacheRoot!.childDirectory('.locks').childFile('$key.lock');
            lockHeldDuringSnapshot = lockFile.existsSync();
            return entryDir.childFile('shell.apk').copySync(snapDir.childFile('shell.apk').path);
          },
          swap: (File snapped) async {
            events.add('swap');
            // Removing the cached entry before reading verifies swap uses the snapshot.
            store.cacheRoot!.childDirectory(key).deleteSync(recursive: true);
            expect(snapped.existsSync(), isTrue);
            output.writeAsStringSync(snapped.readAsStringSync());
            return toNativeBuildCacheSwapResult<File>(
              value: output,
              swapMs: 12,
              signMs: 5,
              assembleMs: 30,
            );
          },
          stageForPopulate: (File artifact, Directory staging) {},
        );

        final File? restored = await session.tryRestore();
        expect(restored?.path, output.path);
        expect(output.readAsStringSync(), 'cached-shell-bytes');
        expect(events, <String>['snapshot', 'swap']);
        expect(lockHeldDuringSnapshot, isTrue);
        expect(seenSnapshotDir, isNotNull);
        expect(seenSnapshotDir!.existsSync(), isFalse);
        expect(traceArgs.single, <String, Object?>{
          'outcome': 'hit',
          'swapMs': 12,
          'signMs': 5,
          'assembleMs': 30,
        });
      },
    );

    testWithoutContext(
      'records missing_cached_shell and cleans up when snapshot returns null',
      () async {
        const key = 'android_apk_missing';
        store.put(key, (Directory staging) {
          staging.childFile('other.txt').writeAsStringSync('not-a-shell');
        });

        Directory? seenSnapshotDir;
        var swapCalled = false;
        final ShorebirdNativeBuildCache cache = makeCache();

        final session = NativeBuildCacheSession<File>(
          cache: cache,
          cacheKey: key,
          fileSystem: fs,
          tempPrefix: 'nbcs_test_null_',
          snapshot: (Directory entryDir, Directory snapDir) {
            seenSnapshotDir = snapDir;
            return null;
          },
          swap: (File snapped) async {
            swapCalled = true;
            return NativeBuildCacheSwapResult<File>.hit(snapped);
          },
          stageForPopulate: (File artifact, Directory staging) {},
        );

        expect(await session.tryRestore(), isNull);
        expect(swapCalled, isFalse);
        expect(seenSnapshotDir, isNotNull);
        expect(seenSnapshotDir!.existsSync(), isFalse);
        expect(cache.lastRecord?.outcome, NativeBuildCacheOutcome.fallback);
        expect(cache.lastRecord?.fallbackReason, 'missing_cached_shell');
      },
    );

    testWithoutContext('cleans up snapshot dir when snapshot or swap throws', () async {
      const key = 'android_apk_throw';
      store.put(key, (Directory staging) {
        staging.childFile('shell.apk').writeAsStringSync('bytes');
      });

      Directory? snapThrowDir;
      final ShorebirdNativeBuildCache snapCache = makeCache();
      final snapSession = NativeBuildCacheSession<File>(
        cache: snapCache,
        cacheKey: key,
        fileSystem: fs,
        tempPrefix: 'nbcs_test_snap_err_',
        snapshot: (Directory entryDir, Directory snapDir) {
          snapThrowDir = snapDir;
          throw const FileSystemException('copy failed');
        },
        swap: (File snapped) async => fail('swap should not run'),
        stageForPopulate: (File artifact, Directory staging) {},
      );
      expect(await snapSession.tryRestore(), isNull);
      expect(snapThrowDir, isNotNull);
      expect(snapThrowDir!.existsSync(), isFalse);
      expect(snapCache.lastRecord?.fallbackReason, 'swap_error');

      Directory? swapThrowDir;
      final ShorebirdNativeBuildCache swapCache = makeCache();
      final swapSession = NativeBuildCacheSession<File>(
        cache: swapCache,
        cacheKey: key,
        fileSystem: fs,
        tempPrefix: 'nbcs_test_swap_err_',
        snapshot: (Directory entryDir, Directory snapDir) {
          swapThrowDir = snapDir;
          return entryDir.childFile('shell.apk').copySync(snapDir.childFile('shell.apk').path);
        },
        swap: (File snapped) async => throw StateError('boom'),
        stageForPopulate: (File artifact, Directory staging) {},
      );
      expect(await swapSession.tryRestore(), isNull);
      expect(swapThrowDir, isNotNull);
      expect(swapThrowDir!.existsSync(), isFalse);
      expect(swapCache.lastRecord?.fallbackReason, 'swap_error');
    });

    testWithoutContext('returns null without creating temp dir on cache miss', () async {
      var snapshotCalled = false;
      final ShorebirdNativeBuildCache cache = makeCache();
      final session = NativeBuildCacheSession<File>(
        cache: cache,
        cacheKey: 'android_apk_nope',
        fileSystem: fs,
        tempPrefix: 'nbcs_test_miss_',
        snapshot: (Directory entryDir, Directory snapDir) {
          snapshotCalled = true;
          return null;
        },
        swap: (File snapped) async => fail('swap should not run'),
        stageForPopulate: (File artifact, Directory staging) {},
      );

      expect(await session.tryRestore(), isNull);
      expect(snapshotCalled, isFalse);
      expect(cache.lastRecord?.outcome, NativeBuildCacheOutcome.miss);
    });

    testWithoutContext(
      'populate stores existing artifact and ignores null, missing, or errors',
      () {
        const key = 'android_aab_pop';
        final ShorebirdNativeBuildCache cache = makeCache();
        var stageCalls = 0;

        final session = NativeBuildCacheSession<File>(
          cache: cache,
          cacheKey: key,
          fileSystem: fs,
          tempPrefix: 'nbcs_test_pop_',
          snapshot: (Directory entryDir, Directory snapDir) => null,
          swap: (File snapped) async => NativeBuildCacheSwapResult<File>.hit(snapped),
          stageForPopulate: (File artifact, Directory staging) {
            stageCalls++;
            artifact.copySync(staging.childFile('shell.aab').path);
          },
        );

        session.populate(null);
        session.populate(tempDir.childFile('does_not_exist.aab'));
        expect(stageCalls, 0);

        final File artifact = tempDir.childFile('built.aab')..writeAsStringSync('aab-data');
        session.populate(artifact);
        expect(stageCalls, 1);

        final NativeShellCacheLookup lookup = store.lookup(key);
        expect(lookup.isHit, isTrue);
        expect(lookup.entryDir!.childFile('shell.aab').readAsStringSync(), 'aab-data');

        final failingSession = NativeBuildCacheSession<File>(
          cache: cache,
          cacheKey: 'android_aab_pop_err',
          fileSystem: fs,
          tempPrefix: 'nbcs_test_pop_err_',
          snapshot: (Directory entryDir, Directory snapDir) => null,
          swap: (File snapped) async => NativeBuildCacheSwapResult<File>.hit(snapped),
          stageForPopulate: (File artifact, Directory staging) => throw StateError('disk full'),
        );
        expect(() => failingSession.populate(artifact), returnsNormally);
        expect(store.lookup('android_aab_pop_err').status, NativeShellCacheLookupStatus.miss);
      },
    );
  });

  group('openNativeBuildCache and helpers', () {
    late MemoryFileSystem fs;
    late BufferLogger logger;
    late NativeShellCacheStore store;
    String? savedFlutterRoot;

    setUp(() {
      savedFlutterRoot = Cache.flutterRoot;
      fs = MemoryFileSystem.test();
      logger = BufferLogger.test();
      store = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(),
        shorebirdRootOverride: fs.directory('/shorebird'),
      );
    });

    tearDown(() {
      Cache.flutterRoot = savedFlutterRoot;
    });

    testWithoutContext('returns null silently when nativeCache flag is disabled', () {
      final emitted = <Map<String, Object?>>[];
      final ({ShorebirdNativeBuildCache cache, String flutterRoot})? opened = openNativeBuildCache(
        buildInfo: BuildInfo.release,
        fileSystem: fs,
        platform: FakePlatform(),
        logger: logger,
        hasOutput: true,
        onTraceArgs: emitted.add,
        store: store,
        flutterRootOverride: '/flutter',
      );
      expect(opened, isNull);
      expect(emitted, isEmpty);
      expect(logger.statusText, isEmpty);
    });

    testWithoutContext('records CI bypass and fallback reasons in priority order', () {
      final ciArgs = <Map<String, Object?>>[];
      expect(
        openNativeBuildCache(
          buildInfo: const BuildInfo(
            BuildMode.release,
            null,
            treeShakeIcons: false,
            packageConfigPath: '.dart_tool/package_config.json',
            nativeCache: true,
          ),
          fileSystem: fs,
          platform: FakePlatform(environment: const <String, String>{'GITHUB_ACTIONS': 'true'}),
          logger: logger,
          hasOutput: true,
          onTraceArgs: ciArgs.add,
          store: store,
          flutterRootOverride: '/flutter',
        ),
        isNull,
      );
      expect(ciArgs.single['outcome'], 'bypass_ci');

      String? checkFallback({
        BuildMode mode = BuildMode.release,
        String? codeSizeDirectory,
        bool hasOutput = true,
        String? fallbackReason,
        String? flutterRoot = '/flutter',
      }) {
        Cache.flutterRoot = null;
        final emitted = <Map<String, Object?>>[];
        final ({ShorebirdNativeBuildCache cache, String flutterRoot})? opened =
            openNativeBuildCache(
              buildInfo: BuildInfo(
                mode,
                null,
                treeShakeIcons: false,
                packageConfigPath: '.dart_tool/package_config.json',
                codeSizeDirectory: codeSizeDirectory,
                nativeCache: true,
              ),
              fileSystem: fs,
              platform: FakePlatform(),
              logger: logger,
              hasOutput: hasOutput,
              fallbackReason: fallbackReason,
              onTraceArgs: emitted.add,
              store: store,
              flutterRootOverride: flutterRoot,
            );
        expect(opened, isNull);
        expect(emitted.single['outcome'], 'fallback');
        return emitted.single['fallbackReason'] as String?;
      }

      expect(
        checkFallback(fallbackReason: 'split_per_abi', codeSizeDirectory: '/sz'),
        'split_per_abi',
      );
      expect(checkFallback(codeSizeDirectory: '/sz', mode: BuildMode.debug), 'code_size_analysis');
      expect(checkFallback(mode: BuildMode.debug, hasOutput: false), 'unsupported_build_mode');
      expect(checkFallback(hasOutput: false), 'invalid_request');
      expect(checkFallback(flutterRoot: '   '), 'invalid_request');
      expect(checkFallback(flutterRoot: null), 'invalid_request');
    });

    testWithoutContext('opens cache for release and profile modes and reads Cache.flutterRoot', () {
      Cache.flutterRoot = '/sdk/flutter';
      for (final mode in <BuildMode>[BuildMode.release, BuildMode.profile]) {
        final ({ShorebirdNativeBuildCache cache, String flutterRoot})? opened =
            openNativeBuildCache(
              buildInfo: BuildInfo(
                mode,
                null,
                treeShakeIcons: false,
                packageConfigPath: '.dart_tool/package_config.json',
                nativeCache: true,
              ),
              fileSystem: fs,
              platform: FakePlatform(),
              logger: logger,
              hasOutput: true,
              store: store,
            );
        expect(opened, isNotNull);
        expect(opened!.cache.isEnabled, isTrue);
        expect(opened.flutterRoot, '/sdk/flutter');
      }
    });

    testWithoutContext(
      'computeNativeCacheKey prefixes hash and records fingerprint_error on throw',
      () {
        final emitted = <Map<String, Object?>>[];
        final cache = ShorebirdNativeBuildCache(
          enabled: true,
          platform: FakePlatform(),
          logger: logger,
          store: store,
          onTraceArgs: emitted.add,
        );

        final String? key = computeNativeCacheKey(
          cache: cache,
          prefix: 'ios_ipa',
          computeFingerprint: () => const NativeFingerprint(
            version: 1,
            hash: 'deadbeef',
            sources: <NativeFingerprintSource>[],
          ),
        );
        expect(key, 'ios_ipa_deadbeef');
        expect(emitted, isEmpty);

        final String? failed = computeNativeCacheKey(
          cache: cache,
          prefix: 'ios_ipa',
          computeFingerprint: () => throw const FormatException('bad plist'),
        );
        expect(failed, isNull);
        expect(emitted.single, <String, Object?>{
          'outcome': 'fallback',
          'fallbackReason': 'fingerprint_error',
        });
      },
    );

    testWithoutContext(
      'toNativeBuildCacheSwapResult maps hit, explicit reason, and default fallback',
      () {
        final NativeBuildCacheSwapResult<String> hit = toNativeBuildCacheSwapResult<String>(
          value: 'ok',
          swapMs: 1,
          signMs: 2,
          assembleMs: 3,
        );
        expect(hit.isHit, isTrue);
        expect(hit.value, 'ok');
        expect(hit.swapMs, 1);
        expect(hit.signMs, 2);
        expect(hit.assembleMs, 3);

        final NativeBuildCacheSwapResult<String> named = toNativeBuildCacheSwapResult<String>(
          value: null,
          failureReason: 'missing_tool',
          assembleMs: 4,
        );
        expect(named.isHit, isFalse);
        expect(named.fallbackReason, 'missing_tool');
        expect(named.assembleMs, 4);

        final NativeBuildCacheSwapResult<String> fallback = toNativeBuildCacheSwapResult<String>(
          value: null,
        );
        expect(fallback.isHit, isFalse);
        expect(fallback.fallbackReason, 'swap_failed');
      },
    );

    testWithoutContext(
      'readFlutterEngineRevision trims engine.version and defaults to unknown',
      () {
        expect(readFlutterEngineRevision(fs, '/flutter'), 'unknown');
        fs.file('/flutter/bin/internal/engine.version')
          ..createSync(recursive: true)
          ..writeAsStringSync('  abc123def  \n');
        expect(readFlutterEngineRevision(fs, '/flutter'), 'abc123def');
      },
    );
  });
}
