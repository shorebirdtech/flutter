// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/io.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/net.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/cache.dart';
import 'package:flutter_tools/src/shorebird/shorebird_download_token.dart';
import 'package:test/fake.dart';

import '../../src/common.dart';
import '../../src/fakes.dart';

void main() {
  /// The Authorization header sent for [url] with [environment].
  String? sent(String url, Map<String, String> environment) {
    final request = _FakeRequest();
    addShorebirdDownloadToken(request, Uri.parse(url), FakePlatform(environment: environment));
    return request.headers.authorization;
  }

  const token = <String, String>{kShorebirdDownloadToken: 'secret'};

  test('is sent to the default storage host', () {
    expect(sent('$kShorebirdStorageUrl/a.zip', token), 'Bearer secret');
  });

  test('is sent to the storage host that is set, and only to it', () {
    const environment = <String, String>{
      ...token,
      kFlutterStorageBaseUrl: 'https://dev.example.com/base',
    };
    expect(sent('https://dev.example.com/base/a.zip', environment), 'Bearer secret');
    expect(sent('$kShorebirdStorageUrl/a.zip', environment), null);
  });

  test('is sent to no other host, port or scheme', () {
    for (final url in <String>[
      'https://chrome-infra-packages.appspot.com/dl/a',
      'https://storage.googleapis.com/a.zip',
      'https://download.shorebird.dev.example.com/a.zip',
      'https://download.shorebird.dev:8443/a.zip',
      'http://download.shorebird.dev/a.zip',
    ]) {
      expect(sent(url, token), null, reason: url);
    }
  });

  test('is not sent to a storage host that is plain http', () {
    const environment = <String, String>{
      ...token,
      kFlutterStorageBaseUrl: 'http://dev.example.com',
    };
    expect(sent('http://dev.example.com/a.zip', environment), null);
  });

  test('is refused, and not printed, when it is not a valid header value', () {
    for (final value in <String>['secret\n', 'sec ret', 'secret"']) {
      expect(
        () => sent('$kShorebirdStorageUrl/a.zip', <String, String>{kShorebirdDownloadToken: value}),
        throwsToolExit(message: RegExp(r'^SHOREBIRD_DOWNLOAD_TOKEN is not a valid token\.$')),
      );
    }
  });

  test('is not sent when unset or empty', () {
    expect(sent('$kShorebirdStorageUrl/a.zip', <String, String>{}), null);
    expect(
      sent('$kShorebirdStorageUrl/a.zip', <String, String>{kShorebirdDownloadToken: ''}),
      null,
    );
  });

  test('goes with ArtifactUpdater and Net requests, and is never logged', () async {
    final client = _FakeClient();
    final logger = BufferLogger.test(verbose: true);
    final Platform platform = FakePlatform(environment: token);
    final fileSystem = MemoryFileSystem.test();
    final url = Uri.parse('$kShorebirdStorageUrl/a.zip');

    final updater = ArtifactUpdater(
      operatingSystemUtils: FakeOperatingSystemUtils(),
      logger: logger,
      fileSystem: fileSystem,
      tempStorage: fileSystem.currentDirectory.childDirectory('temp')..createSync(),
      httpClient: client,
      platform: platform,
      allowedBaseUrls: <String>[kShorebirdStorageUrl],
    );
    await expectLater(
      updater.downloadFile('a', url, fileSystem.currentDirectory),
      throwsToolExit(),
    );
    final net = Net(httpClientFactory: () => client, logger: logger, platform: platform);
    expect(await net.doesRemoteFileExist(url), false);
    await expectLater(net.fetchUrl(url), throwsToolExit());

    // ArtifactUpdater tries twice.
    expect(
      client.requests.map((_FakeRequest request) => request.headers.authorization),
      List<String>.filled(4, 'Bearer secret'),
    );
    expect('${logger.traceText}${logger.statusText}${logger.errorText}', isNot(contains('secret')));
  });
}

class _FakeClient extends Fake implements HttpClient {
  final requests = <_FakeRequest>[];

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final request = _FakeRequest();
    requests.add(request);
    return request;
  }

  @override
  Future<HttpClientRequest> headUrl(Uri url) => getUrl(url);
}

class _FakeRequest extends Fake implements HttpClientRequest {
  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  Future<HttpClientResponse> close() async => _Unauthorized();
}

class _FakeHeaders extends Fake implements HttpHeaders {
  String? authorization;

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    expect(name, HttpHeaders.authorizationHeader);
    authorization = '$value';
  }
}

class _Unauthorized extends Fake implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.unauthorized;

  @override
  String get reasonPhrase => 'Unauthorized';
}
