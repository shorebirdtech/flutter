// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

/// The DER AlgorithmIdentifier for rsaEncryption (OID 1.2.840.113549.1.1.1)
/// with NULL parameters, as RFC 3279 section 2.3.1 requires.
const _rsaEncryptionAlgorithmIdentifier = <int>[
  0x30, 0x0d, //
  0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01,
  0x05, 0x00,
];

const _tagInteger = 0x02;
const _tagBitString = 0x03;
const _tagSequence = 0x30;

/// Thrown when the patch public key is neither form [spkiPatchPublicKey]
/// reads.
class InvalidShorebirdPublicKeyException implements Exception {
  InvalidShorebirdPublicKeyException(this.reason);

  final String reason;

  @override
  String toString() =>
      'The patch public key (SHOREBIRD_PUBLIC_KEY) is not a base64 DER RSA '
      'public key, as a PKCS#1 RSAPublicKey or a SubjectPublicKeyInfo: $reason';
}

/// The generated (bundled) shorebird.yaml's `patch_public_key` for [key],
/// the patch public key the shorebird CLI passes in `SHOREBIRD_PUBLIC_KEY`.
///
/// The CLI passes base64 of a bare PKCS#1 RSAPublicKey (modulus and exponent),
/// which doesn't say what kind of key it is. This writes it as base64 of a DER
/// SubjectPublicKeyInfo (SPKI, RFC 5280): the same key, with an algorithm
/// identifier in front, the bytes `openssl rsa -pubout -outform DER` writes.
/// The engine built from this revision reads SPKI and dispatches on its
/// algorithm (`ParsePatchPublicKey` in
/// `engine/src/flutter/shell/common/shorebird/engine_callbacks.cc`), so a
/// later release can add signature algorithms without changing how the key
/// is written. A release and its patches build with the same Flutter revision,
/// so they always embed the same form.
///
/// A [key] that is already an RSA SPKI is returned as is (re-encoded in
/// standard base64, the alphabet the updater decodes). Anything else throws
/// [InvalidShorebirdPublicKeyException], since an app built with it would
/// refuse every signed patch. This checks only that the key is RSA in DER of
/// the right shape; whether the engine accepts the key itself (its size, for
/// one) is the engine's call.
String spkiPatchPublicKey(String key) {
  final Uint8List der;
  try {
    der = base64.decode(key);
  } on FormatException catch (error) {
    throw InvalidShorebirdPublicKeyException('not base64 (${error.message})');
  }
  final List<_Der> fields = _sequence(der);
  final tags = <int>[for (final _Der field in fields) field.tag];
  if (_listEquals(tags, const <int>[_tagSequence, _tagBitString])) {
    final _Der algorithm = fields[0];
    final _Der bits = fields[1];
    if (!_listEquals(
      der.sublist(algorithm.offset, algorithm.end),
      _rsaEncryptionAlgorithmIdentifier,
    )) {
      throw InvalidShorebirdPublicKeyException('a SubjectPublicKeyInfo for a key that is not RSA');
    }
    if (bits.start == bits.end || der[bits.start] != 0) {
      throw InvalidShorebirdPublicKeyException('a key BIT STRING with unused bits');
    }
    _checkPkcs1(Uint8List.sublistView(der, bits.start + 1, bits.end));
    return base64.encode(der);
  }
  _checkPkcs1(der);
  // A BIT STRING's content is its count of unused bits (0), then the bits.
  final List<int> bitString = _encode(_tagBitString, <int>[0, ...der]);
  return base64.encode(
    _encode(_tagSequence, <int>[..._rsaEncryptionAlgorithmIdentifier, ...bitString]),
  );
}

/// The elements of the DER SEQUENCE that is the whole of [der].
List<_Der> _sequence(Uint8List der) {
  final outer = _Der.read(der, 0);
  if (outer.tag != _tagSequence || outer.end != der.length) {
    throw InvalidShorebirdPublicKeyException('not a single DER SEQUENCE');
  }
  return outer.children(der);
}

/// Throws unless [der] is a PKCS#1 RSAPublicKey: a SEQUENCE of two positive
/// INTEGERs, the modulus and the exponent.
void _checkPkcs1(Uint8List der) {
  final List<_Der> fields = _sequence(der);
  final bool isPkcs1 =
      fields.length == 2 &&
      fields.every(
        (_Der field) =>
            field.tag == _tagInteger && field.start < field.end && der[field.start] & 0x80 == 0,
      );
  if (!isPkcs1) {
    throw InvalidShorebirdPublicKeyException(
      'expected a positive modulus and exponent, or an RSA algorithm and key',
    );
  }
}

bool _listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

/// DER for [tag] and [content], with a definite length.
List<int> _encode(int tag, List<int> content) {
  final int length = content.length;
  final List<int> lengthBytes;
  if (length < 0x80) {
    lengthBytes = <int>[length];
  } else {
    final bytes = <int>[];
    for (var rest = length; rest > 0; rest >>= 8) {
      bytes.insert(0, rest & 0xff);
    }
    lengthBytes = <int>[0x80 | bytes.length, ...bytes];
  }
  return <int>[tag, ...lengthBytes, ...content];
}

/// One DER element: its tag and where its content starts and ends.
class _Der {
  _Der(this.tag, this.offset, this.start, this.end);

  /// Reads the element at [offset] of [bytes].
  factory _Der.read(Uint8List bytes, int offset) {
    if (offset + 2 > bytes.length) {
      throw InvalidShorebirdPublicKeyException('truncated');
    }
    final int tag = bytes[offset];
    int position = offset + 1;
    int length = bytes[position++];
    if (length & 0x80 != 0) {
      final int count = length & 0x7f;
      // DER has no indefinite length (0x80); four bytes is far beyond any key.
      if (count == 0 || count > 4 || position + count > bytes.length) {
        throw InvalidShorebirdPublicKeyException('bad length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | bytes[position++];
      }
      // DER writes each length in the fewest bytes: the short form below
      // 0x80, and no leading zero byte.
      if (length < 0x80 || bytes[position - count] == 0) {
        throw InvalidShorebirdPublicKeyException('a length not in DER');
      }
    }
    if (position + length > bytes.length) {
      throw InvalidShorebirdPublicKeyException('truncated');
    }
    return _Der(tag, offset, position, position + length);
  }

  final int tag;

  /// Where the element's tag is.
  final int offset;

  /// Where its content starts.
  final int start;
  final int end;

  /// The elements this one's content is made of, which must fill it exactly.
  List<_Der> children(Uint8List bytes) {
    final children = <_Der>[];
    for (int offset = start; offset < end;) {
      final child = _Der.read(bytes, offset);
      if (child.end > end) {
        throw InvalidShorebirdPublicKeyException('truncated');
      }
      children.add(child);
      offset = child.end;
    }
    return children;
  }
}
