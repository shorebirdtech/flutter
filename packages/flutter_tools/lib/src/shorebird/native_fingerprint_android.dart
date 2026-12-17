// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:crypto/crypto.dart';

import '../base/file_system.dart';
import '../build_info.dart';
import 'native_fingerprint.dart';

const Set<String> _androidBuildScriptFilenames = <String>{
  'build.gradle',
  'build.gradle.kts',
  'gradle-wrapper.properties',
  'gradle.properties',
  'settings.gradle',
  'settings.gradle.kts',
};

const Set<String> _androidBuildScriptExts = <String>{'.gradle', '.kts', '.toml'};

const Set<String> _androidSourceFilenames = <String>{'CMakeLists.txt'};

const Set<String> _androidSourceExts = <String>{'.c', '.cc', '.cpp', '.h', '.java', '.kt', '.mk'};

const Set<String> _androidResourceFilenames = <String>{'google-services.json'};

const Set<String> _androidResourceExts = <String>{'.pro', '.xml'};

/// Computes the [NativeFingerprint] and [NativeBuildSignals] for an Android
/// Flutter project.
NativeFingerprint computeAndroidNativeFingerprint({
  required Directory projectDirectory,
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
      platform: NativeFingerprintPlatform.android,
      engineRevision: engineRevision,
      buildMode: buildMode,
      flavor: flavor,
      buildName: buildName,
      buildNumber: buildNumber,
      targetAbis: targetAbis,
      dartDefines: dartDefines,
    ),
    ...hashAndroidNativeSources(projectDirectory),
  ];
  return NativeFingerprint.fromSources(
    sources: sources,
    signals: collectAndroidBuildSignals(projectDirectory),
  );
}

/// Walks `android/` using a fail-closed denylist and groups every non-excluded
/// file into deterministic Android fingerprint buckets.
List<NativeFingerprintSource> hashAndroidNativeSources(Directory projectDirectory) {
  final buildScripts = <String, String>{};
  final manifests = <String, String>{};
  final sources = <String, String>{};
  final resources = <String, String>{};
  final other = <String, String>{};

  final Directory androidDir = projectDirectory.childDirectory('android');
  if (androidDir.existsSync()) {
    final FileSystem fs = projectDirectory.fileSystem;
    walkNativeDirectory(
      root: projectDirectory,
      current: androidDir,
      fs: fs,
      excludedDirs: androidNativeExcludedDirs,
      onFile: (String relPath, File file) {
        final String name = fs.path.basename(relPath);
        final String ext = fs.path.extension(name).toLowerCase();
        if (androidNativeExcludedFiles.contains(name) || androidNativeExcludedExts.contains(ext)) {
          return;
        }
        final bool isResFile = relPath.contains('/src/') && relPath.contains('/res/');
        final Map<String, String> bucket;
        if (name == 'AndroidManifest.xml') {
          bucket = manifests;
        } else if (_androidBuildScriptFilenames.contains(name) ||
            _androidBuildScriptExts.contains(ext)) {
          bucket = buildScripts;
        } else if (_androidSourceFilenames.contains(name) || _androidSourceExts.contains(ext)) {
          bucket = sources;
        } else if (isResFile ||
            _androidResourceFilenames.contains(name) ||
            _androidResourceExts.contains(ext)) {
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
      name: 'android_build_scripts',
      hash: buildScripts.isEmpty ? 'none' : hashSortedEntries(buildScripts),
    ),
    NativeFingerprintSource(
      name: 'android_manifest',
      hash: manifests.isEmpty ? 'none' : hashSortedEntries(manifests),
    ),
    NativeFingerprintSource(
      name: 'android_sources',
      hash: sources.isEmpty ? 'none' : hashSortedEntries(sources),
    ),
    NativeFingerprintSource(
      name: 'android_resources',
      hash: resources.isEmpty ? 'none' : hashSortedEntries(resources),
    ),
    NativeFingerprintSource(
      name: 'android_other',
      hash: other.isEmpty ? 'none' : hashSortedEntries(other),
    ),
  ];
}

/// Collects non-identifying Android build readiness signals.
NativeBuildSignals collectAndroidBuildSignals(Directory projectDirectory) {
  final bool hasKeyProperties = projectDirectory
      .childDirectory('android')
      .childFile('key.properties')
      .existsSync();
  return NativeBuildSignals(androidHasKeyProperties: hasKeyProperties);
}
