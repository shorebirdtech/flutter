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
final RegExp _kSha256Hex = RegExp(r'^[0-9a-f]{64}$');
final RegExp _kSaltHex = RegExp(r'^[0-9a-f]{32,}$');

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
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final String key;
  final Map<String, NativeShellManifestFileEntry> files;
  final String bindingMac;

  /// Generates a machine-bound SHA-256 manifest for regular files under [entryDir],
  /// bound to [machineSalt], canonical [cacheRoot], and [key].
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
    for (final FileSystemEntity entity in entryDir.listSync(recursive: true, followLinks: false)) {
      if (entity is Link) {
        throw FileSystemException('Symlinks are not allowed in cached shells', entity.path);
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
    final Map<String, NativeShellManifestFileEntry> sorted = _sortEntries(entries);
    final String mac = _bindingMac(
      currentSchemaVersion,
      _canonicalPath(cacheRoot),
      key,
      sorted,
      machineSalt,
    );
    return NativeShellManifest(
      schemaVersion: currentSchemaVersion,
      key: key,
      files: sorted,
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
    return NativeShellManifestVerification.valid(
      NativeShellManifest(
        schemaVersion: version,
        key: key,
        files: _sortEntries(parsed),
        bindingMac: mac,
      ),
    );
  }

  static NativeShellManifestVerification _verifyTree(
    FileSystem fs,
    Directory entryDir,
    NativeShellManifest manifest,
  ) {
    final seen = <String>{};
    try {
      for (final FileSystemEntity entity in entryDir.listSync(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is Link) {
          return _fail(NativeShellManifestFailure.symlinkDetected, 'Symlink at ${entity.path}.');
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
        path == kNativeShellManifestFileName ||
        path.startsWith('/') ||
        path.endsWith('/') ||
        path.contains(r'\') ||
        path.contains('\x00')) {
      return false;
    }
    return path.split('/').every((String s) => s.isNotEmpty && s != '.' && s != '..');
  }

  static Map<String, NativeShellManifestFileEntry> _sortEntries(
    Map<String, NativeShellManifestFileEntry> entries,
  ) {
    final List<String> keys = entries.keys.toList()..sort();
    return <String, NativeShellManifestFileEntry>{for (final String k in keys) k: entries[k]!};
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
