// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_zip.dart';

import '../../src/common.dart';

void main() {
  Uint8List encodeZip(Map<String, List<int>> files, {String comment = ''}) {
    final archive = Archive()..comment = comment;
    for (final MapEntry<String, List<int>> entry in files.entries) {
      archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return Uint8List.fromList(ZipEncoder().encode(archive)!);
  }

  File writeFile(FileSystem fs, String path, List<int> bytes) {
    return fs.file(path)
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
  }

  Uint8List rawEntryPayload(Uint8List zipBytes, String name) {
    final dir = ZipDirectory.read(InputStream(zipBytes));
    final ZipFileHeader header = dir.fileHeaders.singleWhere(
      (ZipFileHeader h) => h.filename == name,
    );
    final int lfhOffset = header.localHeaderOffset!;
    final view = ByteData.sublistView(zipBytes);
    final int nameLen = view.getUint16(lfhOffset + 26, Endian.little);
    final int extraLen = view.getUint16(lfhOffset + 28, Endian.little);
    final int start = lfhOffset + 30 + nameLen + extraLen;
    return Uint8List.sublistView(zipBytes, start, start + header.compressedSize!);
  }

  testWithoutContext('AAB rewrite strips signatures and stale entries, keeps symbols', () {
    final fs = MemoryFileSystem.test();
    const symPath = 'BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym';
    final File source = writeFile(
      fs,
      '/cache/shell.aab',
      encodeZip(<String, List<int>>{
        'base/dex/classes.dex': utf8.encode('dex-bytes'),
        'base/lib/arm64-v8a/libflutter.so': utf8.encode('flutter-engine'),
        'base/lib/arm64-v8a/libapp.so': utf8.encode('old-arm64-app'),
        'base/lib/armeabi-v7a/libapp.so': utf8.encode('stale-arm32-app'),
        'base/assets/flutter_assets/old.txt': utf8.encode('stale-asset'),
        'base/assets/other.txt': utf8.encode('keep-native-asset'),
        'META-INF/MANIFEST.MF': utf8.encode('sig'),
        'META-INF/CERT.SF': utf8.encode('sig'),
        'META-INF/CERT.RSA': utf8.encode('sig'),
        'META-INF/CERT.DSA': utf8.encode('sig'),
        'META-INF/cert.ec': utf8.encode('sig'),
        'META-INF/SIG-CUSTOM': utf8.encode('sig'),
        'META-INF/services/com.example.Svc': utf8.encode('keep-service'),
        'META-INF/androidx.core_core.version': utf8.encode('1.12.0'),
        'base/root/META-INF/CERT.RSA': utf8.encode('keep-nested'),
        symPath: utf8.encode('original-symbols'),
      }),
    );
    final File newLibApp = writeFile(
      fs,
      '/build/arm64-v8a/libapp.so',
      List<int>.generate(2048, (int i) => i % 29),
    );
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    writeFile(fs, '/build/flutter_assets/kernel_blob.bin', utf8.encode('new-kernel'));
    writeFile(fs, '/build/flutter_assets/images/logo.png', utf8.encode('png-data'));

    final File output = fs.file('/out/app-release.aab');
    final AndroidNativeShellZipResult result = rewriteAndroidNativeShellZip(
      sourceArchive: source,
      outputFile: output,
      format: AndroidArchiveFormat.aab,
      libAppByAbi: <String, File>{'arm64-v8a': newLibApp},
      flutterAssetsDirectory: assets,
    );

    expect(result.strippedEntries, 9);
    expect(result.copiedEntries, 7);
    expect(result.writtenEntries, 3);

    final Uint8List outBytes = output.readAsBytesSync();
    final Archive decoded = ZipDecoder().decodeBytes(outBytes, verify: true);
    final Set<String> names = decoded.files.map((ArchiveFile f) => f.name).toSet();
    expect(names, <String>{
      'base/dex/classes.dex',
      'base/lib/arm64-v8a/libflutter.so',
      'base/assets/other.txt',
      'META-INF/services/com.example.Svc',
      'META-INF/androidx.core_core.version',
      'base/root/META-INF/CERT.RSA',
      symPath,
      'base/lib/arm64-v8a/libapp.so',
      'base/assets/flutter_assets/kernel_blob.bin',
      'base/assets/flutter_assets/images/logo.png',
    });
    expect(decoded.findFile(symPath)!.content, utf8.encode('original-symbols'));
    expect(decoded.findFile('base/lib/arm64-v8a/libapp.so')!.content, newLibApp.readAsBytesSync());

    final dir = ZipDirectory.read(InputStream(outBytes));
    final ZipFileHeader libAppHeader = dir.fileHeaders.singleWhere(
      (ZipFileHeader h) => h.filename == 'base/lib/arm64-v8a/libapp.so',
    );
    expect(libAppHeader.compressionMethod, ZipFile.zipCompressionDeflate);
  });

  testWithoutContext('APK stores libapp.so uncompressed and drops APK Signing Block', () {
    final fs = MemoryFileSystem.test();
    final Uint8List baseApk = encodeZip(<String, List<int>>{
      'classes.dex': utf8.encode('dex'),
      'resources.arsc': utf8.encode('res'),
      'lib/arm64-v8a/libflutter.so': utf8.encode('flutter'),
      'lib/arm64-v8a/libapp.so': utf8.encode('old-app'),
      'assets/flutter_assets/stale.txt': utf8.encode('stale'),
      'META-INF/MANIFEST.MF': utf8.encode('sig'),
    });

    // Insert a fake APK Signing Block between the last entry and central directory.
    final baseDir = ZipDirectory.read(InputStream(baseApk));
    final int cdOffset = baseDir.centralDirectoryOffset;
    final signingBlock = Uint8List.fromList(utf8.encode('APK Sig Block 42-padding-bytes!!'));
    final apkWithBlock = Uint8List(baseApk.length + signingBlock.length)
      ..setRange(0, cdOffset, baseApk)
      ..setRange(cdOffset, cdOffset + signingBlock.length, signingBlock)
      ..setRange(
        cdOffset + signingBlock.length,
        baseApk.length + signingBlock.length,
        baseApk,
        cdOffset,
      );
    final int eocdOffset = baseDir.filePosition + signingBlock.length;
    ByteData.sublistView(apkWithBlock)
        .setUint32(eocdOffset + 16, cdOffset + signingBlock.length, Endian.little);

    final File source = writeFile(fs, '/cache/shell.apk', apkWithBlock);
    // Exceed the 64 KiB copy buffer to exercise multi-chunk CRC streaming.
    final largeLibApp = Uint8List.fromList(
      List<int>.generate(150 * 1024, (int i) => (i * 31) & 0xff),
    );
    final File newLibApp = writeFile(fs, '/build/libapp.so', largeLibApp);
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    writeFile(fs, '/build/flutter_assets/empty.txt', const <int>[]);
    writeFile(fs, '/build/flutter_assets/café.txt', utf8.encode('utf8-name'));

    final File output = fs.file('/out/app-release.apk');
    rewriteAndroidNativeShellZip(
      sourceArchive: source,
      outputFile: output,
      format: AndroidArchiveFormat.apk,
      libAppByAbi: <String, File>{'arm64-v8a': newLibApp},
      flutterAssetsDirectory: assets,
    );

    final Uint8List outBytes = output.readAsBytesSync();
    expect(latin1.decode(outBytes), isNot(contains('APK Sig Block 42')));

    final Archive decoded = ZipDecoder().decodeBytes(outBytes, verify: true);
    expect(decoded.findFile('lib/arm64-v8a/libapp.so')!.content, largeLibApp);
    expect(decoded.findFile('assets/flutter_assets/empty.txt')!.content, isEmpty);
    expect(decoded.findFile('assets/flutter_assets/café.txt')!.content, utf8.encode('utf8-name'));

    final outDir = ZipDirectory.read(InputStream(outBytes));
    final ZipFileHeader libAppHeader = outDir.fileHeaders.singleWhere(
      (ZipFileHeader h) => h.filename == 'lib/arm64-v8a/libapp.so',
    );
    expect(libAppHeader.compressionMethod, ZipFile.zipCompressionStore);
    expect(libAppHeader.compressedSize, largeLibApp.length);
    expect(libAppHeader.uncompressedSize, largeLibApp.length);
  });

  testWithoutContext('copies untouched deflated entries verbatim without re-deflating', () {
    final fs = MemoryFileSystem.test();
    final payload = List<int>.generate(4096, (int i) => i % 17);
    final Uint8List zipBytes = encodeZip(<String, List<int>>{
      'base/dex/classes.dex': payload,
      'base/lib/arm64-v8a/libflutter.so': utf8.encode('flutter'),
      'base/lib/arm64-v8a/libapp.so': utf8.encode('old'),
    });

    // Corrupt compressed bytes in place so any inflate attempt would fail.
    final dir = ZipDirectory.read(InputStream(zipBytes));
    final ZipFileHeader dex = dir.fileHeaders.singleWhere(
      (ZipFileHeader h) => h.filename == 'base/dex/classes.dex',
    );
    expect(dex.compressionMethod, ZipFile.zipCompressionDeflate);
    final int dataStart = dex.localHeaderOffset! + 30 + dex.filename.length;
    for (var i = 0; i < dex.compressedSize!; i++) {
      zipBytes[dataStart + i] ^= 0xa5;
    }
    final expectedRaw = Uint8List.fromList(
      zipBytes.sublist(dataStart, dataStart + dex.compressedSize!),
    );

    final File source = writeFile(fs, '/cache/shell.aab', zipBytes);
    final File libApp = writeFile(fs, '/build/libapp.so', utf8.encode('new'));
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    final File output = fs.file('/out/app.aab');

    rewriteAndroidNativeShellZip(
      sourceArchive: source,
      outputFile: output,
      format: AndroidArchiveFormat.aab,
      libAppByAbi: <String, File>{'arm64-v8a': libApp},
      flutterAssetsDirectory: assets,
    );

    expect(rawEntryPayload(output.readAsBytesSync(), 'base/dex/classes.dex'), expectedRaw);
  });

  testWithoutContext('replaces provided AAB libapp.so.sym entries without duplicating', () {
    final fs = MemoryFileSystem.test();
    const arm64Sym = 'BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym';
    const arm32Sym =
        'BUNDLE-METADATA/com.android.tools.build.debugsymbols/armeabi-v7a/libapp.so.sym';
    const x64Sym = 'BUNDLE-METADATA/com.android.tools.build.debugsymbols/x86_64/libapp.so.sym';
    final File source = writeFile(
      fs,
      '/cache/shell.aab',
      encodeZip(<String, List<int>>{
        'base/dex/classes.dex': utf8.encode('dex'),
        'base/lib/arm64-v8a/libflutter.so': utf8.encode('flutter'),
        arm64Sym: utf8.encode('old-arm64-sym'),
        arm32Sym: utf8.encode('keep-arm32-sym'),
      }),
    );
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    final File output = fs.file('/out/app.aab');

    rewriteAndroidNativeShellZip(
      sourceArchive: source,
      outputFile: output,
      format: AndroidArchiveFormat.aab,
      libAppByAbi: <String, File>{'arm64-v8a': writeFile(fs, '/b/libapp.so', utf8.encode('app'))},
      flutterAssetsDirectory: assets,
      libAppSymbolsByAbi: <String, File>{
        'arm64-v8a': writeFile(fs, '/b/arm64.sym', utf8.encode('new-arm64-sym')),
        'x86_64': writeFile(fs, '/b/x64.sym', utf8.encode('new-x64-sym')),
      },
    );

    final Archive decoded = ZipDecoder().decodeBytes(output.readAsBytesSync(), verify: true);
    expect(decoded.files.where((ArchiveFile f) => f.name == arm64Sym), hasLength(1));
    expect(decoded.findFile(arm64Sym)!.content, utf8.encode('new-arm64-sym'));
    expect(decoded.findFile(arm32Sym)!.content, utf8.encode('keep-arm32-sym'));
    expect(decoded.findFile(x64Sym)!.content, utf8.encode('new-x64-sym'));

    expect(
      () => rewriteAndroidNativeShellZip(
        sourceArchive: source,
        outputFile: output,
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
        libAppSymbolsByAbi: <String, File>{'arm64-v8a': fs.file('/b/arm64.sym')},
      ),
      throwsArgumentError,
    );
  });

  testWithoutContext(
    'normalizes untouched entries with data descriptors and supports EOCD comments',
    () {
      final fs = MemoryFileSystem.test();
      final List<int> content = utf8.encode('streamed-entry-content');
      final int crc = getCrc32(content);
      final List<int> nameBytes = utf8.encode('classes.dex');
      final out = OutputStream()
        // Local file header with bit 3 (data descriptor) set and zeroed CRC/sizes.
        ..writeUint32(0x04034b50)
        ..writeUint16(20)
        ..writeUint16(0x0008)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(0x0021)
        ..writeUint32(0)
        ..writeUint32(0)
        ..writeUint32(0)
        ..writeUint16(nameBytes.length)
        ..writeUint16(0)
        ..writeBytes(nameBytes)
        ..writeBytes(content)
        // 16-byte data descriptor with optional signature.
        ..writeUint32(0x08074b50)
        ..writeUint32(crc)
        ..writeUint32(content.length)
        ..writeUint32(content.length);
      final int cdOffset = out.length;
      out
        ..writeUint32(0x02014b50)
        ..writeUint16(20)
        ..writeUint16(20)
        ..writeUint16(0x0008)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(0x0021)
        ..writeUint32(crc)
        ..writeUint32(content.length)
        ..writeUint32(content.length)
        ..writeUint16(nameBytes.length)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint32(0)
        ..writeUint32(0)
        ..writeBytes(nameBytes);
      final int cdSize = out.length - cdOffset;
      final comment = <int>[0x50, 0x4b, 0x05, 0x06, 0x00, 0x00]; // Embeds fake EOCD signature.
      out
        ..writeUint32(0x06054b50)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(1)
        ..writeUint16(1)
        ..writeUint32(cdSize)
        ..writeUint32(cdOffset)
        ..writeUint16(comment.length)
        ..writeBytes(comment);

      final File source = writeFile(fs, '/cache/streamed.apk', out.getBytes());
      final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
      final File output = fs.file('/out/normalized.apk');

      rewriteAndroidNativeShellZip(
        sourceArchive: source,
        outputFile: output,
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
      );

      final Uint8List outBytes = output.readAsBytesSync();
      final Archive decoded = ZipDecoder().decodeBytes(outBytes, verify: true);
      expect(decoded.findFile('classes.dex')!.content, content);
      final dir = ZipDirectory.read(InputStream(outBytes));
      final ZipFileHeader header = dir.fileHeaders.single;
      expect(header.generalPurposeBitFlag & 0x0008, 0);
      final outView = ByteData.sublistView(outBytes);
      final int lfh = header.localHeaderOffset!;
      expect(outView.getUint16(lfh + 6, Endian.little) & 0x0008, 0);
      expect(outView.getUint32(lfh + 14, Endian.little), crc);
      expect(outView.getUint32(lfh + 18, Endian.little), content.length);
      expect(outView.getUint32(lfh + 22, Endian.little), content.length);
    },
  );

  testWithoutContext('rejects invalid inputs, symlinks, and cleans up temp files', () {
    final fs = MemoryFileSystem.test();
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    final File validZip = writeFile(
      fs,
      '/cache/valid.apk',
      encodeZip(<String, List<int>>{'classes.dex': utf8.encode('dex')}),
    );

    // Truncated / non-zip file.
    final File badZip = writeFile(fs, '/cache/bad.apk', utf8.encode('not-a-zip'));
    expect(
      () => rewriteAndroidNativeShellZip(
        sourceArchive: badZip,
        outputFile: fs.file('/out/bad.apk'),
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
      ),
      throwsFormatException,
    );
    expect(fs.directory('/out').listSync(), isEmpty);

    // Zip64 EOCD sentinel.
    final zip64Eocd = Uint8List(22);
    ByteData.sublistView(zip64Eocd)
      ..setUint32(0, 0x06054b50, Endian.little)
      ..setUint16(8, 0xffff, Endian.little)
      ..setUint16(10, 0xffff, Endian.little);
    final File zip64File = writeFile(fs, '/cache/z64.apk', zip64Eocd);
    expect(
      () => rewriteAndroidNativeShellZip(
        sourceArchive: zip64File,
        outputFile: fs.file('/out/z64.apk'),
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
      ),
      throwsFormatException,
    );

    // Invalid ABI names.
    for (final badAbi in const <String>['', '.', '..', 'arm64/v8a', r'arm64\v8a']) {
      expect(
        () => rewriteAndroidNativeShellZip(
          sourceArchive: validZip,
          outputFile: fs.file('/out/abi.apk'),
          format: AndroidArchiveFormat.apk,
          libAppByAbi: <String, File>{badAbi: validZip},
          flutterAssetsDirectory: assets,
        ),
        throwsArgumentError,
      );
    }

    // Missing flutter_assets directory.
    expect(
      () => rewriteAndroidNativeShellZip(
        sourceArchive: validZip,
        outputFile: fs.file('/out/missing.apk'),
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: fs.directory('/build/does-not-exist'),
      ),
      throwsA(isA<FileSystemException>()),
    );

    // Symlink inside flutter_assets.
    writeFile(fs, '/secret.txt', utf8.encode('secret'));
    assets.childLink('leak.txt').createSync('/secret.txt');
    expect(
      () => rewriteAndroidNativeShellZip(
        sourceArchive: validZip,
        outputFile: fs.file('/out/sym.apk'),
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(fs.directory('/out').listSync(), isEmpty);

    // Overwriting an existing output file (including in-place path) succeeds.
    assets.childLink('leak.txt').deleteSync();
    writeFile(fs, '/build/flutter_assets/ok.txt', utf8.encode('ok'));
    rewriteAndroidNativeShellZip(
      sourceArchive: validZip,
      outputFile: validZip,
      format: AndroidArchiveFormat.apk,
      libAppByAbi: const <String, File>{},
      flutterAssetsDirectory: assets,
    );
    final Archive updated = ZipDecoder().decodeBytes(validZip.readAsBytesSync(), verify: true);
    expect(updated.findFile('assets/flutter_assets/ok.txt')!.content, utf8.encode('ok'));
  });

  testWithoutContext('preserves stored APK flutter_assets and honors noCompress', () {
    final fs = MemoryFileSystem.test();
    final compressible = List<int>.filled(1024, 0x41);
    final archive = Archive()
      ..addFile(ArchiveFile('classes.dex', 3, utf8.encode('dex')))
      ..addFile(
        ArchiveFile('assets/flutter_assets/model.tflite', 4, utf8.encode('old1'))..compress = false,
      )
      ..addFile(ArchiveFile('assets/flutter_assets/config.json', compressible.length, compressible))
      ..addFile(ArchiveFile('assets/flutter_assets/empty.txt', 0, const <int>[])..compress = false);
    final File source = writeFile(fs, '/cache/shell.apk', ZipEncoder().encode(archive)!);

    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    for (final name in const <String>[
      'model.tflite',
      'config.json',
      'empty.txt',
      'images/new.png',
      'raw/exact.dat',
      'plain.txt',
    ]) {
      writeFile(fs, '/build/flutter_assets/$name', compressible);
    }

    final File output = fs.file('/out/app.apk');
    rewriteAndroidNativeShellZip(
      sourceArchive: source,
      outputFile: output,
      format: AndroidArchiveFormat.apk,
      libAppByAbi: const <String, File>{},
      flutterAssetsDirectory: assets,
      noCompress: const <String>{'.PNG', 'raw/exact.dat'},
    );

    final Uint8List outBytes = output.readAsBytesSync();
    expect(ZipDecoder().decodeBytes(outBytes, verify: true).files, isNotEmpty);
    final methods = <String, int>{
      for (final ZipFileHeader h in ZipDirectory.read(InputStream(outBytes)).fileHeaders)
        h.filename: h.compressionMethod,
    };
    expect(methods['assets/flutter_assets/model.tflite'], ZipFile.zipCompressionStore);
    expect(methods['assets/flutter_assets/images/new.png'], ZipFile.zipCompressionStore);
    expect(methods['assets/flutter_assets/raw/exact.dat'], ZipFile.zipCompressionStore);
    expect(methods['assets/flutter_assets/config.json'], ZipFile.zipCompressionDeflate);
    expect(methods['assets/flutter_assets/empty.txt'], ZipFile.zipCompressionDeflate);
    expect(methods['assets/flutter_assets/plain.txt'], ZipFile.zipCompressionDeflate);
  });

  Uint8List buildRawZip(List<Map<String, Object?>> specs) {
    final out = OutputStream();
    final offsets = <int>[];
    final cdSpecs = <Map<String, Object?>>[];
    for (final spec in specs) {
      final name = spec['name']! as String;
      final String lfhName = (spec['lfhName'] as String?) ?? name;
      final List<int> content = (spec['content'] as List<int>?) ?? utf8.encode('data');
      final int crc = getCrc32(content);
      final int cdFlags = (spec['cdFlags'] as int?) ?? 0;
      final int lfhFlags = (spec['lfhFlags'] as int?) ?? cdFlags;
      final int cdMethod = (spec['cdMethod'] as int?) ?? 0;
      final int lfhMethod = (spec['lfhMethod'] as int?) ?? cdMethod;
      final int cdComp = (spec['cdComp'] as int?) ?? content.length;
      final int lfhComp = (spec['lfhComp'] as int?) ?? cdComp;
      final int cdUncomp = (spec['cdUncomp'] as int?) ?? content.length;
      final int lfhUncomp = (spec['lfhUncomp'] as int?) ?? cdUncomp;
      final int lfhCrc = (spec['lfhCrc'] as int?) ?? crc;
      final List<int> lfhNameBytes = utf8.encode(lfhName);
      offsets.add(out.length);
      out
        ..writeUint32(0x04034b50)
        ..writeUint16(20)
        ..writeUint16(lfhFlags)
        ..writeUint16(lfhMethod)
        ..writeUint16(0)
        ..writeUint16(0x0021)
        ..writeUint32(lfhCrc)
        ..writeUint32(lfhComp)
        ..writeUint32(lfhUncomp)
        ..writeUint16(lfhNameBytes.length)
        ..writeUint16(0)
        ..writeBytes(lfhNameBytes)
        ..writeBytes(content);
      if ((spec['descriptor'] as bool?) ?? false) {
        out
          ..writeUint32(0x08074b50)
          ..writeUint32(crc)
          ..writeUint32(content.length)
          ..writeUint32(content.length);
      }
      cdSpecs.add(<String, Object?>{
        ...spec,
        'crc': crc,
        'cdFlags': cdFlags,
        'cdMethod': cdMethod,
        'cdComp': cdComp,
        'cdUncomp': cdUncomp,
      });
    }
    final int cdOffset = out.length;
    for (var i = 0; i < cdSpecs.length; i++) {
      final Map<String, Object?> spec = cdSpecs[i];
      final List<int> nameBytes = utf8.encode(spec['name']! as String);
      final int hostOs = (spec['hostOs'] as int?) ?? 0;
      final int extAttrs = (spec['extAttrs'] as int?) ?? 0;
      out
        ..writeUint32(0x02014b50)
        ..writeUint16((hostOs << 8) | 20)
        ..writeUint16(20)
        ..writeUint16(spec['cdFlags']! as int)
        ..writeUint16(spec['cdMethod']! as int)
        ..writeUint16(0)
        ..writeUint16(0x0021)
        ..writeUint32(spec['crc']! as int)
        ..writeUint32(spec['cdComp']! as int)
        ..writeUint32(spec['cdUncomp']! as int)
        ..writeUint16(nameBytes.length)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint16(0)
        ..writeUint32(extAttrs)
        ..writeUint32(offsets[i])
        ..writeBytes(nameBytes);
    }
    final int cdSize = out.length - cdOffset;
    out
      ..writeUint32(0x06054b50)
      ..writeUint16(0)
      ..writeUint16(0)
      ..writeUint16(cdSpecs.length)
      ..writeUint16(cdSpecs.length)
      ..writeUint32(cdSize)
      ..writeUint32(cdOffset)
      ..writeUint16(0);
    return Uint8List.fromList(out.getBytes());
  }

  testWithoutContext('rejects LFH/CD mismatches, bit-3 drift, and cdOffset overflow', () {
    final fs = MemoryFileSystem.test();
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    final cases = <String, List<Map<String, Object?>>>{
      'lfh bit-3 set without cd bit-3': <Map<String, Object?>>[
        <String, Object?>{
          'name': 'classes.dex',
          'lfhFlags': 0x0008,
          'cdFlags': 0,
          'descriptor': true,
        },
      ],
      'cd bit-3 set without lfh bit-3': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'lfhFlags': 0, 'cdFlags': 0x0008},
      ],
      'bit-3 non-zero lfh crc mismatch': <Map<String, Object?>>[
        <String, Object?>{
          'name': 'classes.dex',
          'lfhFlags': 0x0008,
          'cdFlags': 0x0008,
          'lfhCrc': 0xdeadbeef,
        },
      ],
      'lfh name mismatch same length': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'lfhName': 'claxxed.dex'},
      ],
      'lfh name mismatch different length': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'lfhName': 'a.dex'},
      ],
      'lfh method mismatch': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'lfhMethod': 8, 'cdMethod': 0},
      ],
      'lfh crc mismatch': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'lfhCrc': 0x12345678},
      ],
      'lfh size mismatch': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'lfhComp': 2},
      ],
      'payload extends past cdOffset': <Map<String, Object?>>[
        <String, Object?>{'name': 'classes.dex', 'cdComp': 20, 'cdUncomp': 20},
      ],
    };
    for (final MapEntry<String, List<Map<String, Object?>>> entry in cases.entries) {
      final File source = writeFile(fs, '/cache/bad.apk', buildRawZip(entry.value));
      expect(
        () => rewriteAndroidNativeShellZip(
          sourceArchive: source,
          outputFile: fs.file('/out/bad.apk'),
          format: AndroidArchiveFormat.apk,
          libAppByAbi: const <String, File>{},
          flutterAssetsDirectory: assets,
        ),
        throwsFormatException,
        reason: entry.key,
      );
      expect(fs.directory('/out').listSync(), isEmpty, reason: entry.key);
    }
  });

  testWithoutContext(
    'strips stamp-cert-sha256 and rejects bad paths, duplicates, and symlinks',
    () {
      final fs = MemoryFileSystem.test();
      final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);

      // Strips stamp-cert-sha256 in APK and base/root/stamp-cert-sha256 in AAB; keeps dir entry.
      final File apkSrc = writeFile(
        fs,
        '/cache/stamp.apk',
        buildRawZip(<Map<String, Object?>>[
          <String, Object?>{'name': 'res/', 'content': const <int>[]},
          <String, Object?>{'name': 'classes.dex'},
          <String, Object?>{'name': 'stamp-cert-sha256'},
        ]),
      );
      final File apkOut = fs.file('/out/stamp.apk');
      rewriteAndroidNativeShellZip(
        sourceArchive: apkSrc,
        outputFile: apkOut,
        format: AndroidArchiveFormat.apk,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
      );
      final Set<String> apkNames = ZipDirectory.read(InputStream(apkOut.readAsBytesSync()))
          .fileHeaders
          .map((ZipFileHeader h) => h.filename)
          .toSet();
      expect(apkNames, <String>{'res/', 'classes.dex'});

      final File aabSrc = writeFile(
        fs,
        '/cache/stamp.aab',
        buildRawZip(<Map<String, Object?>>[
          <String, Object?>{'name': 'base/dex/classes.dex'},
          <String, Object?>{'name': 'base/root/stamp-cert-sha256'},
          <String, Object?>{'name': 'stamp-cert-sha256'},
        ]),
      );
      final File aabOut = fs.file('/out/stamp.aab');
      rewriteAndroidNativeShellZip(
        sourceArchive: aabSrc,
        outputFile: aabOut,
        format: AndroidArchiveFormat.aab,
        libAppByAbi: const <String, File>{},
        flutterAssetsDirectory: assets,
      );
      final Set<String> aabNames = ZipDirectory.read(InputStream(aabOut.readAsBytesSync()))
          .fileHeaders
          .map((ZipFileHeader h) => h.filename)
          .toSet();
      expect(aabNames, <String>{'base/dex/classes.dex'});

      for (final badPath in const <String>[
        'META-INF/./CERT.RSA',
        'META-INF/../classes.dex',
        'META-INF//CERT.RSA',
        r'META-INF\CERT.RSA',
        '/classes.dex',
        'res//',
        'classes.dex\x00',
      ]) {
        final File src = writeFile(
          fs,
          '/cache/p.apk',
          buildRawZip(<Map<String, Object?>>[
            <String, Object?>{'name': badPath},
          ]),
        );
        expect(
          () => rewriteAndroidNativeShellZip(
            sourceArchive: src,
            outputFile: fs.file('/out/p.apk'),
            format: AndroidArchiveFormat.apk,
            libAppByAbi: const <String, File>{},
            flutterAssetsDirectory: assets,
          ),
          throwsFormatException,
          reason: badPath,
        );
      }

      // Duplicate entry (exact and trailing-slash collision) and Unix/macOS symlinks.
      for (final badSpecs in <List<Map<String, Object?>>>[
        <Map<String, Object?>>[
          <String, Object?>{'name': 'classes.dex'},
          <String, Object?>{'name': 'classes.dex'},
        ],
        <Map<String, Object?>>[
          <String, Object?>{'name': 'res/', 'content': const <int>[]},
          <String, Object?>{'name': 'res'},
        ],
        <Map<String, Object?>>[
          <String, Object?>{'name': 'link', 'hostOs': 3, 'extAttrs': 0xa1ff0000},
        ],
        <Map<String, Object?>>[
          <String, Object?>{'name': 'link', 'hostOs': 19, 'extAttrs': 0xa1ff0000},
        ],
      ]) {
        final File src = writeFile(fs, '/cache/d.apk', buildRawZip(badSpecs));
        expect(
          () => rewriteAndroidNativeShellZip(
            sourceArchive: src,
            outputFile: fs.file('/out/d.apk'),
            format: AndroidArchiveFormat.apk,
            libAppByAbi: const <String, File>{},
            flutterAssetsDirectory: assets,
          ),
          throwsFormatException,
        );
      }
    },
  );

  testWithoutContext('fails closed when cached shell libflutter.so ABIs differ from requested', () {
    final fs = MemoryFileSystem.test();
    final Directory assets = fs.directory('/build/flutter_assets')..createSync(recursive: true);
    final File arm64App = writeFile(fs, '/build/arm64/libapp.so', utf8.encode('arm64'));
    final File arm32App = writeFile(fs, '/build/arm32/libapp.so', utf8.encode('arm32'));

    File makeShell(String path, AndroidArchiveFormat format, List<String> abis) => writeFile(
      fs,
      path,
      encodeZip(<String, List<int>>{
        if (format == AndroidArchiveFormat.aab) 'base/dex/classes.dex': utf8.encode('dex'),
        if (format == AndroidArchiveFormat.apk) 'classes.dex': utf8.encode('dex'),
        for (final String abi in abis) '${format.libPrefix}$abi/libflutter.so': utf8.encode(abi),
      }),
    );

    for (final (
          :String label,
          :AndroidArchiveFormat fmt,
          :List<String> shell,
          :Map<String, File> req,
        )
        in <({String label, AndroidArchiveFormat fmt, List<String> shell, Map<String, File> req})>[
          (
            label: 'aab empty shell abis',
            fmt: AndroidArchiveFormat.aab,
            shell: const <String>[],
            req: <String, File>{'arm64-v8a': arm64App},
          ),
          (
            label: 'apk empty shell abis',
            fmt: AndroidArchiveFormat.apk,
            shell: const <String>[],
            req: <String, File>{'arm64-v8a': arm64App},
          ),
          (
            label: 'shell missing requested abi',
            fmt: AndroidArchiveFormat.aab,
            shell: const <String>['arm64-v8a'],
            req: <String, File>{'arm64-v8a': arm64App, 'armeabi-v7a': arm32App},
          ),
          (
            label: 'shell has extra abi',
            fmt: AndroidArchiveFormat.apk,
            shell: const <String>['arm64-v8a', 'armeabi-v7a'],
            req: <String, File>{'arm64-v8a': arm64App},
          ),
          (
            label: 'shell has disjoint abi',
            fmt: AndroidArchiveFormat.aab,
            shell: const <String>['x86_64'],
            req: <String, File>{'arm64-v8a': arm64App},
          ),
        ]) {
      final File src = makeShell('/cache/shell.zip', fmt, shell);
      expect(
        () => rewriteAndroidNativeShellZip(
          sourceArchive: src,
          outputFile: fs.file('/out/mismatch.zip'),
          format: fmt,
          libAppByAbi: req,
          flutterAssetsDirectory: assets,
        ),
        throwsFormatException,
        reason: label,
      );
      expect(fs.directory('/out').listSync(), isEmpty, reason: label);
    }

    final File matching = makeShell('/cache/match.apk', AndroidArchiveFormat.apk, const <String>[
      'armeabi-v7a',
      'arm64-v8a',
    ]);
    final File out = fs.file('/out/match.apk');
    rewriteAndroidNativeShellZip(
      sourceArchive: matching,
      outputFile: out,
      format: AndroidArchiveFormat.apk,
      libAppByAbi: <String, File>{'arm64-v8a': arm64App, 'armeabi-v7a': arm32App},
      flutterAssetsDirectory: assets,
    );
    expect(out.existsSync(), isTrue);
  });
}
