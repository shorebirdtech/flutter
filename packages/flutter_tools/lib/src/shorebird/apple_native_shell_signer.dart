// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:process/process.dart';

import '../base/file_system.dart';
import '../base/io.dart';

enum AppleShellCopyMethod { apfsClone, regularCopy }

enum AppleShellSignStatus { signed, skippedNoCodesign, failed }

enum AppleShellSignFailure {
  missingSource,
  samePath,
  copyFailed,
  missingAppFramework,
  missingIdentity,
  entitlementsFailed,
  signFrameworkFailed,
  signAppFailed,
  verifyFailed,
}

class AppleShellCopyResult {
  const AppleShellCopyResult.ok(this.method) : failure = null, detail = null;

  const AppleShellCopyResult.failed(this.failure, this.detail) : method = null;

  final AppleShellCopyMethod? method;
  final AppleShellSignFailure? failure;
  final String? detail;

  bool get isOk => failure == null;
}

class AppleShellSignResult {
  const AppleShellSignResult.signed({required this.preservedEntitlements})
    : status = AppleShellSignStatus.signed,
      failure = null,
      detail = null;

  const AppleShellSignResult.skippedNoCodesign()
    : status = AppleShellSignStatus.skippedNoCodesign,
      preservedEntitlements = false,
      failure = null,
      detail = null;

  const AppleShellSignResult.failed(this.failure, this.detail)
    : status = AppleShellSignStatus.failed,
      preservedEntitlements = false;

  final AppleShellSignStatus status;
  final bool preservedEntitlements;
  final AppleShellSignFailure? failure;
  final String? detail;

  bool get isOk => status != AppleShellSignStatus.failed;
}

/// Restores cached Apple app bundles, swaps `App.framework`, and re-signs them
/// inside-out while preserving embedded XML entitlements.
class AppleNativeShellSigner {
  const AppleNativeShellSigner({required FileSystem fileSystem, required this._processManager})
    : _fs = fileSystem;

  final FileSystem _fs;
  final ProcessManager _processManager;

  /// Returns `App.framework` inside an iOS or macOS `.app` bundle.
  Directory resolveAppFramework(Directory appBundle) {
    final Directory contents = appBundle.childDirectory('Contents');
    final base = contents.existsSync() ? contents : appBundle;
    return base.childDirectory('Frameworks').childDirectory('App.framework');
  }

  /// Restores [cachedShell] to [destination] via APFS clone (`cp -cR`),
  /// falling back to `cp -pR` when cloning is unsupported.
  AppleShellCopyResult restoreShell({
    required Directory cachedShell,
    required Directory destination,
  }) => _copyWithCloneFallback(source: cachedShell, destination: destination);

  /// Deletes the existing `App.framework` in [appBundle] before copying
  /// [newAppFramework] so assets deleted between builds are not left behind.
  AppleShellCopyResult replaceAppFramework({
    required Directory appBundle,
    required Directory newAppFramework,
  }) =>
      _copyWithCloneFallback(source: newAppFramework, destination: resolveAppFramework(appBundle));

  /// Re-signs `App.framework` then the outer [appBundle] with [identity] and
  /// checks `codesign --verify --deep --strict`.
  ///
  /// Skips signing and verification when [codesign] is `false`.
  AppleShellSignResult signAndVerify({
    required Directory appBundle,
    required bool codesign,
    String? identity,
    Directory? entitlementsSource,
  }) {
    if (!codesign) {
      return const AppleShellSignResult.skippedNoCodesign();
    }
    final String trimmedIdentity = (identity ?? '').trim();
    if (trimmedIdentity.isEmpty) {
      return const AppleShellSignResult.failed(
        AppleShellSignFailure.missingIdentity,
        'Missing codesign identity for Apple native shell.',
      );
    }
    final Directory appFramework = resolveAppFramework(appBundle);
    if (!appFramework.existsSync()) {
      return AppleShellSignResult.failed(
        AppleShellSignFailure.missingAppFramework,
        'App.framework not found at ${appFramework.path}',
      );
    }

    final Directory source = entitlementsSource ?? appBundle;
    final ProcessResult? entResult = _run(<String>[
      'codesign',
      '-d',
      '--entitlements',
      '-',
      '--xml',
      source.path,
    ]);
    if (entResult == null || entResult.exitCode != 0) {
      return AppleShellSignResult.failed(
        AppleShellSignFailure.entitlementsFailed,
        _formatError('Failed to extract entitlements from ${source.path}', entResult),
      );
    }

    final entitlementsXml = entResult.stdout as String;
    final bool hasEntitlements = entitlementsXml.trim().isNotEmpty;
    Directory? tempDir;
    try {
      File? entitlementsFile;
      if (hasEntitlements) {
        tempDir = _fs.systemTempDirectory.createTempSync('shorebird_entitlements_');
        entitlementsFile = tempDir.childFile('entitlements.plist')
          ..writeAsStringSync(entitlementsXml);
      }

      var effectiveIdentity = trimmedIdentity;
      ProcessResult? fwResult = _codesign(effectiveIdentity, appFramework.path);
      if (fwResult != null && fwResult.exitCode != 0 && _isAmbiguousIdentity(fwResult)) {
        final String? exactAuthority = _extractSigningAuthority(source);
        if (exactAuthority != null &&
            exactAuthority != effectiveIdentity &&
            _matchesRequestedIdentity(exactAuthority, trimmedIdentity)) {
          effectiveIdentity = exactAuthority;
          fwResult = _codesign(effectiveIdentity, appFramework.path);
        }
      }
      if (fwResult == null || fwResult.exitCode != 0) {
        return AppleShellSignResult.failed(
          AppleShellSignFailure.signFrameworkFailed,
          _formatError('Failed to sign ${appFramework.path}', fwResult),
        );
      }

      final ProcessResult? appResult = _codesign(
        effectiveIdentity,
        appBundle.path,
        entitlementsPath: entitlementsFile?.path,
      );
      if (appResult == null || appResult.exitCode != 0) {
        return AppleShellSignResult.failed(
          AppleShellSignFailure.signAppFailed,
          _formatError('Failed to sign ${appBundle.path}', appResult),
        );
      }

      final ProcessResult? verifyResult = _run(<String>[
        'codesign',
        '--verify',
        '--deep',
        '--strict',
        appBundle.path,
      ]);
      if (verifyResult == null || verifyResult.exitCode != 0) {
        return AppleShellSignResult.failed(
          AppleShellSignFailure.verifyFailed,
          _formatError('Failed to verify ${appBundle.path}', verifyResult),
        );
      }
      return AppleShellSignResult.signed(preservedEntitlements: hasEntitlements);
    } on FileSystemException catch (error) {
      return AppleShellSignResult.failed(AppleShellSignFailure.entitlementsFailed, error.message);
    } finally {
      _deleteIfExists(tempDir, ignoreErrors: true);
    }
  }

  ProcessResult? _codesign(String identity, String targetPath, {String? entitlementsPath}) =>
      _run(<String>[
        'codesign',
        '--force',
        '--preserve-metadata=identifier,flags,runtime',
        '--sign',
        identity,
        if (entitlementsPath != null) ...<String>['--entitlements', entitlementsPath],
        targetPath,
      ]);

  bool _isAmbiguousIdentity(ProcessResult result) =>
      '${result.stderr}\n${result.stdout}'.toLowerCase().contains('ambiguous');

  static const Map<String, String> _legacyIdentityAliases = <String, String>{
    'iPhone Developer': 'Apple Development',
    'iPhone Distribution': 'Apple Distribution',
    'Mac Developer': 'Apple Development',
    '3rd Party Mac Developer Application': 'Apple Distribution',
  };

  bool _matchesRequestedIdentity(String authority, String requestedIdentity) {
    if (authority.startsWith('-')) {
      return false;
    }
    if (authority.startsWith(requestedIdentity)) {
      return true;
    }
    final String? mapped = _legacyIdentityAliases[requestedIdentity];
    return mapped != null && authority.startsWith(mapped);
  }

  String? _extractSigningAuthority(Directory bundle) {
    final ProcessResult? info = _run(<String>['codesign', '-dvv', bundle.path]);
    if (info == null || info.exitCode != 0) {
      return null;
    }
    // codesign -dvv prints signing metadata to stderr; the first Authority=
    // line is the leaf certificate Xcode signed the cached shell with.
    final stderr = info.stderr as String;
    for (final String line in stderr.split('\n')) {
      final String trimmed = line.trim();
      if (trimmed.startsWith('Authority=')) {
        final String authority = trimmed.substring('Authority='.length).trim();
        return authority.isEmpty ? null : authority;
      }
    }
    return null;
  }

  AppleShellCopyResult _copyWithCloneFallback({
    required Directory source,
    required Directory destination,
  }) {
    final String srcPath = _fs.path.normalize(source.path);
    final String dstPath = _fs.path.normalize(destination.path);
    final FileSystemEntityType srcType = _fs.typeSync(srcPath, followLinks: false);
    if (srcType == FileSystemEntityType.notFound) {
      return AppleShellCopyResult.failed(
        AppleShellSignFailure.missingSource,
        'Source directory not found at $srcPath',
      );
    }
    if (srcType != FileSystemEntityType.directory) {
      return AppleShellCopyResult.failed(
        AppleShellSignFailure.copyFailed,
        'Source must be a directory: $srcPath',
      );
    }
    final Directory dstDir = _fs.directory(dstPath);
    try {
      final String resolvedSrc = _fs.directory(srcPath).resolveSymbolicLinksSync();
      final String resolvedDst = _resolveRealPath(dstPath);
      if (_fs.path.equals(resolvedSrc, resolvedDst) ||
          _fs.path.isWithin(resolvedSrc, resolvedDst) ||
          _fs.path.isWithin(resolvedDst, resolvedSrc)) {
        return AppleShellCopyResult.failed(
          AppleShellSignFailure.samePath,
          'Source and destination overlap: $srcPath -> $dstPath',
        );
      }
      // Remove any existing destination first so cp replaces it instead of
      // nesting source inside it or leaving deleted files behind.
      _deleteIfExists(dstDir);
      dstDir.parent.createSync(recursive: true);
    } on FileSystemException catch (error) {
      return AppleShellCopyResult.failed(AppleShellSignFailure.copyFailed, error.message);
    }

    final ProcessResult? cloneResult = _run(<String>['cp', '-cR', srcPath, dstPath]);
    if (cloneResult != null && cloneResult.exitCode == 0) {
      return const AppleShellCopyResult.ok(AppleShellCopyMethod.apfsClone);
    }

    try {
      _deleteIfExists(dstDir);
    } on FileSystemException catch (error) {
      return AppleShellCopyResult.failed(AppleShellSignFailure.copyFailed, error.message);
    }
    final ProcessResult? copyResult = _run(<String>['cp', '-pR', srcPath, dstPath]);
    if (copyResult != null && copyResult.exitCode == 0) {
      return const AppleShellCopyResult.ok(AppleShellCopyMethod.regularCopy);
    }

    _deleteIfExists(dstDir, ignoreErrors: true);
    return AppleShellCopyResult.failed(
      AppleShellSignFailure.copyFailed,
      _formatError('Failed to copy $srcPath to $dstPath', copyResult),
    );
  }

  String _resolveRealPath(String rawPath) {
    String current = _fs.path.canonicalize(rawPath);
    final tail = <String>[];
    while (!_fs.isDirectorySync(current) && !_fs.isFileSync(current)) {
      final String parent = _fs.path.dirname(current);
      if (parent == current) {
        return _fs.path.joinAll(<String>[current, ...tail.reversed]);
      }
      tail.add(_fs.path.basename(current));
      current = parent;
    }
    final FileSystemEntity entity = _fs.isFileSync(current)
        ? _fs.file(current)
        : _fs.directory(current);
    return _fs.path.joinAll(<String>[entity.resolveSymbolicLinksSync(), ...tail.reversed]);
  }

  ProcessResult? _run(List<String> command) {
    try {
      return _processManager.runSync(command);
    } on ProcessException {
      return null;
    }
  }

  void _deleteIfExists(FileSystemEntity? entity, {bool ignoreErrors = false}) {
    if (entity == null) {
      return;
    }
    try {
      final String path = _fs.path.normalize(entity.path);
      final FileSystemEntityType type = _fs.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return;
      }
      if (type == FileSystemEntityType.link) {
        _fs.link(path).deleteSync();
      } else if (type == FileSystemEntityType.directory) {
        _fs.directory(path).deleteSync(recursive: true);
      } else {
        _fs.file(path).deleteSync();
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
