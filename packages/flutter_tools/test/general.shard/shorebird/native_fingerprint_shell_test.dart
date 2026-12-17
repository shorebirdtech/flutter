// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/shorebird/native_fingerprint_shell.dart';

import '../../src/common.dart';

void main() {
  List<int> encodeZip(Map<String, List<int>> files) {
    final archive = Archive();
    for (final MapEntry<String, List<int>> entry in files.entries) {
      archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return ZipEncoder().encode(archive)!;
  }

  void writeBytes(Directory root, String relPath, List<int> bytes) {
    root.fileSystem.file(root.fileSystem.path.join(root.path, relPath))
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
  }

  testWithoutContext('AAB shell hash ignores Dart, assets, r8.json, and signatures', () {
    final fs = MemoryFileSystem.test();
    final File aab = fs.file('/out/app-release.aab')
      ..createSync(recursive: true)
      ..writeAsBytesSync(
        encodeZip(<String, List<int>>{
          'base/dex/classes.dex': <int>[1, 2, 3],
          'base/lib/arm64-v8a/libflutter.so': <int>[4, 5, 6],
          'base/lib/arm64-v8a/libapp.so': <int>[10, 11],
          'base/assets/flutter_assets/app.txt': <int>[20, 21],
          'META-INF/MANIFEST.MF': <int>[30, 31],
          'base/root/stamp-cert-sha256': <int>[40, 41],
          'BUNDLE-METADATA/com.android.tools/r8.json': <int>[50, 51],
          'BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym': <int>[
            60,
            61,
          ],
        }),
      );

    final String? hash1 = computeArtifactShellHash(aab);
    expect(hash1, isNotNull);
    expect(hash1!.length, 64);

    // Mutate only excluded entries and reverse entry order.
    aab.writeAsBytesSync(
      encodeZip(<String, List<int>>{
        'base/lib/arm64-v8a/libflutter.so': <int>[4, 5, 6],
        'base/dex/classes.dex': <int>[1, 2, 3],
        'base/lib/arm64-v8a/libapp.so': <int>[99, 98, 97],
        'base/assets/flutter_assets/app.txt': <int>[88, 87],
        'META-INF/CERT.RSA': <int>[77, 76],
        'base/root/stamp-cert-sha256': <int>[66, 65],
        'BUNDLE-METADATA/com.android.tools/r8.json': <int>[55, 56],
        'BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym': <int>[
          44,
          43,
        ],
      }),
    );
    expect(computeArtifactShellHash(aab), hash1);

    // Mutating native dex changes the shell hash.
    aab.writeAsBytesSync(
      encodeZip(<String, List<int>>{
        'base/dex/classes.dex': <int>[1, 2, 4],
        'base/lib/arm64-v8a/libflutter.so': <int>[4, 5, 6],
      }),
    );
    expect(computeArtifactShellHash(aab), isNot(hash1));
  });

  testWithoutContext('APK shell hash ignores Dart, assets, and signatures', () {
    final fs = MemoryFileSystem.test();
    final File apk = fs.file('/out/app-release.apk')
      ..createSync(recursive: true)
      ..writeAsBytesSync(
        encodeZip(<String, List<int>>{
          'classes.dex': <int>[1, 2, 3],
          'lib/arm64-v8a/libapp.so': <int>[10, 11],
          'assets/flutter_assets/font.ttf': <int>[20, 21],
          'META-INF/MANIFEST.MF': <int>[30, 31],
          'stamp-cert-sha256': <int>[40, 41],
        }),
      );

    final String? hash1 = computeArtifactShellHash(apk);
    expect(hash1, isNotNull);

    apk.writeAsBytesSync(
      encodeZip(<String, List<int>>{
        'classes.dex': <int>[1, 2, 3],
        'lib/arm64-v8a/libapp.so': <int>[99, 98, 97],
        'assets/flutter_assets/font.ttf': <int>[88, 87],
        'META-INF/MANIFEST.MF': <int>[77, 76],
        'stamp-cert-sha256': <int>[66, 65],
      }),
    );
    expect(computeArtifactShellHash(apk), hash1);

    apk.writeAsBytesSync(
      encodeZip(<String, List<int>>{
        'classes.dex': <int>[9, 9, 9],
      }),
    );
    expect(computeArtifactShellHash(apk), isNot(hash1));
  });

  testWithoutContext('zip shell hash digests central directory without decompressing entries', () {
    final fs = MemoryFileSystem.test();
    final payload = List<int>.generate(256, (int i) => i % 13);
    final archive = Archive()
      ..addFile(ArchiveFile('base/dex/classes.dex', payload.length, payload));
    final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive)!);

    final File aab = fs.file('/out/compressed.aab')
      ..createSync(recursive: true)
      ..writeAsBytesSync(zipBytes);
    final String? baseline = computeArtifactShellHash(aab);
    expect(baseline, isNotNull);

    // Corrupt the deflated payload bytes in place while keeping headers and
    // central directory metadata intact; decompression would throw.
    final dir = ZipDirectory.read(InputStream(zipBytes));
    final ZipFileHeader header = dir.fileHeaders.single;
    expect(header.compressionMethod, ZipFile.zipCompressionDeflate);
    final int dataStart = header.localHeaderOffset! + 30 + header.filename.length;
    final corrupted = Uint8List.fromList(zipBytes);
    for (var i = 0; i < header.compressedSize!; i++) {
      corrupted[dataStart + i] ^= 0xff;
    }
    expect(() => ZipDecoder().decodeBytes(corrupted, verify: true), throwsA(anything));

    aab.writeAsBytesSync(corrupted);
    expect(computeArtifactShellHash(aab), baseline);
  });

  testWithoutContext('Apple .app shell hash ignores App.framework, signatures, and profiles', () {
    final fs = MemoryFileSystem.test();
    final Directory app = fs.directory('/out/Runner.app')..createSync(recursive: true);
    writeBytes(app, 'Runner', <int>[1, 2, 3]);
    writeBytes(app, 'Info.plist', <int>[4, 5, 6]);
    writeBytes(app, 'Frameworks/App.framework/App', <int>[10, 20]);
    writeBytes(app, '_CodeSignature/CodeResources', <int>[30, 40]);
    writeBytes(app, 'Frameworks/Flutter.framework/_CodeSignature/CodeResources', <int>[50, 60]);
    writeBytes(app, 'embedded.mobileprovision', <int>[70, 80]);
    app.childDirectory('Frameworks/Flutter.framework/Versions').createSync(recursive: true);
    app.childLink('Frameworks/Flutter.framework/Versions/Current').createSync('A');

    final String? hash1 = computeArtifactShellHash(app);
    expect(hash1, isNotNull);
    expect(hash1!.length, 64);

    writeBytes(app, 'Frameworks/App.framework/App', <int>[99, 98]);
    writeBytes(app, '_CodeSignature/CodeResources', <int>[77, 76]);
    writeBytes(app, 'Frameworks/Flutter.framework/_CodeSignature/CodeResources', <int>[66, 65]);
    writeBytes(app, 'embedded.mobileprovision', <int>[55, 54]);
    expect(computeArtifactShellHash(app), hash1);

    // Changing native Info.plist or binary invalidates the shell hash.
    writeBytes(app, 'Info.plist', <int>[4, 5, 7]);
    expect(computeArtifactShellHash(app), isNot(hash1));
  });

  testWithoutContext(
    'Apple .xcarchive shell hash ignores root Info.plist and App.framework.dSYM',
    () {
      final fs = MemoryFileSystem.test();
      final Directory archive = fs.directory('/out/Runner.xcarchive')..createSync(recursive: true);
      writeBytes(archive, 'Info.plist', <int>[1, 1, 1]);
      writeBytes(archive, 'Products/Applications/Runner.app/Runner', <int>[2, 3, 4]);
      writeBytes(archive, 'Products/Applications/Runner.app/Info.plist', <int>[5, 6, 7]);
      writeBytes(archive, 'Products/Applications/Runner.app/Frameworks/App.framework/App', <int>[
        10,
        11,
      ]);
      writeBytes(archive, 'Products/Applications/Runner.app/_CodeSignature/CodeResources', <int>[
        12,
        13,
      ]);
      writeBytes(archive, 'dSYMs/App.framework.dSYM/Contents/Resources/DWARF/App', <int>[14, 15]);
      writeBytes(archive, 'dSYMs/Runner.app.dSYM/Contents/Resources/DWARF/Runner', <int>[16, 17]);

      final String? hash1 = computeArtifactShellHash(archive);
      expect(hash1, isNotNull);

      // Mutate xcarchive timestamp Info.plist, App.framework, signatures, and App dSYM.
      writeBytes(archive, 'Info.plist', <int>[9, 9, 9]);
      writeBytes(archive, 'Products/Applications/Runner.app/Frameworks/App.framework/App', <int>[
        99,
        98,
      ]);
      writeBytes(archive, 'Products/Applications/Runner.app/_CodeSignature/CodeResources', <int>[
        88,
        87,
      ]);
      writeBytes(archive, 'dSYMs/App.framework.dSYM/Contents/Resources/DWARF/App', <int>[77, 76]);
      expect(computeArtifactShellHash(archive), hash1);

      // Mutating native Runner binary inside the archive changes the shell hash.
      writeBytes(archive, 'Products/Applications/Runner.app/Runner', <int>[2, 3, 5]);
      expect(computeArtifactShellHash(archive), isNot(hash1));
    },
  );

  testWithoutContext('missing artifacts return null and non-zip files fall back to SHA-256', () {
    final fs = MemoryFileSystem.test();
    expect(computeArtifactShellHash(fs.file('/out/missing.aab')), isNull);
    expect(computeArtifactShellHash(fs.directory('/out/missing.app')), isNull);

    final File plain = fs.file('/out/raw.bin')
      ..createSync(recursive: true)
      ..writeAsBytesSync(<int>[1, 2, 3, 4]);
    final String? rawHash1 = computeArtifactShellHash(plain);
    expect(rawHash1, isNotNull);
    expect(rawHash1!.length, 64);

    plain.writeAsBytesSync(<int>[1, 2, 3, 5]);
    expect(computeArtifactShellHash(plain), isNot(rawHash1));
  });
}
