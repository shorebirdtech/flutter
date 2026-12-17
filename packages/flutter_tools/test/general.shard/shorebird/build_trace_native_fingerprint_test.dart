// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/shorebird/android_build_trace_session.dart';
import 'package:flutter_tools/src/shorebird/ios_build_trace_session.dart';
import 'package:flutter_tools/src/shorebird/native_build_cache.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint.dart';
import 'package:shorebird_build_trace/shorebird_build_trace.dart';

import '../../src/common.dart';

void main() {
  Map<String, Object?> findOuterBuildEvent(File traceFile, String expectedName) {
    final List<Map<String, Object?>> events =
        (json.decode(traceFile.readAsStringSync()) as List<Object?>).cast<Map<String, Object?>>();
    return events.firstWhere((Map<String, Object?> e) => e['name'] == expectedName);
  }

  testWithoutContext(
    'AndroidBuildTraceSession emits fingerprint, sources, signals, and shell hash',
    () {
      final fs = MemoryFileSystem.test();
      final Directory projectDir = fs.directory('/wt1/app')..createSync(recursive: true);
      projectDir.childDirectory('android').childFile('gradle.properties')
        ..createSync(recursive: true)
        ..writeAsStringSync('org.gradle.jvmargs=-Xmx4G');
      projectDir.childDirectory('android').childFile('key.properties')
        ..createSync(recursive: true)
        ..writeAsStringSync('storeFile=release.jks');
      final Directory buildDir = projectDir.childDirectory('build')..createSync(recursive: true);
      final File outputAab = buildDir.childFile('app-release.aab')
        ..writeAsBytesSync(<int>[1, 2, 3]);
      final String tracePath = fs.path.join(buildDir.path, 'trace.json');

      final buildInfo = BuildInfo(
        BuildMode.release,
        'prod',
        treeShakeIcons: false,
        packageConfigPath: '.dart_tool/package_config.json',
        shorebirdTraceFilePath: tracePath,
      );
      final AndroidBuildTraceSession? session = AndroidBuildTraceSession.maybeStart(
        AndroidBuildInfo(buildInfo),
        fs,
        buildDir,
        projectDirectory: projectDir,
        engineRevision: 'rev123',
      );
      expect(session, isNotNull);
      session!.finish(buildTarget: 'appbundle', printStatus: (_) {}, outputArtifact: outputAab);
      expect(BuildTracer.current, isNull);

      final Map<String, Object?> outer = findOuterBuildEvent(
        fs.file(tracePath),
        'flutter build appbundle',
      );
      final args = outer['args']! as Map<String, Object?>;
      expect(args['native_fingerprint'], isA<String>());
      expect((args['native_fingerprint']! as String).length, 64);
      expect(args['native_fingerprint_version'], NativeFingerprint.currentVersion);
      final sources = args['native_sources']! as Map<String, Object?>;
      expect(
        sources.keys,
        containsAll(<String>[
          'engine_revision',
          'build_target',
          'app_version',
          'dart_defines',
          'flutter_plugins',
          'android_build_scripts',
          'android_manifest',
          'android_sources',
          'android_resources',
          'android_other',
        ]),
      );
      final signals = args['native_build_signals']! as Map<String, Object?>;
      expect(signals['android_has_key_properties'], isTrue);
      expect(args['native_shell_hash'], isA<String>());
      expect((args['native_shell_hash']! as String).length, 64);
    },
  );

  testWithoutContext(
    'AndroidBuildTraceSession omits optional args when inputs or artifact are absent',
    () {
      final fs = MemoryFileSystem.test();
      final Directory buildDir = fs.directory('/wt1/app/build')..createSync(recursive: true);
      final String tracePath = fs.path.join(buildDir.path, 'trace.json');
      final buildInfo = BuildInfo(
        BuildMode.release,
        null,
        treeShakeIcons: false,
        packageConfigPath: '.dart_tool/package_config.json',
        shorebirdTraceFilePath: tracePath,
      );
      final AndroidBuildTraceSession session = AndroidBuildTraceSession.maybeStart(
        AndroidBuildInfo(buildInfo),
        fs,
        buildDir,
      )!;
      session.finish(
        buildTarget: 'apk',
        printStatus: (_) {},
        outputArtifact: buildDir.childFile('missing.apk'),
      );

      final Map<String, Object?> outer = findOuterBuildEvent(
        fs.file(tracePath),
        'flutter build apk',
      );
      expect(outer.containsKey('args'), isFalse);
    },
  );

  testWithoutContext(
    'IosBuildTraceSession emits worktree-stable fingerprint, signals, and shell hash',
    () {
      final fs = MemoryFileSystem.test();
      Map<String, Object?> runTrace(String projectPath) {
        final Directory projectDir = fs.directory(projectPath)..createSync(recursive: true);
        projectDir.childDirectory('ios/Runner').childFile('Info.plist')
          ..createSync(recursive: true)
          ..writeAsStringSync('<plist><dict/></plist>');
        projectDir.childDirectory('ios/Flutter').childFile('Generated.xcconfig')
          ..createSync(recursive: true)
          ..writeAsStringSync('FLUTTER_APPLICATION_PATH=$projectPath');
        projectDir.childDirectory('ios/Runner.xcodeproj').childFile('project.pbxproj')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            'A /* Runner */ = { isa = PBXNativeTarget; };\n'
            'B /* Custom */ = {\n  isa = PBXShellScriptBuildPhase;\n  name = "Upload dSYMs";\n};\n',
          );
        final Directory appBundle = projectDir.childDirectory('build/ios/Runner.app')
          ..createSync(recursive: true);
        appBundle.childFile('Info.plist').writeAsStringSync('<plist/>');
        final String tracePath = fs.path.join(projectPath, 'trace.json');
        final buildInfo = BuildInfo(
          BuildMode.release,
          null,
          treeShakeIcons: false,
          packageConfigPath: '.dart_tool/package_config.json',
          shorebirdTraceFilePath: tracePath,
        );
        final IosBuildTraceSession session = IosBuildTraceSession.maybeStart(
          shorebirdTraceFilePath: tracePath,
          fileSystem: fs,
          buildDirectoryPath: 'build/ios',
          projectDirectory: projectDir,
          buildInfo: buildInfo,
          engineRevision: 'rev123',
        )!;
        session.finish(buildTarget: 'ios', printStatus: (_) {}, outputArtifact: appBundle);
        final Map<String, Object?> outer = findOuterBuildEvent(
          fs.file(tracePath),
          'flutter build ios',
        );
        return outer['args']! as Map<String, Object?>;
      }

      final Map<String, Object?> alpha = runTrace('/wt/alpha/app');
      final Map<String, Object?> beta = runTrace('/other/beta/app');
      expect(alpha['native_fingerprint'], beta['native_fingerprint']);
      expect(alpha['native_shell_hash'], beta['native_shell_hash']);
      expect((alpha['native_shell_hash']! as String).length, 64);
      final signals = alpha['native_build_signals']! as Map<String, Object?>;
      expect(signals['apple_target_count'], 1);
      expect(signals['custom_xcode_script_count'], 1);
    },
  );

  testWithoutContext('IosBuildTraceSession supports macOS platform target', () {
    final fs = MemoryFileSystem.test();
    final Directory projectDir = fs.directory('/wt/macos_app')..createSync(recursive: true);
    projectDir.childDirectory('macos/Runner').childFile('Info.plist')
      ..createSync(recursive: true)
      ..writeAsStringSync('<plist><dict/></plist>');
    final Directory appBundle = projectDir.childDirectory('build/macos/Runner.app')
      ..createSync(recursive: true);
    appBundle.childDirectory('Contents').childFile('Info.plist')
      ..createSync(recursive: true)
      ..writeAsStringSync('<plist/>');
    final String tracePath = fs.path.join(projectDir.path, 'trace.json');
    final buildInfo = BuildInfo(
      BuildMode.release,
      null,
      treeShakeIcons: false,
      packageConfigPath: '.dart_tool/package_config.json',
      shorebirdTraceFilePath: tracePath,
    );
    final IosBuildTraceSession session = IosBuildTraceSession.maybeStart(
      shorebirdTraceFilePath: tracePath,
      fileSystem: fs,
      buildDirectoryPath: 'build/macos',
      projectDirectory: projectDir,
      buildInfo: buildInfo,
      platform: NativeFingerprintPlatform.macos,
      engineRevision: 'rev123',
    )!;
    session.finish(buildTarget: 'macos', printStatus: (_) {}, outputArtifact: appBundle);

    final Map<String, Object?> outer = findOuterBuildEvent(
      fs.file(tracePath),
      'flutter build macos',
    );
    final args = outer['args']! as Map<String, Object?>;
    expect(args['native_fingerprint'], isA<String>());
    expect((args['native_sources']! as Map<String, Object?>).keys, contains('macos_deps'));
    expect(args['native_shell_hash'], isA<String>());
  });

  testWithoutContext('Trace sessions keep writing trace when fingerprint calculation throws', () {
    final fs = MemoryFileSystem.test();
    final Directory projectDir = fs.directory('/wt/bad')..createSync(recursive: true);
    final String tracePath = fs.path.join(projectDir.path, 'trace.json');
    final buildInfo = BuildInfo(
      BuildMode.release,
      null,
      treeShakeIcons: false,
      packageConfigPath: '.dart_tool/package_config.json',
      shorebirdTraceFilePath: tracePath,
    );
    final IosBuildTraceSession session = IosBuildTraceSession.maybeStart(
      shorebirdTraceFilePath: tracePath,
      fileSystem: fs,
      buildDirectoryPath: 'build/ios',
      projectDirectory: projectDir,
      buildInfo: buildInfo,
      platform: NativeFingerprintPlatform.android,
      engineRevision: 'rev123',
    )!;
    session.finish(buildTarget: 'ios', printStatus: (_) {});
    expect(BuildTracer.current, isNull);
    final Map<String, Object?> outer = findOuterBuildEvent(fs.file(tracePath), 'flutter build ios');
    expect(outer.containsKey('args'), isFalse);
  });

  testWithoutContext('Trace sessions emit native_cache args on the outer build span', () {
    final fs = MemoryFileSystem.test();
    final Directory buildDir = fs.directory('/wt/app/build')..createSync(recursive: true);
    final String androidTrace = fs.path.join(buildDir.path, 'android.json');
    final String iosTrace = fs.path.join(buildDir.path, 'ios.json');
    const cacheArgs = <String, Object?>{'outcome': 'hit', 'assembleMs': 42, 'swapMs': 8};

    final AndroidBuildTraceSession android = AndroidBuildTraceSession.maybeStart(
      AndroidBuildInfo(
        BuildInfo(
          BuildMode.release,
          null,
          treeShakeIcons: false,
          packageConfigPath: '.dart_tool/package_config.json',
          shorebirdTraceFilePath: androidTrace,
        ),
      ),
      fs,
      buildDir,
    )!;
    android.finish(buildTarget: 'appbundle', printStatus: (_) {}, nativeCacheArgs: cacheArgs);
    final Map<String, Object?> androidOuter = findOuterBuildEvent(
      fs.file(androidTrace),
      'flutter build appbundle',
    );
    expect(androidOuter['args'], <String, Object?>{
      ShorebirdNativeBuildCache.traceArgKey: cacheArgs,
    });

    final IosBuildTraceSession ios = IosBuildTraceSession.maybeStart(
      shorebirdTraceFilePath: iosTrace,
      fileSystem: fs,
      buildDirectoryPath: 'build/ios',
    )!;
    ios.finish(buildTarget: 'ios', printStatus: (_) {}, nativeCacheArgs: cacheArgs);
    final Map<String, Object?> iosOuter = findOuterBuildEvent(
      fs.file(iosTrace),
      'flutter build ios',
    );
    expect(iosOuter['args'], <String, Object?>{ShorebirdNativeBuildCache.traceArgKey: cacheArgs});
  });
}
