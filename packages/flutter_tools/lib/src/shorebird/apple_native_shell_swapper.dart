// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:process/process.dart';

import '../base/file_system.dart';
import '../base/io.dart';
import '../build_info.dart';
import 'apple_native_shell_signer.dart';

const _kStagingRootDir = '.shorebird_apple_swap';
const _kAppFrameworkName = 'App.framework';
const _kAppFrameworkDsymName = 'App.framework.dSYM';
const _kAppDillName = 'app.dill';
const _kLastBuildIdFile = '.last_build_id';
const _kMultiOptionDefines = <String>{
  kDartDefines,
  kExtraFrontEndOptions,
  kExtraGenSnapshotOptions,
};

/// Apple output shape supported by [AppleNativeShellSwapper].
enum AppleNativeShellTarget {
  ios,
  ipa,
  macos;

  bool get isArchive => this == ipa;
  bool get isMacOS => this == macos;
}

/// Failure codes returned when an Apple native shell swap cannot complete.
enum AppleShellSwapFailure {
  invalidRequest('invalid_request'),
  missingCachedShell('missing_cached_shell'),
  assembleFailed('assemble_failed'),
  missingAppFramework('missing_app_framework'),
  missingAppDill('missing_app_dill'),
  restoreFailed('restore_failed'),
  missingAppBundle('missing_app_bundle'),
  replaceFrameworkFailed('replace_framework_failed'),
  signFailed('sign_failed');

  const AppleShellSwapFailure(this.reason);

  final String reason;
}

/// Inputs for assembling `App.framework` and swapping it into a cached Apple shell.
class AppleNativeShellSwapRequest {
  const AppleNativeShellSwapRequest({
    required this.target,
    required this.projectDir,
    required this.cachedShell,
    required this.outputDir,
    required this.buildInfo,
    required this.targetFile,
    required this.flutterRoot,
    this.codesign = true,
    this.codesignIdentity,
    this.sdkRoot,
    this.configuration,
    this.archs = const <String>[],
    this.shorebirdTraceFile,
    this.appBundleName,
  });

  final AppleNativeShellTarget target;
  final Directory projectDir;
  final Directory cachedShell;
  final Directory outputDir;
  final BuildInfo buildInfo;
  final String targetFile;
  final String flutterRoot;
  final bool codesign;
  final String? codesignIdentity;
  final String? sdkRoot;
  final String? configuration;
  final List<String> archs;
  final String? shorebirdTraceFile;
  final String? appBundleName;
}

/// Outcome of an [AppleNativeShellSwapper.swap] call.
class AppleShellSwapResult {
  const AppleShellSwapResult.ok({
    required this.outputDir,
    required this.appBundle,
    required this.appDill,
    this.assembleMs,
    this.swapMs,
    this.signMs,
  }) : failure = null,
       detail = null;

  const AppleShellSwapResult.failed(
    this.failure,
    this.detail, {
    this.assembleMs,
    this.swapMs,
    this.signMs,
  }) : outputDir = null,
       appBundle = null,
       appDill = null;

  final Directory? outputDir;
  final Directory? appBundle;
  final File? appDill;
  final int? assembleMs;
  final int? swapMs;
  final int? signMs;
  final AppleShellSwapFailure? failure;
  final String? detail;

  bool get isOk => failure == null;
}

/// Assembles `App.framework` via `flutter assemble` while preserving
/// `.dart_tool/flutter_build` `app.dill`, swaps it into a restored `.app`
/// (`ios`/`macos`) or `Runner.xcarchive` (`ipa`), and re-signs inside-out.
class AppleNativeShellSwapper {
  AppleNativeShellSwapper({
    required FileSystem fileSystem,
    required ProcessManager processManager,
    AppleNativeShellSigner? signer,
  }) : _fs = fileSystem,
       _processManager = processManager,
       _signer =
           signer ?? AppleNativeShellSigner(fileSystem: fileSystem, processManager: processManager);

  final FileSystem _fs;
  final ProcessManager _processManager;
  final AppleNativeShellSigner _signer;

  /// Runs `flutter assemble`, restores the cached shell in [req] to its
  /// output directory, replaces `App.framework`, and verifies code signing.
  ///
  /// Any failure removes the temporary staging directory and any partial output
  /// written to the destination while leaving `.dart_tool/flutter_build` intact.
  Future<AppleShellSwapResult> swap(AppleNativeShellSwapRequest req) async {
    int? assembleMs, swapMs, signMs;
    AppleShellSwapResult fail(AppleShellSwapFailure f, String d) =>
        AppleShellSwapResult.failed(f, d, assembleMs: assembleMs, swapMs: swapMs, signMs: signMs);

    final String? validationError = _validate(req);
    if (validationError != null) {
      return fail(AppleShellSwapFailure.invalidRequest, validationError);
    }
    if (!_isDir(req.cachedShell.path)) {
      return fail(
        AppleShellSwapFailure.missingCachedShell,
        'Missing cached shell at ${req.cachedShell.path}',
      );
    }

    final Directory stagingDir = stagingDirectoryFor(req);
    var cleanupOutput = false;
    var succeeded = false;

    try {
      _deleteIfExists(stagingDir);
      stagingDir.createSync(recursive: true);

      final sw = Stopwatch()..start();
      final ProcessResult? asm = await _run(_buildCommand(req, stagingDir), req.projectDir.path);
      assembleMs = sw.elapsedMilliseconds;
      if (asm == null || asm.exitCode != 0) {
        return fail(
          AppleShellSwapFailure.assembleFailed,
          _formatError('flutter assemble failed', asm),
        );
      }

      final Directory fw = stagingDir.childDirectory(_kAppFrameworkName);
      if (!_isDir(fw.path)) {
        return fail(
          AppleShellSwapFailure.missingAppFramework,
          'Missing $_kAppFrameworkName at ${fw.path}',
        );
      }
      final File? appDill = _findAppDill(req.projectDir, stagingDir);
      if (appDill == null) {
        return fail(
          AppleShellSwapFailure.missingAppDill,
          'Missing $_kAppDillName under ${req.projectDir.path}/.dart_tool/flutter_build',
        );
      }

      sw
        ..reset()
        ..start();
      cleanupOutput = true;
      final AppleShellCopyResult restored = _signer.restoreShell(
        cachedShell: req.cachedShell,
        destination: req.outputDir,
      );
      if (!restored.isOk) {
        // Avoid deleting the caller's cached shell when paths overlap.
        if (restored.failure == AppleShellSignFailure.samePath) {
          cleanupOutput = false;
        }
        swapMs = sw.elapsedMilliseconds;
        return fail(
          AppleShellSwapFailure.restoreFailed,
          restored.detail ?? 'Failed to restore cached shell.',
        );
      }

      final Directory? appBundle = _resolveAppBundle(req);
      if (appBundle == null) {
        swapMs = sw.elapsedMilliseconds;
        return fail(
          AppleShellSwapFailure.missingAppBundle,
          'No unique .app bundle in ${req.outputDir.path}',
        );
      }

      final AppleShellCopyResult replaced = _signer.replaceAppFramework(
        appBundle: appBundle,
        newAppFramework: fw,
      );
      if (!replaced.isOk) {
        swapMs = sw.elapsedMilliseconds;
        return fail(
          AppleShellSwapFailure.replaceFrameworkFailed,
          replaced.detail ?? 'Failed to replace $_kAppFrameworkName.',
        );
      }

      final Directory dsym = stagingDir.childDirectory(_kAppFrameworkDsymName);
      if (req.target.isArchive && _isDir(dsym.path)) {
        final AppleShellCopyResult dsymRes = _signer.restoreShell(
          cachedShell: dsym,
          destination: req.outputDir.childDirectory('dSYMs').childDirectory(_kAppFrameworkDsymName),
        );
        if (!dsymRes.isOk) {
          swapMs = sw.elapsedMilliseconds;
          return fail(
            AppleShellSwapFailure.replaceFrameworkFailed,
            dsymRes.detail ?? 'Failed to update $_kAppFrameworkDsymName.',
          );
        }
      }
      swapMs = sw.elapsedMilliseconds;

      sw
        ..reset()
        ..start();
      final AppleShellSignResult signed = _signer.signAndVerify(
        appBundle: appBundle,
        codesign: req.codesign,
        identity: req.codesignIdentity,
      );
      signMs = sw.elapsedMilliseconds;
      if (!signed.isOk) {
        return fail(
          AppleShellSwapFailure.signFailed,
          signed.detail ?? 'Failed to sign restored app bundle.',
        );
      }

      succeeded = true;
      return AppleShellSwapResult.ok(
        outputDir: req.outputDir,
        appBundle: appBundle,
        appDill: appDill,
        assembleMs: assembleMs,
        swapMs: swapMs,
        signMs: signMs,
      );
    } on FileSystemException catch (error) {
      return fail(
        cleanupOutput ? AppleShellSwapFailure.restoreFailed : AppleShellSwapFailure.assembleFailed,
        error.message,
      );
    } finally {
      _deleteIfExists(stagingDir, ignoreErrors: true);
      if (!succeeded && cleanupOutput) {
        _deleteIfExists(req.outputDir, ignoreErrors: true);
      }
    }
  }

  String? _validate(AppleNativeShellSwapRequest req) {
    if (req.targetFile.trim().isEmpty) {
      return 'Missing targetFile for Apple native shell swap.';
    }
    if (req.flutterRoot.trim().isEmpty) {
      return 'Missing flutterRoot for Apple native shell swap.';
    }
    if (!req.target.isMacOS &&
        req.buildInfo.mode.isPrecompiled &&
        (req.sdkRoot ?? '').trim().isEmpty) {
      return 'Missing sdkRoot for precompiled ${req.target.name} assembly.';
    }
    return null;
  }

  // Deterministic per-configuration staging keeps flutter assemble's
  // .dart_tool/flutter_build hash stable across identical builds while
  // isolating flavors, dart-defines, and targets from one another.
  @visibleForTesting
  Directory stagingDirectoryFor(AppleNativeShellSwapRequest req) {
    final Map<String, String> defines = req.buildInfo.toBuildSystemEnvironment();
    final List<String> sortedKeys = defines.keys.toList()..sort();
    final List<String> sortedDartDefines = req.buildInfo.dartDefines.toList()..sort();
    final buf = StringBuffer()
      ..writeln('target=${req.target.name}')
      ..writeln('targetFile=${req.targetFile}')
      ..writeln('output=${_fs.path.normalize(req.outputDir.path)}')
      ..writeln('sdkRoot=${req.sdkRoot ?? ''}')
      ..writeln('configuration=${req.configuration ?? ''}')
      ..writeln('archs=${req.archs.join(' ')}')
      ..writeln('dartDefines=${sortedDartDefines.join('\u0000')}');
    for (final key in sortedKeys) {
      if (key != kDartDefines) {
        buf.writeln('$key=${defines[key]}');
      }
    }
    final digest = sha256.convert(utf8.encode(buf.toString())).toString();
    return req.projectDir
        .childDirectory('build')
        .childDirectory(_kStagingRootDir)
        .childDirectory('${req.target.name}_${digest.substring(0, 16)}');
  }

  List<String> _buildCommand(AppleNativeShellSwapRequest req, Directory stagingDir) {
    final Map<String, String> defines = req.buildInfo.toBuildSystemEnvironment();
    final List<String> sortedKeys = defines.keys.toList()..sort();
    final platformName = req.target.isMacOS ? 'macos' : 'ios';
    // Omit -dCodesignIdentity so flutter assemble uses its default ad-hoc
    // signature on the staged App.framework; signAndVerify re-signs
    // App.framework and the outer bundle after swap and disambiguates
    // ambiguous identities against the cached shell.
    return <String>[
      _fs.path.join(req.flutterRoot, 'bin', 'flutter'),
      'assemble',
      '--no-version-check',
      '--output=${stagingDir.path}',
      '-d$kTargetPlatform=${req.target.isMacOS ? 'darwin' : 'ios'}',
      '-d$kTargetFile=${req.targetFile}',
      for (final key in sortedKeys)
        '${_kMultiOptionDefines.contains(key) ? '--' : '-d'}$key=${defines[key]}',
      if ((req.sdkRoot ?? '').isNotEmpty) '-d$kSdkRoot=${req.sdkRoot}',
      if ((req.configuration ?? '').isNotEmpty) '-dConfiguration=${req.configuration}',
      if (req.archs.isNotEmpty)
        '-d${req.target.isMacOS ? kDarwinArchs : kIosArchs}=${req.archs.join(' ')}',
      if ((req.shorebirdTraceFile ?? '').isNotEmpty)
        '--shorebird-trace-file=${req.shorebirdTraceFile}',
      '${req.buildInfo.mode.cliName}_${platformName}_bundle_flutter_assets',
    ];
  }

  Directory? _resolveAppBundle(AppleNativeShellSwapRequest req) {
    if (!req.target.isArchive) {
      return req.outputDir;
    }
    final Directory appsDir = req.outputDir
        .childDirectory('Products')
        .childDirectory('Applications');
    if (!_isDir(appsDir.path)) {
      return null;
    }
    final String explicit = (req.appBundleName ?? '').trim();
    if (explicit.isNotEmpty) {
      if (_fs.path.basename(explicit) != explicit || explicit == '.' || explicit == '..') {
        return null;
      }
      final Directory named = appsDir.childDirectory(explicit);
      return _isDir(named.path) ? named : null;
    }
    final apps = <Directory>[
      for (final FileSystemEntity e in appsDir.listSync(followLinks: false))
        if (e is Directory && e.basename.endsWith('.app')) e,
    ];
    return apps.length == 1 ? apps.single : null;
  }

  // Flutter's build system strips .dart_tool paths from --build-outputs, but
  // writes this run's build directory basename to <outputDir>/.last_build_id
  // unconditionally, even when KernelSnapshot is cached and app.dill is untouched.
  File? _findAppDill(Directory projectDir, Directory stagingDir) {
    final File buildIdFile = stagingDir.childFile(_kLastBuildIdFile);
    if (_fs.typeSync(buildIdFile.path, followLinks: false) != FileSystemEntityType.file) {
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
    return _fs.typeSync(dill.path, followLinks: false) == FileSystemEntityType.file ? dill : null;
  }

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
