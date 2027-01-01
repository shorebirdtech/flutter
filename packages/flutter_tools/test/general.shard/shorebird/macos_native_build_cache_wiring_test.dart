// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' show Process, ProcessResult, ProcessStartMode, systemEncoding;

import 'package:file/chroot.dart';
import 'package:file/file.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/file_system.dart' show copyDirectory;
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/os.dart' show HostPlatform, OperatingSystemUtils;
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/commands/build_macos.dart';
import 'package:flutter_tools/src/features.dart';
import 'package:flutter_tools/src/globals.dart' as globals;
import 'package:flutter_tools/src/ios/plist_parser.dart';
import 'package:flutter_tools/src/ios/xcodeproj.dart';
import 'package:flutter_tools/src/macos/build_macos.dart';
import 'package:flutter_tools/src/project.dart';
import 'package:flutter_tools/src/runner/flutter_command.dart';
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

void _createMacOSBundle(Directory appDir, {String marker = 'v1'}) {
  appDir
      .childDirectory('Contents')
      .childDirectory('Frameworks')
      .childDirectory('App.framework')
      .childFile('App')
    ..createSync(recursive: true)
    ..writeAsStringSync(marker);
  appDir.childDirectory('Contents').childFile('Info.plist')
    ..createSync(recursive: true)
    ..writeAsStringSync('<plist/>');
}

class _StubProcess extends Fake implements Process {
  _StubProcess(this._code);
  final int _code;
  @override
  Future<int> get exitCode async => _code;
  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();
  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();
}

class _StubProcessManager extends Fake implements ProcessManager {
  _StubProcessManager(this.fs, {required this.projectDir});
  final FileSystem fs;
  final Directory projectDir;
  final List<List<String>> recorded = <List<String>>[];
  int xcodebuildExitCode = 0;

  bool get ranXcodebuild => recorded.any((List<String> c) => c.contains('xcodebuild'));
  List<String>? get lastAssemble =>
      recorded.where((List<String> c) => c.length >= 2 && c[1] == 'assemble').lastOrNull;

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
      copyDirectory(fs.directory(args[2]), fs.directory(args[3]));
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
      projectDir.childFile('.dart_tool/flutter_build/build_1/app.dill')
        ..createSync(recursive: true)
        ..writeAsStringSync('dill');
    }
    return ProcessResult(1, 0, '', '');
  }

  @override
  Future<Process> start(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    ProcessStartMode mode = ProcessStartMode.normal,
  }) async {
    final List<String> args = command.map((Object e) => e.toString()).toList();
    recorded.add(args);
    if (args.contains('xcodebuild') && xcodebuildExitCode == 0) {
      _createMacOSBundle(
        projectDir.childDirectory('build/macos/Build/Products/Release/Runner.app'),
      );
      projectDir.childFile('macos/Flutter/ephemeral/.app_filename')
        ..createSync(recursive: true)
        ..writeAsStringSync('Runner.app\n');
    }
    return _StubProcess(args.contains('xcodebuild') ? xcodebuildExitCode : 0);
  }
}

class _StubXcodeInterpreter extends FakeXcodeProjectInterpreter {
  _StubXcodeInterpreter({Map<String, String>? settings})
    : settings = settings ?? <String, String>{'CODE_SIGNING_ALLOWED': 'NO'};
  Map<String, String> settings;

  @override
  Future<XcodeProjectInfo?> getInfo(
    XcodeBasedProject project, {
    String? projectFilename,
    required Directory buildDirectory,
  }) async => XcodeProjectInfo(
    const <String>['Runner'],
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
    'PRODUCT_BUNDLE_IDENTIFIER': 'com.example.app',
    'WRAPPER_NAME': 'Runner.app',
    'SDKROOT': '/SDKs/MacOSX15.0.sdk',
    ...settings,
  };
}

class _MutableFeatureFlags extends TestFeatureFlags {
  bool arm64Only = false;
  @override
  bool get isMacOSEnabled => true;
  @override
  bool get isMacOSArm64OnlyEnabled => arm64Only;
}

void main() {
  testWithoutContext('BuildMacosCommand registers --shorebird-native-cache', () {
    final cmd = BuildMacosCommand(
      buildSystem: FakeBuildSystem(),
      featureFlags: TestFeatureFlags(isMacOSEnabled: true),
      toolContext: FakeToolContext(logger: BufferLogger.test()),
      verboseHelp: false,
    );
    expect(cmd.argParser.options.containsKey(FlutterOptions.kShorebirdNativeCache), isTrue);
    expect(cmd.argParser.defaultFor(FlutterOptions.kShorebirdNativeCache), isFalse);
  });

  group('buildMacOS wiring', () {
    // A chroot keeps its own cwd over real files (the cache store needs real
    // file locks): setting LocalFileSystem's cwd would change the whole test
    // process's, which other suites' subprocesses inherit.
    late Directory chrootDir;
    late FileSystem fs;
    late Directory tempDir, projectDir, homeDir;
    String? savedFlutterRoot;

    setUpAll(Cache.disableLocking);

    setUp(() {
      chrootDir = const NoSyncLocalFileSystem().systemTempDirectory.createTempSync(
        'native_cache_wiring_',
      );
      addTearDown(() => chrootDir.deleteSync(recursive: true));
      fs = ChrootFileSystem(const NoSyncLocalFileSystem(), chrootDir.path);
      savedFlutterRoot = Cache.flutterRoot;
      tempDir = fs.systemTempDirectory.createTempSync('macos_cache_wiring_test_');
      homeDir = tempDir.childDirectory('home')..createSync();
      projectDir = tempDir.childDirectory('proj')..createSync();
      projectDir.childFile('pubspec.yaml').writeAsStringSync('name: my_app\nversion: 1.0.0+1\n');
      writePackageConfigFiles(directory: projectDir, mainLibName: 'my_app');
      projectDir.childFile('lib/main.dart').createSync(recursive: true);
      projectDir.childFile('macos/Runner.xcodeproj/project.pbxproj').createSync(recursive: true);
      projectDir.childDirectory('macos/Runner.xcworkspace').createSync(recursive: true);
      projectDir.childFile('macos/Flutter/Flutter-Debug.xcconfig').createSync(recursive: true);
      projectDir.childFile('macos/Flutter/Flutter-Release.xcconfig').createSync(recursive: true);
      projectDir.childFile('macos/Runner/Info.plist')
        ..createSync(recursive: true)
        ..writeAsStringSync('<plist/>');
      tempDir.childFile('flutter/bin/internal/engine.version')
        ..createSync(recursive: true)
        ..writeAsStringSync('rev123\n');
      Cache.flutterRoot = tempDir.childDirectory('flutter').path;
      fs.currentDirectory = projectDir;
    });

    tearDown(() {
      Cache.flutterRoot = savedFlutterRoot;
    });

    Map<Type, Generator> overrides({_StubXcodeInterpreter? xcode, _MutableFeatureFlags? flags}) =>
        <Type, Generator>{
          Artifacts: () => Artifacts.test(),
          FeatureFlags: () => flags ?? _MutableFeatureFlags(),
          FileSystem: () => fs,
          OperatingSystemUtils: () =>
              FakeOperatingSystemUtils(hostPlatform: HostPlatform.darwin_arm64),
          Platform: () => FakePlatform(
            operatingSystem: 'macos',
            environment: <String, String>{'HOME': homeDir.path, 'FLUTTER_ROOT': Cache.flutterRoot!},
          ),
          PlistParser: () => FakePlistParser(),
          ProcessManager: () => _StubProcessManager(fs, projectDir: projectDir),
          XcodeProjectInterpreter: () => xcode ?? _StubXcodeInterpreter(),
        };

    testUsingContext('skips cache when configOnly is true', () async {
      final pm = globals.processManager as _StubProcessManager;
      await buildMacOS(
        flutterProject: FlutterProject.current(),
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
        configOnly: true,
      );
      expect(pm.ranXcodebuild, isFalse);
      expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);
    }, overrides: overrides());

    testUsingContext('populates on miss, ignores failed build, and updates stale nameFile on hit', () async {
      final pm = globals.processManager as _StubProcessManager;
      final FlutterProject project = FlutterProject.current();
      pm.xcodebuildExitCode = 1;
      await expectLater(
        buildMacOS(flutterProject: project, buildInfo: _releaseBuildInfo(), verboseLogging: false),
        throwsToolExit(message: 'Build process failed'),
      );
      expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);

      pm.xcodebuildExitCode = 0;
      await buildMacOS(
        flutterProject: project,
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isTrue);

      // Remove nameFile and build output to verify hit restores both without xcodebuild.
      final File nameFile = project.macos.nameFile..deleteSync();
      projectDir.childDirectory('build').deleteSync(recursive: true);
      pm.recorded.clear();
      final File traceFile = tempDir.childFile('trace.json');
      await buildMacOS(
        flutterProject: project,
        buildInfo: _releaseBuildInfo(tracePath: traceFile.path),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isFalse);
      expect(nameFile.existsSync(), isTrue);
      expect(nameFile.readAsStringSync().trim(), 'Runner.app');
      expect(
        projectDir
            .childFile(
              'build/macos/Build/Products/Release/Runner.app/Contents/Frameworks/App.framework/App',
            )
            .readAsStringSync(),
        'fresh-dart',
      );
      expect(traceFile.readAsStringSync(), contains('"native_cache"'));
      expect(traceFile.readAsStringSync(), contains('"outcome":"hit"'));

      // Stale nameFile is overwritten with the restored wrapperName on a subsequent hit.
      nameFile.writeAsStringSync('Custom.app\n');
      pm.recorded.clear();
      await buildMacOS(
        flutterProject: FlutterProject.fromDirectory(projectDir),
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isFalse);
      expect(nameFile.readAsStringSync(), 'Runner.app\n');
    }, overrides: overrides());

    testUsingContext(
      'falls back without populating or hitting when usingCISystem is true',
      () async {
        final pm = globals.processManager as _StubProcessManager;
        final FlutterProject project = FlutterProject.current();
        projectDir.childFile('macos/Runner/Release.entitlements')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            '<plist><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>',
          );

        // CI build disables sandboxing via a temp entitlements file; must not populate.
        final File ciTrace = tempDir.childFile('ci_trace.json');
        await buildMacOS(
          flutterProject: project,
          buildInfo: _releaseBuildInfo(tracePath: ciTrace.path),
          verboseLogging: false,
          usingCISystem: true,
        );
        expect(pm.ranXcodebuild, isTrue);
        expect(ciTrace.readAsStringSync(), contains('"fallbackReason":"ci_system"'));
        expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);

        // Next local non-CI build must miss and populate its own sandboxed shell.
        pm.recorded.clear();
        await buildMacOS(
          flutterProject: project,
          buildInfo: _releaseBuildInfo(),
          verboseLogging: false,
        );
        expect(pm.ranXcodebuild, isTrue);

        // Subsequent CI build must not restore the cached sandboxed shell.
        pm.recorded.clear();
        final File ciTrace2 = tempDir.childFile('ci_trace_2.json');
        await buildMacOS(
          flutterProject: project,
          buildInfo: _releaseBuildInfo(tracePath: ciTrace2.path),
          verboseLogging: false,
          usingCISystem: true,
        );
        expect(pm.ranXcodebuild, isTrue);
        expect(ciTrace2.readAsStringSync(), contains('"fallbackReason":"ci_system"'));

        // Local non-CI build still hits the cached entry.
        pm.recorded.clear();
        await buildMacOS(
          flutterProject: project,
          buildInfo: _releaseBuildInfo(),
          verboseLogging: false,
        );
        expect(pm.ranXcodebuild, isFalse);
      },
      overrides: overrides(),
    );

    final archFlags = _MutableFeatureFlags();
    final archXcode = _StubXcodeInterpreter();
    testUsingContext('isolates arm64-only, universal, and EXCLUDED_ARCHS keys', () async {
      final pm = globals.processManager as _StubProcessManager;
      final FlutterProject project = FlutterProject.current();

      // Populate universal build.
      await buildMacOS(
        flutterProject: project,
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isTrue);

      // Switching to arm64-only must miss universal entry and populate its own key.
      archFlags.arm64Only = true;
      pm.recorded.clear();
      await buildMacOS(
        flutterProject: project,
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isTrue);

      // Subsequent arm64-only build hits and passes -dDarwinArchs=arm64.
      pm.recorded.clear();
      await buildMacOS(
        flutterProject: project,
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isFalse);
      expect(pm.lastAssemble, contains('-dDarwinArchs=arm64'));

      // Universal with EXCLUDED_ARCHS=arm64 must isolate from both universal and arm64-only.
      archFlags.arm64Only = false;
      archXcode.settings = <String, String>{
        'CODE_SIGNING_ALLOWED': 'NO',
        'EXCLUDED_ARCHS': 'arm64',
      };
      pm.recorded.clear();
      await buildMacOS(
        flutterProject: FlutterProject.fromDirectory(projectDir),
        buildInfo: _releaseBuildInfo(),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isTrue);
    }, overrides: overrides(xcode: archXcode, flags: archFlags));

    testUsingContext(
      'falls back to xcodebuild when EXCLUDED_ARCHS excludes every architecture',
      () async {
        final pm = globals.processManager as _StubProcessManager;
        await buildMacOS(
          flutterProject: FlutterProject.current(),
          buildInfo: _releaseBuildInfo(),
          verboseLogging: false,
        );
        expect(pm.ranXcodebuild, isTrue);
        expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);
      },
      overrides: overrides(
        xcode: _StubXcodeInterpreter(
          settings: <String, String>{
            'CODE_SIGNING_ALLOWED': 'NO',
            'EXCLUDED_ARCHS': 'arm64 x86_64',
          },
        ),
      ),
    );

    testUsingContext('falls back to xcodebuild when the codesign identity is missing', () async {
      final pm = globals.processManager as _StubProcessManager;
      final File traceFile = tempDir.childFile('missing_id_trace.json');
      await buildMacOS(
        flutterProject: FlutterProject.current(),
        buildInfo: _releaseBuildInfo(tracePath: traceFile.path),
        verboseLogging: false,
      );
      expect(pm.ranXcodebuild, isTrue);
      expect(traceFile.readAsStringSync(), contains('"missing_codesign_identity"'));
      expect(homeDir.childDirectory('.shorebird/cache/native_shells').existsSync(), isFalse);
    }, overrides: overrides(xcode: _StubXcodeInterpreter(settings: <String, String>{})));
  });
}
