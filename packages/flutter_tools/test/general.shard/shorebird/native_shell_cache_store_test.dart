// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:file/file.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';
import 'package:flutter_tools/src/shorebird/native_shell_manifest.dart';
import 'package:test/test.dart';

import '../../src/shorebird_no_sync_file_system.dart';

void main() {
  const FileSystem fs = NoSyncLocalFileSystem();
  const Platform hostPlatform = LocalPlatform();

  Directory tempDir() {
    final Directory dir = fs.systemTempDirectory.createTempSync('native_shell_cache_store_test.');
    addTearDown(() {
      if (dir.existsSync()) {
        dir.deleteSync(recursive: true);
      }
    });
    return dir;
  }

  NativeShellCacheStore makeStore(
    Directory root, {
    int maxBytes = kDefaultNativeShellCacheMaxBytes,
    Duration orphanTmpAge = kDefaultOrphanTmpAge,
    DateTime Function()? clock,
  }) => NativeShellCacheStore(
    fileSystem: fs,
    platform: hostPlatform,
    shorebirdRootOverride: root,
    maxBytes: maxBytes,
    orphanTmpAge: orphanTmpAge,
    clock: clock,
  );

  group('NativeShellCacheStore', () {
    test('resolves ~/.shorebird/cache/native_shells with 5 GB default budget', () {
      final Directory fakeHome = tempDir();
      final posixStore = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(environment: <String, String>{'HOME': fakeHome.path}),
      );
      expect(
        posixStore.cacheRoot!.path,
        fs.path.join(fakeHome.path, '.shorebird', 'cache', 'native_shells'),
      );
      expect(
        posixStore.saltFile!.path,
        fs.path.join(fakeHome.path, '.shorebird', kNativeCacheMachineSaltFileName),
      );
      expect(posixStore.maxBytes, 5 * 1024 * 1024 * 1024);

      final winStore = NativeShellCacheStore(
        fileSystem: fs,
        platform: FakePlatform(
          operatingSystem: 'windows',
          environment: <String, String>{'USERPROFILE': fakeHome.path},
        ),
      );
      expect(
        winStore.cacheRoot!.path,
        fs.path.join(fakeHome.path, '.shorebird', 'cache', 'native_shells'),
      );
    });

    test('put, lookup, atomic overwrite, and invalid key rejection', () {
      final NativeShellCacheStore store = makeStore(tempDir());
      expect(store.lookup('shell-v1').status, NativeShellCacheLookupStatus.miss);

      expect(
        store.put('shell-v1', (Directory stage) {
          stage.childFile('app.aab').writeAsBytesSync(utf8.encode('version-1'));
        }),
        NativeShellCachePutStatus.stored,
      );

      String? readBack;
      final NativeShellCacheLookup hit1 = store.lookup(
        'shell-v1',
        onHit: (Directory dir, NativeShellManifest manifest) {
          readBack = dir.childFile('app.aab').readAsStringSync();
          expect(manifest.key, 'shell-v1');
        },
      );
      expect(hit1.isHit, isTrue);
      expect(readBack, 'version-1');

      // Overwrite existing key (exercises Windows-safe target-exists backup swap).
      expect(
        store.put('shell-v1', (Directory stage) {
          stage.childFile('app.aab').writeAsBytesSync(utf8.encode('version-2'));
        }),
        NativeShellCachePutStatus.stored,
      );
      final NativeShellCacheLookup hit2 = store.lookup('shell-v1');
      expect(hit2.isHit, isTrue);
      expect(hit2.entryDir!.childFile('app.aab').readAsStringSync(), 'version-2');

      for (final bad in <String>['', '.hidden', '..', '../escape', 'a/b', r'a\b']) {
        expect(() => store.lookup(bad), throwsArgumentError);
        expect(() => store.put(bad, (_) {}), throwsArgumentError);
      }
    });

    test('detects and purges corrupted entries (bit-flip, truncated json, rogue, symlink)', () {
      final NativeShellCacheStore store = makeStore(tempDir());
      void seed(String key) {
        expect(
          store.put(key, (Directory stage) {
            stage.childFile('shell.bin').writeAsBytesSync(<int>[1, 2, 3, 4, 5, 6]);
          }),
          NativeShellCachePutStatus.stored,
        );
      }

      seed('bitflip');
      final File target = store.cacheRoot!.childDirectory('bitflip').childFile('shell.bin');
      final Uint8List bytes = target.readAsBytesSync();
      bytes[2] ^= 0x01;
      target.writeAsBytesSync(bytes, flush: true);
      final NativeShellCacheLookup r1 = store.lookup('bitflip');
      expect(r1.status, NativeShellCacheLookupStatus.corrupted);
      expect(r1.failure, NativeShellManifestFailure.fileDigestMismatch);
      expect(store.cacheRoot!.childDirectory('bitflip').existsSync(), isFalse);
      expect(store.lookup('bitflip').status, NativeShellCacheLookupStatus.miss);

      seed('truncated');
      store.cacheRoot!
          .childDirectory('truncated')
          .childFile(kNativeShellManifestFileName)
          .writeAsStringSync('{', flush: true);
      final NativeShellCacheLookup r2 = store.lookup('truncated');
      expect(r2.failure, NativeShellManifestFailure.invalidJson);
      expect(store.cacheRoot!.childDirectory('truncated').existsSync(), isFalse);

      seed('rogue');
      store.cacheRoot!.childDirectory('rogue').childFile('extra.bin').writeAsBytesSync(<int>[9]);
      expect(store.lookup('rogue').failure, NativeShellManifestFailure.rogueFile);
      expect(store.cacheRoot!.childDirectory('rogue').existsSync(), isFalse);

      seed('symlinked');
      final Directory outside = tempDir();
      final Directory moved = store.cacheRoot!
          .childDirectory('symlinked')
          .renameSync(outside.childDirectory('moved').path);
      store.cacheRoot!.childLink('symlinked').createSync(moved.path);
      expect(store.lookup('symlinked').failure, NativeShellManifestFailure.symlinkDetected);
      expect(
        fs.typeSync(store.cacheRoot!.childDirectory('symlinked').path, followLinks: false),
        FileSystemEntityType.notFound,
      );
    });

    test('recoverOrphans removes stale .tmp-* dirs and keeps fresh ones', () {
      var now = DateTime.now();
      final NativeShellCacheStore store = makeStore(
        tempDir(),
        orphanTmpAge: const Duration(minutes: 30),
        clock: () => now,
      );
      store.cacheRoot!.createSync(recursive: true);
      final Directory stale = store.cacheRoot!.childDirectory('.tmp-deadkey-99999')..createSync();
      stale.childFile('partial.bin').writeAsBytesSync(<int>[1, 2]);
      final Directory staleBackup = store.cacheRoot!.childDirectory('.tmp-deadkey-99999-old')
        ..createSync();

      // Fresh: not removed yet.
      expect(store.recoverOrphans(), 0);
      expect(stale.existsSync(), isTrue);
      expect(staleBackup.existsSync(), isTrue);

      // Advance clock past orphanTmpAge: both removed.
      now = now.add(const Duration(hours: 1));
      expect(store.recoverOrphans(), 2);
      expect(stale.existsSync(), isFalse);
      expect(staleBackup.existsSync(), isFalse);
    });

    test('soft LRU trims oldest entries on budget overflow and respects lookup refresh', () {
      var now = DateTime.utc(2026, 12, 16, 12);
      // Each entry has ~200B manifest + 400B payload (~600B); budget fits 2 entries.
      final NativeShellCacheStore store = makeStore(tempDir(), maxBytes: 1400, clock: () => now);
      void writeEntry(String key, int payloadBytes) {
        now = now.add(const Duration(seconds: 10));
        expect(
          store.put(key, (Directory stage) {
            stage.childFile('payload.bin').writeAsBytesSync(Uint8List(payloadBytes));
          }),
          NativeShellCachePutStatus.stored,
        );
      }

      writeEntry('key-a', 400);
      writeEntry('key-b', 400);
      // Touch key-a so key-b becomes the least-recently-used entry.
      now = now.add(const Duration(seconds: 10));
      expect(store.lookup('key-a').isHit, isTrue);

      writeEntry('key-c', 400);
      expect(store.lookup('key-b').status, NativeShellCacheLookupStatus.miss);
      expect(store.lookup('key-a').isHit, isTrue);
      expect(store.lookup('key-c').isHit, isTrue);

      // Soft budget: a single entry exceeding maxBytes still succeeds and is protected.
      writeEntry('key-huge', 2000);
      expect(store.lookup('key-huge').isHit, isTrue);
      expect(store.lookup('key-a').status, NativeShellCacheLookupStatus.miss);
      expect(store.lookup('key-c').status, NativeShellCacheLookupStatus.miss);
    });

    test('falls back cleanly when HOME is missing or cache directory is read-only', () {
      final noHomeStore = NativeShellCacheStore(fileSystem: fs, platform: FakePlatform());
      expect(noHomeStore.put('k1', (_) {}), NativeShellCachePutStatus.readOnlyFallback);
      expect(noHomeStore.lookup('k1').status, NativeShellCacheLookupStatus.miss);
      expect(noHomeStore.recoverOrphans(), 0);
      expect(noHomeStore.trimToBudget(), 0);

      if (hostPlatform.isWindows) {
        return;
      }
      final Directory root = tempDir();
      final NativeShellCacheStore store = makeStore(root);
      expect(
        store.put('existing', (Directory stage) {
          stage.childFile('shell.bin').writeAsBytesSync(utf8.encode('readonly-ok'));
        }),
        NativeShellCachePutStatus.stored,
      );

      final Directory cacheRoot = store.cacheRoot!;
      final Directory locksDir = cacheRoot.childDirectory('.locks');
      io.Process.runSync('chmod', <String>['-R', 'a-w', root.path]);
      addTearDown(() => io.Process.runSync('chmod', <String>['-R', 'u+w', root.path]));

      expect(store.put('new-key', (_) {}), NativeShellCachePutStatus.readOnlyFallback);
      final NativeShellCacheLookup hit = store.lookup('existing');
      expect(hit.isHit, isTrue);
      expect(hit.entryDir!.childFile('shell.bin').readAsStringSync(), 'readonly-ok');
      expect(store.lookup('missing').status, NativeShellCacheLookupStatus.miss);
      expect(store.recoverOrphans(), 0);
      expect(store.trimToBudget(), 0);
      expect(locksDir.existsSync(), isTrue);
    });
  });
}
