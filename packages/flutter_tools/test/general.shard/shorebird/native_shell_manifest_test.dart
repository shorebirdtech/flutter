// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:file/file.dart';
import 'package:flutter_tools/src/shorebird/native_shell_manifest.dart';
import 'package:test/test.dart';

import '../../src/shorebird_no_sync_file_system.dart';

typedef _Fixture = ({Directory root, Directory entry, String salt, File saltFile});

void main() {
  const FileSystem fs = NoSyncLocalFileSystem();

  Directory tempDir() {
    final Directory dir = fs.systemTempDirectory.createTempSync('native_shell_manifest_test.');
    addTearDown(() {
      if (dir.existsSync()) {
        dir.deleteSync(recursive: true);
      }
    });
    return dir;
  }

  _Fixture buildFixture({String key = 'abc123def456'}) {
    final Directory sandbox = tempDir();
    final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
    final File saltFile = sandbox.childFile(kNativeCacheMachineSaltFileName);
    final String salt = NativeShellManifest.loadOrCreateMachineSalt(saltFile);
    final Directory staging = cacheRoot.childDirectory('.tmp-$key-1')..createSync();
    staging.childFile('app.aab').writeAsBytesSync(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
    staging.childDirectory('nested/sub').createSync(recursive: true);
    staging.childFile('nested/sub/lib.so').writeAsBytesSync(utf8.encode('native-shell-bytes'));
    staging.childFile('empty.bin').writeAsBytesSync(const <int>[]);
    NativeShellManifest.generate(
      entryDir: staging,
      cacheRoot: cacheRoot,
      machineSalt: salt,
      key: key,
    ).writeTo(staging);
    final Directory entry = staging.renameSync(cacheRoot.childDirectory(key).path);
    return (root: cacheRoot, entry: entry, salt: salt, saltFile: saltFile);
  }

  NativeShellManifestVerification verify(
    _Fixture f, {
    Directory? entry,
    Directory? root,
    String? salt,
  }) => NativeShellManifest.verify(
    entryDir: entry ?? f.entry,
    cacheRoot: root ?? f.root,
    machineSalt: salt ?? f.salt,
  );

  group('NativeShellManifest', () {
    test('generates in staging dir, renames to final key, and verifies cleanly', () {
      final _Fixture f = buildFixture();
      final NativeShellManifestVerification result = verify(f);
      expect(result.isValid, isTrue, reason: result.detail);
      expect(result.manifest!.files.keys, <String>['app.aab', 'empty.bin', 'nested/sub/lib.so']);
    });

    test('loadOrCreateMachineSalt persists 64-char hex and rejects symlinks', () {
      final Directory sandbox = tempDir();
      final File saltFile = sandbox.childFile(kNativeCacheMachineSaltFileName);
      expect(NativeShellManifest.readMachineSalt(saltFile), isNull);

      final String first = NativeShellManifest.loadOrCreateMachineSalt(saltFile);
      expect(first, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(NativeShellManifest.loadOrCreateMachineSalt(saltFile), first);
      expect(NativeShellManifest.readMachineSalt(saltFile), first);

      final File target = sandbox.childFile('other')..writeAsStringSync('$first\n');
      final Link link = sandbox.childLink('linked')..createSync(target.path);
      expect(NativeShellManifest.readMachineSalt(fs.file(link.path)), isNull);
      expect(
        () => NativeShellManifest.loadOrCreateMachineSalt(fs.file(link.path)),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('rejects single bit-flip and size change in cached files', () {
      final _Fixture f1 = buildFixture();
      final File target = f1.entry.childFile('app.aab');
      final Uint8List bytes = target.readAsBytesSync();
      bytes[3] ^= 0x01;
      target.writeAsBytesSync(bytes, flush: true);
      expect(verify(f1).failure, NativeShellManifestFailure.fileDigestMismatch);

      final _Fixture f2 = buildFixture();
      f2.entry.childFile('app.aab').writeAsBytesSync(<int>[1, 2, 3, 4], flush: true);
      expect(verify(f2).failure, NativeShellManifestFailure.fileSizeMismatch);
    });

    test('rejects truncated, empty, malformed, and unsupported-version JSON', () {
      final _Fixture f = buildFixture();
      final File manifest = f.entry.childFile(kNativeShellManifestFileName);
      final String valid = manifest.readAsStringSync();

      for (final bad in <String>['', valid.substring(0, valid.length ~/ 2), '[]']) {
        manifest.writeAsStringSync(bad, flush: true);
        expect(verify(f).failure, NativeShellManifestFailure.invalidJson);
      }

      final decoded = jsonDecode(valid) as Map<String, Object?>;
      decoded['schemaVersion'] = 999;
      manifest.writeAsStringSync(jsonEncode(decoded), flush: true);
      expect(verify(f).failure, NativeShellManifestFailure.unsupportedSchemaVersion);
    });

    test('rejects manifest bindingMac bit-flip and path traversal entries', () {
      final _Fixture f = buildFixture();
      final File manifest = f.entry.childFile(kNativeShellManifestFileName);
      final decoded = jsonDecode(manifest.readAsStringSync()) as Map<String, Object?>;
      final mac = decoded['bindingMac']! as String;
      decoded['bindingMac'] = (mac.startsWith('0') ? '1' : '0') + mac.substring(1);
      manifest.writeAsStringSync(jsonEncode(decoded), flush: true);
      expect(verify(f).failure, NativeShellManifestFailure.bindingMismatch);

      decoded['files'] = <String, Object>{
        '../escape.bin': <String, Object>{'size': 0, 'sha256': '0' * 64},
      };
      manifest.writeAsStringSync(jsonEncode(decoded), flush: true);
      expect(verify(f).failure, NativeShellManifestFailure.invalidPath);
    });

    test('rejects symlink swaps for file, subdir, manifest, and entry root', () {
      final Directory outside = tempDir();

      final _Fixture f1 = buildFixture();
      final File t1 = outside.childFile('app.aab')
        ..writeAsBytesSync(f1.entry.childFile('app.aab').readAsBytesSync());
      f1.entry.childFile('app.aab').deleteSync();
      f1.entry.childLink('app.aab').createSync(t1.path);
      expect(verify(f1).failure, NativeShellManifestFailure.symlinkDetected);

      final _Fixture f2 = buildFixture();
      final Directory t2 = outside.childDirectory('sub')..createSync();
      t2
          .childFile('lib.so')
          .writeAsBytesSync(f2.entry.childFile('nested/sub/lib.so').readAsBytesSync());
      f2.entry.childDirectory('nested/sub').deleteSync(recursive: true);
      f2.entry.childLink('nested/sub').createSync(t2.path);
      expect(verify(f2).failure, NativeShellManifestFailure.symlinkDetected);

      final _Fixture f3 = buildFixture();
      final File t3 = outside.childFile('manifest.json')
        ..writeAsStringSync(f3.entry.childFile(kNativeShellManifestFileName).readAsStringSync());
      f3.entry.childFile(kNativeShellManifestFileName).deleteSync();
      f3.entry.childLink(kNativeShellManifestFileName).createSync(t3.path);
      expect(verify(f3).failure, NativeShellManifestFailure.symlinkDetected);

      final _Fixture f4 = buildFixture();
      final Directory moved = f4.entry.renameSync(outside.childDirectory('moved').path);
      final Link rootLink = f4.root.childLink('abc123def456')..createSync(moved.path);
      expect(
        verify(f4, entry: fs.directory(rootLink.path)).failure,
        NativeShellManifestFailure.symlinkDetected,
      );
    });

    test('rejects rogue files and missing files', () {
      final _Fixture f1 = buildFixture();
      f1.entry.childFile('nested/rogue.bin').writeAsBytesSync(<int>[9, 9, 9]);
      expect(verify(f1).failure, NativeShellManifestFailure.rogueFile);

      final _Fixture f2 = buildFixture();
      f2.entry.childFile('empty.bin').deleteSync();
      expect(verify(f2).failure, NativeShellManifestFailure.missingFile);
    });

    test('rejects copied cache dir (different root, different machine salt, renamed key)', () {
      final _Fixture f = buildFixture();

      final Directory copiedRoot = tempDir().childDirectory('copied_cache')..createSync();
      final Directory copiedEntry = copiedRoot.childDirectory('abc123def456')..createSync();
      for (final FileSystemEntity entity in f.entry.listSync(recursive: true)) {
        final String rel = fs.path.relative(entity.path, from: f.entry.path);
        if (entity is Directory) {
          copiedEntry.childDirectory(rel).createSync(recursive: true);
        } else if (entity is File) {
          copiedEntry.childFile(rel)
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(entity.readAsBytesSync());
        }
      }
      expect(
        verify(f, entry: copiedEntry, root: copiedRoot).failure,
        NativeShellManifestFailure.bindingMismatch,
      );

      final String otherSalt = NativeShellManifest.loadOrCreateMachineSalt(
        tempDir().childFile(kNativeCacheMachineSaltFileName),
      );
      expect(verify(f, salt: otherSalt).failure, NativeShellManifestFailure.bindingMismatch);

      final Directory renamed = f.entry.renameSync(f.root.childDirectory('other_key').path);
      expect(verify(f, entry: renamed).failure, NativeShellManifestFailure.bindingMismatch);
    });

    test('accepts safe internal relative symlinks (macOS frameworks) and catches tampering', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );
      const key = 'apple_macos_fw';
      final Directory staging = cacheRoot.childDirectory('.tmp-$key-1')..createSync();
      final Directory fw = staging.childDirectory(
        'shell.app/Contents/Frameworks/FlutterMacOS.framework',
      );
      fw.childFile('Versions/A/FlutterMacOS')
        ..createSync(recursive: true)
        ..writeAsBytesSync(utf8.encode('mach-o'));
      fw.childFile('Versions/A/Resources/Info.plist')
        ..createSync(recursive: true)
        ..writeAsStringSync('<plist/>');
      fw.childLink('Versions/Current').createSync('A');
      fw.childLink('FlutterMacOS').createSync('Versions/Current/FlutterMacOS');
      fw.childLink('Resources').createSync('Versions/Current/Resources');

      NativeShellManifest.generate(
        entryDir: staging,
        cacheRoot: cacheRoot,
        machineSalt: salt,
        key: key,
      ).writeTo(staging);
      final Directory entry = staging.renameSync(cacheRoot.childDirectory(key).path);

      final NativeShellManifestVerification ok = NativeShellManifest.verify(
        entryDir: entry,
        cacheRoot: cacheRoot,
        machineSalt: salt,
      );
      expect(ok.isValid, isTrue, reason: ok.detail);
      expect(ok.manifest!.symlinks, <String, String>{
        'shell.app/Contents/Frameworks/FlutterMacOS.framework/FlutterMacOS':
            'Versions/Current/FlutterMacOS',
        'shell.app/Contents/Frameworks/FlutterMacOS.framework/Resources':
            'Versions/Current/Resources',
        'shell.app/Contents/Frameworks/FlutterMacOS.framework/Versions/Current': 'A',
      });

      // Tampering with symlink target must fail with symlinkDetected.
      final Link currentLink = entry.childLink(
        'shell.app/Contents/Frameworks/FlutterMacOS.framework/Versions/Current',
      );
      currentLink.deleteSync();
      currentLink.createSync('B');
      expect(
        NativeShellManifest.verify(
          entryDir: entry,
          cacheRoot: cacheRoot,
          machineSalt: salt,
        ).failure,
        NativeShellManifestFailure.symlinkDetected,
      );

      // Deleting a recorded symlink must fail with missingFile.
      currentLink.deleteSync();
      expect(
        NativeShellManifest.verify(
          entryDir: entry,
          cacheRoot: cacheRoot,
          machineSalt: salt,
        ).failure,
        NativeShellManifestFailure.missingFile,
      );
    });

    test('generate rejects absolute, escaping, and manifest-targeting symlinks', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );
      for (final badTarget in <String>['/etc/passwd', '../../escape', '../manifest.json']) {
        final Directory staging = cacheRoot.childDirectory('.tmp-bad-${badTarget.hashCode}')
          ..createSync();
        staging.childDirectory('sub').createSync();
        staging.childLink('sub/bad').createSync(badTarget);
        expect(
          () => NativeShellManifest.generate(
            entryDir: staging,
            cacheRoot: cacheRoot,
            machineSalt: salt,
            key: 'bad_key',
          ),
          throwsA(isA<FileSystemException>()),
          reason: 'Should reject target: $badTarget',
        );
        staging.deleteSync(recursive: true);
      }
    });

    test('rejects chained symlink escape in generate and verify', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );
      sandbox.childFile('outside').writeAsStringSync('secret');

      // Missing target (dangling) and existing target must both fail generate.
      for (final target in <String>['dirlink/../../outside_missing', 'dirlink/../../outside']) {
        final Directory staging = cacheRoot.childDirectory('.tmp-chain-${target.hashCode}')
          ..createSync();
        staging.childDirectory('a/b').createSync(recursive: true);
        staging.childLink('a/b/dirlink').createSync('..');
        staging.childLink('a/b/escape').createSync(target);
        expect(
          () => NativeShellManifest.generate(
            entryDir: staging,
            cacheRoot: cacheRoot,
            machineSalt: salt,
            key: 'chain_escape',
          ),
          throwsA(isA<FileSystemException>()),
          reason: 'generate should reject chained escape: $target',
        );
        staging.deleteSync(recursive: true);
      }

      // Crafted manifest with chained escape must fail verify with symlinkDetected.
      final _Fixture f = buildFixture();
      f.entry.childDirectory('a/b').createSync(recursive: true);
      f.entry.childLink('a/b/dirlink').createSync('..');
      f.entry.childLink('a/b/escape').createSync('dirlink/../../outside');
      final File manifestFile = f.entry.childFile(kNativeShellManifestFileName);
      final decoded = jsonDecode(manifestFile.readAsStringSync()) as Map<String, Object?>;
      decoded['symlinks'] = <String, String>{
        'a/b/dirlink': '..',
        'a/b/escape': 'dirlink/../../outside',
      };
      manifestFile.writeAsStringSync(jsonEncode(decoded), flush: true);
      expect(verify(f).failure, NativeShellManifestFailure.symlinkDetected);
    });

    test('rejects chained symlink to manifest.json in generate and verify', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );
      final Directory staging = cacheRoot.childDirectory('.tmp-chain-manifest')..createSync();
      staging.childDirectory('a/b').createSync(recursive: true);
      staging.childLink('a/b/dirlink').createSync('..');
      staging.childLink('a/b/to_manifest').createSync('dirlink/../manifest.json');
      expect(
        () => NativeShellManifest.generate(
          entryDir: staging,
          cacheRoot: cacheRoot,
          machineSalt: salt,
          key: 'chain_manifest',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final _Fixture f = buildFixture();
      f.entry.childDirectory('a/b').createSync(recursive: true);
      f.entry.childLink('a/b/dirlink').createSync('..');
      f.entry.childLink('a/b/to_manifest').createSync('dirlink/../manifest.json');
      final File manifestFile = f.entry.childFile(kNativeShellManifestFileName);
      final decoded = jsonDecode(manifestFile.readAsStringSync()) as Map<String, Object?>;
      decoded['symlinks'] = <String, String>{
        'a/b/dirlink': '..',
        'a/b/to_manifest': 'dirlink/../manifest.json',
      };
      manifestFile.writeAsStringSync(jsonEncode(decoded), flush: true);
      expect(verify(f).failure, NativeShellManifestFailure.symlinkDetected);
    });

    test('rejects symlink cycles in generate and verify', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );
      final Directory staging = cacheRoot.childDirectory('.tmp-cycle')..createSync();
      staging.childDirectory('sub').createSync();
      staging.childLink('sub/a').createSync('b');
      staging.childLink('sub/b').createSync('a');
      expect(
        () => NativeShellManifest.generate(
          entryDir: staging,
          cacheRoot: cacheRoot,
          machineSalt: salt,
          key: 'cycle_key',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final _Fixture f = buildFixture();
      f.entry.childDirectory('sub').createSync();
      f.entry.childLink('sub/a').createSync('b');
      f.entry.childLink('sub/b').createSync('a');
      final File manifestFile = f.entry.childFile(kNativeShellManifestFileName);
      final decoded = jsonDecode(manifestFile.readAsStringSync()) as Map<String, Object?>;
      decoded['symlinks'] = <String, String>{'sub/a': 'b', 'sub/b': 'a'};
      manifestFile.writeAsStringSync(jsonEncode(decoded), flush: true);
      expect(verify(f).failure, NativeShellManifestFailure.symlinkDetected);
    });

    test('rejects root-level symlinks and cross-subdir escapes in generate and verify', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );

      final Directory rootStaging = cacheRoot.childDirectory('.tmp-root-link')..createSync();
      rootStaging.childDirectory('sub').createSync();
      rootStaging.childFile('sub/file.bin').writeAsBytesSync(<int>[1]);
      rootStaging.childLink('root_link').createSync('sub/file.bin');
      expect(
        () => NativeShellManifest.generate(
          entryDir: rootStaging,
          cacheRoot: cacheRoot,
          machineSalt: salt,
          key: 'root_link_key',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final _Fixture f1 = buildFixture();
      f1.entry.childLink('root_link').createSync('nested/sub/lib.so');
      final File m1 = f1.entry.childFile(kNativeShellManifestFileName);
      final d1 = jsonDecode(m1.readAsStringSync()) as Map<String, Object?>;
      d1['symlinks'] = <String, String>{'root_link': 'nested/sub/lib.so'};
      m1.writeAsStringSync(jsonEncode(d1), flush: true);
      expect(verify(f1).failure, NativeShellManifestFailure.symlinkDetected);

      for (final createVictim in <bool>[false, true]) {
        final Directory staging = cacheRoot.childDirectory('.tmp-cross-$createVictim')
          ..createSync();
        staging.childDirectory('shell.app').createSync();
        if (createVictim) {
          staging.childDirectory('victim').createSync();
        }
        staging.childLink('shell.app/Frameworks').createSync('../victim');
        expect(
          () => NativeShellManifest.generate(
            entryDir: staging,
            cacheRoot: cacheRoot,
            machineSalt: salt,
            key: 'cross_subdir',
          ),
          throwsA(isA<FileSystemException>()),
          reason: 'Should reject shell.app/Frameworks -> ../victim (victim exists: $createVictim)',
        );
        staging.deleteSync(recursive: true);
      }

      final _Fixture f2 = buildFixture();
      f2.entry.childDirectory('shell.app').createSync();
      f2.entry.childDirectory('victim').createSync();
      f2.entry.childLink('shell.app/Frameworks').createSync('../victim');
      final File m2 = f2.entry.childFile(kNativeShellManifestFileName);
      final d2 = jsonDecode(m2.readAsStringSync()) as Map<String, Object?>;
      d2['symlinks'] = <String, String>{'shell.app/Frameworks': '../victim'};
      m2.writeAsStringSync(jsonEncode(d2), flush: true);
      expect(verify(f2).failure, NativeShellManifestFailure.symlinkDetected);
    });

    test('rejects case-variant symlink chain escapes, manifest targets, and colliding keys', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );

      final Directory chainStaging = cacheRoot.childDirectory('.tmp-case-chain')..createSync();
      chainStaging.childDirectory('a/b').createSync(recursive: true);
      chainStaging.childLink('a/b/dirlink').createSync('..');
      chainStaging.childLink('a/b/escape').createSync('DIRLINK/../../outside_missing');
      expect(
        () => NativeShellManifest.generate(
          entryDir: chainStaging,
          cacheRoot: cacheRoot,
          machineSalt: salt,
          key: 'case_chain',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final Directory manifestStaging = cacheRoot.childDirectory('.tmp-case-manifest')
        ..createSync();
      manifestStaging.childDirectory('sub').createSync();
      manifestStaging.childLink('sub/bad').createSync('../MANIFEST.JSON');
      expect(
        () => NativeShellManifest.generate(
          entryDir: manifestStaging,
          cacheRoot: cacheRoot,
          machineSalt: salt,
          key: 'case_manifest',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final _Fixture f1 = buildFixture();
      final File m1 = f1.entry.childFile(kNativeShellManifestFileName);
      final d1 = jsonDecode(m1.readAsStringSync()) as Map<String, Object?>;
      d1['symlinks'] = <String, String>{
        'a/b/dirlink': '..',
        'a/b/escape': 'DIRLINK/../../outside_missing',
      };
      m1.writeAsStringSync(jsonEncode(d1), flush: true);
      expect(verify(f1).failure, NativeShellManifestFailure.symlinkDetected);

      final _Fixture f2 = buildFixture();
      final File m2 = f2.entry.childFile(kNativeShellManifestFileName);
      final d2 = jsonDecode(m2.readAsStringSync()) as Map<String, Object?>;
      d2['symlinks'] = <String, String>{'sub/Link': 'target_a', 'sub/link': 'target_b'};
      m2.writeAsStringSync(jsonEncode(d2), flush: true);
      expect(verify(f2).failure, NativeShellManifestFailure.invalidPath);
    });

    test('bindingMac authenticates manifest symlinks', () {
      final Directory sandbox = tempDir();
      final Directory cacheRoot = sandbox.childDirectory('cache')..createSync(recursive: true);
      final String salt = NativeShellManifest.loadOrCreateMachineSalt(
        sandbox.childFile(kNativeCacheMachineSaltFileName),
      );
      const key = 'symlink_mac_key';
      final Directory staging = cacheRoot.childDirectory('.tmp-$key-1')..createSync();
      final Directory sub = staging.childDirectory('shell.app/sub')..createSync(recursive: true);
      sub.childFile('target_a').writeAsStringSync('a');
      sub.childFile('target_b').writeAsStringSync('b');
      sub.childLink('link').createSync('target_a');

      NativeShellManifest.generate(
        entryDir: staging,
        cacheRoot: cacheRoot,
        machineSalt: salt,
        key: key,
      ).writeTo(staging);
      final Directory entry = staging.renameSync(cacheRoot.childDirectory(key).path);
      expect(
        NativeShellManifest.verify(
          entryDir: entry,
          cacheRoot: cacheRoot,
          machineSalt: salt,
        ).isValid,
        isTrue,
      );

      final Link onDisk = entry.childLink('shell.app/sub/link');
      onDisk.deleteSync();
      onDisk.createSync('target_b');
      final File manifestFile = entry.childFile(kNativeShellManifestFileName);
      final decoded = jsonDecode(manifestFile.readAsStringSync()) as Map<String, Object?>;
      decoded['symlinks'] = <String, String>{'shell.app/sub/link': 'target_b'};
      manifestFile.writeAsStringSync(jsonEncode(decoded), flush: true);

      expect(
        NativeShellManifest.verify(
          entryDir: entry,
          cacheRoot: cacheRoot,
          machineSalt: salt,
        ).failure,
        NativeShellManifestFailure.bindingMismatch,
      );
    });
  });
}
