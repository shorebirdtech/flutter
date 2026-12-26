// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

@TestOn('!windows')
library;

import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file/file.dart' as f;
import 'package:file/local.dart';

import '../../src/common.dart';

const _kRefused = 'signed-in Shorebird account';
const _kCorrupt = 'the downloaded file is corrupt';

/// Runs the real bin/internal/update_dart_sdk.sh, in a Flutter root of its own,
/// against a local server.
void main() {
  const f.FileSystem fileSystem = LocalFileSystem();
  late f.Directory root;
  late HttpServer server;
  late void Function(HttpRequest request) answerZip;
  late List<String?> zipRanges;

  setUp(() async {
    root = fileSystem.systemTempDirectory.createTempSync('shorebird_update_dart_sdk_test.');
    final f.Directory internal = root.childDirectory('bin/internal')..createSync(recursive: true);
    for (final name in <String>[
      'update_dart_sdk.sh',
      'shorebird_dart_sdk_tar_xz.sh',
      'shorebird_check_sha256.sh',
    ]) {
      // Copying keeps the executable bit.
      fileSystem
          .file(fileSystem.path.join(getFlutterRoot(), 'bin', 'internal', name))
          .copySync(internal.childFile(name).path);
    }
    root.childFile('bin/cache/engine.stamp')
      ..createSync(recursive: true)
      ..writeAsStringSync('abc123\n');
    root.childFile('bin/cache/engine.realm').writeAsStringSync('\n');

    zipRanges = <String?>[];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) {
      if (request.uri.path.endsWith('.zip')) {
        zipRanges.add(request.headers.value('range'));
        answerZip(request);
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      unawaited(request.response.close());
    });
  });

  tearDown(() async {
    await server.close(force: true);
    root.deleteSync(recursive: true);
  });

  // The name the script gives the zip on this host.
  f.File zip() =>
      root.childFile('bin/cache/dart-sdk-${Platform.isMacOS ? 'darwin' : 'linux'}-x64.zip');

  Future<ProcessResult> update() {
    return Process.run(
      root.childFile('bin/internal/update_dart_sdk.sh').path,
      <String>[],
      environment: <String, String>{
        ...Platform.environment,
        'FLUTTER_STORAGE_BASE_URL': 'http://127.0.0.1:${server.port}',
        'FLUTTER_HOST_ARCH': 'x64',
        'no_proxy': '127.0.0.1',
      }..remove('SHOREBIRD_DOWNLOAD_TOKEN'),
      includeParentEnvironment: false,
    );
  }

  for (final status in <int>[HttpStatus.unauthorized, HttpStatus.forbidden]) {
    test('says a $status without a token needs a signed-in account', () async {
      answerZip = (HttpRequest request) {
        request.response
          ..statusCode = status
          ..write('refused');
      };
      final ProcessResult result = await update();
      expect(result.exitCode, 1);
      expect(result.stderr, contains('HTTP $status'));
      expect(result.stderr, contains(_kRefused));
      expect(result.stderr, isNot(contains(_kCorrupt)));
      expect(zip().existsSync(), isFalse);
      expect(root.childDirectory('bin/cache/dart-sdk').existsSync(), isFalse);
    });
  }

  test('says so when an interrupted run left part of the zip', () async {
    zip().writeAsStringSync('part');
    answerZip = (HttpRequest request) {
      request.response
        ..statusCode = HttpStatus.unauthorized
        ..write('refused');
    };
    final ProcessResult result = await update();
    expect(result.exitCode, 1);
    expect(result.stderr, contains(_kRefused));
    expect(zip().existsSync(), isFalse);
  });

  test('other errors read as they do upstream', () async {
    answerZip = (HttpRequest request) {
      request.response
        ..statusCode = HttpStatus.notFound
        ..write('not found');
    };
    final ProcessResult result = await update();
    expect(result.exitCode, 1);
    expect(result.stderr, contains(_kCorrupt));
    expect(result.stderr, isNot(contains(_kRefused)));
  });

  void answerWithSdk() {
    final List<int> bytes = ZipEncoder().encode(
      Archive()..addFile(ArchiveFile.string('dart-sdk/version', '1.2.3')),
    )!;
    answerZip = (HttpRequest request) {
      request.response
        ..contentLength = bytes.length
        ..add(bytes);
    };
  }

  void expectInstalled(ProcessResult result) {
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(root.childFile('bin/cache/dart-sdk/version').readAsStringSync(), '1.2.3');
    expect(root.childFile('bin/cache/engine-dart-sdk.stamp').readAsStringSync(), 'abc123\n');
    expect(root.childDirectory('bin/cache/dart-sdk.tmp').existsSync(), isFalse);
  }

  test('installs the zip', () async {
    answerWithSdk();
    expectInstalled(await update());
    expect(zipRanges, <String?>[null]);
  });

  test(
    'retries without a range when the server ignores them',
    () async {
      zip().writeAsStringSync('part');
      answerWithSdk();
      expectInstalled(await update());
      expect(zipRanges, <String?>['bytes=4-', null]);
    },
    // [intended] The script's retry never runs there, upstream's included.
    skip: Platform.isMacOS
        ? "macOS's curl 8.14.1 exits 0, not 33, on a range error when given --retry"
        : false,
  );
}
