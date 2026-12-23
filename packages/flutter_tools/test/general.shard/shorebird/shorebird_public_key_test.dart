// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter_tools/src/shorebird/shorebird_public_key.dart';
import 'package:test/test.dart';

// One RSA-2048 key, made with `openssl genrsa -out k.pem 2048`, in both forms:
//   openssl rsa -in k.pem -RSAPublicKey_out -outform DER | base64  (PKCS#1)
//   openssl rsa -in k.pem -pubout -outform DER | base64            (SPKI)
const pkcs1Key =
    'MIIBCgKCAQEA4kp/5heNsy4jGEBQ9ehFyvAp9JIVlwAEybnJ4oOX1dLsD0Neym8KASS1xsPYNzyqo3xTRIQcqJsLmXB2SyYBNeGPKqHvg63Cbze564mc7wF2inCKf8qn5/52qxhUNYdB3/f0J90UDsao9rSWr+B6dywUMKfhVIICcAgEXxRGUJLEUu/lQHIqpPaYTHrb8LbaxmPkjNM915aT45YglWdZ0SX76D7Cv1+ISVeuwfU0AJnndPySiF+Iq4mjJw1TwSyo2trwygZag35QzWNfFql1OY/iGrge84zonMCUtXviiAj2NBvijvAFDt2fgQ2k7kpbI+jS/Ji9fz/IyWA0fnQhwQIDAQAB';
const spkiKey =
    'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA4kp/5heNsy4jGEBQ9ehFyvAp9JIVlwAEybnJ4oOX1dLsD0Neym8KASS1xsPYNzyqo3xTRIQcqJsLmXB2SyYBNeGPKqHvg63Cbze564mc7wF2inCKf8qn5/52qxhUNYdB3/f0J90UDsao9rSWr+B6dywUMKfhVIICcAgEXxRGUJLEUu/lQHIqpPaYTHrb8LbaxmPkjNM915aT45YglWdZ0SX76D7Cv1+ISVeuwfU0AJnndPySiF+Iq4mjJw1TwSyo2trwygZag35QzWNfFql1OY/iGrge84zonMCUtXviiAj2NBvijvAFDt2fgQ2k7kpbI+jS/Ji9fz/IyWA0fnQhwQIDAQAB';

// A toy RSA key (n = 7, e = 3), short enough that every length is one byte:
//   printf '\x30\x06\x02\x01\x07\x02\x01\x03' > tiny.der
//   openssl rsa -RSAPublicKey_in -inform DER -in tiny.der -pubout -outform DER
const tinyPkcs1Key = 'MAYCAQcCAQM=';
const tinySpkiKey = 'MBowDQYJKoZIhvcNAQEBBQADCQAwBgIBBwIBAw==';

// An Ed25519 key's SPKI (`openssl genpkey -algorithm ed25519`, then
// `openssl pkey -pubout -outform DER`): SPKI for an algorithm the engine may
// refuse, which isn't ours to judge here.
const ed25519SpkiKey = 'MCowBQYDK2VwAyEANL92mc7eBpMW7G/AnoTyhu6Smni96WN8ZWGIcVRb+7Y=';

void main() {
  group('spkiPatchPublicKey', () {
    test("writes a PKCS#1 key as openssl's SPKI DER", () {
      expect(spkiPatchPublicKey(pkcs1Key), spkiKey);
      expect(spkiPatchPublicKey(tinyPkcs1Key), tinySpkiKey);
    });

    test('passes an SPKI key through unchanged', () {
      expect(spkiPatchPublicKey(spkiKey), spkiKey);
      expect(spkiPatchPublicKey(tinySpkiKey), tinySpkiKey);
      expect(spkiPatchPublicKey(ed25519SpkiKey), ed25519SpkiKey);
    });

    for (final (String name, String key) in <(String, String)>[
      ('not base64', 'my_public_key'),
      ('empty', ''),
      ('a DER INTEGER, not a SEQUENCE', 'AgEH'),
      ('a SEQUENCE of one INTEGER', 'MAMCAQc='),
      ('a SEQUENCE of three INTEGERs', 'MAkCAQcCAQMCAQE='),
      ('a SEQUENCE with bytes after it', 'MAYCAQcCAQMA'),
      ('a truncated SEQUENCE', 'MAgCAQcCAQM='),
      ('a PKCS#1 key cut short', pkcs1Key.substring(0, 200)),
    ]) {
      test('refuses a key that is $name', () {
        expect(
          () => spkiPatchPublicKey(key),
          throwsA(
            isA<InvalidShorebirdPublicKeyException>().having(
              (InvalidShorebirdPublicKeyException e) => e.toString(),
              'message',
              contains('SHOREBIRD_PUBLIC_KEY'),
            ),
          ),
        );
      });
    }
  });
}
