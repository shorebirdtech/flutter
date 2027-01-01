// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:flutter_tools/src/android/android_sdk.dart';
import 'package:flutter_tools/src/android/gradle.dart';
import 'package:flutter_tools/src/android/gradle_errors.dart';
import 'package:flutter_tools/src/android/gradle_utils.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/config.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/build_system/build_system.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/commands/build_apk.dart';
import 'package:flutter_tools/src/commands/build_appbundle.dart';
import 'package:flutter_tools/src/project.dart';
import 'package:flutter_tools/src/runner/flutter_command.dart';
import 'package:flutter_tools/src/shorebird/android_native_build_cache_hook.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_swapper.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_zip.dart';
import 'package:flutter_tools/src/shorebird/native_build_cache_session.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';
import 'package:test/fake.dart';
import 'package:unified_analytics/unified_analytics.dart';

import '../../src/android_common.dart';
import '../../src/common.dart';
import '../../src/context.dart';
import '../../src/fake_process_manager.dart';
import '../../src/fakes.dart';
import '../../src/shorebird_no_sync_file_system.dart';
import '../../src/test_build_system.dart';

const String _kManifest = r'''
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.example.app">
  <application android:name="${applicationName}">
    <meta-data android:name="flutterEmbedding" android:value="2" />
  </application>
</manifest>
''';

class _FakeSwapper extends Fake implements AndroidNativeShellSwapper {
  _FakeSwapper(this._onSwap);

  final AndroidShellSwapResult Function(AndroidNativeShellSwapRequest req) _onSwap;
  int calls = 0;

  @override
  Future<AndroidShellSwapResult> swap(AndroidNativeShellSwapRequest req) async {
    calls++;
    return _onSwap(req);
  }
}

class _FakeGradleUtils extends Fake implements GradleUtils {
  @override
  String getExecutable(FlutterProject project) => 'gradlew';
}

class _SpyAndroidSdk extends Fake implements AndroidSdk {
  Config? seenConfig;

  @override
  AndroidSdkVersion? get latestVersion => null;

  @override
  String? getNdkBinaryPath(String binaryName, {Platform? platform, Config? config}) {
    seenConfig = config;
    return null;
  }
}

AndroidBuildInfo _androidInfo({
  bool nativeCache = true,
  BuildMode mode = BuildMode.release,
  String? flavor,
  bool splitPerAbi = false,
  List<CpuArch> targetArchs = const <CpuArch>[CpuArch.arm64],
  String? traceFile,
}) => AndroidBuildInfo(
  BuildInfo(
    mode,
    flavor,
    treeShakeIcons: false,
    packageConfigPath: '.dart_tool/package_config.json',
    nativeCache: nativeCache,
    shorebirdTraceFilePath: traceFile,
  ),
  splitPerAbi: splitPerAbi,
  targetArchs: targetArchs,
);

FlutterProject _makeProject(Directory root, {String extraPubspec = ''}) {
  root.childFile('pubspec.yaml')
    ..createSync(recursive: true)
    ..writeAsStringSync(
      'name: app\nversion: 1.0.0+1\nflutter:\n  uses-material-design: true\n$extraPubspec',
    );
  root.childFile('lib/main.dart').createSync(recursive: true);
  final Directory android = root.childDirectory('android')..createSync(recursive: true);
  android.childFile('gradlew').createSync();
  android.childFile('gradle.properties').createSync();
  android.childFile('build.gradle').createSync();
  android.childDirectory('app').childFile('build.gradle')
    ..createSync(recursive: true)
    ..writeAsStringSync('apply from: irrelevant/flutter.gradle');
  android.childFile('app/src/main/AndroidManifest.xml')
    ..createSync(recursive: true)
    ..writeAsStringSync(_kManifest);
  return FlutterProject.fromDirectoryTest(root);
}

AndroidNativeShellZipResult _emptyZipResult() =>
    const AndroidNativeShellZipResult(copiedEntries: 1, strippedEntries: 0, writtenEntries: 2);

void main() {
  testUsingContext(
    'BuildApkCommand and BuildAppBundleCommand register --shorebird-native-cache',
    () {
      final fs = MemoryFileSystem.test();
      final logger = BufferLogger.test();
      final toolContext = FakeToolContext(
        cache: Cache.test(
          rootOverride: fs.directory('/flutter'),
          logger: logger,
          processManager: FakeProcessManager.empty(),
        ),
        fs: fs,
        logger: logger,
        platform: FakePlatform(),
        processManager: FakeProcessManager.empty(),
        projectFactory: FlutterProjectFactory(fileSystem: fs, logger: logger),
      );
      final apk = BuildApkCommand(
        androidBuilder: FakeAndroidBuilder(),
        androidContext: FakeAndroidContext(),
        buildSystem: TestBuildSystem.all(BuildResult(success: true)),
        toolContext: toolContext,
      );
      final aab = BuildAppBundleCommand(
        androidBuilder: FakeAndroidBuilder(),
        androidContext: FakeAndroidContext(),
        buildSystem: TestBuildSystem.all(BuildResult(success: true)),
        toolContext: toolContext,
      );
      for (final cmd in <FlutterCommand>[apk, aab]) {
        expect(cmd.argParser.options, contains(FlutterOptions.kShorebirdNativeCache));
        expect(
          cmd.argParser.parse(const <String>[])[FlutterOptions.kShorebirdNativeCache],
          isFalse,
        );
        expect(
          cmd.argParser.parse(const <String>[
            '--shorebird-native-cache',
          ])[FlutterOptions.kShorebirdNativeCache],
          isTrue,
        );
      }
    },
  );

  group('startAndroidNativeBuildCache', () {
    const FileSystem fs = NoSyncLocalFileSystem();
    late Directory tempDir;
    late Directory flutterRoot;
    late NativeShellCacheStore store;
    late BufferLogger logger;

    setUp(() {
      tempDir = fs.systemTempDirectory.createTempSync('android_nbc_hook_test_');
      flutterRoot = tempDir.childDirectory('flutter');
      flutterRoot.childFile('bin/internal/engine.version')
        ..createSync(recursive: true)
        ..writeAsStringSync('rev-1\n');
      store = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(),
        shorebirdRootOverride: tempDir.childDirectory('shorebird'),
      );
      logger = BufferLogger.test();
    });

    tearDown(() => tempDir.deleteSync(recursive: true));

    NativeBuildCacheSession<File>? start({
      FlutterProject? project,
      AndroidBuildInfo? info,
      bool isBuildingBundle = false,
      Map<String, String> env = const <String, String>{},
      bool isLocalEngine = false,
      AndroidSdk? androidSdk,
      Config? config,
      AndroidNativeShellSwapper? swapper,
      void Function(Map<String, Object?>)? onTraceArgs,
    }) {
      final FlutterProject proj = project ?? _makeProject(tempDir.childDirectory('proj'));
      return startAndroidNativeBuildCache(
        project: proj,
        androidBuildInfo: info ?? _androidInfo(),
        target: 'lib/main.dart',
        isBuildingBundle: isBuildingBundle,
        outputDirectory: isBuildingBundle ? getBundleDirectory(proj) : getApkDirectory(proj),
        fileSystem: fs,
        platform: FakePlatform(environment: env),
        processManager: FakeProcessManager.empty(),
        logger: logger,
        androidSdk: androidSdk,
        config: config,
        isLocalEngine: isLocalEngine,
        onTraceArgs: onTraceArgs,
        store: store,
        swapper: swapper,
        flutterRootOverride: flutterRoot.path,
      );
    }

    testWithoutContext('returns null silently when disabled and records bypass/fallbacks', () {
      final trace = <Map<String, Object?>>[];
      expect(start(info: _androidInfo(nativeCache: false), onTraceArgs: trace.add), isNull);
      expect(trace, isEmpty);
      expect(logger.statusText, isEmpty);

      expect(start(env: const <String, String>{'CI': 'true'}, onTraceArgs: trace.add), isNull);
      expect(trace.removeLast()['outcome'], 'bypass_ci');

      expect(start(info: _androidInfo(splitPerAbi: true), onTraceArgs: trace.add), isNull);
      expect(trace.removeLast()['fallbackReason'], 'split_per_abi');

      expect(start(isLocalEngine: true, onTraceArgs: trace.add), isNull);
      expect(trace.removeLast()['fallbackReason'], 'local_engine');

      expect(
        start(
          info: _androidInfo(targetArchs: const <CpuArch>[]),
          onTraceArgs: trace.add,
        ),
        isNull,
      );
      expect(trace.removeLast()['fallbackReason'], 'invalid_request');

      final FlutterProject mod = _makeProject(
        tempDir.childDirectory('mod'),
        extraPubspec: '  module:\n    androidPackage: com.example.m\n    androidX: true\n',
      );
      expect(start(project: mod, onTraceArgs: trace.add), isNull);
      expect(trace.removeLast()['fallbackReason'], 'module_project');

      final FlutterProject def = _makeProject(
        tempDir.childDirectory('def'),
        extraPubspec: '  deferred-components:\n    - name: feat\n',
      );
      expect(start(project: def, isBuildingBundle: true, onTraceArgs: trace.add), isNull);
      expect(trace.removeLast()['fallbackReason'], 'deferred_components');
    });

    testWithoutContext(
      'keys include targetArchs and format, and snapshots shell under lock',
      () async {
        final FlutterProject proj = _makeProject(tempDir.childDirectory('proj'));
        final NativeBuildCacheSession<File> arm64 = start(project: proj, info: _androidInfo())!;
        final NativeBuildCacheSession<File> bothA = start(
          project: proj,
          info: _androidInfo(targetArchs: const <CpuArch>[CpuArch.arm64, CpuArch.armv7]),
        )!;
        final NativeBuildCacheSession<File> bothB = start(
          project: proj,
          info: _androidInfo(targetArchs: const <CpuArch>[CpuArch.armv7, CpuArch.arm64]),
        )!;
        expect(arm64.cacheKey, startsWith('android_apk_'));
        expect(arm64.cacheKey, isNot(bothA.cacheKey));
        expect(bothA.cacheKey, bothB.cacheKey);

        final File built = tempDir.childFile('built.aab')..writeAsStringSync('aab-bytes');
        final File appDill = tempDir.childFile('app.dill')..createSync();
        late Directory snapshotDir;
        late NativeBuildCacheSession<File> aabSession;
        final swapper = _FakeSwapper((AndroidNativeShellSwapRequest req) {
          snapshotDir = req.cachedShell.parent;
          store.cacheRoot!.childDirectory(aabSession.cacheKey).deleteSync(recursive: true);
          expect(req.cachedShell.readAsStringSync(), 'aab-bytes');
          req.outputArchive
            ..createSync(recursive: true)
            ..writeAsStringSync('swapped-aab');
          return AndroidShellSwapResult.ok(
            outputArchive: req.outputArchive,
            appDill: appDill,
            zipResult: _emptyZipResult(),
            swapMs: 7,
          );
        });
        aabSession = start(
          project: proj,
          isBuildingBundle: true,
          info: _androidInfo(flavor: 'dev'),
          swapper: swapper,
        )!;
        expect(aabSession.cacheKey, startsWith('android_aab_'));
        aabSession.populate(built);

        final File? restored = await aabSession.tryRestore();
        expect(
          restored?.path,
          endsWith(fs.path.join('bundle', 'devRelease', 'app-dev-release.aab')),
        );
        expect(restored?.readAsStringSync(), 'swapped-aab');
        expect(snapshotDir.existsSync(), isFalse);
      },
    );

    testWithoutContext(
      'uses injected Config without globals and fails closed without fake swapper',
      () async {
        final FlutterProject proj = _makeProject(tempDir.childDirectory('proj'));
        final trace = <Map<String, Object?>>[];
        final sdk = _SpyAndroidSdk();
        final cfg = Config.test();
        final NativeBuildCacheSession<File> session = start(
          project: proj,
          androidSdk: sdk,
          config: cfg,
          onTraceArgs: trace.add,
        )!;
        final File built = tempDir.childFile('built.apk')..writeAsStringSync('apk-bytes');
        session.populate(built);

        expect(await session.tryRestore(), isNull);
        expect(sdk.seenConfig, same(cfg));
        expect(trace.last, <String, Object?>{
          'outcome': 'fallback',
          'fallbackReason': 'missing_objcopy',
        });
      },
    );
  });

  group('AndroidGradleBuilder.buildGradleApp wiring', () {
    const FileSystem fs = NoSyncLocalFileSystem();
    late Directory tempDir;
    late Directory flutterRoot;
    late String? savedFlutterRoot;

    setUp(() {
      savedFlutterRoot = Cache.flutterRoot;
      tempDir = fs.systemTempDirectory.createTempSync('gradle_nbc_wiring_test_');
      flutterRoot = tempDir.childDirectory('flutter');
      flutterRoot.childFile('bin/internal/engine.version')
        ..createSync(recursive: true)
        ..writeAsStringSync('rev-2\n');
      Cache.flutterRoot = flutterRoot.path;
    });

    tearDown(() {
      Cache.flutterRoot = savedFlutterRoot;
      tempDir.deleteSync(recursive: true);
    });

    Future<BufferLogger> runBuild({
      required FlutterProject project,
      required AndroidBuildInfo info,
      required Directory homeDir,
      required FakeProcessManager processManager,
      AndroidNativeShellSwapper? swapper,
      bool isBuildingBundle = false,
      Map<String, String> extraEnv = const <String, String>{},
    }) async {
      final logger = BufferLogger.test();
      final platform = FakePlatform(
        operatingSystem: const LocalPlatform().operatingSystem,
        environment: <String, String>{
          'HOME': homeDir.path,
          'USERPROFILE': homeDir.path,
          ...extraEnv,
        },
      );
      final builder = AndroidGradleBuilder(
        analytics: const NoOpAnalytics(),
        androidStudio: FakeAndroidStudio(),
        androidSdk: AndroidSdk(tempDir.childDirectory('missing_sdk'), java: FakeJava()),
        artifacts: Artifacts.test(),
        fileSystem: fs,
        gradleUtils: _FakeGradleUtils(),
        java: FakeJava(),
        logger: logger,
        platform: platform,
        processManager: processManager,
      );
      await builder.buildGradleApp(
        project: project,
        androidBuildInfo: info,
        target: 'lib/main.dart',
        isBuildingBundle: isBuildingBundle,
        localGradleErrors: const <GradleHandledError>[],
        configOnly: false,
        nativeCacheSwapper: swapper,
      );
      return logger;
    }

    testUsingContext(
      'default build skips cache; enabled build populates on miss, skips Gradle on hit, and falls back on error',
      () async {
        final FlutterProject project = _makeProject(tempDir.childDirectory('app'));
        final Directory home = tempDir.childDirectory('home')..createSync();
        final File apk = getApkDirectory(project).childFile('app-release.apk')
          ..createSync(recursive: true)
          ..writeAsStringSync('gradle-apk');
        final File traceFile = tempDir.childFile('trace.json');
        final File appDill = tempDir.childFile('app.dill')..createSync();

        final pmDefault = FakeProcessManager.list(<FakeCommand>[
          const FakeCommand(
            command: <String>[
              'gradlew',
              '-q',
              '-Ptarget-platform=android-arm64',
              '-Ptarget=lib/main.dart',
              '-Pbase-application-name=android.app.Application',
              '-Pdart-obfuscation=false',
              '-Ptrack-widget-creation=false',
              '-Ptree-shake-icons=false',
              'assembleRelease',
            ],
          ),
        ]);
        final BufferLogger defaultLog = await runBuild(
          project: project,
          info: _androidInfo(nativeCache: false),
          homeDir: home,
          processManager: pmDefault,
        );
        expect(defaultLog.statusText, isNot(contains('Native build cache')));
        expect(home.childDirectory('.shorebird').existsSync(), isFalse);

        final pmMiss = FakeProcessManager.list(<FakeCommand>[
          const FakeCommand(
            command: <String>[
              'gradlew',
              '-q',
              '-Ptarget-platform=android-arm64',
              '-Ptarget=lib/main.dart',
              '-Pbase-application-name=android.app.Application',
              '-Pdart-obfuscation=false',
              '-Ptrack-widget-creation=false',
              '-Ptree-shake-icons=false',
              'assembleRelease',
            ],
          ),
        ]);
        final BufferLogger missLog = await runBuild(
          project: project,
          info: _androidInfo(),
          homeDir: home,
          processManager: pmMiss,
        );
        expect(missLog.statusText, contains('Native build cache: miss'));
        expect(home.childDirectory('.shorebird/cache/native_shells').existsSync(), isTrue);

        apk.deleteSync();
        final pmHit = FakeProcessManager.empty();
        final hitSwapper = _FakeSwapper((AndroidNativeShellSwapRequest req) {
          req.outputArchive.writeAsStringSync('cached-apk');
          return AndroidShellSwapResult.ok(
            outputArchive: req.outputArchive,
            appDill: appDill,
            zipResult: _emptyZipResult(),
            assembleMs: 5,
            swapMs: 3,
            signMs: 2,
          );
        });
        final BufferLogger hitLog = await runBuild(
          project: project,
          info: _androidInfo(traceFile: traceFile.path),
          homeDir: home,
          processManager: pmHit,
          swapper: hitSwapper,
        );
        expect(hitSwapper.calls, 1);
        expect(apk.readAsStringSync(), 'cached-apk');
        expect(getApkDirectory(project).childFile('app-release.apk.sha1').existsSync(), isTrue);
        expect(hitLog.statusText, contains('Native build cache: hit'));
        final events = jsonDecode(traceFile.readAsStringSync()) as List<Object?>;
        final Map<String, Object?> buildSpan = events.cast<Map<String, Object?>>().firstWhere(
          (Map<String, Object?> e) => e['name'] == 'flutter build apk',
        );
        expect((buildSpan['args']! as Map<String, Object?>)['native_cache'], <String, Object?>{
          'outcome': 'hit',
          'swapMs': 3,
          'signMs': 2,
          'assembleMs': 5,
        });

        final pmFallback = FakeProcessManager.list(<FakeCommand>[
          const FakeCommand(
            command: <String>[
              'gradlew',
              '-q',
              '-Ptarget-platform=android-arm64',
              '-Ptarget=lib/main.dart',
              '-Pbase-application-name=android.app.Application',
              '-Pdart-obfuscation=false',
              '-Ptrack-widget-creation=false',
              '-Ptree-shake-icons=false',
              'assembleRelease',
            ],
          ),
        ]);
        final failSwapper = _FakeSwapper(
          (_) => const AndroidShellSwapResult.failed(AndroidShellSwapFailure.signFailed, 'bad key'),
        );
        final BufferLogger fbLog = await runBuild(
          project: project,
          info: _androidInfo(),
          homeDir: home,
          processManager: pmFallback,
          swapper: failSwapper,
        );
        expect(fbLog.statusText, contains('Native build cache: fallback (sign_failed)'));
        expect(pmFallback, hasNoRemainingExpectations);
      },
      overrides: <Type, Generator>{
        FileSystem: () => fs,
        ProcessManager: () => FakeProcessManager.any(),
      },
    );
  });
}
