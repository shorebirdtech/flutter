// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../base/file_system.dart';
import '../build_info.dart';

/// Target platform for native build fingerprinting.
enum NativeFingerprintPlatform {
  android,
  ios,
  macos;

  String get wireName => name;
}

/// One named input group contributing to a [NativeFingerprint].
class NativeFingerprintSource {
  const NativeFingerprintSource({required this.name, required this.hash});

  final String name;
  final String hash;

  Map<String, Object?> toJson() => <String, Object?>{'name': name, 'hash': hash};
}

/// Non-identifying build-structure signals collected alongside a
/// [NativeFingerprint] (custom Xcode script phases, Apple target count, and
/// Android `key.properties` presence).
class NativeBuildSignals {
  const NativeBuildSignals({
    this.androidHasKeyProperties,
    this.appleTargetCount,
    this.customXcodeScriptCount,
  });

  final bool? androidHasKeyProperties;
  final int? appleTargetCount;
  final int? customXcodeScriptCount;

  bool get isEmpty =>
      androidHasKeyProperties == null && appleTargetCount == null && customXcodeScriptCount == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'android_has_key_properties': ?androidHasKeyProperties,
    'apple_target_count': ?appleTargetCount,
    'custom_xcode_script_count': ?customXcodeScriptCount,
  };
}

/// Deterministic, versioned fingerprint of native build inputs.
///
/// Two git worktrees of the same repository at different absolute paths
/// produce the identical [hash] when their native inputs match.
class NativeFingerprint {
  const NativeFingerprint({
    required this.version,
    required this.hash,
    required this.sources,
    this.signals = const NativeBuildSignals(),
  });

  /// Builds a [NativeFingerprint] by hashing [version] and [sources] in order.
  factory NativeFingerprint.fromSources({
    required List<NativeFingerprintSource> sources,
    NativeBuildSignals signals = const NativeBuildSignals(),
    int version = currentVersion,
  }) {
    final topLevel = StringBuffer()..writeln('v=$version');
    for (final source in sources) {
      topLevel.writeln('${source.name}=${source.hash}');
    }
    return NativeFingerprint(
      version: version,
      hash: sha256.convert(utf8.encode(topLevel.toString())).toString(),
      sources: sources,
      signals: signals,
    );
  }

  static const int currentVersion = 1;

  final int version;
  final String hash;
  final List<NativeFingerprintSource> sources;
  final NativeBuildSignals signals;

  Map<String, Object?> toJson() => <String, Object?>{
    'version': version,
    'hash': hash,
    'sources': <Map<String, Object?>>[
      for (final NativeFingerprintSource source in sources) source.toJson(),
    ],
    if (!signals.isEmpty) 'signals': signals.toJson(),
  };

  Map<String, String> get sourceHashes => <String, String>{
    for (final NativeFingerprintSource source in sources) source.name: source.hash,
  };
}

/// Shared directory and file exclusion defaults for Android native trees.
const Set<String> androidNativeExcludedDirs = <String>{
  '.cxx',
  '.gradle',
  '.idea',
  '.kotlin',
  'build',
};
const Set<String> androidNativeExcludedFiles = <String>{'.DS_Store', 'local.properties'};
const Set<String> androidNativeExcludedExts = <String>{'.hprof', '.iml', '.log'};

/// Shared directory and file exclusion defaults for Apple native trees.
const Set<String> appleNativeExcludedDirs = <String>{
  '.symlinks',
  'DerivedData',
  'Pods',
  'build',
  'ephemeral',
  'xcuserdata',
};
const Set<String> appleNativeExcludedFiles = <String>{'.DS_Store'};
const Set<String> appleNativeExcludedExts = <String>{
  '.mode1v3',
  '.pbxuser',
  '.perspectivev3',
  '.xcuserstate',
};

/// Returns [targetPath] relative to [rootPath] with forward-slash separators so
/// hashes match across worktrees and operating systems.
String toPosixRelativePath(FileSystem fs, String rootPath, String targetPath) {
  final String rel = fs.path.relative(targetPath, from: rootPath);
  return fs.path.split(rel).join('/');
}

/// Hashes sorted `key:value` entries with SHA-256 for deterministic digests.
String hashSortedEntries(Map<String, String> entries) {
  final List<String> keys = entries.keys.toList()..sort();
  final buf = StringBuffer();
  for (final key in keys) {
    buf.writeln('$key:${entries[key]}');
  }
  return sha256.convert(Uint8List.fromList(utf8.encode(buf.toString()))).toString();
}

/// Walks [current] in deterministic sorted order without following symlinks,
/// skipping any directory whose basename is in [excludedDirs].
void walkNativeDirectory({
  required Directory root,
  required Directory current,
  required FileSystem fs,
  required Set<String> excludedDirs,
  required void Function(String relPath, File file) onFile,
  void Function(String relPath, Link link)? onLink,
}) {
  final List<FileSystemEntity> children = current.listSync(followLinks: false)
    ..sort((FileSystemEntity a, FileSystemEntity b) => a.path.compareTo(b.path));
  for (final entity in children) {
    final String relPath = toPosixRelativePath(fs, root.path, entity.path);
    if (entity is Link) {
      onLink?.call(relPath, entity);
    } else if (entity is Directory) {
      if (excludedDirs.contains(fs.path.basename(entity.path))) {
        continue;
      }
      walkNativeDirectory(
        root: root,
        current: entity,
        fs: fs,
        excludedDirs: excludedDirs,
        onFile: onFile,
        onLink: onLink,
      );
    } else if (entity is File) {
      onFile(relPath, entity);
    }
  }
}

/// Computes the platform-independent fingerprint sources shared across Android,
/// iOS, and macOS builds.
List<NativeFingerprintSource> computeCommonNativeSources({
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
  return <NativeFingerprintSource>[
    NativeFingerprintSource(
      name: 'engine_revision',
      hash: sha256.convert(utf8.encode(engineRevision)).toString(),
    ),
    NativeFingerprintSource(
      name: 'build_target',
      hash: hashBuildTarget(
        platform: platform,
        buildMode: buildMode,
        flavor: flavor,
        targetAbis: targetAbis,
      ),
    ),
    NativeFingerprintSource(
      name: 'app_version',
      hash: hashAppVersion(
        projectDirectory: projectDirectory,
        buildName: buildName,
        buildNumber: buildNumber,
      ),
    ),
    NativeFingerprintSource(name: 'dart_defines', hash: hashDartDefines(dartDefines)),
    NativeFingerprintSource(
      name: 'flutter_plugins',
      hash: hashFlutterPlugins(projectDirectory, platform),
    ),
  ];
}

/// Hashes the target platform, build mode, flavor, and sorted ABIs.
String hashBuildTarget({
  required NativeFingerprintPlatform platform,
  required BuildMode buildMode,
  required String? flavor,
  required List<String> targetAbis,
}) {
  final sortedAbis = List<String>.of(targetAbis)..sort();
  final buf = StringBuffer()
    ..writeln('platform=${platform.wireName}')
    ..writeln('build_mode=${buildMode.cliName}')
    ..writeln('flavor=${flavor ?? ''}')
    ..writeln('abis=${sortedAbis.join(',')}');
  return sha256.convert(utf8.encode(buf.toString())).toString();
}

/// Hashes explicit build name/number overrides together with the `pubspec.yaml`
/// `version:` fallback whenever either override is omitted.
String hashAppVersion({
  required Directory projectDirectory,
  required String? buildName,
  required String? buildNumber,
}) {
  if (buildName != null && buildNumber != null) {
    return sha256.convert(utf8.encode('name=$buildName\nnumber=$buildNumber')).toString();
  }
  String? pubspecVersion;
  final File pubspec = projectDirectory.childFile('pubspec.yaml');
  if (pubspec.existsSync()) {
    for (final String line in pubspec.readAsLinesSync()) {
      final String trimmed = line.trim();
      if (trimmed.startsWith('version:')) {
        final String value = trimmed.split('#').first.trim().substring('version:'.length).trim();
        if (value.isNotEmpty) {
          pubspecVersion = value;
          break;
        }
      }
    }
  }
  if (buildName != null || buildNumber != null) {
    final raw =
        'name=${buildName ?? ''}\nnumber=${buildNumber ?? ''}\npubspec=${pubspecVersion ?? ''}';
    return sha256.convert(utf8.encode(raw)).toString();
  }
  if (pubspecVersion != null) {
    return sha256.convert(utf8.encode('pubspec=$pubspecVersion')).toString();
  }
  return 'none';
}

/// Hashes sorted `--dart-define` entries, or returns `'none'` when empty.
String hashDartDefines(List<String> dartDefines) {
  if (dartDefines.isEmpty) {
    return 'none';
  }
  final sortedDefines = List<String>.of(dartDefines)..sort();
  return sha256.convert(utf8.encode(sortedDefines.join('\u0000'))).toString();
}

/// Returns true when [pluginPath] points into a pub cache directory.
bool isPubCachePath(String pluginPath) {
  final String normalized = pluginPath.replaceAll(r'\', '/').toLowerCase();
  return normalized.contains('/.pub-cache/') || normalized.contains('/pub/cache/');
}

/// Hashes `.flutter-plugins-dependencies` for [platform] without embedding
/// absolute worktree paths.
///
/// Hosted plugins from the pub cache are keyed by their `pubspec.yaml` digest;
/// local path plugins also hash their platform native source trees so edits
/// without a version bump invalidate the fingerprint.
String hashFlutterPlugins(Directory projectDirectory, NativeFingerprintPlatform platform) {
  final File depsFile = projectDirectory.childFile('.flutter-plugins-dependencies');
  if (!depsFile.existsSync()) {
    return 'none';
  }
  final String raw = depsFile.readAsStringSync();
  try {
    final Object? decoded = json.decode(raw);
    if (decoded is! Map<String, Object?>) {
      return sha256.convert(utf8.encode(raw)).toString();
    }
    final Object? pluginsMap = decoded['plugins'];
    if (pluginsMap is! Map<String, Object?>) {
      return 'none';
    }
    final Object? platformPlugins = pluginsMap[platform.wireName];
    if (platformPlugins is! List<Object?>) {
      return 'none';
    }
    final normalized = <String>[];
    for (final Object? entry in platformPlugins) {
      if (entry is! Map<String, Object?>) {
        continue;
      }
      final String name = (entry['name'] as String?) ?? '';
      final Object? nativeBuild = entry['native_build'];
      final Object? sharedDarwin = entry['shared_darwin_source'];
      final pluginPath = entry['path'] as String?;
      final String token = pluginVersionToken(projectDirectory.fileSystem, pluginPath, platform);
      normalized.add('$name|native=$nativeBuild|darwin=$sharedDarwin|ver=$token');
    }
    normalized.sort();
    if (normalized.isEmpty) {
      return 'none';
    }
    return sha256.convert(utf8.encode(normalized.join('\n'))).toString();
  } on FormatException {
    return sha256.convert(utf8.encode(raw)).toString();
  }
}

/// Computes a worktree-independent digest token for a single plugin path.
String pluginVersionToken(FileSystem fs, String? pluginPath, NativeFingerprintPlatform platform) {
  if (pluginPath == null || pluginPath.isEmpty) {
    return '';
  }
  final Directory pluginDir = fs.directory(pluginPath);
  final File pubspec = pluginDir.childFile('pubspec.yaml');
  final String pubspecToken = pubspec.existsSync()
      ? sha256.convert(pubspec.readAsBytesSync()).toString()
      : fs.path.basename(pluginPath);

  if (isPubCachePath(pluginPath) || !pluginDir.existsSync()) {
    return pubspecToken;
  }

  // Local path plugins can change native code without bumping pubspec.yaml.
  final List<String> nativeSubdirs = switch (platform) {
    NativeFingerprintPlatform.android => const <String>['android'],
    NativeFingerprintPlatform.ios => const <String>['ios', 'darwin'],
    NativeFingerprintPlatform.macos => const <String>['macos', 'darwin'],
  };
  final Set<String> excludedDirs = platform == NativeFingerprintPlatform.android
      ? androidNativeExcludedDirs
      : appleNativeExcludedDirs;
  final Set<String> excludedFiles = platform == NativeFingerprintPlatform.android
      ? androidNativeExcludedFiles
      : appleNativeExcludedFiles;
  final Set<String> excludedExts = platform == NativeFingerprintPlatform.android
      ? androidNativeExcludedExts
      : appleNativeExcludedExts;

  final entries = <String, String>{'pubspec.yaml': pubspecToken};
  for (final subdir in nativeSubdirs) {
    final Directory nativeDir = pluginDir.childDirectory(subdir);
    if (!nativeDir.existsSync()) {
      continue;
    }
    walkNativeDirectory(
      root: pluginDir,
      current: nativeDir,
      fs: fs,
      excludedDirs: excludedDirs,
      onFile: (String relPath, File file) {
        final String name = fs.path.basename(relPath);
        final String ext = fs.path.extension(name);
        if (excludedFiles.contains(name) ||
            excludedExts.contains(ext) ||
            relPath.contains('.xcworkspace/')) {
          return;
        }
        entries[relPath] = sha256.convert(file.readAsBytesSync()).toString();
      },
    );
  }
  return hashSortedEntries(entries);
}
