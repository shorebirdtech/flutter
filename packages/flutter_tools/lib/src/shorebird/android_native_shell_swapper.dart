// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:process/process.dart';

import '../android/android_sdk.dart';
import '../base/config.dart';
import '../base/file_system.dart';
import '../base/io.dart';
import '../base/platform.dart';
import '../build_info.dart';
import 'android_native_shell_signer.dart';
import 'android_native_shell_zip.dart';

const String _kStagingRootDir = '.shorebird_android_swap';
const String _kFlutterAssetsDir = 'flutter_assets';
const String _kAppDillName = 'app.dill';
const String _kLastBuildIdFile = '.last_build_id';
const Set<String> _kMultiOptionDefines = <String>{
  kDartDefines,
  kExtraFrontEndOptions,
  kExtraGenSnapshotOptions,
};

/// Failure codes returned when an Android native shell swap cannot complete
/// and the caller must fall back to Gradle.
enum AndroidShellSwapFailure {
  splitPerAbi('split_per_abi'),
  unsupportedBuildMode('unsupported_build_mode'),
  deferredComponents('deferred_components'),
  invalidRequest('invalid_request'),
  missingCachedShell('missing_cached_shell'),
  signingDiscoveryFailed('signing_discovery_failed'),
  missingObjcopy('missing_objcopy'),
  assembleFailed('assemble_failed'),
  missingLibApp('missing_lib_app'),
  missingFlutterAssets('missing_flutter_assets'),
  missingAppDill('missing_app_dill'),
  stripFailed('strip_failed'),
  zipFailed('zip_failed'),
  signFailed('sign_failed'),
  ioFailed('io_failed');

  const AndroidShellSwapFailure(this.reason);

  final String reason;
}

/// Inputs for assembling Android Dart/asset artifacts and swapping them into a
/// cached AAB or APK shell.
class AndroidNativeShellSwapRequest {
  const AndroidNativeShellSwapRequest({
    required this.format,
    required this.projectDir,
    required this.cachedShell,
    required this.outputArchive,
    required this.androidBuildInfo,
    required this.targetFile,
    required this.flutterRoot,
    required this.signingTools,
    this.llvmObjcopyPath,
    this.stripDebugSymbols = true,
    this.extractDebugSymbols = true,
    this.deferredComponents = false,
    this.minSdkVersion,
    this.shorebirdTraceFile,
    this.noCompress = const <String>{},
  });

  final AndroidArchiveFormat format;
  final Directory projectDir;
  final File cachedShell;
  final File outputArchive;
  final AndroidBuildInfo androidBuildInfo;
  final String targetFile;
  final String flutterRoot;
  final AndroidSigningTools signingTools;
  final String? llvmObjcopyPath;
  final bool stripDebugSymbols;
  final bool extractDebugSymbols;
  final bool deferredComponents;
  final String? minSdkVersion;
  final String? shorebirdTraceFile;
  final Set<String> noCompress;
}

/// Outcome of an [AndroidNativeShellSwapper.swap] call.
class AndroidShellSwapResult {
  const AndroidShellSwapResult.ok({
    required this.outputArchive,
    required this.appDill,
    required this.zipResult,
    this.assembleMs,
    this.swapMs,
    this.signMs,
  }) : failure = null,
       signFailure = null,
       detail = null;

  const AndroidShellSwapResult.failed(
    this.failure,
    this.detail, {
    this.signFailure,
    this.assembleMs,
    this.swapMs,
    this.signMs,
  }) : outputArchive = null,
       appDill = null,
       zipResult = null;

  final File? outputArchive;
  final File? appDill;
  final AndroidNativeShellZipResult? zipResult;
  final int? assembleMs;
  final int? swapMs;
  final int? signMs;
  final AndroidShellSwapFailure? failure;
  final AndroidShellSignFailure? signFailure;
  final String? detail;

  bool get isOk => failure == null;
}

/// Orchestrates Gradle-free Android AAB/APK assembly by running multi-ABI
/// `flutter assemble` targets, stripping `libapp.so` debug symbols via
/// `llvm-objcopy`, rewriting the cached archive, and signing with verification.
///
/// Fails closed on `--split-per-abi`, non-AOT modes, deferred components,
/// missing tools, or invalid signing configuration, leaving the destination
/// archive and `.dart_tool/flutter_build` untouched on failure.
class AndroidNativeShellSwapper {
  AndroidNativeShellSwapper({
    required FileSystem fileSystem,
    required ProcessManager processManager,
    required this._platform,
    AndroidNativeShellSigner? signer,
  }) : _fs = fileSystem,
       _processManager = processManager,
       _signer =
           signer ??
           AndroidNativeShellSigner(fileSystem: fileSystem, processManager: processManager);

  final FileSystem _fs;
  final ProcessManager _processManager;
  final Platform _platform;
  final AndroidNativeShellSigner _signer;

  /// Locates `llvm-objcopy` inside the resolved Android NDK toolchain, or null.
  static String? resolveLlvmObjcopy({
    required Platform platform,
    AndroidSdk? androidSdk,
    Config? config,
  }) {
    return androidSdk?.getNdkBinaryPath(
      platform.isWindows ? 'llvm-objcopy.exe' : 'llvm-objcopy',
      platform: platform,
      config: config,
    );
  }

  /// Runs preflight checks, `flutter assemble`, optional `llvm-objcopy`
  /// stripping, zip rewriting, and strict archive signing/verification.
  Future<AndroidShellSwapResult> swap(AndroidNativeShellSwapRequest req) async {
    int? assembleMs, swapMs, signMs;
    AndroidShellSwapResult fail(
      AndroidShellSwapFailure f,
      String d, {
      AndroidShellSignFailure? signFailure,
    }) => AndroidShellSwapResult.failed(
      f,
      d,
      signFailure: signFailure,
      assembleMs: assembleMs,
      swapMs: swapMs,
      signMs: signMs,
    );

    final (List<CpuArch>? archs, AndroidShellSwapResult? preflightErr) = _preflight(req);
    if (preflightErr != null) {
      return preflightErr;
    }

    final List<CpuArch> resolvedArchs = archs!;
    final Directory stagingDir = stagingDirectoryFor(req, resolvedArchs);
    try {
      _deleteIfExists(stagingDir);
      stagingDir.createSync(recursive: true);

      final sw = Stopwatch()..start();
      final ProcessResult? asm = await _run(
        _buildAssembleCommand(req, resolvedArchs, stagingDir),
        req.projectDir.path,
      );
      assembleMs = sw.elapsedMilliseconds;
      if (asm == null || asm.exitCode != 0) {
        return fail(
          AndroidShellSwapFailure.assembleFailed,
          _formatError('flutter assemble failed', asm),
        );
      }

      final Directory assetsDir = stagingDir.childDirectory(_kFlutterAssetsDir);
      if (!_isDir(assetsDir.path)) {
        return fail(
          AndroidShellSwapFailure.missingFlutterAssets,
          'Missing $_kFlutterAssetsDir at ${assetsDir.path}.',
        );
      }
      final File? appDill = _findAppDill(req.projectDir, stagingDir);
      if (appDill == null) {
        return fail(
          AndroidShellSwapFailure.missingAppDill,
          'Missing $_kAppDillName under ${req.projectDir.path}/.dart_tool/flutter_build.',
        );
      }

      sw
        ..reset()
        ..start();
      final libAppByAbi = <String, File>{};
      final libAppSymbolsByAbi = <String, File>{};
      final bool extractSyms =
          req.stripDebugSymbols &&
          req.extractDebugSymbols &&
          req.format == AndroidArchiveFormat.aab;

      for (final arch in resolvedArchs) {
        final String abi = arch.androidArchName;
        final File rawSo = stagingDir.childDirectory(abi).childFile('app.so');
        if (!_isFile(rawSo.path)) {
          swapMs = sw.elapsedMilliseconds;
          return fail(
            AndroidShellSwapFailure.missingLibApp,
            'Missing assembled app.so for $abi at ${rawSo.path}.',
          );
        }
        if (!req.stripDebugSymbols) {
          libAppByAbi[abi] = rawSo;
          continue;
        }
        if (extractSyms) {
          final File symFile = stagingDir
              .childDirectory('symbols')
              .childDirectory(abi)
              .childFile('libapp.so.sym');
          symFile.parent.createSync(recursive: true);
          final ProcessResult? symRes = await _run(<String>[
            req.llvmObjcopyPath!,
            '--only-keep-debug',
            rawSo.path,
            symFile.path,
          ], req.projectDir.path);
          if (symRes == null || symRes.exitCode != 0 || !_isFile(symFile.path)) {
            swapMs = sw.elapsedMilliseconds;
            return fail(
              AndroidShellSwapFailure.stripFailed,
              _formatError('llvm-objcopy --only-keep-debug failed for $abi', symRes),
            );
          }
          libAppSymbolsByAbi[abi] = symFile;
        }
        final File strippedSo = stagingDir
            .childDirectory('stripped')
            .childDirectory(abi)
            .childFile('libapp.so');
        strippedSo.parent.createSync(recursive: true);
        final ProcessResult? stripRes = await _run(<String>[
          req.llvmObjcopyPath!,
          '--strip-unneeded',
          rawSo.path,
          strippedSo.path,
        ], req.projectDir.path);
        if (stripRes == null || stripRes.exitCode != 0 || !_isFile(strippedSo.path)) {
          swapMs = sw.elapsedMilliseconds;
          return fail(
            AndroidShellSwapFailure.stripFailed,
            _formatError('llvm-objcopy --strip-unneeded failed for $abi', stripRes),
          );
        }
        libAppByAbi[abi] = strippedSo;
      }

      final File unsigned = stagingDir.childFile('unsigned.${req.format.name}');
      final AndroidNativeShellZipResult zipResult;
      try {
        zipResult = rewriteAndroidNativeShellZip(
          sourceArchive: req.cachedShell,
          outputFile: unsigned,
          format: req.format,
          libAppByAbi: libAppByAbi,
          flutterAssetsDirectory: assetsDir,
          libAppSymbolsByAbi: libAppSymbolsByAbi,
          noCompress: req.noCompress,
        );
      } on Exception catch (e) {
        swapMs = sw.elapsedMilliseconds;
        return fail(AndroidShellSwapFailure.zipFailed, 'Failed to rewrite archive: $e');
      } on ArgumentError catch (e) {
        swapMs = sw.elapsedMilliseconds;
        return fail(AndroidShellSwapFailure.zipFailed, 'Failed to rewrite archive: $e');
      }
      swapMs = sw.elapsedMilliseconds;

      sw
        ..reset()
        ..start();
      final AndroidShellSignResult signed = _signer.signAndVerify(
        projectDirectory: req.projectDir,
        inputArchive: unsigned,
        outputArchive: req.outputArchive,
        format: req.format,
        tools: req.signingTools,
      );
      signMs = sw.elapsedMilliseconds;
      if (!signed.isOk) {
        return fail(
          AndroidShellSwapFailure.signFailed,
          signed.detail ?? 'Failed to sign archive.',
          signFailure: signed.failure,
        );
      }
      return AndroidShellSwapResult.ok(
        outputArchive: req.outputArchive,
        appDill: appDill,
        zipResult: zipResult,
        assembleMs: assembleMs,
        swapMs: swapMs,
        signMs: signMs,
      );
    } on FileSystemException catch (e) {
      return fail(AndroidShellSwapFailure.ioFailed, e.message);
    } finally {
      _deleteIfExists(stagingDir, ignoreErrors: true);
    }
  }

  (List<CpuArch>?, AndroidShellSwapResult?) _preflight(AndroidNativeShellSwapRequest req) {
    if (req.androidBuildInfo.splitPerAbi) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.splitPerAbi,
          '--split-per-abi emits multiple archives and falls back to Gradle.',
        ),
      );
    }
    final BuildMode mode = req.androidBuildInfo.buildInfo.mode;
    if (mode != BuildMode.release && mode != BuildMode.profile) {
      return (
        null,
        AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.unsupportedBuildMode,
          'Unsupported Android build mode "${mode.cliName}"; only release and profile are supported.',
        ),
      );
    }
    if (req.deferredComponents) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.deferredComponents,
          'Deferred components are not supported by the native shell swapper.',
        ),
      );
    }
    if (req.targetFile.trim().isEmpty || req.flutterRoot.trim().isEmpty) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.invalidRequest,
          'targetFile and flutterRoot must be non-empty.',
        ),
      );
    }
    final archs = <CpuArch>{};
    for (final CpuArch arch in req.androidBuildInfo.targetArchs) {
      if (arch != CpuArch.armv7 && arch != CpuArch.arm64 && arch != CpuArch.x64) {
        return (
          null,
          AndroidShellSwapResult.failed(
            AndroidShellSwapFailure.invalidRequest,
            'Unsupported Android target architecture: $arch.',
          ),
        );
      }
      archs.add(arch);
    }
    if (archs.isEmpty) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.invalidRequest,
          'At least one Android target architecture is required.',
        ),
      );
    }
    final List<CpuArch> sortedArchs = archs.toList()
      ..sort((CpuArch a, CpuArch b) => a.androidPlatformName.compareTo(b.androidPlatformName));
    if (_fs.path.normalize(req.cachedShell.absolute.path) ==
        _fs.path.normalize(req.outputArchive.absolute.path)) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.invalidRequest,
          'outputArchive must differ from cachedShell.',
        ),
      );
    }
    if (!_isFile(req.cachedShell.path)) {
      return (
        null,
        AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.missingCachedShell,
          'Missing cached shell archive at ${req.cachedShell.path}.',
        ),
      );
    }
    if (req.stripDebugSymbols && !_canRun(req.llvmObjcopyPath)) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.missingObjcopy,
          'llvm-objcopy executable not found in Android NDK.',
        ),
      );
    }
    final isApk = req.format == AndroidArchiveFormat.apk;
    if (isApk && !_canRun(req.signingTools.zipalignPath)) {
      return (
        null,
        const AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.signingDiscoveryFailed,
          'zipalign executable not found (requires Android build-tools 35+ for 16 KB page alignment).',
          signFailure: AndroidShellSignFailure.missingTool,
        ),
      );
    }
    if (isApk
        ? !_canRun(req.signingTools.apksignerPath)
        : !_canRun(req.signingTools.jarsignerPath)) {
      return (
        null,
        AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.signingDiscoveryFailed,
          '${isApk ? 'apksigner' : 'jarsigner'} executable not found.',
          signFailure: AndroidShellSignFailure.missingTool,
        ),
      );
    }
    final AndroidSigningDiscoveryResult discovery = _signer.discover(
      projectDirectory: req.projectDir,
    );
    if (!discovery.isOk) {
      return (
        null,
        AndroidShellSwapResult.failed(
          AndroidShellSwapFailure.signingDiscoveryFailed,
          discovery.detail ?? 'Signing discovery failed.',
          signFailure: discovery.failure,
        ),
      );
    }
    return (sortedArchs, null);
  }

  /// Deterministic per-configuration staging directory so `flutter assemble`
  /// keeps `.dart_tool/flutter_build` cache hits across identical builds while
  /// isolating flavors, dart-defines, ABIs, and archive formats.
  @visibleForTesting
  Directory stagingDirectoryFor(AndroidNativeShellSwapRequest req, [List<CpuArch>? archs]) {
    final BuildInfo info = req.androidBuildInfo.buildInfo;
    final Map<String, String> defines = info.toBuildSystemEnvironment();
    final List<String> sortedKeys = defines.keys.toList()..sort();
    final List<String> sortedDefines = info.dartDefines.toList()..sort();
    final List<String> platformNames = <String>{
      for (final CpuArch a in (archs ?? req.androidBuildInfo.targetArchs)) a.androidPlatformName,
    }.toList()..sort();
    final buf = StringBuffer()
      ..writeln('format=${req.format.name}')
      ..writeln('targetFile=${req.targetFile}')
      ..writeln('output=${_fs.path.normalize(req.outputArchive.path)}')
      ..writeln('archs=${platformNames.join(' ')}')
      ..writeln('minSdk=${req.minSdkVersion ?? ''}')
      ..writeln('dartDefines=${sortedDefines.join('\u0000')}');
    for (final key in sortedKeys) {
      if (key != kDartDefines) {
        buf.writeln('$key=${defines[key]}');
      }
    }
    final digest = sha256.convert(utf8.encode(buf.toString())).toString();
    return req.projectDir
        .childDirectory('build')
        .childDirectory(_kStagingRootDir)
        .childDirectory('${req.format.name}_${digest.substring(0, 16)}');
  }

  List<String> _buildAssembleCommand(
    AndroidNativeShellSwapRequest req,
    List<CpuArch> archs,
    Directory stagingDir,
  ) {
    final BuildInfo info = req.androidBuildInfo.buildInfo;
    final Map<String, String> defines = info.toBuildSystemEnvironment();
    final List<String> sortedKeys = defines.keys.toList()..sort();
    final platformNames = <String>[for (final CpuArch a in archs) a.androidPlatformName];
    final String flutterBin = _fs.path.join(
      req.flutterRoot,
      'bin',
      _platform.isWindows ? 'flutter.bat' : 'flutter',
    );
    return <String>[
      flutterBin,
      'assemble',
      '--no-version-check',
      '--depfile=${stagingDir.childFile('flutter_build.d').path}',
      '--output=${stagingDir.path}',
      if ((req.shorebirdTraceFile ?? '').isNotEmpty)
        '--shorebird-trace-file=${req.shorebirdTraceFile}',
      '-d$kTargetPlatform=android',
      '-d$kTargetFile=${req.targetFile}',
      for (final key in sortedKeys)
        '${_kMultiOptionDefines.contains(key) ? '--' : '-d'}$key=${defines[key]}',
      '-d$kAndroidArchs=${platformNames.join(' ')}',
      if ((req.minSdkVersion ?? '').isNotEmpty) '-dMinSdkVersion=${req.minSdkVersion}',
      for (final name in platformNames) 'android_aot_bundle_${info.mode.cliName}_$name',
    ];
  }

  File? _findAppDill(Directory projectDir, Directory stagingDir) {
    final File buildIdFile = stagingDir.childFile(_kLastBuildIdFile);
    if (!_isFile(buildIdFile.path)) {
      return null;
    }
    final String buildId = buildIdFile.readAsStringSync().trim();
    if (buildId.isEmpty ||
        _fs.path.basename(buildId) != buildId ||
        buildId == '.' ||
        buildId == '..') {
      return null;
    }
    final File dill = projectDir
        .childDirectory('.dart_tool')
        .childDirectory('flutter_build')
        .childDirectory(buildId)
        .childFile(_kAppDillName);
    return _isFile(dill.path) ? dill : null;
  }

  bool _canRun(String? path) =>
      path != null && path.trim().isNotEmpty && _processManager.canRun(path);

  bool _isFile(String rawPath) =>
      _fs.typeSync(_fs.path.normalize(rawPath), followLinks: false) == FileSystemEntityType.file;

  bool _isDir(String rawPath) =>
      _fs.typeSync(_fs.path.normalize(rawPath), followLinks: false) ==
      FileSystemEntityType.directory;

  Future<ProcessResult?> _run(List<String> command, String workingDirectory) async {
    try {
      return await _processManager.run(command, workingDirectory: workingDirectory);
    } on ProcessException {
      return null;
    }
  }

  void _deleteIfExists(FileSystemEntity entity, {bool ignoreErrors = false}) {
    try {
      final String path = _fs.path.normalize(entity.path);
      switch (_fs.typeSync(path, followLinks: false)) {
        case FileSystemEntityType.link:
          _fs.link(path).deleteSync();
        case FileSystemEntityType.directory:
          _fs.directory(path).deleteSync(recursive: true);
        case FileSystemEntityType.file:
          _fs.file(path).deleteSync();
        case FileSystemEntityType.notFound:
        case FileSystemEntityType.pipe:
        case FileSystemEntityType.unixDomainSock:
          break;
      }
    } on FileSystemException {
      if (!ignoreErrors) {
        rethrow;
      }
    }
  }

  String _formatError(String prefix, ProcessResult? result) {
    if (result == null) {
      return '$prefix: process execution failed.';
    }
    final String stderr = (result.stderr as String).trim();
    final String stdout = (result.stdout as String).trim();
    final detail = stderr.isNotEmpty ? stderr : stdout;
    return detail.isEmpty ? '$prefix (exit ${result.exitCode}).' : '$prefix: $detail';
  }
}
