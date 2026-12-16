// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:crypto/crypto.dart';

import '../base/file_system.dart';
import '../build_info.dart';
import 'native_fingerprint.dart';

// Generated files embed absolute worktree paths (such as
// FLUTTER_APPLICATION_PATH) and must not invalidate cross-worktree hashes.
const Set<String> _appleExcludedRelPaths = <String>{
  'ios/Flutter/Generated.xcconfig',
  'ios/Flutter/flutter_export_environment.sh',
  'macos/Flutter/Generated.xcconfig',
  'macos/Flutter/flutter_export_environment.sh',
};

const Set<String> _appleDepFilenames = <String>{
  'Package.resolved',
  'Package.swift',
  'Podfile',
  'Podfile.lock',
};
const Set<String> _appleProjectFilenames = <String>{'project.pbxproj'};
const Set<String> _appleProjectExts = <String>{'.xcconfig'};
const Set<String> _applePlistFilenames = <String>{'Info.plist'};
const Set<String> _applePlistExts = <String>{'.entitlements', '.plist'};
const Set<String> _appleSourceExts = <String>{'.c', '.cc', '.cpp', '.h', '.m', '.mm', '.swift'};
const Set<String> _appleResourceExts = <String>{
  '.intentdefinition',
  '.storyboard',
  '.strings',
  '.xcprivacy',
  '.xib',
};

final RegExp _pbxNativeTargetPattern = RegExp(r'\bisa\s*=\s*PBXNativeTarget\s*;');
final RegExp _pbxShellScriptBlockPattern = RegExp(
  r'\bisa\s*=\s*PBXShellScriptBuildPhase\s*;[\s\S]*?\r?\n[ \t]*\};',
);
final RegExp _pbxPhaseNamePattern = RegExp(r'\bname\s*=\s*"?([^";\n]+)"?\s*;');
const Set<String> _standardXcodeScriptPhases = <String>{'Run Script', 'Thin Binary'};

String _appleSubdirFor(NativeFingerprintPlatform platform) => switch (platform) {
  NativeFingerprintPlatform.ios => 'ios',
  NativeFingerprintPlatform.macos => 'macos',
  NativeFingerprintPlatform.android => throw ArgumentError.value(
    platform,
    'platform',
    'Expected ios or macos',
  ),
};

/// Computes a deterministic [NativeFingerprint] for an iOS or macOS project.
NativeFingerprint computeAppleNativeFingerprint({
  required Directory projectDirectory,
  required NativeFingerprintPlatform platform,
  required String engineRevision,
  required BuildMode buildMode,
  String? flavor,
  String? buildName,
  String? buildNumber,
  List<String> targetAbis = const <String>[],
  List<String> dartDefines = const <String>[],
}) {
  final sources = <NativeFingerprintSource>[
    ...computeCommonNativeSources(
      projectDirectory: projectDirectory,
      platform: platform,
      engineRevision: engineRevision,
      buildMode: buildMode,
      flavor: flavor,
      buildName: buildName,
      buildNumber: buildNumber,
      targetAbis: targetAbis,
      dartDefines: dartDefines,
    ),
    ...hashAppleNativeSources(projectDirectory, platform: platform),
  ];
  return NativeFingerprint.fromSources(
    sources: sources,
    signals: collectAppleBuildSignals(projectDirectory, platform: platform),
  );
}

/// Walks `ios/` or `macos/` and hashes native inputs into granular digest
/// buckets, skipping generated files, CocoaPods, DerivedData, and IDE state.
List<NativeFingerprintSource> hashAppleNativeSources(
  Directory projectDirectory, {
  required NativeFingerprintPlatform platform,
}) {
  final String subdir = _appleSubdirFor(platform);
  final deps = <String, String>{};
  final project = <String, String>{};
  final plistEntitlements = <String, String>{};
  final sources = <String, String>{};
  final resources = <String, String>{};
  final other = <String, String>{};

  final Directory appleDir = projectDirectory.childDirectory(subdir);
  if (appleDir.existsSync()) {
    final FileSystem fs = projectDirectory.fileSystem;
    walkNativeDirectory(
      root: projectDirectory,
      current: appleDir,
      fs: fs,
      excludedDirs: appleNativeExcludedDirs,
      onFile: (String relPath, File file) {
        final String name = fs.path.basename(relPath);
        final String ext = fs.path.extension(name).toLowerCase();
        if (_appleExcludedRelPaths.contains(relPath) ||
            appleNativeExcludedFiles.contains(name) ||
            appleNativeExcludedExts.contains(ext) ||
            (relPath.contains('.xcworkspace/') && name != 'Package.resolved')) {
          return;
        }
        final bool isAssetCatalog = relPath.contains('.xcassets/');
        final Map<String, String> bucket;
        if (_appleDepFilenames.contains(name)) {
          bucket = deps;
        } else if (_appleProjectFilenames.contains(name) || _appleProjectExts.contains(ext)) {
          bucket = project;
        } else if (_applePlistFilenames.contains(name) || _applePlistExts.contains(ext)) {
          bucket = plistEntitlements;
        } else if (_appleSourceExts.contains(ext)) {
          bucket = sources;
        } else if (isAssetCatalog || _appleResourceExts.contains(ext)) {
          bucket = resources;
        } else {
          bucket = other;
        }
        bucket[relPath] = sha256.convert(file.readAsBytesSync()).toString();
      },
    );
  }

  return <NativeFingerprintSource>[
    NativeFingerprintSource(
      name: '${subdir}_deps',
      hash: deps.isEmpty ? 'none' : hashSortedEntries(deps),
    ),
    NativeFingerprintSource(
      name: '${subdir}_project',
      hash: project.isEmpty ? 'none' : hashSortedEntries(project),
    ),
    NativeFingerprintSource(
      name: '${subdir}_plist_entitlements',
      hash: plistEntitlements.isEmpty ? 'none' : hashSortedEntries(plistEntitlements),
    ),
    NativeFingerprintSource(
      name: '${subdir}_sources',
      hash: sources.isEmpty ? 'none' : hashSortedEntries(sources),
    ),
    NativeFingerprintSource(
      name: '${subdir}_resources',
      hash: resources.isEmpty ? 'none' : hashSortedEntries(resources),
    ),
    NativeFingerprintSource(
      name: '${subdir}_other',
      hash: other.isEmpty ? 'none' : hashSortedEntries(other),
    ),
  ];
}

/// Counts Xcode `PBXNativeTarget` entries and non-Flutter, non-CocoaPods
/// `PBXShellScriptBuildPhase` blocks in `Runner.xcodeproj/project.pbxproj`.
NativeBuildSignals collectAppleBuildSignals(
  Directory projectDirectory, {
  required NativeFingerprintPlatform platform,
}) {
  final String subdir = _appleSubdirFor(platform);
  final File pbxproj = projectDirectory
      .childDirectory(subdir)
      .childDirectory('Runner.xcodeproj')
      .childFile('project.pbxproj');
  if (!pbxproj.existsSync()) {
    return const NativeBuildSignals(appleTargetCount: 0, customXcodeScriptCount: 0);
  }
  final String content = pbxproj.readAsStringSync();
  final int targetCount = _pbxNativeTargetPattern.allMatches(content).length;
  var customScripts = 0;
  for (final RegExpMatch match in _pbxShellScriptBlockPattern.allMatches(content)) {
    final String block = match.group(0) ?? '';
    if (_isStandardXcodeScriptPhase(block)) {
      continue;
    }
    customScripts++;
  }
  return NativeBuildSignals(appleTargetCount: targetCount, customXcodeScriptCount: customScripts);
}

bool _isStandardXcodeScriptPhase(String block) {
  final RegExpMatch? nameMatch = _pbxPhaseNamePattern.firstMatch(block);
  final String phaseName = (nameMatch?.group(1) ?? '').trim();
  if (_standardXcodeScriptPhases.contains(phaseName) || phaseName.startsWith('[CP]')) {
    return true;
  }
  // Flutter's macOS template phases omit `name` and invoke macos_assemble.sh.
  return phaseName.isEmpty &&
      (block.contains('macos_assemble.sh') || block.contains('xcode_backend.sh'));
}
