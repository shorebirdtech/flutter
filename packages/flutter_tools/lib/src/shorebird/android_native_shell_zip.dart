// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

import '../base/file_system.dart';
import '../base/io.dart';
import 'native_fingerprint.dart';

const int _lfhSignature = 0x04034b50;
const int _cdSignature = 0x02014b50;
const int _eocdSignature = 0x06054b50;
const int _lfhFixedSize = 30;
const int _cdFixedSize = 46;
const int _eocdFixedSize = 22;
const int _maxEocdSearch = _eocdFixedSize + 0xffff;

const int _methodStored = 0;
const int _methodDeflated = 8;
const int _flagDataDescriptor = 0x0008;
const int _flagUtf8 = 0x0800;
const int _zipVersion = 20;
const int _dosDate1980 = 0x0021; // 1980-01-01, matching Gradle reproducible archives.
const int _uint16Max = 0xffff;
const int _uint32Max = 0xffffffff;
const int _copyBufferSize = 64 * 1024;

const String _debugSymbolsPrefix = 'BUNDLE-METADATA/com.android.tools.build.debugsymbols/';

/// Container layout for an Android native shell archive.
enum AndroidArchiveFormat {
  aab,
  apk;

  String get libPrefix => this == aab ? 'base/lib/' : 'lib/';
  String get assetsPrefix => this == aab ? 'base/assets/flutter_assets/' : 'assets/flutter_assets/';
}

/// Summary of entries processed by [rewriteAndroidNativeShellZip].
class AndroidNativeShellZipResult {
  const AndroidNativeShellZipResult({
    required this.copiedEntries,
    required this.strippedEntries,
    required this.writtenEntries,
  });

  final int copiedEntries;
  final int strippedEntries;
  final int writtenEntries;
}

/// Rewrites [sourceArchive] into [outputFile], stream-copying untouched entries
/// verbatim without decompressing or re-deflating.
///
/// Strips JAR v1 signature entries under `META-INF/`, `stamp-cert-sha256` (and
/// `base/root/stamp-cert-sha256` for AABs), any trailing APK Signing Block
/// between entries and the central directory, stale `flutter_assets/`, and
/// previous `libapp.so` entries. Writes [libAppByAbi] stored uncompressed for
/// APKs (for `zipalign -p 4`) and deflated for AABs, along with all files in
/// [flutterAssetsDirectory]. Preserves uncompressed storage for existing
/// non-empty stored `flutter_assets` and entries matching [noCompress]. Keeps
/// existing `libapp.so.sym` entries unless replaced in [libAppSymbolsByAbi].
AndroidNativeShellZipResult rewriteAndroidNativeShellZip({
  required File sourceArchive,
  required File outputFile,
  required AndroidArchiveFormat format,
  required Map<String, File> libAppByAbi,
  required Directory flutterAssetsDirectory,
  Map<String, File> libAppSymbolsByAbi = const <String, File>{},
  Set<String> noCompress = const <String>{},
}) {
  if (format == AndroidArchiveFormat.apk && libAppSymbolsByAbi.isNotEmpty) {
    throw ArgumentError('libAppSymbolsByAbi is only supported for AAB archives.');
  }
  final List<String> sortedAbis = libAppByAbi.keys.toList()..sort();
  final List<String> sortedSymbolAbis = libAppSymbolsByAbi.keys.toList()..sort();
  sortedAbis.forEach(_validateAbi);
  sortedSymbolAbis.forEach(_validateAbi);
  if (!flutterAssetsDirectory.existsSync()) {
    throw FileSystemException(
      'flutter_assets directory does not exist',
      flutterAssetsDirectory.path,
    );
  }

  outputFile.parent.createSync(recursive: true);
  final File tempFile = outputFile.parent.childFile('${outputFile.basename}.tmp.$pid');
  final buffer = Uint8List(_copyBufferSize);
  final cdRecords = <Uint8List>[];
  var copied = 0;
  var stripped = 0;
  var written = 0;
  var writeOffset = 0;
  var succeeded = false;

  final noCompressLower = <String>{
    for (final String s in noCompress)
      if (s.isNotEmpty) s.toLowerCase(),
  };
  final storedAssets = <String>{};
  final RandomAccessFile input = sourceArchive.openSync();
  RandomAccessFile? output;
  try {
    final int fileLength = input.lengthSync();
    final ({int cdOffset, List<_CdEntry> entries}) cd = _readCentralDirectory(input, fileLength);
    if (sortedAbis.isNotEmpty) {
      final shellAbis = <String>{
        for (final _CdEntry entry in cd.entries)
          if (_libAbiFor(entry.name, format, 'libflutter.so') case final String abi) abi,
      };
      if (shellAbis.isEmpty ||
          shellAbis.length != sortedAbis.length ||
          !shellAbis.containsAll(sortedAbis)) {
        final List<String> sortedShellAbis = shellAbis.toList()..sort();
        throw FormatException(
          'Cached shell libflutter.so ABIs (${sortedShellAbis.join(', ')}) '
          'do not match requested ABIs (${sortedAbis.join(', ')}).',
        );
      }
    }
    final RandomAccessFile out = output = tempFile.openSync(mode: FileMode.writeOnly);

    void record(Uint8List header, {required bool isWritten}) {
      writeOffset = out.positionSync();
      _ensureUint32(writeOffset, 'output archive offset');
      cdRecords.add(header);
      if (isWritten) {
        written++;
      } else {
        copied++;
      }
    }

    for (final _CdEntry entry in cd.entries) {
      if (_isStrippedEntry(entry.name, format, libAppSymbolsByAbi)) {
        if (entry.method == _methodStored &&
            entry.uncompressedSize > 0 &&
            entry.name.startsWith(format.assetsPrefix)) {
          storedAssets.add(entry.name);
        }
        stripped++;
        continue;
      }
      record(
        _copyEntryVerbatim(input, out, entry, cd.cdOffset, writeOffset, buffer),
        isWritten: false,
      );
    }

    for (final abi in sortedAbis) {
      final entryName = '${format.libPrefix}$abi/libapp.so';
      final File file = libAppByAbi[abi]!;
      record(
        format == AndroidArchiveFormat.apk
            ? _writeStoredFile(out, entryName, file, writeOffset, buffer)
            : _writeDeflatedFile(out, entryName, file, writeOffset),
        isWritten: true,
      );
    }

    walkNativeDirectory(
      root: flutterAssetsDirectory,
      current: flutterAssetsDirectory,
      fs: flutterAssetsDirectory.fileSystem,
      excludedDirs: const <String>{},
      onFile: (String relPath, File file) {
        final entryName = '${format.assetsPrefix}$relPath';
        final bool store = _shouldStoreAsset(entryName, relPath, storedAssets, noCompressLower);
        record(
          store
              ? _writeStoredFile(out, entryName, file, writeOffset, buffer)
              : _writeDeflatedFile(out, entryName, file, writeOffset),
          isWritten: true,
        );
      },
      onLink: (String relPath, Link link) {
        throw FileSystemException('Symlink not allowed in flutter_assets', link.path);
      },
    );

    for (final abi in sortedSymbolAbis) {
      final sym = '$_debugSymbolsPrefix$abi/libapp.so.sym';
      record(_writeDeflatedFile(out, sym, libAppSymbolsByAbi[abi]!, writeOffset), isWritten: true);
    }

    _writeCentralDirectoryAndEocd(out, cdRecords, writeOffset);
    succeeded = true;
  } finally {
    input.closeSync();
    output?.closeSync();
    if (!succeeded && tempFile.existsSync()) {
      tempFile.deleteSync();
    }
  }

  if (outputFile.existsSync()) {
    outputFile.deleteSync();
  }
  tempFile.renameSync(outputFile.path);
  return AndroidNativeShellZipResult(
    copiedEntries: copied,
    strippedEntries: stripped,
    writtenEntries: written,
  );
}

void _validateAbi(String abi) {
  if (abi.isEmpty || abi == '.' || abi == '..' || abi.contains('/') || abi.contains(r'\')) {
    throw ArgumentError.value(abi, 'abi', 'Invalid Android ABI name.');
  }
}

bool _shouldStoreAsset(String entryName, String relPath, Set<String> stored, Set<String> rules) {
  final String lower = relPath.toLowerCase();
  return stored.contains(entryName) ||
      rules.contains(lower) ||
      rules.any((String s) => lower.endsWith(s.startsWith('.') ? s : '.$s'));
}

String _validateEntryName(String name) {
  final String trimmed = name.endsWith('/') ? name.substring(0, name.length - 1) : name;
  if (trimmed.isEmpty ||
      name.startsWith('/') ||
      name.contains(r'\') ||
      name.contains('\x00') ||
      trimmed.split('/').any((String s) => s.isEmpty || s == '.' || s == '..')) {
    throw FormatException('Invalid or non-normalized ZIP entry path: $name.');
  }
  return trimmed;
}

bool _isStrippedEntry(
  String name,
  AndroidArchiveFormat format,
  Map<String, File> replacementSymbols,
) {
  if (_isMetaInfSignature(name) ||
      name == 'stamp-cert-sha256' ||
      (format == AndroidArchiveFormat.aab && name == 'base/root/stamp-cert-sha256')) {
    return true;
  }
  if (name.startsWith(format.assetsPrefix) ||
      name == format.assetsPrefix.substring(0, format.assetsPrefix.length - 1)) {
    return true;
  }
  if (_libAbiFor(name, format, 'libapp.so') != null) {
    return true;
  }
  if (format == AndroidArchiveFormat.aab &&
      name.startsWith(_debugSymbolsPrefix) &&
      name.endsWith('/libapp.so.sym')) {
    final String rest = name.substring(_debugSymbolsPrefix.length);
    final int slash = rest.indexOf('/');
    if (slash > 0 && slash == rest.length - '/libapp.so.sym'.length) {
      final String abi = rest.substring(0, slash);
      return replacementSymbols.containsKey(abi);
    }
  }
  return false;
}

String? _libAbiFor(String name, AndroidArchiveFormat format, String libraryFileName) {
  final suffix = '/$libraryFileName';
  if (!name.startsWith(format.libPrefix) || !name.endsWith(suffix)) {
    return null;
  }
  final String rest = name.substring(format.libPrefix.length);
  final int slash = rest.indexOf('/');
  if (slash <= 0 || slash != rest.length - suffix.length) {
    return null;
  }
  return rest.substring(0, slash);
}

bool _isMetaInfSignature(String name) {
  if (!name.startsWith('META-INF/')) {
    return false;
  }
  final String file = name.substring('META-INF/'.length);
  if (file.isEmpty || file.contains('/')) {
    return false;
  }
  final String upper = file.toUpperCase();
  return upper == 'MANIFEST.MF' ||
      upper.startsWith('SIG-') ||
      upper.endsWith('.SF') ||
      upper.endsWith('.RSA') ||
      upper.endsWith('.DSA') ||
      upper.endsWith('.EC');
}

class _CdEntry {
  const _CdEntry(
    this.name,
    this.flags,
    this.method,
    this.crc32,
    this.compressedSize,
    this.uncompressedSize,
    this.localHeaderOffset,
    this.rawHeader,
  );

  final String name;
  final int flags, method, crc32, compressedSize, uncompressedSize, localHeaderOffset;
  final Uint8List rawHeader;
}

({int cdOffset, List<_CdEntry> entries}) _readCentralDirectory(
  RandomAccessFile input,
  int fileLength,
) {
  if (fileLength < _eocdFixedSize) {
    throw const FormatException('Archive is too small to be a valid ZIP file.');
  }
  final int searchLen = fileLength < _maxEocdSearch ? fileLength : _maxEocdSearch;
  input.setPositionSync(fileLength - searchLen);
  final Uint8List tail = _readExact(input, searchLen);
  final tailView = ByteData.sublistView(tail);

  var eocdIndex = -1;
  for (int i = searchLen - _eocdFixedSize; i >= 0; i--) {
    if (tailView.getUint32(i, Endian.little) == _eocdSignature &&
        tailView.getUint16(i + 20, Endian.little) == searchLen - (i + _eocdFixedSize)) {
      eocdIndex = i;
      break;
    }
  }
  if (eocdIndex < 0) {
    throw const FormatException('Could not find ZIP End of Central Directory record.');
  }

  final int diskNum = tailView.getUint16(eocdIndex + 4, Endian.little);
  final int cdDisk = tailView.getUint16(eocdIndex + 6, Endian.little);
  final int diskEntries = tailView.getUint16(eocdIndex + 8, Endian.little);
  final int totalEntries = tailView.getUint16(eocdIndex + 10, Endian.little);
  final int cdSize = tailView.getUint32(eocdIndex + 12, Endian.little);
  final int cdOffset = tailView.getUint32(eocdIndex + 16, Endian.little);

  if (diskEntries == _uint16Max ||
      totalEntries == _uint16Max ||
      cdSize == _uint32Max ||
      cdOffset == _uint32Max) {
    throw const FormatException('Zip64 archives are not supported.');
  }
  if (diskNum != 0 || cdDisk != 0 || diskEntries != totalEntries) {
    throw const FormatException('Multi-disk ZIP archives are not supported.');
  }
  if (cdOffset + cdSize > fileLength - searchLen + eocdIndex) {
    throw const FormatException('ZIP Central Directory extends past end of file.');
  }

  input.setPositionSync(cdOffset);
  final Uint8List cdBytes = _readExact(input, cdSize);
  final cdView = ByteData.sublistView(cdBytes);
  final entries = <_CdEntry>[];
  final seenNames = <String>{};
  var pos = 0;

  for (var i = 0; i < totalEntries; i++) {
    if (pos + _cdFixedSize > cdSize || cdView.getUint32(pos, Endian.little) != _cdSignature) {
      throw const FormatException('Invalid ZIP Central Directory entry header.');
    }
    final int hostOs = cdView.getUint16(pos + 4, Endian.little) >> 8;
    final int flags = cdView.getUint16(pos + 8, Endian.little);
    final int method = cdView.getUint16(pos + 10, Endian.little);
    final int crc32 = cdView.getUint32(pos + 16, Endian.little);
    final int compressedSize = cdView.getUint32(pos + 20, Endian.little);
    final int uncompressedSize = cdView.getUint32(pos + 24, Endian.little);
    final int nameLen = cdView.getUint16(pos + 28, Endian.little);
    final int extraLen = cdView.getUint16(pos + 30, Endian.little);
    final int commentLen = cdView.getUint16(pos + 32, Endian.little);
    final int externalAttrs = cdView.getUint32(pos + 38, Endian.little);
    final int localOffset = cdView.getUint32(pos + 42, Endian.little);
    if (compressedSize == _uint32Max ||
        uncompressedSize == _uint32Max ||
        localOffset == _uint32Max) {
      throw const FormatException('Zip64 archive entries are not supported.');
    }
    final int recordEnd = pos + _cdFixedSize + nameLen + extraLen + commentLen;
    if (recordEnd > cdSize) {
      throw const FormatException('ZIP Central Directory entry extends past directory end.');
    }
    final String name = utf8.decode(
      cdBytes.sublist(pos + _cdFixedSize, pos + _cdFixedSize + nameLen),
    );
    if ((hostOs == 3 || hostOs == 19) && ((externalAttrs >> 16) & 0xf000) == 0xa000) {
      throw FormatException('Symlink entry not allowed in ZIP archive: $name.');
    }
    final String normalizedKey = _validateEntryName(name);
    if (!seenNames.add(normalizedKey)) {
      throw FormatException('Duplicate ZIP entry: $name.');
    }
    entries.add(
      _CdEntry(
        name,
        flags,
        method,
        crc32,
        compressedSize,
        uncompressedSize,
        localOffset,
        Uint8List.fromList(cdBytes.sublist(pos, recordEnd)),
      ),
    );
    pos = recordEnd;
  }
  if (pos != cdSize) {
    throw const FormatException('ZIP Central Directory size mismatch.');
  }
  return (cdOffset: cdOffset, entries: entries);
}

Uint8List _copyEntryVerbatim(
  RandomAccessFile input,
  RandomAccessFile output,
  _CdEntry entry,
  int cdOffset,
  int newOffset,
  Uint8List buffer,
) {
  if (entry.localHeaderOffset + _lfhFixedSize > cdOffset) {
    throw FormatException('Local file header out of bounds for ${entry.name}.');
  }
  input.setPositionSync(entry.localHeaderOffset);
  final Uint8List lfh = _readExact(input, _lfhFixedSize);
  final lfhView = ByteData.sublistView(lfh);
  if (lfhView.getUint32(0, Endian.little) != _lfhSignature) {
    throw FormatException('Invalid local file header signature for ${entry.name}.');
  }
  final Uint8List cd = entry.rawHeader;
  final cdView = ByteData.sublistView(cd);
  final int localFlags = lfhView.getUint16(6, Endian.little);
  final int localMethod = lfhView.getUint16(8, Endian.little);
  final int localCrc32 = lfhView.getUint32(14, Endian.little);
  final int localComp = lfhView.getUint32(18, Endian.little);
  final int localUncomp = lfhView.getUint32(22, Endian.little);
  final int localNameLen = lfhView.getUint16(26, Endian.little);
  final int localExtraLen = lfhView.getUint16(28, Endian.little);
  if (localMethod != entry.method || localNameLen != cdView.getUint16(28, Endian.little)) {
    throw FormatException('Local file header mismatch for ${entry.name}.');
  }
  if (entry.method == _methodStored && entry.compressedSize != entry.uncompressedSize) {
    throw FormatException('Stored entry size mismatch for ${entry.name}.');
  }
  final int remainingPayload = localExtraLen + entry.compressedSize;
  if (entry.localHeaderOffset + _lfhFixedSize + localNameLen + remainingPayload > cdOffset) {
    throw FormatException('Entry payload out of bounds for ${entry.name}.');
  }
  final Uint8List localName = _readExact(input, localNameLen);
  for (var i = 0; i < localNameLen; i++) {
    if (localName[i] != cd[_cdFixedSize + i]) {
      throw FormatException('Local file header name mismatch for ${entry.name}.');
    }
  }
  final cdHasDd = (entry.flags & _flagDataDescriptor) != 0;
  if (cdHasDd != ((localFlags & _flagDataDescriptor) != 0)) {
    throw FormatException('Mismatched data descriptor flag for ${entry.name}.');
  }
  bool matches(int local, int central) => local == central || (cdHasDd && local == 0);
  if (!matches(localCrc32, entry.crc32) ||
      !matches(localComp, entry.compressedSize) ||
      !matches(localUncomp, entry.uncompressedSize)) {
    throw FormatException('Local file header metadata mismatch for ${entry.name}.');
  }
  if (cdHasDd) {
    // Materialize CRC/sizes from CD into LFH and clear bit 3 so trailing descriptors are dropped.
    lfhView
      ..setUint16(6, localFlags & ~_flagDataDescriptor, Endian.little)
      ..setUint32(14, entry.crc32, Endian.little)
      ..setUint32(18, entry.compressedSize, Endian.little)
      ..setUint32(22, entry.uncompressedSize, Endian.little);
    cdView.setUint16(8, entry.flags & ~_flagDataDescriptor, Endian.little);
  }
  cdView.setUint32(42, newOffset, Endian.little);
  output
    ..writeFromSync(lfh)
    ..writeFromSync(localName);
  _copyRange(input, output, remainingPayload, buffer);
  return cd;
}

Uint8List _writeStoredFile(
  RandomAccessFile output,
  String entryName,
  File file,
  int offset,
  Uint8List buffer,
) {
  final RandomAccessFile raf = file.openSync();
  try {
    final int size = raf.lengthSync();
    _ensureUint32(size, 'stored entry $entryName');
    var crc = 0;
    var remaining = size;
    while (remaining > 0) {
      final int toRead = remaining < buffer.length ? remaining : buffer.length;
      final int read = raf.readIntoSync(buffer, 0, toRead);
      if (read <= 0) {
        throw FileSystemException('Unexpected EOF while hashing file', file.path);
      }
      crc = getCrc32(Uint8List.sublistView(buffer, 0, read), crc);
      remaining -= read;
    }
    final Uint8List nameBytes = _encodeEntryName(entryName);
    _writeLocalHeader(output, nameBytes, _methodStored, crc, size, size);
    raf.setPositionSync(0);
    _copyRange(raf, output, size, buffer);
    return _buildCentralHeader(nameBytes, _methodStored, crc, size, size, offset);
  } finally {
    raf.closeSync();
  }
}

Uint8List _writeDeflatedFile(RandomAccessFile output, String entryName, File file, int offset) {
  final Uint8List raw = file.readAsBytesSync();
  _ensureUint32(raw.length, 'entry $entryName');
  final Uint8List nameBytes = _encodeEntryName(entryName);
  if (raw.isEmpty) {
    _writeLocalHeader(output, nameBytes, _methodStored, 0, 0, 0);
    return _buildCentralHeader(nameBytes, _methodStored, 0, 0, 0, offset);
  }
  final int crc = getCrc32(raw);
  final List<int> compressed = ZLibEncoder(raw: true).convert(raw);
  _ensureUint32(compressed.length, 'compressed entry $entryName');
  _writeLocalHeader(output, nameBytes, _methodDeflated, crc, compressed.length, raw.length);
  output.writeFromSync(compressed);
  return _buildCentralHeader(
    nameBytes,
    _methodDeflated,
    crc,
    compressed.length,
    raw.length,
    offset,
  );
}

Uint8List _encodeEntryName(String entryName) {
  final Uint8List bytes = utf8.encode(entryName);
  if (bytes.length > _uint16Max) {
    throw FormatException('ZIP entry name exceeds 65535 bytes: $entryName');
  }
  return bytes;
}

void _writeLocalHeader(
  RandomAccessFile output,
  Uint8List nameBytes,
  int method,
  int crc32,
  int compressedSize,
  int uncompressedSize,
) {
  final header = Uint8List(_lfhFixedSize);
  ByteData.sublistView(header)
    ..setUint32(0, _lfhSignature, Endian.little)
    ..setUint16(4, _zipVersion, Endian.little)
    ..setUint16(6, _flagUtf8, Endian.little)
    ..setUint16(8, method, Endian.little)
    ..setUint16(12, _dosDate1980, Endian.little)
    ..setUint32(14, crc32, Endian.little)
    ..setUint32(18, compressedSize, Endian.little)
    ..setUint32(22, uncompressedSize, Endian.little)
    ..setUint16(26, nameBytes.length, Endian.little);
  output
    ..writeFromSync(header)
    ..writeFromSync(nameBytes);
}

Uint8List _buildCentralHeader(
  Uint8List nameBytes,
  int method,
  int crc32,
  int compressedSize,
  int uncompressedSize,
  int localOffset,
) {
  final record = Uint8List(_cdFixedSize + nameBytes.length);
  ByteData.sublistView(record)
    ..setUint32(0, _cdSignature, Endian.little)
    ..setUint16(4, _zipVersion, Endian.little)
    ..setUint16(6, _zipVersion, Endian.little)
    ..setUint16(8, _flagUtf8, Endian.little)
    ..setUint16(10, method, Endian.little)
    ..setUint16(14, _dosDate1980, Endian.little)
    ..setUint32(16, crc32, Endian.little)
    ..setUint32(20, compressedSize, Endian.little)
    ..setUint32(24, uncompressedSize, Endian.little)
    ..setUint16(28, nameBytes.length, Endian.little)
    ..setUint32(42, localOffset, Endian.little);
  record.setRange(_cdFixedSize, record.length, nameBytes);
  return record;
}

void _writeCentralDirectoryAndEocd(
  RandomAccessFile output,
  List<Uint8List> cdRecords,
  int cdOffset,
) {
  if (cdRecords.length >= _uint16Max) {
    throw const FormatException('Zip64 entry counts are not supported.');
  }
  _ensureUint32(cdOffset, 'central directory offset');
  var cdSize = 0;
  for (final record in cdRecords) {
    output.writeFromSync(record);
    cdSize += record.length;
  }
  _ensureUint32(cdSize, 'central directory size');

  final eocd = Uint8List(_eocdFixedSize);
  ByteData.sublistView(eocd)
    ..setUint32(0, _eocdSignature, Endian.little)
    ..setUint16(8, cdRecords.length, Endian.little)
    ..setUint16(10, cdRecords.length, Endian.little)
    ..setUint32(12, cdSize, Endian.little)
    ..setUint32(16, cdOffset, Endian.little);
  output.writeFromSync(eocd);
}

Uint8List _readExact(RandomAccessFile input, int length) {
  final out = Uint8List(length);
  var offset = 0;
  while (offset < length) {
    final int read = input.readIntoSync(out, offset, length);
    if (read <= 0) {
      throw const FormatException('Unexpected end of ZIP archive.');
    }
    offset += read;
  }
  return out;
}

void _copyRange(RandomAccessFile input, RandomAccessFile output, int length, Uint8List buffer) {
  var remaining = length;
  while (remaining > 0) {
    final int toRead = remaining < buffer.length ? remaining : buffer.length;
    final int read = input.readIntoSync(buffer, 0, toRead);
    if (read <= 0) {
      throw const FormatException('Unexpected end of file while copying entry.');
    }
    output.writeFromSync(buffer, 0, read);
    remaining -= read;
  }
}

void _ensureUint32(int value, String label) {
  if (value >= _uint32Max) {
    throw FormatException('Zip64 limit exceeded for $label.');
  }
}
