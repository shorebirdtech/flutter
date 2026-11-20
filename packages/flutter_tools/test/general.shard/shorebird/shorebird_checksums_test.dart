// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:file_testing/file_testing.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/os.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/shorebird/shorebird_checksums.dart';
import 'package:test/fake.dart';

import '../../src/common.dart';
import '../../src/fake_http_client.dart';

const _kBase = 'https://download.shorebird.dev';
const _kPath = 'flutter_infra_release/flutter/abc123/linux-x64/artifacts.zip';
// sha256 of no bytes, the body FakeHttpClient.any() returns.
const _kSha256OfEmpty = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
const _kOtherSha256 = '0000000000000000000000000000000000000000000000000000000000000000';

void main() {
  group('ShorebirdPinnedChecksums', () {
    test('parses sha256sum lines, text and binary mode', () {
      final Map<String, String> sums = ShorebirdPinnedChecksums.parse(
        '$_kSha256OfEmpty  $_kPath\n'
        '\n'
        '$_kOtherSha256 *shorebird/abc123/aot-tools.dill\r\n',
      );
      expect(sums, <String, String>{
        _kPath: _kSha256OfEmpty,
        'shorebird/abc123/aot-tools.dill': _kOtherSha256,
      });
    });

    test('throws on a malformed line', () {
      expect(
        () => ShorebirdPinnedChecksums.parse('not-a-hash  $_kPath\n', source: 'sums'),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('sums'))),
      );
    });

    test('load returns null without a Flutter root or a pinned file', () {
      final fileSystem = MemoryFileSystem.test();
      expect(ShorebirdPinnedChecksums.load(fileSystem: fileSystem, flutterRoot: null), isNull);
      expect(
        ShorebirdPinnedChecksums.load(fileSystem: fileSystem, flutterRoot: '/flutter'),
        isNull,
      );
    });

    test('load reads bin/internal/shorebird_engine.sha256sums', () {
      final fileSystem = MemoryFileSystem.test();
      _writePins(fileSystem, '$_kSha256OfEmpty  $_kPath\n');
      final ShorebirdPinnedChecksums pins = ShorebirdPinnedChecksums.load(
        fileSystem: fileSystem,
        flutterRoot: '/flutter',
      )!;
      expect(pins.sha256For(Uri.parse('$_kBase/$_kPath'), <String>[_kBase]), _kSha256OfEmpty);
    });

    test('sha256For strips any allowed base, realm or mirror', () {
      final pins = ShorebirdPinnedChecksums(<String, String>{_kPath: _kSha256OfEmpty});
      const mirror = 'https://mirror.example.com/flutter/';
      expect(
        pins.sha256For(Uri.parse('$mirror$_kPath'), <String>[_kBase, mirror]),
        _kSha256OfEmpty,
      );
      const realm = '$_kBase/flutter_archives_v2';
      expect(pins.sha256For(Uri.parse('$realm/$_kPath'), <String>[realm]), _kSha256OfEmpty);
      // FLUTTER_STORAGE_BASE_URL given with a trailing slash.
      expect(pins.sha256For(Uri.parse('$_kBase//$_kPath'), <String>['$_kBase/']), _kSha256OfEmpty);
      expect(pins.sha256For(Uri.parse('$_kBase/other.zip'), <String>[_kBase]), isNull);
      expect(pins.sha256For(Uri.parse('https://elsewhere/$_kPath'), <String>[_kBase]), isNull);
    });
  });

  group('ArtifactUpdater', () {
    late MemoryFileSystem fileSystem;
    late BufferLogger logger;
    String? oldFlutterRoot;

    setUp(() {
      fileSystem = MemoryFileSystem.test();
      logger = BufferLogger.test();
      oldFlutterRoot = Cache.flutterRoot;
      Cache.flutterRoot = '/flutter';
    });

    tearDown(() {
      Cache.flutterRoot = oldFlutterRoot;
    });

    ArtifactUpdater updater() {
      return ArtifactUpdater(
        fileSystem: fileSystem,
        logger: logger,
        operatingSystemUtils: _FakeOperatingSystemUtils(),
        platform: FakePlatform(),
        httpClient: FakeHttpClient.any(),
        tempStorage: fileSystem.currentDirectory.childDirectory('temp')..createSync(),
        allowedBaseUrls: <String>[_kBase],
      );
    }

    Future<void> download(ArtifactUpdater updater) {
      return updater.downloadZipArchive(
        'test message',
        Uri.parse('$_kBase/$_kPath'),
        fileSystem.currentDirectory.childDirectory('out'),
      );
    }

    testWithoutContext('accepts a download matching its pinned sha256', () async {
      _writePins(fileSystem, '$_kSha256OfEmpty  $_kPath\n');
      await download(updater());
      expect(fileSystem.file('out/artifacts'), exists);
    });

    testWithoutContext('refuses a download not matching its pinned sha256', () async {
      _writePins(fileSystem, '$_kOtherSha256  $_kPath\n');
      await expectLater(() => download(updater()), throwsToolExit(message: _kOtherSha256));
      expect(fileSystem.file('out/artifacts'), isNot(exists));
    });

    testWithoutContext('downloads a path the pinned file does not list', () async {
      _writePins(fileSystem, '$_kOtherSha256  some/other/path.zip\n');
      await download(updater());
      expect(fileSystem.file('out/artifacts'), exists);
    });

    testWithoutContext('downloads without a pinned file, as upstream does', () async {
      await download(updater());
      expect(fileSystem.file('out/artifacts'), exists);
    });
  });
}

void _writePins(FileSystem fileSystem, String contents) {
  fileSystem.file('/flutter/bin/internal/$kShorebirdEngineSha256sums')
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);
}

class _FakeOperatingSystemUtils extends Fake implements OperatingSystemUtils {
  @override
  void unzip(File file, Directory targetDirectory) {
    targetDirectory
        .childFile(file.fileSystem.path.basenameWithoutExtension(file.path))
        .createSync();
  }
}
