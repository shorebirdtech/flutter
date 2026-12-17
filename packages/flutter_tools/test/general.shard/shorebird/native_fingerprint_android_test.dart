// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint_android.dart';

import '../../src/common.dart';

void main() {
  void writeFile(Directory root, String path, String content) {
    root.fileSystem.file(root.fileSystem.path.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  Directory createAndroidProject(FileSystem fs, String rootPath) {
    final Directory root = fs.directory(rootPath)..createSync(recursive: true);
    writeFile(root, 'pubspec.yaml', 'name: sample\nversion: 1.0.0+1\n');
    writeFile(root, 'lib/main.dart', 'void main() {}');
    writeFile(root, 'assets/hello.txt', 'hello v1');
    writeFile(root, 'android/gradle.properties', 'org.gradle.jvmargs=-Xmx4G');
    writeFile(root, 'android/local.properties', 'flutter.sdk=$rootPath/flutter');
    writeFile(
      root,
      'android/app/src/main/AndroidManifest.xml',
      '<manifest package="com.example.app"/>',
    );
    writeFile(root, 'android/app/src/main/kotlin/MainActivity.kt', 'class MainActivity');
    writeFile(
      root,
      '.flutter-plugins-dependencies',
      json.encode(<String, Object?>{
        'plugins': <String, Object?>{
          'android': <Object?>[
            <String, Object?>{
              'name': 'firebase_core',
              'path': '$rootPath/.pub-cache/hosted/firebase_core-3.0.0/',
              'native_build': true,
            },
          ],
        },
      }),
    );
    return root;
  }

  testWithoutContext('identical Android projects across worktrees produce the same hash', () {
    final fs = MemoryFileSystem.test();
    final Directory wt1 = createAndroidProject(fs, '/worktrees/alpha/app');
    final Directory wt2 = createAndroidProject(fs, '/other/beta/app');

    final NativeFingerprint fp1 = computeAndroidNativeFingerprint(
      projectDirectory: wt1,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
      targetAbis: const <String>['android-arm64', 'android-arm'],
    );
    final NativeFingerprint fp2 = computeAndroidNativeFingerprint(
      projectDirectory: wt2,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
      targetAbis: const <String>['android-arm', 'android-arm64'],
    );

    expect(fp1.version, NativeFingerprint.currentVersion);
    expect(fp1.hash, fp2.hash);
    expect(fp1.sourceHashes, fp2.sourceHashes);
    expect(fp1.signals.androidHasKeyProperties, isFalse);

    // Dart and asset edits do not change the native fingerprint.
    writeFile(wt1, 'lib/main.dart', 'void main() { print(1); }');
    writeFile(wt1, 'assets/hello.txt', 'hello v2');
    final NativeFingerprint afterDartEdit = computeAndroidNativeFingerprint(
      projectDirectory: wt1,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
      targetAbis: const <String>['android-arm64', 'android-arm'],
    );
    expect(afterDartEdit.hash, fp1.hash);
  });

  testWithoutContext('isolates granular Android buckets, flavors, and dart-defines', () {
    final fs = MemoryFileSystem.test();
    final Directory root = createAndroidProject(fs, '/app');

    NativeFingerprint compute({String? flavor, List<String> dartDefines = const <String>[]}) {
      return computeAndroidNativeFingerprint(
        projectDirectory: root,
        engineRevision: 'abc123',
        buildMode: BuildMode.release,
        flavor: flavor,
        dartDefines: dartDefines,
      );
    }

    final NativeFingerprint base = compute(flavor: 'prod', dartDefines: const <String>['API=1']);

    // Flavor and dart-define changes isolate to their respective sources.
    final NativeFingerprint staging = compute(
      flavor: 'staging',
      dartDefines: const <String>['API=1'],
    );
    expect(staging.hash, isNot(base.hash));
    expect(staging.sourceHashes['build_target'], isNot(base.sourceHashes['build_target']));
    expect(staging.sourceHashes['dart_defines'], base.sourceHashes['dart_defines']);

    final NativeFingerprint newDefine = compute(
      flavor: 'prod',
      dartDefines: const <String>['API=2'],
    );
    expect(newDefine.hash, isNot(base.hash));
    expect(newDefine.sourceHashes['dart_defines'], isNot(base.sourceHashes['dart_defines']));
    expect(newDefine.sourceHashes['build_target'], base.sourceHashes['build_target']);

    // Manifest edit moves only android_manifest.
    writeFile(
      root,
      'android/app/src/main/AndroidManifest.xml',
      '<manifest package="com.example.app" versionCode="2"/>',
    );
    final NativeFingerprint afterManifest = compute(
      flavor: 'prod',
      dartDefines: const <String>['API=1'],
    );
    expect(
      afterManifest.sourceHashes['android_manifest'],
      isNot(base.sourceHashes['android_manifest']),
    );
    expect(afterManifest.sourceHashes['android_sources'], base.sourceHashes['android_sources']);
    expect(
      afterManifest.sourceHashes['android_build_scripts'],
      base.sourceHashes['android_build_scripts'],
    );

    // google-services.json and res/ files move android_resources.
    writeFile(root, 'android/app/google-services.json', '{"project_info":{}}');
    final NativeFingerprint afterRes = compute(
      flavor: 'prod',
      dartDefines: const <String>['API=1'],
    );
    expect(
      afterRes.sourceHashes['android_resources'],
      isNot(afterManifest.sourceHashes['android_resources']),
    );
    expect(afterRes.sourceHashes['android_other'], afterManifest.sourceHashes['android_other']);
  });

  testWithoutContext(
    'denylist catches .toml and vendored binaries while ignoring IDE/OS noise',
    () {
      final fs = MemoryFileSystem.test();
      final Directory root = createAndroidProject(fs, '/app');

      NativeFingerprint compute() => computeAndroidNativeFingerprint(
        projectDirectory: root,
        engineRevision: 'abc123',
        buildMode: BuildMode.release,
      );

      final NativeFingerprint base = compute();

      // IDE, OS, and Gradle build noise do not change the fingerprint.
      writeFile(root, 'android/.idea/workspace.xml', '<project/>');
      writeFile(root, 'android/.gradle/cache.bin', 'x');
      writeFile(root, 'android/build/outputs/app.apk', 'x');
      writeFile(root, 'android/app.iml', '<module/>');
      writeFile(root, 'android/debug.log', 'log');
      writeFile(root, 'android/.DS_Store', 'ds');
      expect(compute().hash, base.hash);

      // gradle/libs.versions.toml belongs in android_build_scripts.
      writeFile(root, 'android/gradle/libs.versions.toml', '[versions]\nkotlin = "2.0.0"\n');
      final NativeFingerprint withToml = compute();
      expect(
        withToml.sourceHashes['android_build_scripts'],
        isNot(base.sourceHashes['android_build_scripts']),
      );
      expect(withToml.sourceHashes['android_other'], base.sourceHashes['android_other']);

      // Vendored .aar lands in android_other (fail-closed denylist).
      root.fileSystem.file('/app/android/app/libs/vendor.aar')
        ..createSync(recursive: true)
        ..writeAsBytesSync(<int>[10, 20, 30]);
      final NativeFingerprint withAar = compute();
      expect(withAar.sourceHashes['android_other'], isNot(withToml.sourceHashes['android_other']));
    },
  );

  testWithoutContext('hashes local path plugin native Android code across worktrees', () {
    final fs = MemoryFileSystem.test();

    Directory setupLocalPlugin(String rootPath) {
      final Directory root = createAndroidProject(fs, rootPath);
      final pluginPath = '$rootPath/packages/my_plugin';
      writeFile(root, 'packages/my_plugin/pubspec.yaml', 'name: my_plugin\nversion: 0.1.0\n');
      writeFile(
        root,
        'packages/my_plugin/android/src/main/kotlin/MyPlugin.kt',
        'class MyPlugin { fun v() = 1 }',
      );
      writeFile(
        root,
        '.flutter-plugins-dependencies',
        json.encode(<String, Object?>{
          'plugins': <String, Object?>{
            'android': <Object?>[
              <String, Object?>{'name': 'my_plugin', 'path': '$pluginPath/', 'native_build': true},
            ],
          },
        }),
      );
      return root;
    }

    final Directory wt1 = setupLocalPlugin('/wt/one/app');
    final Directory wt2 = setupLocalPlugin('/wt/two/app');
    final NativeFingerprint fp1 = computeAndroidNativeFingerprint(
      projectDirectory: wt1,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
    );
    final NativeFingerprint fp2 = computeAndroidNativeFingerprint(
      projectDirectory: wt2,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
    );
    expect(fp1.hash, fp2.hash);

    writeFile(
      wt1,
      'packages/my_plugin/android/src/main/kotlin/MyPlugin.kt',
      'class MyPlugin { fun v() = 2 }',
    );
    final NativeFingerprint mutated = computeAndroidNativeFingerprint(
      projectDirectory: wt1,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
    );
    expect(mutated.sourceHashes['flutter_plugins'], isNot(fp1.sourceHashes['flutter_plugins']));
  });

  testWithoutContext('collectAndroidBuildSignals reports android_has_key_properties', () {
    final fs = MemoryFileSystem.test();
    final Directory root = fs.directory('/empty_app')..createSync(recursive: true);

    final NativeFingerprint missingAndroid = computeAndroidNativeFingerprint(
      projectDirectory: root,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
    );
    expect(missingAndroid.sourceHashes['android_build_scripts'], 'none');
    expect(missingAndroid.sourceHashes['android_other'], 'none');
    expect(missingAndroid.signals.androidHasKeyProperties, isFalse);
    expect(missingAndroid.toJson()['signals'], <String, Object?>{
      'android_has_key_properties': false,
    });

    writeFile(root, 'android/key.properties', 'storeFile=release.jks\n');
    final NativeFingerprint withKeyProps = computeAndroidNativeFingerprint(
      projectDirectory: root,
      engineRevision: 'abc123',
      buildMode: BuildMode.release,
    );
    expect(withKeyProps.signals.androidHasKeyProperties, isTrue);
    expect(withKeyProps.toJson()['signals'], <String, Object?>{'android_has_key_properties': true});
  });
}
