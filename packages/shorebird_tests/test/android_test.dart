// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:test/test.dart';

import 'shorebird_tests.dart';

void main() {
  setUpAll(warmUpTemplateProject);

  group('shorebird android projects', () {
    testWithShorebirdProject('can build an apk', (projectDirectory) async {
      await projectDirectory.runFlutterBuildApk();

      expect(projectDirectory.apkFile().existsSync(), isTrue);
      expect(projectDirectory.shorebirdFile.existsSync(), isTrue);
      expect(projectDirectory.getGeneratedAndroidShorebirdYaml(), completes);
    });

    testWithShorebirdProject(
      'the Gradle plugin reads SHOREBIRD_DOWNLOAD_TOKEN',
      (projectDirectory) async {
        // So that the build has nothing to download before it runs Gradle: the
        // flutter tool refuses this token too.
        await projectDirectory.runFlutterPrecacheAndroid();

        await expectLater(
          projectDirectory.runFlutterBuildApk(
            environment: {'SHOREBIRD_DOWNLOAD_TOKEN': 'not valid'},
          ),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'message',
              allOf(
                contains('FAILURE: Build failed with an exception.'),
                contains('SHOREBIRD_DOWNLOAD_TOKEN is not a valid token.'),
              ),
            ),
          ),
        );
      },
    );

    group('when passing the public key through the environment variable', () {
      testWithShorebirdProject(
        'adds the public key on top of the original file',
        (projectDirectory) async {
          final originalYaml = projectDirectory.shorebirdYaml;

          // A toy RSA key (n = 7, e = 3) as PKCS#1, which the build writes
          // as SubjectPublicKeyInfo (shorebird_public_key_test.dart).
          const base64PublicKey = 'MAYCAQcCAQM=';
          await projectDirectory.runFlutterBuildApk(
            environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
          );

          final generatedYaml = await projectDirectory
              .getGeneratedAndroidShorebirdYaml();

          expect(generatedYaml.keys, containsAll(originalYaml.keys));

          expect(
            generatedYaml['patch_public_key'],
            equals('MBowDQYJKoZIhvcNAQEBBQADCQAwBgIBBwIBAw=='),
          );
        },
      );
    });

    group('when building with a flavor', () {
      testWithShorebirdProject('correctly changes the app id', (
        projectDirectory,
      ) async {
        await projectDirectory.addProjectFlavors();
        projectDirectory.addShorebirdFlavors();

        await projectDirectory.runFlutterBuildApk(flavor: 'internal');

        final generatedYaml = await projectDirectory
            .getGeneratedAndroidShorebirdYaml(flavor: 'internal');

        expect(generatedYaml['app_id'], equals('internal_123'));
      });

      group('when public key passed through environment variable', () {
        testWithShorebirdProject(
          'correctly changes the app id and adds the public key',
          (projectDirectory) async {
            // A toy RSA key (n = 7, e = 3) as PKCS#1, which the build writes
            // as SubjectPublicKeyInfo (shorebird_public_key_test.dart).
            const base64PublicKey = 'MAYCAQcCAQM=';
            await projectDirectory.addProjectFlavors();
            projectDirectory.addShorebirdFlavors();

            await projectDirectory.runFlutterBuildApk(
              flavor: 'internal',
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
            );

            final generatedYaml = await projectDirectory
                .getGeneratedAndroidShorebirdYaml(flavor: 'internal');

            expect(generatedYaml['app_id'], equals('internal_123'));
            expect(
              generatedYaml['patch_public_key'],
              equals('MBowDQYJKoZIhvcNAQEBBQADCQAwBgIBBwIBAw=='),
            );
          },
        );
      });
    });
  });
}
