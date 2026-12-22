// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// Shorebird: NativeShellCacheStore's file locks across real processes. Lives in
// commands.shard/permeable, not general.shard with the store's unit tests: it
// compiles a worker and starts four Dart VMs, which can't fit general.shard's
// 2-second per-test budget.

import 'dart:convert';
import 'dart:io' as io;

import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';
import 'package:test/test.dart';

import '../../src/common.dart' show getFlutterRoot;

void main() {
  const FileSystem fs = LocalFileSystem();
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

  NativeShellCacheStore makeStore(Directory root, {required Duration orphanTmpAge}) =>
      NativeShellCacheStore(
        fileSystem: fs,
        platform: hostPlatform,
        shorebirdRootOverride: root,
        orphanTmpAge: orphanTmpAge,
      );

  group('NativeShellCacheStore', () {
    test(
      'multi-process lock serializes concurrent put/lookup and protects active staging',
      () async {
        final Directory root = tempDir();
        final Directory scriptDir = tempDir();
        final File worker = scriptDir.childFile('worker.dart')
          ..writeAsStringSync(r'''
import 'dart:io';
import 'package:file/local.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/shorebird/native_shell_cache_store.dart';

void main(List<String> args) {
  const fs = LocalFileSystem();
  final store = NativeShellCacheStore(
    fileSystem: fs,
    platform: const LocalPlatform(),
    shorebirdRootOverride: fs.directory(args[0]),
  );
  final mode = args[1];
  final key = args[2];
  if (mode == 'hold') {
    final readyFile = File(args[3]);
    final status = store.put(key, (stage) {
      stage.childFile('data.txt').writeAsStringSync('from-holder', flush: true);
      readyFile.writeAsStringSync('ready', flush: true);
      sleep(const Duration(milliseconds: 250));
    });
    if (status != NativeShellCachePutStatus.stored) {
      stderr.writeln('unexpected status: $status');
      exit(2);
    }
    return;
  }
  final id = args[3];
  for (var i = 0; i < 4; i++) {
    final putStatus = store.put(key, (stage) {
      stage.childFile('data.txt').writeAsStringSync('worker-$id-$i', flush: true);
    });
    if (putStatus != NativeShellCachePutStatus.stored) {
      stderr.writeln('put failed: $putStatus');
      exit(3);
    }
    final lookup = store.lookup(key, onHit: (dir, manifest) {
      final text = dir.childFile('data.txt').readAsStringSync();
      if (!text.startsWith('worker-')) {
        stderr.writeln('corrupt payload: $text');
        exit(4);
      }
    });
    if (!lookup.isHit) {
      stderr.writeln('lookup failed: ${lookup.status} ${lookup.failure} ${lookup.detail}');
      exit(5);
    }
  }
}
''');

        // Found from FLUTTER_ROOT, never the process cwd, and every subprocess
        // runs in scriptDir: test suites can share a process, and one that
        // changes the cwd to a temp dir it later deletes breaks the others.
        // The repo is a pub workspace: `pub get` at its root writes the
        // config there (as CI does); a `pub get` in flutter_tools alone writes
        // its own.
        final String flutterRoot = getFlutterRoot();
        final File workspaceConfig = fs.file(
          fs.path.join(flutterRoot, '.dart_tool', 'package_config.json'),
        );
        final String packageConfig = workspaceConfig.existsSync()
            ? workspaceConfig.path
            : fs.path.join(
                flutterRoot,
                'packages',
                'flutter_tools',
                '.dart_tool',
                'package_config.json',
              );
        final File cachedDart = fs.file(
          fs.path.join(
            flutterRoot,
            'bin',
            'cache',
            'dart-sdk',
            'bin',
            hostPlatform.isWindows ? 'dart.exe' : 'dart',
          ),
        );
        final String dartExecutable = cachedDart.existsSync()
            ? cachedDart.path
            : io.Platform.resolvedExecutable;
        final File workerDill = scriptDir.childFile('worker.dill');
        final io.ProcessResult compile = await io.Process.run(dartExecutable, <String>[
          'compile',
          'kernel',
          '--packages=$packageConfig',
          '-o',
          workerDill.path,
          worker.path,
        ], workingDirectory: scriptDir.path);
        expect(compile.exitCode, 0, reason: 'compile failed: ${compile.stderr}\n${compile.stdout}');

        // 1. Hold lock in a child process: recoverOrphans skips active .tmp-* and lookup waits.
        final File readyFile = scriptDir.childFile('ready.marker');
        final io.Process holder = await io.Process.start(dartExecutable, <String>[
          workerDill.path,
          root.path,
          'hold',
          'locked-key',
          readyFile.path,
        ], workingDirectory: scriptDir.path);
        final Future<String> holderErr = holder.stderr.transform(utf8.decoder).join();
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 30));
        while (!readyFile.existsSync() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        if (!readyFile.existsSync()) {
          holder.kill();
          fail('holder never signaled ready; stderr: ${await holderErr}');
        }

        final NativeShellCacheStore parentStore = makeStore(root, orphanTmpAge: Duration.zero);
        expect(parentStore.recoverOrphans(), 0);

        final NativeShellCacheLookup waitedHit = parentStore.lookup('locked-key');
        expect(waitedHit.isHit, isTrue);
        expect(waitedHit.entryDir!.childFile('data.txt').readAsStringSync(), 'from-holder');
        expect(await holder.exitCode, 0, reason: await holderErr);

        // 2. Concurrent multi-process writers + readers on the same key.
        final runs = List<Future<io.ProcessResult>>.generate(
          3,
          (int i) => io.Process.run(dartExecutable, <String>[
            workerDill.path,
            root.path,
            'race',
            'shared-key',
            '$i',
          ], workingDirectory: scriptDir.path),
        );
        final List<io.ProcessResult> results = await Future.wait(runs);
        for (final result in results) {
          expect(result.exitCode, 0, reason: 'stderr: ${result.stderr}\nstdout: ${result.stdout}');
        }
        expect(parentStore.lookup('shared-key').isHit, isTrue);
        final List<String> leftoverTmps = parentStore.cacheRoot!
            .listSync(followLinks: false)
            .map((FileSystemEntity e) => fs.path.basename(e.path))
            .where((String name) => name.startsWith('.tmp-'))
            .toList();
        expect(leftoverTmps, isEmpty);
      },
    );
  });
}
