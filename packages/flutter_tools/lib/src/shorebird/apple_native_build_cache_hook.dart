// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:process/process.dart';

import '../artifacts.dart';
import '../base/file_system.dart';
import '../base/logger.dart';
import '../base/platform.dart';
import '../build_info.dart';
import '../ios/xcodeproj.dart';
import 'apple_native_shell_signer.dart';
import 'apple_native_shell_swapper.dart';
import 'native_build_cache.dart';
import 'native_build_cache_session.dart';
import 'native_fingerprint.dart';
import 'native_fingerprint_apple.dart';
import 'native_shell_cache_store.dart';

const String _kShellAppName = 'shell.app';
const String _kShellArchiveName = 'shell.xcarchive';

/// Resolves the final iOS bundle output directory expected by `buildXcodeProject`.
///
/// Mirrors `buildXcodeProject`'s `iphoneos` -> `iphonesimulator` rewrite when a
/// watchOS companion app is built for the simulator, and strips the
/// `/<configuration>-` segment for `.app` builds.
Directory? resolveIosNativeCacheOutputDir({
  required bool isArchive,
  required String archiveBundleOutputPath,
  required Map<String, String> buildSettings,
  required String configuration,
  required bool hasWatchCompanion,
  required bool isSimulator,
  required FileSystem fileSystem,
}) {
  if (isArchive) {
    return fileSystem.directory(fileSystem.path.absolute(archiveBundleOutputPath));
  }
  String? targetBuildDir = buildSettings['TARGET_BUILD_DIR']?.trim();
  final String? wrapperName = buildSettings['WRAPPER_NAME']?.trim();
  if (targetBuildDir == null ||
      targetBuildDir.isEmpty ||
      wrapperName == null ||
      wrapperName.isEmpty) {
    return null;
  }
  if (hasWatchCompanion && isSimulator) {
    targetBuildDir = targetBuildDir.replaceFirst(
      XcodeSdk.IPhoneOS.platformName,
      XcodeSdk.IPhoneSimulator.platformName,
    );
  }
  final String normalizedDir = targetBuildDir.replaceFirst('/$configuration-', '/');
  return fileSystem.directory(fileSystem.path.join(normalizedDir, wrapperName));
}

/// Resolves the target iOS architectures to pass as `-dIosArchs` to
/// `flutter assemble` on a cache hit.
///
/// Prefers [activeArch] when targeting a single architecture without a watchOS
/// companion, then concrete `ARCHS` from [buildSettings] filtered by
/// `EXCLUDED_ARCHS`, and finally [defaultIOSArchsForEnvironment] so `flutter
/// build ios` and `flutter build ipa` always supply `IosArchs`.
List<String> resolveIosNativeCacheArchs({
  required CpuArch? activeArch,
  required bool hasWatchCompanion,
  required EnvironmentType environmentType,
  required Map<String, String> buildSettings,
  required Artifacts artifacts,
}) {
  if (activeArch != null && !hasWatchCompanion) {
    return <String>[activeArch.darwinArchName];
  }
  final String? rawExcluded = buildSettings['EXCLUDED_ARCHS']?.trim();
  final Set<String> excluded = (rawExcluded == null || rawExcluded.isEmpty)
      ? const <String>{}
      : rawExcluded
            .split(RegExp(r'\s+'))
            .where((String a) => a.isNotEmpty && !a.startsWith(r'$('))
            .toSet();
  final String? rawArchs = buildSettings['ARCHS']?.trim();
  if (rawArchs != null && rawArchs.isNotEmpty) {
    final List<String> fromSettings =
        rawArchs
            .split(RegExp(r'\s+'))
            .where((String a) => a.isNotEmpty && !a.startsWith(r'$(') && !excluded.contains(a))
            .toSet()
            .toList()
          ..sort();
    if (fromSettings.isNotEmpty) {
      return fromSettings;
    }
  }
  final List<String> defaults =
      defaultIOSArchsForEnvironment(environmentType, artifacts)
          .map((CpuArch arch) => arch.darwinArchName)
          .where((String a) => !excluded.contains(a))
          .toSet()
          .toList()
        ..sort();
  return defaults;
}

/// Returns the first non-empty trimmed value from [candidates], or null.
String? resolveAppleCodesignIdentity(Iterable<String?> candidates) {
  for (final raw in candidates) {
    final String? trimmed = raw?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
  }
  return null;
}

/// Starts a [NativeBuildCacheSession] for an Apple (`ios`, `ipa`, or `macos`)
/// build when `--shorebird-native-cache` is active and eligible.
///
/// Snapshots and stages shell bundles via [AppleNativeShellSigner.restoreShell]
/// (APFS `cp -cR` with `cp -pR` fallback) while the cache store holds the
/// per-key lock. Returns null without logging when caching is disabled, or
/// after recording CI bypass or a fallback reason when ineligible.
NativeBuildCacheSession<Directory>? startAppleNativeBuildCache({
  required AppleNativeShellTarget target,
  required Directory projectDirectory,
  required BuildInfo buildInfo,
  required String targetFile,
  required Directory? outputDir,
  required FileSystem fileSystem,
  required Platform platform,
  required ProcessManager processManager,
  required Logger logger,
  bool codesign = true,
  String? codesignIdentity,
  String? sdkRoot,
  String? configuration,
  List<String> archs = const <String>[],
  String? shorebirdTraceFile,
  String? appBundleName,
  String? fallbackReason,
  void Function(Map<String, Object?> nativeCacheArgs)? onTraceArgs,
  @visibleForTesting NativeShellCacheStore? store,
  @visibleForTesting AppleNativeShellSigner? signer,
  @visibleForTesting AppleNativeShellSwapper? swapper,
  @visibleForTesting String? flutterRootOverride,
}) {
  final ({ShorebirdNativeBuildCache cache, String flutterRoot})? opened = openNativeBuildCache(
    buildInfo: buildInfo,
    fileSystem: fileSystem,
    platform: platform,
    logger: logger,
    hasOutput: outputDir != null,
    fallbackReason: fallbackReason,
    onTraceArgs: onTraceArgs,
    // ignore: invalid_use_of_visible_for_testing_member
    store: store,
    // ignore: invalid_use_of_visible_for_testing_member
    flutterRootOverride: flutterRootOverride,
  );
  if (opened == null) {
    return null;
  }
  final String? trimmedIdentity = resolveAppleCodesignIdentity(<String?>[codesignIdentity]);
  if (codesign && trimmedIdentity == null) {
    opened.cache.recordFallback('missing_codesign_identity');
    return null;
  }

  final List<String> sortedArchs = archs.where((String a) => a.trim().isNotEmpty).toList()..sort();
  final String trimmedSdkRoot = (sdkRoot ?? '').trim();
  final String sdkTag = trimmedSdkRoot.isEmpty ? '' : fileSystem.path.basename(trimmedSdkRoot);
  final String parentTag = fileSystem.path.basename(outputDir!.parent.path);
  final String variantHash = sha256
      .convert(
        utf8.encode(
          '${codesign ? '1' : '0'}\u0000'
          '${codesign ? trimmedIdentity ?? '' : ''}\u0000'
          '$sdkTag\u0000'
          '${configuration?.trim() ?? ''}\u0000'
          '${appBundleName?.trim() ?? ''}\u0000'
          '$parentTag',
        ),
      )
      .toString()
      .substring(0, 12);
  final NativeFingerprintPlatform fpPlatform = target.isMacOS
      ? NativeFingerprintPlatform.macos
      : NativeFingerprintPlatform.ios;
  final String? cacheKey = computeNativeCacheKey(
    cache: opened.cache,
    prefix: 'apple_${target.name}_$variantHash',
    computeFingerprint: () => computeAppleNativeFingerprint(
      projectDirectory: projectDirectory,
      platform: fpPlatform,
      engineRevision: readFlutterEngineRevision(fileSystem, opened.flutterRoot),
      buildMode: buildInfo.mode,
      flavor: buildInfo.flavor,
      buildName: buildInfo.buildName,
      buildNumber: buildInfo.buildNumber,
      targetAbis: sortedArchs,
      dartDefines: buildInfo.dartDefines,
    ),
  );
  if (cacheKey == null) {
    return null;
  }

  final AppleNativeShellSigner effectiveSigner =
      signer ?? AppleNativeShellSigner(fileSystem: fileSystem, processManager: processManager);
  final AppleNativeShellSwapper effectiveSwapper =
      swapper ??
      AppleNativeShellSwapper(
        fileSystem: fileSystem,
        processManager: processManager,
        signer: effectiveSigner,
      );
  final String shellName = target.isArchive ? _kShellArchiveName : _kShellAppName;

  return NativeBuildCacheSession<Directory>(
    cache: opened.cache,
    cacheKey: cacheKey,
    fileSystem: fileSystem,
    tempPrefix: 'shorebird_apple_cache_',
    snapshot: (Directory entryDir, Directory tempDir) {
      final Directory cached = entryDir.childDirectory(shellName);
      if (fileSystem.typeSync(cached.path, followLinks: false) != FileSystemEntityType.directory) {
        return null;
      }
      final Directory snapped = tempDir.childDirectory(shellName);
      final AppleShellCopyResult copied = effectiveSigner.restoreShell(
        cachedShell: cached,
        destination: snapped,
      );
      if (!copied.isOk) {
        throw FileSystemException(
          copied.detail ?? 'Failed to snapshot cached Apple shell.',
          cached.path,
        );
      }
      return snapped;
    },
    swap: (Directory snapped) async {
      final AppleShellSwapResult result = await effectiveSwapper.swap(
        AppleNativeShellSwapRequest(
          target: target,
          projectDir: projectDirectory,
          cachedShell: snapped,
          outputDir: outputDir,
          buildInfo: buildInfo,
          targetFile: targetFile,
          flutterRoot: opened.flutterRoot,
          codesign: codesign,
          codesignIdentity: trimmedIdentity,
          sdkRoot: trimmedSdkRoot.isEmpty ? null : trimmedSdkRoot,
          configuration: configuration,
          archs: sortedArchs,
          shorebirdTraceFile: shorebirdTraceFile,
          appBundleName: appBundleName,
        ),
      );
      return toNativeBuildCacheSwapResult<Directory>(
        value: result.isOk ? result.outputDir : null,
        failureReason: result.failure?.reason,
        swapMs: result.swapMs,
        signMs: result.signMs,
        assembleMs: result.assembleMs,
      );
    },
    stageForPopulate: (Directory artifact, Directory stagingDir) {
      final AppleShellCopyResult copied = effectiveSigner.restoreShell(
        cachedShell: artifact,
        destination: stagingDir.childDirectory(shellName),
      );
      if (!copied.isOk) {
        throw FileSystemException(
          copied.detail ?? 'Failed to stage Apple shell for cache.',
          artifact.path,
        );
      }
    },
  );
}
