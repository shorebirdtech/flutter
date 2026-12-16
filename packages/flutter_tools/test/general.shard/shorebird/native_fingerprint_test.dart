// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint.dart';

import '../../src/common.dart';

void main() {
  void writeFile(Directory root, String path, String content) {
    root.fileSystem.file(root.fileSystem.path.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  testWithoutContext('NativeFingerprint.fromSources produces deterministic JSON and hashes', () {
    const sources = <NativeFingerprintSource>[
      NativeFingerprintSource(name: 'engine_revision', hash: 'aaa'),
      NativeFingerprintSource(name: 'build_target', hash: 'bbb'),
    ];
    final fp1 = NativeFingerprint.fromSources(sources: sources);
    final fp2 = NativeFingerprint.fromSources(
      sources: sources,
      signals: const NativeBuildSignals(androidHasKeyProperties: true),
    );
    expect(fp1.version, NativeFingerprint.currentVersion);
    expect(fp1.hash, fp2.hash);
    expect(fp1.hash.length, 64);
    expect(fp1.sourceHashes, <String, String>{'engine_revision': 'aaa', 'build_target': 'bbb'});
    expect(fp1.toJson().containsKey('signals'), isFalse);
    expect(fp2.toJson()['signals'], <String, Object?>{'android_has_key_properties': true});
  });

  testWithoutContext('normalizes Windows paths and hashes sorted entries deterministically', () {
    final winFs = MemoryFileSystem.test(style: FileSystemStyle.windows);
    expect(
      toPosixRelativePath(winFs, r'C:\work\app', r'C:\work\app\android\app\build.gradle'),
      'android/app/build.gradle',
    );
    expect(
      hashSortedEntries(<String, String>{'b': '2', 'a': '1'}),
      hashSortedEntries(<String, String>{'a': '1', 'b': '2'}),
    );
  });

  testWithoutContext('walkNativeDirectory skips excluded dirs and reports links', () {
    final fs = MemoryFileSystem.test();
    final Directory root = fs.directory('/repo')..createSync(recursive: true);
    writeFile(root, 'src/b.kt', 'b');
    writeFile(root, 'src/a.kt', 'a');
    writeFile(root, 'build/ignored.kt', 'x');
    root.childLink('link').createSync('/elsewhere');

    final files = <String>[];
    final links = <String>[];
    walkNativeDirectory(
      root: root,
      current: root,
      fs: fs,
      excludedDirs: const <String>{'build'},
      onFile: (String relPath, File _) => files.add(relPath),
      onLink: (String relPath, Link _) => links.add(relPath),
    );
    expect(files, <String>['src/a.kt', 'src/b.kt']);
    expect(links, <String>['link']);
  });

  testWithoutContext('computeCommonNativeSources isolates target, version, and worktrees', () {
    final fs = MemoryFileSystem.test();

    Directory makeProject(String rootPath) {
      final Directory root = fs.directory(rootPath)..createSync(recursive: true);
      writeFile(root, 'pubspec.yaml', 'name: app\nversion: 1.2.3+4 # comment\n');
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

    final Directory wt1 = makeProject('/wt/alpha/app');
    final Directory wt2 = makeProject('/other/beta/app');
    final fp1 = NativeFingerprint.fromSources(
      sources: computeCommonNativeSources(
        projectDirectory: wt1,
        platform: NativeFingerprintPlatform.android,
        engineRevision: 'rev1',
        buildMode: BuildMode.release,
        flavor: 'prod',
        targetAbis: const <String>['android-arm64', 'android-arm'],
        dartDefines: const <String>['B=2', 'A=1'],
      ),
    );
    final fp2 = NativeFingerprint.fromSources(
      sources: computeCommonNativeSources(
        projectDirectory: wt2,
        platform: NativeFingerprintPlatform.android,
        engineRevision: 'rev1',
        buildMode: BuildMode.release,
        flavor: 'prod',
        targetAbis: const <String>['android-arm', 'android-arm64'],
        dartDefines: const <String>['A=1', 'B=2'],
      ),
    );
    expect(fp1.hash, fp2.hash);
    expect(fp1.sourceHashes, fp2.sourceHashes);
    expect(
      hashAppVersion(projectDirectory: wt1, buildName: '2.0.0', buildNumber: '9'),
      isNot(fp1.sourceHashes['app_version']),
    );
    expect(hashDartDefines(const <String>[]), 'none');
  });

  testWithoutContext('hashAppVersion invalidates single overrides when pubspec.yaml changes', () {
    final fs = MemoryFileSystem.test();
    final Directory root = fs.directory('/app')..createSync(recursive: true);
    writeFile(root, 'pubspec.yaml', 'name: app\nversion: 1.2.3+4\n');
    final String nameOnly1 = hashAppVersion(
      projectDirectory: root,
      buildName: '2.0.0',
      buildNumber: null,
    );
    final String numOnly1 = hashAppVersion(
      projectDirectory: root,
      buildName: null,
      buildNumber: '42',
    );
    final String both1 = hashAppVersion(
      projectDirectory: root,
      buildName: '2.0.0',
      buildNumber: '42',
    );
    writeFile(root, 'pubspec.yaml', 'name: app\nversion: 1.3.0+5\n');
    expect(
      hashAppVersion(projectDirectory: root, buildName: '2.0.0', buildNumber: null),
      isNot(nameOnly1),
    );
    expect(
      hashAppVersion(projectDirectory: root, buildName: null, buildNumber: '42'),
      isNot(numOnly1),
    );
    expect(hashAppVersion(projectDirectory: root, buildName: '2.0.0', buildNumber: '42'), both1);
  });

  testWithoutContext('hashFlutterPlugins hashes local path plugins across worktrees', () {
    final fs = MemoryFileSystem.test();

    Directory setupLocalPlugin(String rootPath) {
      final Directory root = fs.directory(rootPath)..createSync(recursive: true);
      final pluginPath = '$rootPath/packages/my_plugin';
      final Directory pluginDir = fs.directory(pluginPath)..createSync(recursive: true);
      writeFile(pluginDir, 'pubspec.yaml', 'name: my_plugin\nversion: 0.1.0\n');
      writeFile(pluginDir, 'android/src/main/kotlin/MyPlugin.kt', 'class MyPlugin { fun v() = 1 }');
      writeFile(pluginDir, 'android/build/noise.o', 'ignored');
      writeFile(pluginDir, 'darwin/Classes/MyPlugin.swift', 'class MyPlugin { let v = 1 }');
      writeFile(
        root,
        '.flutter-plugins-dependencies',
        json.encode(<String, Object?>{
          'plugins': <String, Object?>{
            'android': <Object?>[
              <String, Object?>{'name': 'my_plugin', 'path': '$pluginPath/', 'native_build': true},
            ],
            'ios': <Object?>[
              <String, Object?>{
                'name': 'my_plugin',
                'path': '$pluginPath/',
                'native_build': true,
                'shared_darwin_source': true,
              },
            ],
          },
        }),
      );
      return root;
    }

    final Directory wt1 = setupLocalPlugin('/wt/one/app');
    final Directory wt2 = setupLocalPlugin('/wt/two/app');
    final String and1 = hashFlutterPlugins(wt1, NativeFingerprintPlatform.android);
    final String ios1 = hashFlutterPlugins(wt1, NativeFingerprintPlatform.ios);
    expect(and1, hashFlutterPlugins(wt2, NativeFingerprintPlatform.android));
    expect(ios1, hashFlutterPlugins(wt2, NativeFingerprintPlatform.ios));

    // Editing local plugin Kotlin without touching pubspec.yaml invalidates Android only.
    writeFile(wt1, 'packages/my_plugin/android/src/main/kotlin/MyPlugin.kt', 'fun v() = 2');
    expect(hashFlutterPlugins(wt1, NativeFingerprintPlatform.android), isNot(and1));
    expect(hashFlutterPlugins(wt1, NativeFingerprintPlatform.ios), ios1);

    // Editing darwin/ Swift invalidates iOS.
    writeFile(wt1, 'packages/my_plugin/darwin/Classes/MyPlugin.swift', 'let v = 2');
    expect(hashFlutterPlugins(wt1, NativeFingerprintPlatform.ios), isNot(ios1));

    // Missing file returns 'none'; malformed JSON falls back to raw digest.
    final Directory bad = fs.directory('/bad')..createSync();
    expect(hashFlutterPlugins(bad, NativeFingerprintPlatform.macos), 'none');
    writeFile(bad, '.flutter-plugins-dependencies', '{not-json');
    expect(hashFlutterPlugins(bad, NativeFingerprintPlatform.macos).length, 64);

    // Pub cache detection handles POSIX and Windows paths.
    expect(isPubCachePath(r'C:\Users\dev\AppData\Local\Pub\Cache\hosted\a'), isTrue);
    expect(isPubCachePath('/home/dev/.pub-cache/hosted/a'), isTrue);
    expect(isPubCachePath('/repo/packages/local_plugin'), isFalse);
  });
}
