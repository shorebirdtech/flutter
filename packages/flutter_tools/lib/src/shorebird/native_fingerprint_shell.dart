// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

import '../base/file_system.dart';
import 'native_fingerprint.dart';

const Set<String> _appleShellExcludedDirs = <String>{
  '_CodeSignature',
  'App.framework',
  'App.framework.dSYM',
};

const Set<String> _appleShellExcludedFiles = <String>{
  '.DS_Store',
  'CodeResources',
  'embedded.mobileprovision',
  'embedded.provisionprofile',
};

/// Computes a deterministic SHA-256 digest of the native shell portion of a
/// built artifact (`.aab`, `.apk`, `.app`, or `.xcarchive`).
///
/// For Android zip archives (`.aab` / `.apk`), reads only the Zip Central
/// Directory metadata (`crc32` and `uncompressedSize`) without decompressing
/// entry payloads, excluding Dart AOT snapshots, `flutter_assets`, signatures,
/// and non-deterministic build metadata.
///
/// For Apple bundle directories (`.app` / `.xcarchive`), walks the directory
/// tree in sorted order without following symlinks, excluding `App.framework`,
/// `App.framework.dSYM`, code signatures, provisioning profiles, and the
/// `.xcarchive` root `Info.plist` timestamp file.
///
/// Returns `null` if [artifact] does not exist or is neither a [File] nor a
/// [Directory].
String? computeArtifactShellHash(FileSystemEntity artifact) {
  if (!artifact.existsSync()) {
    return null;
  }
  if (artifact is File) {
    final Uint8List bytes = artifact.readAsBytesSync();
    return _hashZipNativeShell(bytes) ?? sha256.convert(bytes).toString();
  }
  if (artifact is Directory) {
    return _hashAppleBundleShell(artifact);
  }
  return null;
}

String? _hashZipNativeShell(Uint8List bytes) {
  final ZipDirectory directory;
  try {
    // Parse only the Zip Central Directory so large AAB/APK archives are
    // digested without decompressing any entry payloads.
    directory = ZipDirectory.read(InputStream(bytes));
  } on Object {
    return null;
  }

  final entries = <String, String>{};
  for (final ZipFileHeader header in directory.fileHeaders) {
    final String name = header.filename.replaceAll(r'\', '/');
    if (_isExcludedAndroidShellEntry(name)) {
      continue;
    }
    entries[name] = '${header.crc32 ?? 0}:${header.uncompressedSize ?? 0}';
  }
  return hashSortedEntries(entries);
}

bool _isExcludedAndroidShellEntry(String name) {
  if (name.endsWith('/')) {
    return true;
  }
  if (name.startsWith('META-INF/')) {
    return true;
  }
  if (name == 'stamp-cert-sha256' || name == 'base/root/stamp-cert-sha256') {
    return true;
  }
  if (name == 'BUNDLE-METADATA/com.android.tools/r8.json') {
    return true;
  }
  if (name.startsWith('base/assets/flutter_assets/') || name.startsWith('assets/flutter_assets/')) {
    return true;
  }
  if ((name.startsWith('base/lib/') || name.startsWith('lib/')) && name.endsWith('/libapp.so')) {
    return true;
  }
  if (name.startsWith('BUNDLE-METADATA/com.android.tools.build.debugsymbols/') &&
      name.endsWith('/libapp.so.sym')) {
    return true;
  }
  return false;
}

String _hashAppleBundleShell(Directory bundle) {
  final FileSystem fs = bundle.fileSystem;
  final isXcarchive = fs.path.extension(bundle.path).toLowerCase() == '.xcarchive';
  final entries = <String, String>{};

  walkNativeDirectory(
    root: bundle,
    current: bundle,
    fs: fs,
    excludedDirs: _appleShellExcludedDirs,
    onFile: (String relPath, File file) {
      if (_isExcludedAppleShellPath(fs, relPath, isXcarchive: isXcarchive)) {
        return;
      }
      entries[relPath] = sha256.convert(file.readAsBytesSync()).toString();
    },
    onLink: (String relPath, Link link) {
      if (_isExcludedAppleShellPath(fs, relPath, isXcarchive: isXcarchive)) {
        return;
      }
      entries[relPath] = 'SYMLINK:${link.targetSync()}';
    },
  );
  return hashSortedEntries(entries);
}

bool _isExcludedAppleShellPath(FileSystem fs, String relPath, {required bool isXcarchive}) {
  if (isXcarchive && relPath == 'Info.plist') {
    return true;
  }
  final String name = fs.path.basename(relPath);
  return _appleShellExcludedDirs.contains(name) || _appleShellExcludedFiles.contains(name);
}
