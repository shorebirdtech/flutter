// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart';
import 'package:process/process.dart';

import '../android/android_sdk.dart';
import '../android/java.dart';
import '../base/config.dart';
import '../base/file_system.dart';
import '../base/logger.dart';
import '../base/platform.dart';
import '../base/utils.dart';
import '../build_info.dart';
import '../globals.dart' as globals;
import '../project.dart';
import 'android_native_shell_signer.dart';
import 'android_native_shell_swapper.dart';
import 'android_native_shell_zip.dart';
import 'native_build_cache.dart';
import 'native_build_cache_session.dart';
import 'native_fingerprint_android.dart';
import 'native_shell_cache_store.dart';

/// Starts a [NativeBuildCacheSession] for an Android APK or App Bundle build.
///
/// Returns null silently when [BuildInfo.nativeCache] is false, or after
/// recording a CI bypass or fallback reason when the build cannot reuse a
/// cached native shell.
NativeBuildCacheSession<File>? startAndroidNativeBuildCache({
  required FlutterProject project,
  required AndroidBuildInfo androidBuildInfo,
  required String target,
  required bool isBuildingBundle,
  required Directory outputDirectory,
  required FileSystem fileSystem,
  required Platform platform,
  required ProcessManager processManager,
  required Logger logger,
  AndroidSdk? androidSdk,
  Java? java,
  Config? config,
  bool isLocalEngine = false,
  void Function(Map<String, Object?> nativeCacheArgs)? onTraceArgs,
  @visibleForTesting NativeShellCacheStore? store,
  @visibleForTesting AndroidNativeShellSwapper? swapper,
  @visibleForTesting String? flutterRootOverride,
}) {
  final BuildInfo buildInfo = androidBuildInfo.buildInfo;
  if (!buildInfo.nativeCache) {
    return null;
  }
  final String? fallbackReason = project.isModule
      ? 'module_project'
      : androidBuildInfo.splitPerAbi
      ? 'split_per_abi'
      : (project.manifest.deferredComponents?.isNotEmpty ?? false)
      ? 'deferred_components'
      : isLocalEngine
      ? 'local_engine'
      : androidBuildInfo.targetArchs.isEmpty
      ? 'invalid_request'
      : null;
  final ({ShorebirdNativeBuildCache cache, String flutterRoot})? opened = openNativeBuildCache(
    buildInfo: buildInfo,
    fileSystem: fileSystem,
    platform: platform,
    logger: logger,
    hasOutput: true,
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

  final AndroidArchiveFormat format = isBuildingBundle
      ? AndroidArchiveFormat.aab
      : AndroidArchiveFormat.apk;
  final shellFileName = 'shell.${format.name}';
  final File outputArchive = _resolveAndroidOutputArchive(
    outputDirectory: outputDirectory,
    buildInfo: buildInfo,
    isBuildingBundle: isBuildingBundle,
  );
  final List<String> targetAbis = <String>{
    for (final CpuArch arch in androidBuildInfo.targetArchs) arch.name,
  }.toList();
  final String? cacheKey = computeNativeCacheKey(
    cache: opened.cache,
    prefix: 'android_${format.name}',
    computeFingerprint: () => computeAndroidNativeFingerprint(
      projectDirectory: project.directory,
      engineRevision: readFlutterEngineRevision(fileSystem, opened.flutterRoot),
      buildMode: buildInfo.mode,
      flavor: buildInfo.flavor,
      buildName: buildInfo.buildName,
      buildNumber: buildInfo.buildNumber,
      targetAbis: targetAbis,
      dartDefines: buildInfo.dartDefines,
    ),
  );
  if (cacheKey == null) {
    return null;
  }

  return NativeBuildCacheSession<File>(
    cache: opened.cache,
    cacheKey: cacheKey,
    fileSystem: fileSystem,
    tempPrefix: 'shorebird_android_cache_',
    snapshot: (Directory entryDir, Directory snapDir) {
      final File source = entryDir.childFile(shellFileName);
      if (fileSystem.typeSync(source.path, followLinks: false) != FileSystemEntityType.file) {
        return null;
      }
      return source.copySync(snapDir.childFile(shellFileName).path);
    },
    swap: (File snappedShell) async {
      final AndroidNativeShellSwapper activeSwapper =
          swapper ??
          AndroidNativeShellSwapper(
            fileSystem: fileSystem,
            processManager: processManager,
            platform: platform,
          );
      final AndroidShellSwapResult result = await activeSwapper.swap(
        AndroidNativeShellSwapRequest(
          format: format,
          projectDir: project.directory,
          cachedShell: snappedShell,
          outputArchive: outputArchive,
          androidBuildInfo: androidBuildInfo,
          targetFile: target,
          flutterRoot: opened.flutterRoot,
          signingTools: AndroidSigningTools.resolve(
            fileSystem: fileSystem,
            platform: platform,
            androidSdk: androidSdk,
            java: java,
          ),
          llvmObjcopyPath: androidSdk == null
              ? null
              : AndroidNativeShellSwapper.resolveLlvmObjcopy(
                  platform: platform,
                  androidSdk: androidSdk,
                  config: config ?? globals.config,
                ),
        ),
      );
      return toNativeBuildCacheSwapResult<File>(
        value: result.isOk ? result.outputArchive : null,
        failureReason: result.failure?.reason,
        swapMs: result.swapMs,
        signMs: result.signMs,
        assembleMs: result.assembleMs,
      );
    },
    stageForPopulate: (File artifact, Directory stagingDir) {
      artifact.copySync(stagingDir.childFile(shellFileName).path);
    },
  );
}

File _resolveAndroidOutputArchive({
  required Directory outputDirectory,
  required BuildInfo buildInfo,
  required bool isBuildingBundle,
}) {
  final String flavor = buildInfo.flavor ?? '';
  final String lowerFlavor = buildInfo.lowerCasedFlavor ?? '';
  final String modeName = buildInfo.modeName;
  if (isBuildingBundle) {
    final variantDir = flavor.isEmpty ? modeName : '$flavor${sentenceCase(modeName)}';
    final fileName = lowerFlavor.isEmpty ? 'app-$modeName.aab' : 'app-$lowerFlavor-$modeName.aab';
    return outputDirectory.childDirectory(variantDir).childFile(fileName);
  }
  final String buildType = camelCase(modeName);
  final fileName = lowerFlavor.isEmpty ? 'app-$buildType.apk' : 'app-$lowerFlavor-$buildType.apk';
  return outputDirectory.childFile(fileName);
}
