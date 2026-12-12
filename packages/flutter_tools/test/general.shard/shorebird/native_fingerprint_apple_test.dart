// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint_apple.dart';

import '../../src/common.dart';

void main() {
  void writeFile(Directory root, String path, String content) {
    root.fileSystem.file(root.fileSystem.path.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  Directory createAppleProject(FileSystem fs, String rootPath) {
    final Directory root = fs.directory(rootPath)..createSync(recursive: true);
    writeFile(root, 'pubspec.yaml', 'name: app\nversion: 1.0.0+1\n');
    // iOS tree
    writeFile(root, 'ios/Podfile.lock', 'PODS:\n  - Flutter (1.0.0)\n');
    writeFile(root, 'ios/Runner.xcodeproj/project.pbxproj', '// pbxproj\n');
    writeFile(root, 'ios/Runner/Info.plist', '<plist><dict/></plist>');
    writeFile(root, 'ios/Runner/AppDelegate.swift', 'class AppDelegate {}');
    writeFile(root, 'ios/Runner/Assets.xcassets/Contents.json', '{}');
    writeFile(root, 'ios/Runner/extra.metal', 'kernel void noop() {}');
    // Worktree-specific and IDE noise under ios/
    writeFile(root, 'ios/Flutter/Generated.xcconfig', 'FLUTTER_APPLICATION_PATH=$rootPath\n');
    writeFile(root, 'ios/Flutter/flutter_export_environment.sh', 'export APP=$rootPath\n');
    writeFile(root, 'ios/Pods/Manifest.lock', 'root=$rootPath\n');
    writeFile(root, 'ios/DerivedData/Runner/info.txt', 'root=$rootPath\n');
    writeFile(root, 'ios/Runner.xcworkspace/xcshareddata/IDEWorkspaceChecks.plist', '<plist/>');
    writeFile(
      root,
      'ios/Runner.xcodeproj/xcuserdata/dev.xcuserdatad/UserInterfaceState.xcuserstate',
      rootPath,
    );
    // macOS tree
    writeFile(root, 'macos/Podfile', 'platform :osx, "10.15"\n');
    writeFile(root, 'macos/Runner.xcodeproj/project.pbxproj', '// mac pbxproj\n');
    writeFile(root, 'macos/Runner/DebugProfile.entitlements', '<plist/>');
    writeFile(root, 'macos/Runner/MainFlutterWindow.swift', 'class MainFlutterWindow {}');
    writeFile(root, 'macos/Runner/Base.lproj/MainMenu.xib', '<document/>');
    writeFile(root, 'macos/Runner/custom.sh', 'echo hi\n');
    // Worktree-specific noise under macos/
    writeFile(root, 'macos/Flutter/Generated.xcconfig', 'FLUTTER_APPLICATION_PATH=$rootPath\n');
    writeFile(root, 'macos/Flutter/ephemeral/Flutter-Generated.xcconfig', 'ROOT=$rootPath\n');
    writeFile(root, 'macos/Pods/Pods.xcodeproj/project.pbxproj', rootPath);
    writeFile(root, 'macos/DerivedData/cache.bin', rootPath);
    return root;
  }

  testWithoutContext('produces identical iOS and macOS fingerprints across worktrees', () {
    final fs = MemoryFileSystem.test();
    final Directory wt1 = createAppleProject(fs, '/worktrees/alpha/my_app');
    final Directory wt2 = createAppleProject(fs, '/Users/ci/beta/my_app');

    for (final platform in const <NativeFingerprintPlatform>[
      NativeFingerprintPlatform.ios,
      NativeFingerprintPlatform.macos,
    ]) {
      final NativeFingerprint fp1 = computeAppleNativeFingerprint(
        projectDirectory: wt1,
        platform: platform,
        engineRevision: 'rev1',
        buildMode: BuildMode.release,
        flavor: 'prod',
      );
      final NativeFingerprint fp2 = computeAppleNativeFingerprint(
        projectDirectory: wt2,
        platform: platform,
        engineRevision: 'rev1',
        buildMode: BuildMode.release,
        flavor: 'prod',
      );
      expect(fp1.hash, fp2.hash);
      expect(fp1.sourceHashes, fp2.sourceHashes);
      final String prefix = platform.wireName;
      for (final bucket in const <String>[
        'deps',
        'project',
        'plist_entitlements',
        'sources',
        'resources',
        'other',
      ]) {
        expect(fp1.sourceHashes['${prefix}_$bucket'], isNot('none'));
      }
    }
  });

  testWithoutContext('invalidates only the matching Apple digest bucket on edits', () {
    final fs = MemoryFileSystem.test();
    final Directory root = createAppleProject(fs, '/app');
    final NativeFingerprint base = computeAppleNativeFingerprint(
      projectDirectory: root,
      platform: NativeFingerprintPlatform.ios,
      engineRevision: 'rev1',
      buildMode: BuildMode.release,
    );

    final edits = <String, (String, String)>{
      'ios_deps': (
        'ios/Runner.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved',
        '{"pins":[]}',
      ),
      'ios_project': ('ios/Flutter/Release.xcconfig', '#include "Generated.xcconfig"\n'),
      'ios_plist_entitlements': (
        'ios/Runner/Info.plist',
        '<plist><dict><key>A</key></dict></plist>',
      ),
      'ios_sources': ('ios/Runner/AppDelegate.swift', 'class AppDelegate { let v = 2 }'),
      'ios_resources': ('ios/Widget/App.intentdefinition', '<plist/>'),
      'ios_other': ('ios/Runner/extra.metal', 'kernel void changed() {}'),
    };

    var prev = base;
    for (final MapEntry<String, (String, String)> entry in edits.entries) {
      final (String path, String content) = entry.value;
      writeFile(root, path, content);
      final NativeFingerprint next = computeAppleNativeFingerprint(
        projectDirectory: root,
        platform: NativeFingerprintPlatform.ios,
        engineRevision: 'rev1',
        buildMode: BuildMode.release,
      );
      expect(next.hash, isNot(prev.hash));
      expect(next.sourceHashes[entry.key], isNot(prev.sourceHashes[entry.key]));
      for (final String otherKey in edits.keys.where((String k) => k != entry.key)) {
        expect(next.sourceHashes[otherKey], prev.sourceHashes[otherKey]);
      }
      prev = next;
    }
  });

  testWithoutContext('returns none buckets and zero signals when Apple directory is missing', () {
    final fs = MemoryFileSystem.test();
    final Directory empty = fs.directory('/empty')..createSync();
    final List<NativeFingerprintSource> sources = hashAppleNativeSources(
      empty,
      platform: NativeFingerprintPlatform.macos,
    );
    expect(sources.map((NativeFingerprintSource s) => s.hash).toSet(), <String>{'none'});
    final NativeBuildSignals signals = collectAppleBuildSignals(
      empty,
      platform: NativeFingerprintPlatform.macos,
    );
    expect(signals.appleTargetCount, 0);
    expect(signals.customXcodeScriptCount, 0);
    expect(
      () => hashAppleNativeSources(empty, platform: NativeFingerprintPlatform.android),
      throwsArgumentError,
    );
  });

  testWithoutContext('collectAppleBuildSignals counts targets and custom script phases', () {
    final fs = MemoryFileSystem.test();
    final Directory root = fs.directory('/app')..createSync();
    writeFile(root, 'ios/Runner.xcodeproj/project.pbxproj', '''
\t\t97C146ED1CF9000F007C117D /* Runner */ = {
\t\t\tisa = PBXNativeTarget;
\t\t};
\t\t111111111111111111111111 /* ShareExtension */ = {
\t\t\tisa = PBXNativeTarget;
\t\t};
\t\t9740EEB61CF901F6004384FC /* Run Script */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tname = "Run Script";
\t\t\tshellScript = "/bin/sh xcode_backend.sh build";
\t\t};
\t\t3B06AD1E1E4923F5004D2608 /* Thin Binary */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tname = "Thin Binary";
\t\t};
\t\tAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA /* [CP] Embed Pods Frameworks */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tname = "[CP] Embed Pods Frameworks";
\t\t};
\t\tBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB /* Crashlytics */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tname = "Crashlytics";
\t\t\tshellScript = "./upload-symbols";
\t\t};
\t\tCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC /* Custom Unnamed */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tshellScript = "./custom.sh";
\t\t};
''');

    final NativeBuildSignals iosSignals = collectAppleBuildSignals(
      root,
      platform: NativeFingerprintPlatform.ios,
    );
    expect(iosSignals.appleTargetCount, 2);
    expect(iosSignals.customXcodeScriptCount, 2);

    // Stock Flutter macOS phases omit `name` and run macos_assemble.sh.
    writeFile(root, 'macos/Runner.xcodeproj/project.pbxproj', '''
\t\t33CC10EC2044A3C60003C045 /* Runner */ = {
\t\t\tisa = PBXNativeTarget;
\t\t};
\t\t3399D490228B24CF009A79C7 /* ShellScript */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tshellScript = "macos_assemble.sh embed";
\t\t};
\t\t33CC111E2044C6BF0003C045 /* ShellScript */ = {
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tshellScript = "macos_assemble.sh && touch tripwire";
\t\t};
''');
    final NativeBuildSignals macSignals = collectAppleBuildSignals(
      root,
      platform: NativeFingerprintPlatform.macos,
    );
    expect(macSignals.appleTargetCount, 1);
    expect(macSignals.customXcodeScriptCount, 0);
  });
}
