// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:args/args.dart';
import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/shorebird/native_build_cache.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';
import 'package:flutter_tools/src/shorebird/native_shell_manifest.dart';

import '../../src/common.dart';
import '../../src/context.dart';
import '../../src/shorebird_no_sync_file_system.dart';
import '../runner/utils.dart';

class _NativeCacheCommand extends DummyFlutterCommand {
  _NativeCacheCommand() {
    usesShorebirdTraceOption(hide: true);
  }

  @override
  ArgResults? argResults;
}

void main() {
  group('CLI flag and BuildInfo threading', () {
    late FileSystem fileSystem;

    setUpAll(() {
      Cache.flutterRoot = '/path/to/sdk/flutter';
    });

    setUp(() {
      Cache.disableLocking();
      fileSystem = MemoryFileSystem.test();
      fileSystem.file('pubspec.yaml').createSync();
      fileSystem.directory('.dart_tool').childFile('package_config.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"configVersion": 2, "packages": []}');
    });

    testUsingContext(
      'defaults to false and threads --shorebird-native-cache into BuildInfo without polluting defines',
      () async {
        final command = _NativeCacheCommand();
        command.argResults = command.argParser.parse(const <String>[]);
        final BuildInfo defaultInfo = await command.getBuildInfo(
          forcedBuildMode: BuildMode.release,
        );
        expect(defaultInfo.nativeCache, isFalse);

        command.argResults = command.argParser.parse(const <String>['--shorebird-native-cache']);
        final BuildInfo enabledInfo = await command.getBuildInfo(
          forcedBuildMode: BuildMode.release,
        );
        expect(enabledInfo.nativeCache, isTrue);
        expect(enabledInfo.copyWith().nativeCache, isTrue);
        expect(enabledInfo.toBuildSystemEnvironment(), isNot(contains('nativeCache')));
        expect(enabledInfo.toEnvironmentConfig(), isNot(contains('NATIVE_CACHE')));
        expect(enabledInfo.toGradleConfig(), isNot(contains(contains('native-cache'))));
      },
      overrides: <Type, Generator>{
        FileSystem: () => fileSystem,
        ProcessManager: () => FakeProcessManager.any(),
      },
    );
  });

  group('ShorebirdNativeBuildCache', () {
    const FileSystem fs = NoSyncLocalFileSystem();
    late Directory tempDir;
    late BufferLogger logger;
    late NativeShellCacheStore store;

    setUp(() {
      tempDir = fs.systemTempDirectory.createTempSync('native_build_cache_test_');
      logger = BufferLogger.test();
      store = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(),
        shorebirdRootOverride: tempDir,
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    for (final String ciVar in kNativeCacheCiEnvVars) {
      testWithoutContext('auto-disables when $ciVar is set', () async {
        final emitted = <Map<String, Object?>>[];
        final cache = ShorebirdNativeBuildCache(
          enabled: true,
          platform: FakePlatform(environment: <String, String>{ciVar: 'true'}),
          logger: logger,
          store: store,
          onTraceArgs: emitted.add,
        );
        expect(cache.isEnabled, isFalse);
        expect(cache.isBypassedForCi, isTrue);
        expect(cache.detectedCiEnvVar, ciVar);

        final String result = await cache.run<String>(
          key: 'abc123',
          restore: (_) async => fail('should not restore on CI'),
          buildFallback: () async => 'built',
        );
        expect(result, 'built');
        expect(cache.lastRecord?.outcome, NativeBuildCacheOutcome.bypassCi);
        expect(emitted.single, <String, Object?>{
          'outcome': 'bypass_ci',
          'fallbackReason': 'ci_env',
        });
        expect(
          logger.statusText.trim(),
          'Native build cache: bypassed (CI environment detected: $ciVar).',
        );
      });
    }

    testWithoutContext('ignores empty, false, and 0 CI env vars', () {
      for (final value in const <String>['', 'false', 'FALSE', '0']) {
        final cache = ShorebirdNativeBuildCache(
          enabled: true,
          platform: FakePlatform(environment: <String, String>{'CI': value}),
          logger: logger,
          store: store,
        );
        expect(cache.isEnabled, isTrue);
        expect(cache.isBypassedForCi, isFalse);
      }
    });

    testWithoutContext('runs silently when disabled and records disabled outcome', () async {
      final cache = ShorebirdNativeBuildCache(
        enabled: false,
        platform: FakePlatform(),
        logger: logger,
        store: store,
      );
      expect(cache.isEnabled, isFalse);
      final String result = await cache.run<String>(
        key: 'abc123',
        restore: (_) async => fail('should not restore when disabled'),
        buildFallback: () async => 'built',
      );
      expect(result, 'built');
      expect(logger.statusText, isEmpty);
      expect(cache.traceArgs, <String, Object?>{
        'native_cache': <String, Object?>{'outcome': 'disabled'},
      });
    });

    testWithoutContext('populates on miss and records hit with timings on reuse', () async {
      final cache = ShorebirdNativeBuildCache(
        enabled: true,
        platform: FakePlatform(),
        logger: logger,
        store: store,
      );
      final String first = await cache.run<String>(
        key: 'deadbeef',
        restore: (_) async => fail('unexpected hit'),
        buildFallback: () async => 'shell-v1',
        populate: (String value, Directory stagingDir) {
          stagingDir.childFile('shell.bin').writeAsStringSync(value);
        },
      );
      expect(first, 'shell-v1');
      expect(cache.lastRecord?.outcome, NativeBuildCacheOutcome.miss);
      expect(logger.statusText.trim(), 'Native build cache: miss (building natively).');

      logger.clear();
      final String second = await cache.run<String>(
        key: 'deadbeef',
        restore: (Directory entryDir) async {
          expect(entryDir.childFile('shell.bin').readAsStringSync(), 'shell-v1');
          return const NativeBuildCacheSwapResult<String>.hit(
            'swapped',
            assembleMs: 120,
            swapMs: 30,
            signMs: 45,
          );
        },
        buildFallback: () async => fail('unexpected fallback'),
      );
      expect(second, 'swapped');
      expect(cache.traceArgs, <String, Object?>{
        'native_cache': <String, Object?>{
          'outcome': 'hit',
          'swapMs': 30,
          'signMs': 45,
          'assembleMs': 120,
        },
      });
      expect(
        logger.statusText.trim(),
        'Native build cache: hit (assemble: 120ms, swap: 30ms, sign: 45ms).',
      );
    });

    testWithoutContext(
      'falls back fail-closed on swap failure and filters invalid trace fields',
      () async {
        store.put('cafe', (Directory stagingDir) {
          stagingDir.childFile('shell.bin').writeAsStringSync('shell');
        });
        final cache = ShorebirdNativeBuildCache(
          enabled: true,
          platform: FakePlatform(),
          logger: logger,
          store: store,
        );
        final String result = await cache.run<String>(
          key: 'cafe',
          restore: (_) async => const NativeBuildCacheSwapResult<String>.fallback(
            'codesign_failed',
            swapMs: 10,
            signMs: -1,
          ),
          buildFallback: () async => 'rebuilt',
        );
        expect(result, 'rebuilt');
        expect(cache.traceArgs, <String, Object?>{
          'native_cache': <String, Object?>{
            'outcome': 'fallback',
            'swapMs': 10,
            'fallbackReason': 'codesign_failed',
          },
        });
        expect(logger.statusText.trim(), 'Native build cache: fallback (codesign_failed).');

        logger.clear();
        final String thrown = await cache.run<String>(
          key: 'cafe',
          restore: (_) async => throw StateError('boom'),
          buildFallback: () async => 'rebuilt-after-throw',
        );
        expect(thrown, 'rebuilt-after-throw');
        expect(cache.lastRecord?.fallbackReason, 'swap_error');

        const bad = NativeBuildCacheRecord(
          outcome: NativeBuildCacheOutcome.fallback,
          fallbackReason: 'bad reason /path/secret',
          assembleMs: -5,
        );
        expect(bad.toTraceArgs(), <String, Object?>{'outcome': 'fallback'});

        store.cacheRoot!
            .childDirectory('cafe')
            .childFile('shell.bin')
            .writeAsStringSync('tampered');
        logger.clear();
        final String corrupted = await cache.run<String>(
          key: 'cafe',
          restore: (_) async => fail('should not restore corrupted entry'),
          buildFallback: () async => 'rebuilt-corrupt',
        );
        expect(corrupted, 'rebuilt-corrupt');
        expect(cache.lastRecord?.fallbackReason, 'corrupted_entry');

        logger.clear();
        final String invalidKey = await cache.run<String>(
          key: '../escape',
          restore: (_) async => fail('should not restore invalid key'),
          buildFallback: () async => 'rebuilt-invalid',
        );
        expect(invalidKey, 'rebuilt-invalid');
        expect(cache.lastRecord?.fallbackReason, 'lookup_error');

        logger.clear();
        cache.recordFallback('split_per_abi');
        expect(cache.lastRecord?.fallbackReason, 'split_per_abi');
        expect(logger.statusText.trim(), 'Native build cache: fallback (split_per_abi).');
      },
    );

    testWithoutContext('tryRestore forwards onHit under lookup and supports void hits', () async {
      final events = <String>[];
      final cache = ShorebirdNativeBuildCache(
        enabled: true,
        platform: FakePlatform(),
        logger: logger,
        store: store,
      );
      cache.populateEntry('locked', (Directory stagingDir) {
        stagingDir.childFile('shell.bin').writeAsStringSync('payload');
      });

      final NativeBuildCacheSwapResult<void>? hit = await cache.tryRestore<void>(
        key: 'locked',
        onHit: (Directory entryDir, NativeShellManifest manifest) {
          events.add('onHit:${manifest.key}');
          // Copy under the store's per-key lock before returning to async restore.
          expect(entryDir.childFile('shell.bin').readAsStringSync(), 'payload');
        },
        restore: (Directory entryDir) async {
          events.add('restore');
          return const NativeBuildCacheSwapResult<void>.hit(null, swapMs: 12);
        },
      );
      expect(hit, isNotNull);
      expect(hit!.isHit, isTrue);
      expect(events, <String>['onHit:locked', 'restore']);
      expect(cache.traceArgs, <String, Object?>{
        'native_cache': <String, Object?>{'outcome': 'hit', 'swapMs': 12},
      });

      final NativeBuildCacheSwapResult<void>? miss = await cache.tryRestore<void>(
        key: 'missing',
        onHit: (_, _) => fail('onHit must not run on miss'),
        restore: (_) async => fail('restore must not run on miss'),
      );
      expect(miss, isNull);
      expect(cache.lastRecord?.outcome, NativeBuildCacheOutcome.miss);

      logger.clear();
      final NativeBuildCacheSwapResult<void>? onHitError = await cache.tryRestore<void>(
        key: 'locked',
        onHit: (_, _) => throw StateError('clone failed'),
        restore: (_) async => fail('restore must not run after onHit throws'),
      );
      expect(onHitError, isNull);
      expect(cache.lastRecord?.fallbackReason, 'swap_error');
      expect(logger.statusText.trim(), 'Native build cache: fallback (swap_error).');
    });

    testWithoutContext('populateEntry and recordBypassForCi honor enabled and CI state', () {
      final disabled = ShorebirdNativeBuildCache(
        enabled: false,
        platform: FakePlatform(environment: const <String, String>{'CI': 'true'}),
        logger: logger,
        store: store,
      );
      disabled.populateEntry('ignored', (_) => fail('should not populate when disabled'));
      disabled.recordBypassForCi();
      expect(disabled.lastRecord, isNull);
      expect(logger.statusText, isEmpty);

      final bypassed = ShorebirdNativeBuildCache(
        enabled: true,
        platform: FakePlatform(environment: const <String, String>{'GITHUB_ACTIONS': 'true'}),
        logger: logger,
        store: store,
      );
      bypassed.populateEntry('ignored', (_) => fail('should not populate on CI'));
      bypassed.recordBypassForCi();
      expect(bypassed.lastRecord?.outcome, NativeBuildCacheOutcome.bypassCi);
      expect(bypassed.lastRecord?.fallbackReason, 'ci_env');
      expect(
        logger.statusText.trim(),
        'Native build cache: bypassed (CI environment detected: GITHUB_ACTIONS).',
      );

      logger.clear();
      final enabled = ShorebirdNativeBuildCache(
        enabled: true,
        platform: FakePlatform(),
        logger: logger,
        store: store,
      );
      enabled.recordBypassForCi();
      expect(enabled.lastRecord, isNull);
      expect(logger.statusText, isEmpty);
      // Invalid key and throwing callbacks are swallowed.
      enabled.populateEntry('../escape', (_) {});
      enabled.populateEntry('boom', (_) => throw StateError('disk full'));
      expect(store.lookup('boom').status, NativeShellCacheLookupStatus.miss);
    });
  });
}
