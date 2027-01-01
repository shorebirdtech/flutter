// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' show ProcessResult, systemEncoding;

import 'package:file/chroot.dart';
import 'package:file/file.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/file_system.dart' show copyDirectory;
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/commands/build_ios.dart';
import 'package:flutter_tools/src/globals.dart' as globals;
import 'package:flutter_tools/src/ios/application_package.dart';
import 'package:flutter_tools/src/ios/mac.dart';
import 'package:flutter_tools/src/ios/plist_parser.dart';
import 'package:flutter_tools/src/ios/xcodeproj.dart';
import 'package:flutter_tools/src/project.dart';
import 'package:flutter_tools/src/runner/flutter_command.dart';
import 'package:flutter_tools/src/shorebird/apple_native_build_cache_hook.dart';
import 'package:flutter_tools/src/shorebird/apple_native_shell_swapper.dart';
import 'package:flutter_tools/src/shorebird/native_build_cache_session.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';
import 'package:test/fake.dart';

import '../../src/common.dart';
import '../../src/context.dart';
import '../../src/fakes.dart';
import '../../src/package_config.dart';
import '../../src/shorebird_no_sync_file_system.dart';

BuildInfo _releaseBuildInfo({bool nativeCache = true, String? tracePath}) => BuildInfo(
  BuildMode.release,
  null,
  treeShakeIcons: false,
  packageConfigPath: '.dart_tool/package_config.json',
  nativeCache: nativeCache,
  shorebirdTraceFilePath: tracePath,
);

void _createBundle(Directory dir, {bool isArchive = false, String marker = 'v1'}) {
  final Directory appDir = isArchive
      ? dir.childDirectory('Products').childDirectory('Applications').childDirectory('Runner.app')
      : dir;
  appDir.childDirectory('Frameworks').childDirectory('App.framework').childFile('App')
    ..createSync(recursive: true)
    ..writeAsStringSync(marker);
  appDir.childFile('Info.plist')
    ..createSync(recursive: true)
    ..writeAsStringSync('<plist/>');
}

class _StubProcessManager extends Fake implements ProcessManager {
  _StubProcessManager(this.fs, {required this.projectDir});

  final FileSystem fs;
  final Directory projectDir;
  final List<List<String>> recorded = <List<String>>[];
  bool failCopy = false;
  int xcodebuildExitCode = 0;

  bool get ranXcodebuild => recorded.any((List<String> c) => c.contains('xcodebuild'));

  @override
  bool canRun(dynamic executable, {String? workingDirectory}) => true;

  @override
  ProcessResult runSync(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    Encoding? stdoutEncoding = systemEncoding,
    Encoding? stderrEncoding = systemEncoding,
  }) {
    final List<String> args = command.map((Object e) => e.toString()).toList();
    recorded.add(args);
    if (args.isNotEmpty && args.first == 'cp') {
      if (failCopy) {
        return ProcessResult(1, 1, '', 'cp failed');
      }
      copyDirectory(fs.directory(args[2]), fs.directory(args[3]));
      return ProcessResult(1, 0, '', '');
    }
    return ProcessResult(1, 0, '', '');
  }

  @override
  Future<ProcessResult> run(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    Encoding? stdoutEncoding = systemEncoding,
    Encoding? stderrEncoding = systemEncoding,
  }) async {
    final List<String> args = command.map((Object e) => e.toString()).toList();
    recorded.add(args);
    if (args.length >= 2 && args[1] == 'assemble') {
      final String outFlag = args.firstWhere((String a) => a.startsWith('--output='));
      final Directory staging = fs.directory(outFlag.substring('--output='.length));
      staging.childDirectory('App.framework').childFile('App')
        ..createSync(recursive: true)
        ..writeAsStringSync('fresh-dart');
      staging.childFile('.last_build_id').writeAsStringSync('build_1');
      projectDir
          .childDirectory('.dart_tool')
          .childDirectory('flutter_build')
          .childDirectory('build_1')
          .childFile('app.dill')
        ..createSync(recursive: true)
        ..writeAsStringSync('dill');
      return ProcessResult(1, 0, '', '');
    }
    if (args.contains('xcodebuild')) {
      if (xcodebuildExitCode == 0) {
        _createBundle(projectDir.childDirectory('build/ios/Release-iphoneos/Runner.app'));
      }
      return ProcessResult(1, xcodebuildExitCode, '', '');
    }
    if (args.isNotEmpty && args.first == 'rsync') {
      final Directory src = fs.directory(args[args.length - 2]);
      final Directory dstParent = fs.directory(args.last);
      copyDirectory(src, dstParent.childDirectory(src.basename));
      return ProcessResult(1, 0, '', '');
    }
    return ProcessResult(1, 0, '', '');
  }
}

class _StubXcodeInterpreter extends FakeXcodeProjectInterpreter {
  _StubXcodeInterpreter({required this.targetBuildDir, this.targets = const <String>['Runner']});

  final String targetBuildDir;
  final List<String> targets;

  @override
  Future<XcodeProjectInfo?> getInfo(
    XcodeBasedProject project, {
    String? projectFilename,
    required Directory buildDirectory,
  }) async => XcodeProjectInfo(
    targets,
    const <String>['Debug', 'Release'],
    const <String>['Runner'],
    BufferLogger.test(),
  );

  @override
  Future<Map<String, String>> getBuildSettings(
    XcodeBasedProject project, {
    required XcodeProjectBuildContext buildContext,
    Duration timeout = const Duration(minutes: 1),
  }) async => <String, String>{
    'PRODUCT_BUNDLE_IDENTIFIER': 'io.flutter.someProject',
    'TARGET_BUILD_DIR': targetBuildDir,
    'WRAPPER_NAME': 'Runner.app',
    'SDKROOT': '/SDKs/iPhoneOS18.0.sdk',
  };
}

class _FakeSwapper extends Fake implements AppleNativeShellSwapper {
  AppleShellSwapResult? nextResult;
  AppleNativeShellSwapRequest? lastRequest;
  bool Function(Directory cachedShell)? onSwap;

  @override
  Future<AppleShellSwapResult> swap(AppleNativeShellSwapRequest req) async {
    lastRequest = req;
    if (onSwap != null) {
      expect(onSwap!(req.cachedShell), isTrue);
    }
    return nextResult ??
        AppleShellSwapResult.ok(
          outputDir: req.outputDir,
          appBundle: req.outputDir,
          appDill: req.projectDir.childFile('app.dill'),
          assembleMs: 11,
          swapMs: 7,
          signMs: 3,
        );
  }
}

void main() {
  testWithoutContext(
    'BuildIOSCommand and BuildIOSArchiveCommand register --shorebird-native-cache',
    () {
      final iosCmd = BuildIOSCommand(
        appleContext: FakeAppleContext(),
        buildSystem: FakeBuildSystem(),
        toolContext: FakeToolContext(logger: BufferLogger.test()),
        verboseHelp: false,
      );
      final ipaCmd = BuildIOSArchiveCommand(
        appleContext: FakeAppleContext(),
        buildSystem: FakeBuildSystem(),
        toolContext: FakeToolContext(logger: BufferLogger.test()),
        verboseHelp: false,
      );
      for (final cmd in <FlutterCommand>[iosCmd, ipaCmd]) {
        expect(cmd.argParser.options.containsKey(FlutterOptions.kShorebirdNativeCache), isTrue);
        expect(cmd.argParser.defaultFor(FlutterOptions.kShorebirdNativeCache), isFalse);
      }
    },
  );

  testWithoutContext(
    'resolveIosNativeCacheArchs defaults physical release to arm64 and respects ARCHS',
    () {
      final artifacts = Artifacts.test();
      expect(
        resolveIosNativeCacheArchs(
          activeArch: null,
          hasWatchCompanion: false,
          environmentType: EnvironmentType.physical,
          buildSettings: const <String, String>{'ARCHS': r'$(ARCHS_STANDARD)'},
          artifacts: artifacts,
        ),
        <String>['arm64'],
      );
      expect(
        resolveIosNativeCacheArchs(
          activeArch: null,
          hasWatchCompanion: false,
          environmentType: EnvironmentType.physical,
          buildSettings: const <String, String>{'ARCHS': r'${ARCHS_STANDARD}'},
          artifacts: artifacts,
        ),
        <String>['arm64'],
      );
      expect(
        resolveIosNativeCacheArchs(
          activeArch: null,
          hasWatchCompanion: false,
          environmentType: EnvironmentType.simulator,
          buildSettings: const <String, String>{},
          artifacts: artifacts,
        ),
        <String>['arm64', 'x86_64'],
      );
      expect(
        resolveIosNativeCacheArchs(
          activeArch: null,
          hasWatchCompanion: false,
          environmentType: EnvironmentType.simulator,
          buildSettings: const <String, String>{
            'ARCHS': 'arm64 x86_64',
            'EXCLUDED_ARCHS': 'x86_64',
          },
          artifacts: artifacts,
        ),
        <String>['arm64'],
      );
      expect(
        resolveIosNativeCacheArchs(
          activeArch: CpuArch.arm64,
          hasWatchCompanion: false,
          environmentType: EnvironmentType.simulator,
          buildSettings: const <String, String>{},
          artifacts: artifacts,
        ),
        <String>['arm64'],
      );
      expect(
        resolveIosNativeCacheArchs(
          activeArch: CpuArch.arm64,
          hasWatchCompanion: true,
          environmentType: EnvironmentType.simulator,
          buildSettings: const <String, String>{},
          artifacts: artifacts,
        ),
        <String>['arm64', 'x86_64'],
      );
    },
  );

  testWithoutContext('resolveIosNativeCacheOutputDir matches upstream watch-companion paths', () {
    const FileSystem fs = NoSyncLocalFileSystem();
    final settings = <String, String>{
      'TARGET_BUILD_DIR': '/app/build/ios/Release-iphoneos',
      'WRAPPER_NAME': 'Runner.app',
    };
    expect(
      resolveIosNativeCacheOutputDir(
        isArchive: false,
        archiveBundleOutputPath: '/app/build/ios/archive/Runner.xcarchive',
        buildSettings: settings,
        configuration: 'Release',
        hasWatchCompanion: true,
        isSimulator: true,
        fileSystem: fs,
      )?.path,
      '/app/build/ios/iphonesimulator/Runner.app',
    );
    expect(
      resolveIosNativeCacheOutputDir(
        isArchive: false,
        archiveBundleOutputPath: '/app/build/ios/archive/Runner.xcarchive',
        buildSettings: settings,
        configuration: 'Release',
        hasWatchCompanion: true,
        isSimulator: false,
        fileSystem: fs,
      )?.path,
      '/app/build/ios/iphoneos/Runner.app',
    );
    expect(
      resolveIosNativeCacheOutputDir(
        isArchive: true,
        archiveBundleOutputPath: '/app/build/ios/archive/Runner.xcarchive',
        buildSettings: const <String, String>{},
        configuration: 'Release',
        hasWatchCompanion: false,
        isSimulator: false,
        fileSystem: fs,
      )?.path,
      '/app/build/ios/archive/Runner.xcarchive',
    );
    expect(
      resolveIosNativeCacheOutputDir(
        isArchive: false,
        archiveBundleOutputPath: '/app/build/ios/archive/Runner.xcarchive',
        buildSettings: const <String, String>{'TARGET_BUILD_DIR': ''},
        configuration: 'Release',
        hasWatchCompanion: false,
        isSimulator: false,
        fileSystem: fs,
      ),
      isNull,
    );
  });

  group('startAppleNativeBuildCache', () {
    const FileSystem fs = NoSyncLocalFileSystem();
    late Directory tempDir;
    late Directory projectDir;
    late Directory flutterRoot;
    late BufferLogger logger;
    late NativeShellCacheStore store;

    setUp(() {
      tempDir = fs.systemTempDirectory.createTempSync('apple_cache_hook_test_');
      projectDir = tempDir.childDirectory('app')..createSync();
      projectDir.childFile('pubspec.yaml').writeAsStringSync('name: app\nversion: 1.0.0+1\n');
      flutterRoot = tempDir.childDirectory('flutter');
      flutterRoot.childFile('bin/internal/engine.version')
        ..createSync(recursive: true)
        ..writeAsStringSync('rev123\n');
      logger = BufferLogger.test();
      store = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(operatingSystem: 'macos'),
        shorebirdRootOverride: tempDir.childDirectory('shorebird'),
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    testWithoutContext('skips when disabled and records CI bypass or missing identity', () {
      final pm = _StubProcessManager(fs, projectDir: projectDir);
      final emitted = <Map<String, Object?>>[];
      expect(
        startAppleNativeBuildCache(
          target: AppleNativeShellTarget.ios,
          projectDirectory: projectDir,
          buildInfo: _releaseBuildInfo(nativeCache: false),
          targetFile: 'lib/main.dart',
          outputDir: tempDir.childDirectory('out/iphoneos/Runner.app'),
          fileSystem: fs,
          platform: FakePlatform(operatingSystem: 'macos'),
          processManager: pm,
          logger: logger,
          onTraceArgs: emitted.add,
          store: store,
          flutterRootOverride: flutterRoot.path,
        ),
        isNull,
      );
      expect(emitted, isEmpty);

      expect(
        startAppleNativeBuildCache(
          target: AppleNativeShellTarget.ios,
          projectDirectory: projectDir,
          buildInfo: _releaseBuildInfo(),
          targetFile: 'lib/main.dart',
          outputDir: tempDir.childDirectory('out/iphoneos/Runner.app'),
          fileSystem: fs,
          platform: FakePlatform(
            operatingSystem: 'macos',
            environment: const <String, String>{'CI': 'true'},
          ),
          processManager: pm,
          logger: logger,
          onTraceArgs: emitted.add,
          store: store,
          flutterRootOverride: flutterRoot.path,
        ),
        isNull,
      );
      expect(emitted.last['outcome'], 'bypass_ci');

      expect(
        startAppleNativeBuildCache(
          target: AppleNativeShellTarget.ios,
          projectDirectory: projectDir,
          buildInfo: _releaseBuildInfo(),
          targetFile: 'lib/main.dart',
          outputDir: tempDir.childDirectory('out/iphoneos/Runner.app'),
          fileSystem: fs,
          platform: FakePlatform(operatingSystem: 'macos'),
          processManager: pm,
          logger: logger,
          codesignIdentity: '   ',
          onTraceArgs: emitted.add,
          store: store,
          flutterRootOverride: flutterRoot.path,
        ),
        isNull,
      );
      expect(emitted.last['fallbackReason'], 'missing_codesign_identity');
    });

    testWithoutContext('clones under lock and isolates ios, ipa, and macos targets', () async {
      final keys = <String>{};
      for (final AppleNativeShellTarget target in AppleNativeShellTarget.values) {
        final pm = _StubProcessManager(fs, projectDir: projectDir);
        final swapper = _FakeSwapper();
        final emitted = <Map<String, Object?>>[];
        final Directory built = tempDir.childDirectory(
          'built_${target.name}/${target.isArchive ? 'Runner.xcarchive' : 'Runner.app'}',
        );
        _createBundle(built, isArchive: target.isArchive, marker: target.name);
        final Directory out = tempDir.childDirectory(
          'out_${target.name}/sub/${target.isArchive ? 'Runner.xcarchive' : 'Runner.app'}',
        );
        final NativeBuildCacheSession<Directory> session = startAppleNativeBuildCache(
          target: target,
          projectDirectory: projectDir,
          buildInfo: _releaseBuildInfo(),
          targetFile: 'lib/main.dart',
          outputDir: out,
          fileSystem: fs,
          platform: FakePlatform(operatingSystem: 'macos'),
          processManager: pm,
          logger: logger,
          codesign: false,
          sdkRoot: target.isMacOS ? '/SDKs/MacOSX.sdk' : '/SDKs/iPhoneOS18.0.sdk',
          configuration: 'Release',
          onTraceArgs: emitted.add,
          store: store,
          swapper: swapper,
          flutterRootOverride: flutterRoot.path,
        )!;
        keys.add(session.cacheKey);

        expect(await session.tryRestore(), isNull);
        expect(emitted.last['outcome'], 'miss');

        session.populate(built);
        expect(
          pm.recorded.any((List<String> c) => c.length >= 2 && c[0] == 'cp' && c[1] == '-cR'),
          isTrue,
        );

        Directory? snapshotParent;
        swapper.onSwap = (Directory snapped) {
          snapshotParent = snapped.parent;
          // Lock was released after cloning; deleting the live entry must not break swap.
          store.cacheRoot!.childDirectory(session.cacheKey).deleteSync(recursive: true);
          return snapped.existsSync() &&
              snapped.basename == (target.isArchive ? 'shell.xcarchive' : 'shell.app');
        };
        final Directory? restored = await session.tryRestore();
        expect(restored?.path, out.path);
        expect(snapshotParent!.existsSync(), isFalse);
        expect(emitted.last, <String, Object?>{
          'outcome': 'hit',
          'swapMs': 7,
          'signMs': 3,
          'assembleMs': 11,
        });
      }
      expect(keys.length, 3);
    });

    testWithoutContext('fails closed on missing shell, copy error, or swap failure', () async {
      final pm = _StubProcessManager(fs, projectDir: projectDir);
      final swapper = _FakeSwapper();
      final emitted = <Map<String, Object?>>[];
      final NativeBuildCacheSession<Directory> session = startAppleNativeBuildCache(
        target: AppleNativeShellTarget.ios,
        projectDirectory: projectDir,
        buildInfo: _releaseBuildInfo(),
        targetFile: 'lib/main.dart',
        outputDir: tempDir.childDirectory('out/iphoneos/Runner.app'),
        fileSystem: fs,
        platform: FakePlatform(operatingSystem: 'macos'),
        processManager: pm,
        logger: logger,
        codesign: false,
        onTraceArgs: emitted.add,
        store: store,
        swapper: swapper,
        flutterRootOverride: flutterRoot.path,
      )!;

      store.put(session.cacheKey, (Directory d) => d.childFile('other.txt').writeAsStringSync('x'));
      expect(await session.tryRestore(), isNull);
      expect(emitted.last['fallbackReason'], 'missing_cached_shell');

      final Directory built = tempDir.childDirectory('built/Runner.app');
      _createBundle(built);
      session.populate(built);

      pm.failCopy = true;
      expect(await session.tryRestore(), isNull);
      expect(emitted.last['fallbackReason'], 'swap_error');

      pm.failCopy = false;
      swapper.nextResult = const AppleShellSwapResult.failed(
        AppleShellSwapFailure.signFailed,
        'revoked',
      );
      expect(await session.tryRestore(), isNull);
      expect(emitted.last['fallbackReason'], 'sign_failed');
    });
  });

  group('buildXcodeProject wiring', () {
    // A chroot keeps its own cwd over real files (the cache store needs real
    // file locks): setting LocalFileSystem's cwd would change the whole test
    // process's, which other suites' subprocesses inherit.
    late Directory chrootDir;
    late FileSystem fs;
    late Directory tempDir;
    late Directory projectDir;
    late Directory homeDir;
    String? savedFlutterRoot;

    setUpAll(() {
      Cache.disableLocking();
    });

    setUp(() {
      chrootDir = const NoSyncLocalFileSystem().systemTempDirectory.createTempSync(
        'native_cache_wiring_',
      );
      addTearDown(() => chrootDir.deleteSync(recursive: true));
      fs = ChrootFileSystem(const NoSyncLocalFileSystem(), chrootDir.path);
      savedFlutterRoot = Cache.flutterRoot;
      tempDir = fs.systemTempDirectory.createTempSync('mac_cache_wiring_test_');
      homeDir = tempDir.childDirectory('home')..createSync();
      projectDir = tempDir.childDirectory('proj')..createSync();
      projectDir.childFile('pubspec.yaml').writeAsStringSync('name: my_app\nversion: 1.0.0+1\n');
      writePackageConfigFiles(directory: projectDir, mainLibName: 'my_app');
      projectDir.childFile('lib/main.dart').createSync(recursive: true);
      projectDir.childFile('ios/Runner.xcodeproj/project.pbxproj').createSync(recursive: true);
      projectDir.childDirectory('ios/Runner.xcworkspace').createSync(recursive: true);
      projectDir.childFile('ios/Watch/Info.plist').createSync(recursive: true);
      final Directory flutterRoot = tempDir.childDirectory('flutter');
      flutterRoot.childFile('bin/internal/engine.version')
        ..createSync(recursive: true)
        ..writeAsStringSync('rev123\n');
      Cache.flutterRoot = flutterRoot.path;
      fs.currentDirectory = projectDir;
    });

    tearDown(() {
      Cache.flutterRoot = savedFlutterRoot;
    });

    Platform macPlatform() => FakePlatform(
      operatingSystem: 'macos',
      environment: <String, String>{'HOME': homeDir.path, 'FLUTTER_ROOT': Cache.flutterRoot!},
    );

    testUsingContext(
      'skips cache when configOnly is true',
      () async {
        final pm = globals.processManager as _StubProcessManager;
        final FlutterProject project = FlutterProject.current();
        final XcodeBuildResult result = await buildXcodeProject(
          app: BuildableIOSApp(project.ios, 'com.example.app', 'Runner'),
          buildInfo: _releaseBuildInfo(),
          codesign: false,
          configOnly: true,
        );
        expect(result.success, isTrue);
        expect(pm.ranXcodebuild, isFalse);
        expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);
      },
      overrides: <Type, Generator>{
        Artifacts: () => Artifacts.test(),
        FileSystem: () => fs,
        Platform: macPlatform,
        ProcessManager: () => _StubProcessManager(fs, projectDir: projectDir),
        XcodeProjectInterpreter: () =>
            _StubXcodeInterpreter(targetBuildDir: '${projectDir.path}/build/ios/Release-iphoneos'),
      },
    );

    testUsingContext(
      'populates on miss and hits on watch-companion simulator with trace args',
      () async {
        final pm = globals.processManager as _StubProcessManager;
        final FlutterProject project = FlutterProject.current();
        final app = BuildableIOSApp(project.ios, 'io.flutter.someProject', 'Runner');

        // Failed xcodebuild must not populate the cache.
        pm.xcodebuildExitCode = 1;
        final XcodeBuildResult failResult = await buildXcodeProject(
          app: app,
          buildInfo: _releaseBuildInfo(),
          codesign: false,
        );
        expect(failResult.success, isFalse);
        expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);
        pm.xcodebuildExitCode = 0;

        final XcodeBuildResult missResult = await buildXcodeProject(
          app: app,
          buildInfo: _releaseBuildInfo(),
          codesign: false,
        );
        expect(missResult.success, isTrue);
        expect(pm.ranXcodebuild, isTrue);
        expect(
          missResult.output,
          fs.path.join(projectDir.path, 'build', 'ios', 'iphoneos', 'Runner.app'),
        );

        // Pre-populate the simulator watch-companion key and verify cache hit skips xcodebuild.
        final Directory expectedSimOut = fs.directory(
          fs.path.join(projectDir.path, 'build', 'ios', 'iphonesimulator', 'Runner.app'),
        );
        final NativeBuildCacheSession<Directory> simSession = startAppleNativeBuildCache(
          target: AppleNativeShellTarget.ios,
          projectDirectory: projectDir,
          buildInfo: _releaseBuildInfo(),
          targetFile: fs.path.join('lib', 'main.dart'),
          outputDir: expectedSimOut,
          fileSystem: fs,
          platform: macPlatform(),
          processManager: pm,
          logger: BufferLogger.test(),
          codesign: false,
          sdkRoot: '/SDKs/iPhoneOS18.0.sdk',
          configuration: 'Release',
          archs: const <String>['arm64', 'x86_64'],
          appBundleName: 'Runner.app',
          flutterRootOverride: Cache.flutterRoot,
        )!;
        simSession.populate(fs.directory(missResult.output));

        pm.recorded.clear();
        final File traceFile = tempDir.childFile('trace.json');
        final XcodeBuildResult hitResult = await buildXcodeProject(
          app: app,
          buildInfo: _releaseBuildInfo(tracePath: traceFile.path),
          environmentType: EnvironmentType.simulator,
          deviceID: 'sim-1',
          codesign: false,
        );
        expect(hitResult.success, isTrue);
        expect(pm.ranXcodebuild, isFalse);
        expect(
          pm.recorded.any((List<String> cmd) => cmd.contains('-dIosArchs=arm64 x86_64')),
          isTrue,
        );
        expect(hitResult.output, expectedSimOut.path);
        expect(
          expectedSimOut.childFile('Frameworks/App.framework/App').readAsStringSync(),
          'fresh-dart',
        );
        expect(traceFile.readAsStringSync(), contains('"native_cache"'));
        expect(traceFile.readAsStringSync(), contains('"outcome":"hit"'));
      },
      overrides: <Type, Generator>{
        Artifacts: () => Artifacts.test(),
        FileSystem: () => fs,
        Platform: macPlatform,
        PlistParser: () => FakePlistParser(<String, Object>{
          'WKCompanionAppBundleIdentifier': 'io.flutter.someProject',
        }),
        ProcessManager: () => _StubProcessManager(fs, projectDir: projectDir),
        XcodeProjectInterpreter: () => _StubXcodeInterpreter(
          targetBuildDir: fs.path.join(projectDir.path, 'build', 'ios', 'Release-iphoneos'),
          targets: const <String>['Runner', 'Watch'],
        ),
      },
    );
  });
}
