// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' show pid;
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';

import '../base/file_system.dart';

const String kNativeShellManifestFileName = 'manifest.json';
const String kNativeCacheMachineSaltFileName = '.native_cache_machine_id';
const int _kHashChunkBytes = 64 * 1024;
const int _kSaltByteLength = 32;
const int _kMaxSymlinkHops = 40;
final RegExp _kSha256Hex = RegExp(r'^[0-9a-f]{64}$');
final RegExp _kSaltHex = RegExp(r'^[0-9a-f]{32,}$');
final RegExp _kWindowsDrivePrefix = RegExp(r'^[a-zA-Z]:');

enum NativeShellManifestFailure {
  missingManifest,
  symlinkDetected,
  invalidJson,
  unsupportedSchemaVersion,
  bindingMismatch,
  missingFile,
  rogueFile,
  fileSizeMismatch,
  fileDigestMismatch,
  invalidPath,
  ioError,
}

class NativeShellManifestFileEntry {
  const NativeShellManifestFileEntry({required this.sizeBytes, required this.sha256Hex});
  final int sizeBytes;
  final String sha256Hex;
}

class NativeShellManifestVerification {
  const NativeShellManifestVerification.valid(this.manifest)
    : isValid = true,
      failure = null,
      detail = null;
  const NativeShellManifestVerification.invalid(this.failure, this.detail)
    : isValid = false,
      manifest = null;

  final bool isValid;
  final NativeShellManifest? manifest;
  final NativeShellManifestFailure? failure;
  final String? detail;
}

class NativeShellManifest {
  const NativeShellManifest({
    required this.schemaVersion,
    required this.key,
    required this.files,
    required this.bindingMac,
    this.symlinks = const <String, String>{},
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final String key;
  final Map<String, NativeShellManifestFileEntry> files;
  final Map<String, String> symlinks;
  final String bindingMac;

  /// Generates a machine-bound SHA-256 manifest for regular files and safe
  /// internal relative symlinks under [entryDir], bound to [machineSalt],
  /// canonical [cacheRoot], and [key].
  static NativeShellManifest generate({
    required Directory entryDir,
    required Directory cacheRoot,
    required String machineSalt,
    required String key,
  }) {
    if (machineSalt.isEmpty) {
      throw ArgumentError.value(machineSalt, 'machineSalt', 'must not be empty');
    }
    if (key.isEmpty || !_isSafeKey(key)) {
      throw ArgumentError.value(key, 'key', 'must be a single safe path segment');
    }
    final FileSystem fs = entryDir.fileSystem;
    if (fs.typeSync(entryDir.path, followLinks: false) != FileSystemEntityType.directory) {
      throw FileSystemException('Entry directory must be a real directory', entryDir.path);
    }
    final entries = <String, NativeShellManifestFileEntry>{};
    final symlinks = <String, String>{};
    final seenLowercaseSymlinks = <String>{};
    final String canonicalEntryDir = _canonicalPath(entryDir);
    for (final FileSystemEntity entity in entryDir.listSync(recursive: true, followLinks: false)) {
      if (entity is Link) {
        final String rel = _relPosix(fs, entryDir.path, entity.path);
        if (!_isValidRelPath(rel)) {
          throw FileSystemException('Invalid symlink path in cached shell', entity.path);
        }
        if (!seenLowercaseSymlinks.add(rel.toLowerCase())) {
          throw FileSystemException('Case-colliding symlink path in cached shell', entity.path);
        }
        final String target = entity.targetSync();
        if (!_isSafeInternalSymlinkTarget(rel, target)) {
          throw FileSystemException('Unsafe symlink target in cached shell: $target', entity.path);
        }
        if (!_isResolvedSymlinkWithinEntryDir(fs, canonicalEntryDir, rel, entity)) {
          throw FileSystemException('Symlink resolves outside cached shell: $target', entity.path);
        }
        symlinks[rel] = target;
        continue;
      }
      if (entity is Directory) {
        continue;
      }
      if (entity is! File) {
        throw FileSystemException('Unsupported filesystem entry in cached shell', entity.path);
      }
      final String rel = _relPosix(fs, entryDir.path, entity.path);
      if (rel == kNativeShellManifestFileName) {
        continue;
      }
      if (!_isValidRelPath(rel)) {
        throw FileSystemException('Invalid relative path in cached shell', entity.path);
      }
      entries[rel] = _hashFile(entity);
    }
    if (!_areSafeInternalSymlinks(symlinks)) {
      throw FileSystemException('Unsafe symlink chain in cached shell', entryDir.path);
    }
    final Map<String, NativeShellManifestFileEntry> sorted = _sortEntries(entries);
    final Map<String, String> sortedSymlinks = _sortSymlinks(symlinks);
    final String mac = _bindingMac(
      currentSchemaVersion,
      _canonicalPath(cacheRoot),
      key,
      sorted,
      sortedSymlinks,
      machineSalt,
    );
    return NativeShellManifest(
      schemaVersion: currentSchemaVersion,
      key: key,
      files: sorted,
      symlinks: sortedSymlinks,
      bindingMac: mac,
    );
  }

  /// Writes this manifest as JSON to [entryDir]/manifest.json.
  void writeTo(Directory entryDir) {
    final payload = <String, Object>{
      'schemaVersion': schemaVersion,
      'key': key,
      'bindingMac': bindingMac,
      'files': <String, Object>{
        for (final MapEntry<String, NativeShellManifestFileEntry> e in files.entries)
          e.key: <String, Object>{'size': e.value.sizeBytes, 'sha256': e.value.sha256Hex},
      },
      if (symlinks.isNotEmpty) 'symlinks': symlinks,
    };
    entryDir
        .childFile(kNativeShellManifestFileName)
        .writeAsStringSync(jsonEncode(payload), flush: true);
  }

  /// Verifies [entryDir] against its manifest, canonical [cacheRoot], and [machineSalt].
  static NativeShellManifestVerification verify({
    required Directory entryDir,
    required Directory cacheRoot,
    required String machineSalt,
    String? key,
  }) {
    if (machineSalt.isEmpty) {
      return _fail(NativeShellManifestFailure.bindingMismatch, 'Machine salt is empty.');
    }
    final FileSystem fs = entryDir.fileSystem;
    final FileSystemEntityType entryType = fs.typeSync(entryDir.path, followLinks: false);
    if (entryType == FileSystemEntityType.link) {
      return _fail(NativeShellManifestFailure.symlinkDetected, 'Cache entry root is a symlink.');
    }
    if (entryType != FileSystemEntityType.directory) {
      return _fail(NativeShellManifestFailure.ioError, 'Cache entry directory does not exist.');
    }
    final String canonicalRoot;
    final String canonicalParent;
    try {
      canonicalRoot = _canonicalPath(cacheRoot);
      canonicalParent = _canonicalPath(entryDir.parent);
    } on FileSystemException catch (e) {
      return _fail(NativeShellManifestFailure.ioError, 'Failed to canonicalize cache root: $e');
    }
    if (canonicalParent != canonicalRoot) {
      return _fail(NativeShellManifestFailure.bindingMismatch, 'Entry outside canonical root.');
    }
    final File manifestFile = entryDir.childFile(kNativeShellManifestFileName);
    final FileSystemEntityType manifestType = fs.typeSync(manifestFile.path, followLinks: false);
    if (manifestType == FileSystemEntityType.link) {
      return _fail(NativeShellManifestFailure.symlinkDetected, 'Manifest file is a symlink.');
    }
    if (manifestType != FileSystemEntityType.file) {
      return _fail(NativeShellManifestFailure.missingManifest, 'Manifest file is missing.');
    }
    final NativeShellManifestVerification parsed = _parseManifest(manifestFile);
    if (!parsed.isValid) {
      return parsed;
    }
    final NativeShellManifest manifest = parsed.manifest!;
    if (manifest.key != (key ?? fs.path.basename(entryDir.path))) {
      return _fail(NativeShellManifestFailure.bindingMismatch, 'Manifest key mismatch.');
    }
    final String expectedMac = _bindingMac(
      manifest.schemaVersion,
      canonicalRoot,
      manifest.key,
      manifest.files,
      manifest.symlinks,
      machineSalt,
    );
    if (!_constantTimeEquals(expectedMac, manifest.bindingMac)) {
      return _fail(NativeShellManifestFailure.bindingMismatch, 'Binding MAC mismatch.');
    }
    return _verifyTree(fs, entryDir, manifest);
  }

  /// Loads an existing machine salt from [saltFile], or creates a 256-bit random hex salt.
  static String loadOrCreateMachineSalt(File saltFile, {Random? random}) {
    if (saltFile.fileSystem.typeSync(saltFile.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw FileSystemException('Machine salt file must not be a symlink', saltFile.path);
    }
    final String? existing = readMachineSalt(saltFile);
    if (existing != null) {
      return existing;
    }
    saltFile.parent.createSync(recursive: true);
    final Random rng = random ?? Random.secure();
    final bytes = Uint8List(_kSaltByteLength);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = rng.nextInt(256);
    }
    final String salt = hex.encode(bytes);
    final File tmp = saltFile.parent.childFile(
      '${saltFile.basename}.tmp.$pid.${rng.nextInt(1 << 30)}',
    );
    tmp.writeAsStringSync('$salt\n', flush: true);
    tmp.renameSync(saltFile.path);
    return salt;
  }

  /// Reads an existing machine salt from [saltFile], or null if missing, symlinked, or invalid.
  static String? readMachineSalt(File saltFile) {
    if (saltFile.fileSystem.typeSync(saltFile.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    try {
      final String value = saltFile.readAsStringSync().trim();
      return _kSaltHex.hasMatch(value) ? value : null;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static NativeShellManifestVerification _parseManifest(File file) {
    final Object? decoded;
    try {
      decoded = jsonDecode(file.readAsStringSync());
    } on FileSystemException catch (e) {
      return _fail(NativeShellManifestFailure.ioError, '$e');
    } on FormatException catch (e) {
      return _fail(NativeShellManifestFailure.invalidJson, '$e');
    }
    if (decoded is! Map<String, Object?>) {
      return _fail(NativeShellManifestFailure.invalidJson, 'Manifest root must be a JSON object.');
    }
    final Object? version = decoded['schemaVersion'];
    if (version is! int) {
      return _fail(NativeShellManifestFailure.invalidJson, 'Missing integer schemaVersion.');
    }
    if (version != currentSchemaVersion) {
      return _fail(NativeShellManifestFailure.unsupportedSchemaVersion, 'Version $version.');
    }
    final Object? key = decoded['key'];
    final Object? mac = decoded['bindingMac'];
    final Object? rawFiles = decoded['files'];
    if (key is! String ||
        key.isEmpty ||
        !_isSafeKey(key) ||
        mac is! String ||
        !_kSha256Hex.hasMatch(mac) ||
        rawFiles is! Map<String, Object?>) {
      return _fail(NativeShellManifestFailure.invalidJson, 'Manifest missing required fields.');
    }
    final parsed = <String, NativeShellManifestFileEntry>{};
    for (final MapEntry<String, Object?> entry in rawFiles.entries) {
      if (!_isValidRelPath(entry.key)) {
        return _fail(NativeShellManifestFailure.invalidPath, 'Invalid path: ${entry.key}');
      }
      final Object? v = entry.value;
      if (v is! Map<String, Object?>) {
        return _fail(NativeShellManifestFailure.invalidJson, 'File entry must be an object.');
      }
      final Object? size = v['size'];
      final Object? digest = v['sha256'];
      if (size is! int || size < 0 || digest is! String || !_kSha256Hex.hasMatch(digest)) {
        return _fail(NativeShellManifestFailure.invalidJson, 'Invalid size or sha256.');
      }
      parsed[entry.key] = NativeShellManifestFileEntry(sizeBytes: size, sha256Hex: digest);
    }
    final parsedSymlinks = <String, String>{};
    final Object? rawSymlinks = decoded['symlinks'];
    if (rawSymlinks != null) {
      if (rawSymlinks is! Map<String, Object?>) {
        return _fail(NativeShellManifestFailure.invalidJson, 'Symlinks field must be an object.');
      }
      final seenLowercaseSymlinks = <String>{};
      for (final MapEntry<String, Object?> entry in rawSymlinks.entries) {
        if (!_isValidRelPath(entry.key) ||
            parsed.containsKey(entry.key) ||
            !seenLowercaseSymlinks.add(entry.key.toLowerCase())) {
          return _fail(
            NativeShellManifestFailure.invalidPath,
            'Invalid symlink path: ${entry.key}',
          );
        }
        final Object? target = entry.value;
        if (target is! String || !_isSafeInternalSymlinkTarget(entry.key, target)) {
          return _fail(
            NativeShellManifestFailure.symlinkDetected,
            'Unsafe symlink target for ${entry.key}.',
          );
        }
        parsedSymlinks[entry.key] = target;
      }
      if (!_areSafeInternalSymlinks(parsedSymlinks)) {
        return _fail(
          NativeShellManifestFailure.symlinkDetected,
          'Unsafe symlink chain in manifest.',
        );
      }
    }
    return NativeShellManifestVerification.valid(
      NativeShellManifest(
        schemaVersion: version,
        key: key,
        files: _sortEntries(parsed),
        symlinks: _sortSymlinks(parsedSymlinks),
        bindingMac: mac,
      ),
    );
  }

  static NativeShellManifestVerification _verifyTree(
    FileSystem fs,
    Directory entryDir,
    NativeShellManifest manifest,
  ) {
    if (!_areSafeInternalSymlinks(manifest.symlinks)) {
      return _fail(NativeShellManifestFailure.symlinkDetected, 'Unsafe symlink chain in manifest.');
    }
    final seen = <String>{};
    final seenSymlinks = <String>{};
    try {
      final String canonicalEntryDir = _canonicalPath(entryDir);
      for (final FileSystemEntity entity in entryDir.listSync(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is Link) {
          final String rel = _relPosix(fs, entryDir.path, entity.path);
          if (rel.toLowerCase() == kNativeShellManifestFileName.toLowerCase()) {
            return _fail(NativeShellManifestFailure.symlinkDetected, 'Manifest file is a symlink.');
          }
          final String? expectedTarget = manifest.symlinks[rel];
          if (expectedTarget == null) {
            return _fail(NativeShellManifestFailure.symlinkDetected, 'Symlink at ${entity.path}.');
          }
          final String actualTarget = entity.targetSync();
          if (actualTarget != expectedTarget || !_isSafeInternalSymlinkTarget(rel, actualTarget)) {
            return _fail(
              NativeShellManifestFailure.symlinkDetected,
              'Symlink target mismatch at $rel.',
            );
          }
          if (!_isResolvedSymlinkWithinEntryDir(fs, canonicalEntryDir, rel, entity)) {
            return _fail(
              NativeShellManifestFailure.symlinkDetected,
              'Symlink resolves outside cached shell at $rel.',
            );
          }
          seenSymlinks.add(rel);
          continue;
        }
        if (entity is Directory) {
          continue;
        }
        if (entity is! File) {
          return _fail(NativeShellManifestFailure.ioError, 'Unsupported entity ${entity.path}.');
        }
        final String rel = _relPosix(fs, entryDir.path, entity.path);
        if (rel == kNativeShellManifestFileName) {
          continue;
        }
        final NativeShellManifestFileEntry? expected = manifest.files[rel];
        if (expected == null) {
          return _fail(NativeShellManifestFailure.rogueFile, 'Unexpected file: $rel');
        }
        seen.add(rel);
        final NativeShellManifestFileEntry actual = _hashFile(entity);
        if (actual.sizeBytes != expected.sizeBytes) {
          return _fail(NativeShellManifestFailure.fileSizeMismatch, 'Size mismatch: $rel');
        }
        if (actual.sha256Hex != expected.sha256Hex) {
          return _fail(NativeShellManifestFailure.fileDigestMismatch, 'SHA-256 mismatch: $rel');
        }
      }
    } on FileSystemException catch (e) {
      return _fail(NativeShellManifestFailure.ioError, '$e');
    }
    if (seen.length != manifest.files.length) {
      final String missing = manifest.files.keys.firstWhere((String p) => !seen.contains(p));
      return _fail(NativeShellManifestFailure.missingFile, 'Missing cached file: $missing');
    }
    if (seenSymlinks.length != manifest.symlinks.length) {
      final String missing = manifest.symlinks.keys.firstWhere(
        (String p) => !seenSymlinks.contains(p),
      );
      return _fail(NativeShellManifestFailure.missingFile, 'Missing cached symlink: $missing');
    }
    return NativeShellManifestVerification.valid(manifest);
  }

  static NativeShellManifestVerification _fail(NativeShellManifestFailure failure, String detail) =>
      NativeShellManifestVerification.invalid(failure, detail);

  static NativeShellManifestFileEntry _hashFile(File file) {
    final output = AccumulatorSink<Digest>();
    final ByteConversionSink input = sha256.startChunkedConversion(output);
    final buffer = Uint8List(_kHashChunkBytes);
    var total = 0;
    final RandomAccessFile raf = file.openSync();
    try {
      for (int read = raf.readIntoSync(buffer); read > 0; read = raf.readIntoSync(buffer)) {
        total += read;
        input.addSlice(buffer, 0, read, false);
      }
    } finally {
      raf.closeSync();
    }
    input.close();
    return NativeShellManifestFileEntry(
      sizeBytes: total,
      sha256Hex: output.events.single.toString(),
    );
  }

  static String _bindingMac(
    int schemaVersion,
    String canonicalRoot,
    String key,
    Map<String, NativeShellManifestFileEntry> files,
    Map<String, String> symlinks,
    String machineSalt,
  ) {
    final payload = <Object>[
      schemaVersion,
      canonicalRoot,
      key,
      <List<Object>>[
        for (final MapEntry<String, NativeShellManifestFileEntry> e in files.entries)
          <Object>[e.key, e.value.sizeBytes, e.value.sha256Hex],
      ],
      if (symlinks.isNotEmpty)
        <List<Object>>[
          for (final MapEntry<String, String> e in symlinks.entries) <Object>[e.key, e.value],
        ],
    ];
    return Hmac(
      sha256,
      utf8.encode(machineSalt),
    ).convert(utf8.encode(jsonEncode(payload))).toString();
  }

  static String _canonicalPath(Directory dir) =>
      dir.fileSystem.path.canonicalize(dir.resolveSymbolicLinksSync());

  static String _relPosix(FileSystem fs, String rootPath, String entityPath) =>
      fs.path.split(fs.path.relative(entityPath, from: rootPath)).join('/');

  static bool _isSafeKey(String key) =>
      key != '.' &&
      key != '..' &&
      !key.contains('/') &&
      !key.contains(r'\') &&
      !key.contains('\x00');

  static bool _isValidRelPath(String path) {
    if (path.isEmpty ||
        path.toLowerCase() == kNativeShellManifestFileName.toLowerCase() ||
        path.startsWith('/') ||
        path.endsWith('/') ||
        path.contains(r'\') ||
        path.contains('\x00')) {
      return false;
    }
    return path.split('/').every((String s) => s.isNotEmpty && s != '.' && s != '..');
  }

  static bool _isSafeSymlinkTargetSyntax(String target) =>
      target.isNotEmpty &&
      !target.startsWith('/') &&
      !target.contains(r'\') &&
      !target.contains('\x00') &&
      !_kWindowsDrivePrefix.hasMatch(target);

  static bool _isSafeInternalSymlinkTarget(String relPosix, String target) =>
      _resolveSymlinkTarget(relPosix, target, const <String, String>{});

  static bool _areSafeInternalSymlinks(Map<String, String> symlinks) {
    final normalized = <String, String>{};
    for (final MapEntry<String, String> entry in symlinks.entries) {
      final String lowerKey = entry.key.toLowerCase();
      if (normalized.containsKey(lowerKey)) {
        return false;
      }
      normalized[lowerKey] = entry.value;
    }
    for (final MapEntry<String, String> entry in symlinks.entries) {
      if (!_resolveSymlinkTarget(entry.key, entry.value, normalized)) {
        return false;
      }
    }
    return true;
  }

  static bool _resolveSymlinkTarget(
    String relPosix,
    String target,
    Map<String, String> normalizedSymlinks,
  ) {
    if (!_isSafeSymlinkTargetSyntax(target)) {
      return false;
    }
    final List<String> parentParts = relPosix.split('/')..removeLast();
    if (parentParts.isEmpty) {
      return false;
    }
    final resolved = <String>[];
    final pending = <String>[...target.split('/').reversed, ...parentParts.reversed];
    var hops = 0;
    while (pending.isNotEmpty) {
      final String segment = pending.removeLast();
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        if (resolved.length <= 1) {
          return false;
        }
        resolved.removeLast();
        continue;
      }
      resolved.add(segment);
      final String? linkTarget = normalizedSymlinks[resolved.join('/').toLowerCase()];
      if (linkTarget != null) {
        hops++;
        if (hops > _kMaxSymlinkHops || !_isSafeSymlinkTargetSyntax(linkTarget)) {
          return false;
        }
        resolved.removeLast();
        pending.addAll(linkTarget.split('/').reversed);
      }
    }
    if (resolved.isEmpty) {
      return false;
    }
    return resolved.join('/').toLowerCase() != kNativeShellManifestFileName.toLowerCase();
  }

  static bool _isResolvedSymlinkWithinEntryDir(
    FileSystem fs,
    String canonicalEntryDir,
    String relPosix,
    Link link,
  ) {
    final int slash = relPosix.indexOf('/');
    if (slash <= 0) {
      return false;
    }
    if (fs.typeSync(link.path) == FileSystemEntityType.notFound) {
      return true;
    }
    final String topLevelDir = fs.path.canonicalize(
      fs.path.join(canonicalEntryDir, relPosix.substring(0, slash)),
    );
    final String resolvedTarget = fs.path.canonicalize(link.resolveSymbolicLinksSync());
    if (!fs.path.isWithin(topLevelDir, resolvedTarget) && resolvedTarget != topLevelDir) {
      return false;
    }
    return _relPosix(fs, canonicalEntryDir, resolvedTarget).toLowerCase() !=
        kNativeShellManifestFileName.toLowerCase();
  }

  static Map<String, NativeShellManifestFileEntry> _sortEntries(
    Map<String, NativeShellManifestFileEntry> entries,
  ) {
    final List<String> keys = entries.keys.toList()..sort();
    return <String, NativeShellManifestFileEntry>{for (final String k in keys) k: entries[k]!};
  }

  static Map<String, String> _sortSymlinks(Map<String, String> symlinks) {
    final List<String> keys = symlinks.keys.toList()..sort();
    return <String, String>{for (final String k in keys) k: symlinks[k]!};
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
