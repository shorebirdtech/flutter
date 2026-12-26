// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import '../base/common.dart';
import '../base/io.dart';
import '../base/net.dart';
import '../base/platform.dart';
import '../cache.dart';

/// The environment variable holding the token to download Flutter
/// artifacts with, set by the Shorebird CLI.
const kShorebirdDownloadToken = 'SHOREBIRD_DOWNLOAD_TOKEN';

/// Where Flutter's artifacts are fetched from, as in [Cache.storageBaseUrl] but
/// without needing a [Cache], its validation or its warning. An engine realm's
/// host may differ there.
Uri? shorebirdStorageUri(Platform platform) =>
    Uri.tryParse(platform.environment[kFlutterStorageBaseUrl] ?? kShorebirdStorageUrl);

/// Sends [kShorebirdDownloadToken], when set, with a [request] for [url] on the
/// host that serves Flutter's artifacts, and with no other.
///
/// [HttpClient] drops the header when it is redirected to another host, as
/// some downloads are, to a signed URL.
void addShorebirdDownloadToken(HttpClientRequest request, Uri url, Platform platform) {
  final String? token = platform.environment[kShorebirdDownloadToken];
  if (token == null || token.isEmpty) {
    return;
  }
  final Uri? storage = shorebirdStorageUri(platform);
  if (url.isScheme('https') && url.host == storage?.host && url.port == storage?.port) {
    // An invalid header value would be printed in full by the exception it throws.
    if (!RegExp(r'^[A-Za-z0-9._~+/=-]+$').hasMatch(token)) {
      throwToolExit('$kShorebirdDownloadToken is not a valid token.');
    }
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
}
