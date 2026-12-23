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

// An RSA-1024 key, made and written the same way: short enough that its
// SPKI's lengths take the one-byte long form (0x81).
const pkcs1Key1024 =
    'MIGJAoGBAL+42pc7lERQyDg24SRtL5/R/652FZSyfJYIrCHiR6xvGD0fIOSnDldqhSx3/SVhm2FZkxWox9GrqsN8sl1UH3pigfxKBpqMRH7ZM2tRczEgDhEbAPoVK3/TjI5ikb0try/FBr8CSif/0lFe3ASt+A5nPtEIj17Z+Zs0BdPzdVxdAgMBAAE=';
const spkiKey1024 =
    'MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQC/uNqXO5REUMg4NuEkbS+f0f+udhWUsnyWCKwh4kesbxg9HyDkpw5XaoUsd/0lYZthWZMVqMfRq6rDfLJdVB96YoH8SgaajER+2TNrUXMxIA4RGwD6FSt/04yOYpG9La8vxQa/Akon/9JRXtwErfgOZz7RCI9e2fmbNAXT83VcXQIDAQAB';

// A toy RSA key (n = 7, e = 3), short enough that every length is one byte:
//   printf '\x30\x06\x02\x01\x07\x02\x01\x03' > tiny.der
//   openssl rsa -RSAPublicKey_in -inform DER -in tiny.der -pubout -outform DER
const tinyPkcs1Key = 'MAYCAQcCAQM=';
const tinySpkiKey = 'MBowDQYJKoZIhvcNAQEBBQADCQAwBgIBBwIBAw==';

// An Ed25519 key's SPKI (`openssl genpkey -algorithm ed25519`, then
// `openssl pkey -pubout -outform DER`): the engine reads only RSA.
const ed25519SpkiKey = 'MCowBQYDK2VwAyEANL92mc7eBpMW7G/AnoTyhu6Smni96WN8ZWGIcVRb+7Y=';

void main() {
  group('spkiPatchPublicKey', () {
    test("writes a PKCS#1 key as openssl's SPKI DER", () {
      expect(spkiPatchPublicKey(pkcs1Key), spkiKey);
      expect(spkiPatchPublicKey(pkcs1Key1024), spkiKey1024);
      expect(spkiPatchPublicKey(tinyPkcs1Key), tinySpkiKey);
    });

    test('passes an SPKI key through unchanged', () {
      expect(spkiPatchPublicKey(spkiKey), spkiKey);
      expect(spkiPatchPublicKey(spkiKey1024), spkiKey1024);
      expect(spkiPatchPublicKey(tinySpkiKey), tinySpkiKey);
    });

    test('writes a URL-safe base64 key in standard base64', () {
      // The updater decodes standard base64 only.
      String urlSafe(String key) => key.replaceAll('+', '-').replaceAll('/', '_');
      expect(spkiPatchPublicKey(urlSafe(spkiKey)), spkiKey);
      expect(spkiPatchPublicKey(urlSafe(pkcs1Key)), spkiKey);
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
      ('PKCS#1 with a length in two bytes where one is DER', 'MIEGAgEHAgED'),
      ('PKCS#1 with a leading zero length byte', 'MIIABgIBBwIBAw=='),
      ('PKCS#1 with empty INTEGERs', 'MAQCAAIA'),
      ('PKCS#1 with a negative modulus', 'MAYCAYcCAQM='),
      ('an Ed25519 SPKI', ed25519SpkiKey),
      ('an RSA-PSS SPKI', 'MBowDQYJKoZIhvcNAQEKBQADCQAwBgIBBwIBAw=='),
      ('an SPKI whose key has unused bits', 'MBowDQYJKoZIhvcNAQEBBQADCQEwBgIBBwIBAw=='),
      ('an SPKI with an empty algorithm and key', 'MAQwAAMA'),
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
