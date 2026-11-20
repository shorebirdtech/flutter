// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:crypto/crypto.dart';

import '../base/file_system.dart';
import '../convert.dart';

/// The name of the file in `bin/internal/` that pins the sha256 of every
/// object the engine named by `bin/internal/engine.version` published.
///
/// Shorebird's release process copies it, byte for byte, from the engine
/// build's attested `shorebird/<engine>/sha256sums.txt`, in the same commit
/// that pins `engine.version`. Lines are in `sha256sum` format:
/// `<64 hex digits>  <path relative to the storage base URL>`.
const kShorebirdEngineSha256sums = 'shorebird_engine.sha256sums';

/// The sha256 digests pinned in `bin/internal/shorebird_engine.sha256sums`,
/// by storage path.
class ShorebirdPinnedChecksums {
  ShorebirdPinnedChecksums(this._sha256ByPath);

  /// Reads the pinned file under [flutterRoot], or returns null when there is
  /// none (Flutter versions released before it existed, or no Flutter root).
  ///
  /// Throws a [FormatException] for a malformed file: a bad pin stops every
  /// download rather than letting one through unchecked.
  static ShorebirdPinnedChecksums? load({
    required FileSystem fileSystem,
    required String? flutterRoot,
  }) {
    if (flutterRoot == null) {
      return null;
    }
    final File file = fileSystem.file(
      fileSystem.path.join(flutterRoot, 'bin', 'internal', kShorebirdEngineSha256sums),
    );
    if (!file.existsSync()) {
      return null;
    }
    return ShorebirdPinnedChecksums(parse(file.readAsStringSync(), source: file.path));
  }

  static final RegExp _line = RegExp(r'^([0-9a-f]{64}) [ *](.+)$');

  /// Parses `sha256sum` output into a map of path to hex digest.
  static Map<String, String> parse(String contents, {String? source}) {
    final sha256ByPath = <String, String>{};
    for (final String line in const LineSplitter().convert(contents)) {
      if (line.trim().isEmpty) {
        continue;
      }
      final RegExpMatch? match = _line.firstMatch(line);
      if (match == null) {
        throw FormatException('Malformed line in ${source ?? kShorebirdEngineSha256sums}', line);
      }
      sha256ByPath[match.group(2)!] = match.group(1)!;
    }
    return sha256ByPath;
  }

  final Map<String, String> _sha256ByPath;

  /// The pinned hex sha256 for [url], or null when the path isn't listed.
  ///
  /// The path is [url] with whichever of [baseUrls] it starts with removed,
  /// so a realm or a `FLUTTER_STORAGE_BASE_URL` mirror finds the same pin.
  String? sha256For(Uri url, Iterable<String> baseUrls) {
    final urlString = url.toString();
    for (final baseUrl in baseUrls) {
      final base = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';
      if (urlString.startsWith(base)) {
        // A base URL given with a trailing slash leaves a doubled one.
        final String path = urlString.substring(base.length).replaceFirst(RegExp('^/+'), '');
        final String? digest = _sha256ByPath[path];
        if (digest != null) {
          return digest;
        }
      }
    }
    return null;
  }
}

/// Hashes a download as it streams and checks it against a pinned sha256.
class ShorebirdSha256Check {
  ShorebirdSha256Check(this.url, this.expected) {
    _sink = sha256.startChunkedConversion(_digest);
  }

  /// Returns a check for [url] if [pins] lists it, or null.
  static ShorebirdSha256Check? forUrl(
    ShorebirdPinnedChecksums? pins,
    Uri url,
    Iterable<String> baseUrls,
  ) {
    final String? expected = pins?.sha256For(url, baseUrls);
    return expected == null ? null : ShorebirdSha256Check(url, expected);
  }

  final Uri url;
  final String expected;
  final _digest = _DigestSink();
  late final ByteConversionSink _sink;

  void add(List<int> chunk) => _sink.add(chunk);

  /// Throws if the bytes added don't hash to [expected].
  void verify() {
    _sink.close();
    final actual = _digest.value.toString();
    if (actual != expected) {
      throw Exception(
        'Expected $url to have sha256 $expected (pinned in bin/internal/'
        '$kShorebirdEngineSha256sums), but was $actual. The download was '
        'corrupted or altered in transit.',
      );
    }
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
