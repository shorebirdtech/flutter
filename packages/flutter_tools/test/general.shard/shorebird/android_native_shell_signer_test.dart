// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/android/android_sdk.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/base/version.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_signer.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_zip.dart';
import 'package:test/fake.dart';

import '../../src/common.dart';
import '../../src/fake_process_manager.dart';

const String _groovyBuildGradle = '''
def keystoreProperties = new Properties()
def keystorePropertiesFile = rootProject.file('key.properties')
keystoreProperties.load(new FileInputStream(keystorePropertiesFile))

android {
    signingConfigs {
        release {
            keyAlias keystoreProperties['keyAlias']
            keyPassword keystoreProperties['keyPassword']
            storeFile file(keystoreProperties['storeFile'])
            storePassword keystoreProperties['storePassword']
        }
    }
    buildTypes {
        release {
            signingConfig signingConfigs.release
        }
    }
}
''';

const String _kotlinBuildGradle = '''
val keystorePropertiesFile = rootProject.file("key.properties")
android {
    signingConfigs {
        getByName("debug") {}
        create("release") {
            keyAlias = keystoreProperties.getProperty("keyAlias")
            keyPassword = keystoreProperties.getProperty("keyPassword")
            storeFile = keystoreProperties.getProperty("storeFile")?.let { file(it) }
            storePassword = keystoreProperties.getProperty("storePassword")
        }
    }
    buildTypes {
        getByName("release") {
            signingConfig = signingConfigs.getByName("release")
        }
    }
}
''';

const AndroidSigningTools _tools = AndroidSigningTools(
  zipalignPath: '/sdk/build-tools/36.0.0/zipalign',
  apksignerPath: '/sdk/build-tools/36.0.0/apksigner',
  jarsignerPath: '/jdk/bin/jarsigner',
  environment: <String, String>{'JAVA_HOME': '/jdk'},
);

void main() {
  void writeFile(FileSystem fs, String path, String content) {
    fs.file(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  Directory setupProject(
    FileSystem fs, {
    String buildGradle = _groovyBuildGradle,
    String buildFileName = 'build.gradle',
    String? keyProps =
        'storeFile=upload.jks\nstorePassword=store-pw\nkeyAlias=upload\nkeyPassword=key-pw\n',
    bool createKeystore = true,
  }) {
    final Directory project = fs.directory('/proj')..createSync(recursive: true);
    writeFile(fs, '/proj/android/app/$buildFileName', buildGradle);
    if (keyProps != null) {
      writeFile(fs, '/proj/android/key.properties', keyProps);
    }
    if (createKeystore) {
      writeFile(fs, '/proj/android/app/upload.jks', 'keystore-bytes');
    }
    return project;
  }

  testWithoutContext('discover parses Groovy key.properties and redacts secrets', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(
      fs,
      keyProps:
          '# comment\n'
          '! bang comment\n'
          'storeFile: keys\\=dir/upload.jks\n'
          'storePassword = s\\:ecret \n'
          'keyAlias = upload\n'
          'keyPassword = k\\=secret\n',
      createKeystore: false,
    );
    writeFile(fs, '/proj/android/app/keys=dir/upload.jks', 'ks');

    final signer = AndroidNativeShellSigner(
      fileSystem: fs,
      processManager: FakeProcessManager.empty(),
    );
    final AndroidSigningDiscoveryResult res = signer.discover(projectDirectory: project);
    expect(res.isOk, isTrue);
    expect(res.config!.storeFile.path, '/proj/android/app/keys=dir/upload.jks');
    expect(res.config!.storePassword, 's:ecret ');
    expect(res.config!.keyAlias, 'upload');
    expect(res.config!.keyPassword, 'k=secret');
    expect(res.config.toString(), isNot(contains('s:ecret')));
    expect(res.config.toString(), isNot(contains('k=secret')));
  });

  testWithoutContext('discover supports Kotlin DSL with debug and release signingConfigs', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(
      fs,
      buildGradle: _kotlinBuildGradle,
      buildFileName: 'build.gradle.kts',
    );
    final signer = AndroidNativeShellSigner(
      fileSystem: fs,
      processManager: FakeProcessManager.empty(),
    );
    expect(signer.discover(projectDirectory: project).isOk, isTrue);
  });

  testWithoutContext('discover does not cache key.properties across calls', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(fs);
    final signer = AndroidNativeShellSigner(
      fileSystem: fs,
      processManager: FakeProcessManager.empty(),
    );
    expect(signer.discover(projectDirectory: project).config!.storePassword, 'store-pw');

    writeFile(
      fs,
      '/proj/android/key.properties',
      'storeFile=upload.jks\nstorePassword=rotated-pw\nkeyAlias=upload\nkeyPassword=key-pw\n',
    );
    expect(signer.discover(projectDirectory: project).config!.storePassword, 'rotated-pw');

    fs.file('/proj/android/key.properties').deleteSync();
    expect(
      signer.discover(projectDirectory: project).failure,
      AndroidShellSignFailure.missingKeyProperties,
    );
  });

  testWithoutContext('discover fails closed on missing or invalid key.properties or keystore', () {
    final fs = MemoryFileSystem.test();
    final signer = AndroidNativeShellSigner(
      fileSystem: fs,
      processManager: FakeProcessManager.empty(),
    );
    expect(
      signer.discover(projectDirectory: setupProject(fs, keyProps: null)).failure,
      AndroidShellSignFailure.missingKeyProperties,
    );
    expect(
      signer
          .discover(projectDirectory: setupProject(fs, keyProps: 'storeFile=upload.jks\n'))
          .failure,
      AndroidShellSignFailure.invalidKeyProperties,
    );
    expect(
      signer
          .discover(
            projectDirectory: setupProject(
              fs,
              keyProps:
                  'storeFile=upload.jks\nstorePassword=   \nkeyAlias=upload\nkeyPassword=kp\n',
            ),
          )
          .failure,
      AndroidShellSignFailure.invalidKeyProperties,
    );
    fs.file('/proj/android/app/upload.jks').deleteSync();
    expect(
      signer.discover(projectDirectory: setupProject(fs, createKeystore: false)).failure,
      AndroidShellSignFailure.missingKeystore,
    );
  });

  testWithoutContext('discover fails closed on custom Gradle signing configurations', () {
    final cases = <String, String>{
      'no key.properties ref (commented out)': _groovyBuildGradle.replaceFirst(
        "rootProject.file('key.properties')",
        "rootProject.file('other.properties') // 'key.properties'",
      ),
      'System.getenv inside signingConfigs': _groovyBuildGradle.replaceFirst(
        "keystoreProperties['storePassword']",
        "System.getenv('STORE_PW')",
      ),
      'multiple non-debug signingConfigs': _groovyBuildGradle.replaceFirst(
        'signingConfigs {',
        'signingConfigs {\n staging { keyAlias "a" keyPassword "b" storeFile file("c") storePassword "d" }',
      ),
      'flavor-specific signingConfig': _groovyBuildGradle.replaceFirst(
        'buildTypes {',
        'productFlavors { pro { signingConfig signingConfigs.release } }\nbuildTypes {',
      ),
      'release buildType uses debug signing': _groovyBuildGradle.replaceFirst(
        'signingConfig signingConfigs.release',
        'signingConfig signingConfigs.debug',
      ),
    };
    for (final MapEntry<String, String> entry in cases.entries) {
      final fs = MemoryFileSystem.test();
      final Directory project = setupProject(fs, buildGradle: entry.value);
      final signer = AndroidNativeShellSigner(
        fileSystem: fs,
        processManager: FakeProcessManager.empty(),
      );
      expect(
        signer.discover(projectDirectory: project).failure,
        AndroidShellSignFailure.customGradleSigning,
        reason: entry.key,
      );
    }
  });

  testWithoutContext(
    'signAndVerify APK runs zipalign -P 16 4, apksigner sign (env), and verify',
    () {
      final fs = MemoryFileSystem.test();
      final Directory project = setupProject(fs);
      final File input = fs.file('/out/unsigned.apk')
        ..createSync(recursive: true)
        ..writeAsStringSync('unsigned');
      final File output = fs.file('/out/app-release.apk')..writeAsStringSync('old');

      final pm = FakeProcessManager.list(<FakeCommand>[
        FakeCommand(
          command: const <String>[
            '/sdk/build-tools/36.0.0/zipalign',
            '-f',
            '-P',
            '16',
            '4',
            '/out/unsigned.apk',
            '/out/.shorebird_android_sign_rand0/aligned.apk',
          ],
          onRun: (List<String> args) => writeFile(fs, args.last, 'aligned'),
        ),
        FakeCommand(
          command: const <String>[
            '/sdk/build-tools/36.0.0/apksigner',
            'sign',
            '--ks',
            '/proj/android/app/upload.jks',
            '--ks-key-alias',
            'upload',
            '--ks-pass',
            'env:SHOREBIRD_ANDROID_KS_PASS',
            '--key-pass',
            'env:SHOREBIRD_ANDROID_KEY_PASS',
            '--out',
            '/out/.shorebird_android_sign_rand0/signed.apk',
            '/out/.shorebird_android_sign_rand0/aligned.apk',
          ],
          environment: const <String, String>{
            'JAVA_HOME': '/jdk',
            'SHOREBIRD_ANDROID_KS_PASS': 'store-pw',
            'SHOREBIRD_ANDROID_KEY_PASS': 'key-pw',
          },
          onRun: (List<String> args) {
            expect(args, isNot(contains('store-pw')));
            expect(args, isNot(contains('key-pw')));
            writeFile(fs, '/out/.shorebird_android_sign_rand0/signed.apk', 'signed-apk');
          },
        ),
        const FakeCommand(
          command: <String>[
            '/sdk/build-tools/36.0.0/apksigner',
            'verify',
            '/out/.shorebird_android_sign_rand0/signed.apk',
          ],
        ),
      ]);

      final signer = AndroidNativeShellSigner(fileSystem: fs, processManager: pm);
      final AndroidShellSignResult res = signer.signAndVerify(
        projectDirectory: project,
        inputArchive: input,
        outputArchive: output,
        format: AndroidArchiveFormat.apk,
        tools: _tools,
      );
      expect(res.isOk, isTrue, reason: res.detail);
      expect(output.readAsStringSync(), 'signed-apk');
      expect(fs.directory('/out/.shorebird_android_sign_rand0').existsSync(), isFalse);
      expect(pm, hasNoRemainingExpectations);
    },
  );

  testWithoutContext('signAndVerify AAB runs jarsigner sign (env) and strict verify', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(fs);
    final File input = fs.file('/out/unsigned.aab')
      ..createSync(recursive: true)
      ..writeAsStringSync('unsigned');
    final File output = fs.file('/out/app-release.aab');

    final pm = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: const <String>[
          '/jdk/bin/jarsigner',
          '-keystore',
          '/proj/android/app/upload.jks',
          '-storepass:env',
          'SHOREBIRD_ANDROID_KS_PASS',
          '-keypass:env',
          'SHOREBIRD_ANDROID_KEY_PASS',
          '-signedjar',
          '/out/.shorebird_android_sign_rand0/signed.aab',
          '/out/unsigned.aab',
          'upload',
        ],
        environment: const <String, String>{
          'JAVA_HOME': '/jdk',
          'SHOREBIRD_ANDROID_KS_PASS': 'store-pw',
          'SHOREBIRD_ANDROID_KEY_PASS': 'key-pw',
        },
        onRun: (List<String> _) =>
            writeFile(fs, '/out/.shorebird_android_sign_rand0/signed.aab', 'signed-aab'),
      ),
      const FakeCommand(
        command: <String>[
          '/jdk/bin/jarsigner',
          '-verify',
          '-strict',
          '-keystore',
          '/proj/android/app/upload.jks',
          '-storepass:env',
          'SHOREBIRD_ANDROID_KS_PASS',
          '/out/.shorebird_android_sign_rand0/signed.aab',
          'upload',
        ],
        environment: <String, String>{'JAVA_HOME': '/jdk', 'SHOREBIRD_ANDROID_KS_PASS': 'store-pw'},
      ),
    ]);

    final signer = AndroidNativeShellSigner(fileSystem: fs, processManager: pm);
    final AndroidShellSignResult res = signer.signAndVerify(
      projectDirectory: project,
      inputArchive: input,
      outputArchive: output,
      format: AndroidArchiveFormat.aab,
      tools: _tools,
    );
    expect(res.isOk, isTrue, reason: res.detail);
    expect(output.readAsStringSync(), 'signed-aab');
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('bad keystore fails closed, keeps output untouched, redacts passwords', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(fs);
    final File input = fs.file('/out/unsigned.aab')
      ..createSync(recursive: true)
      ..writeAsStringSync('unsigned');
    final File output = fs.file('/out/app-release.aab')..writeAsStringSync('keep-me');

    final pm = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(
        command: <String>[
          '/jdk/bin/jarsigner',
          '-keystore',
          '/proj/android/app/upload.jks',
          '-storepass:env',
          'SHOREBIRD_ANDROID_KS_PASS',
          '-keypass:env',
          'SHOREBIRD_ANDROID_KEY_PASS',
          '-signedjar',
          '/out/.shorebird_android_sign_rand0/signed.aab',
          '/out/unsigned.aab',
          'upload',
        ],
        exitCode: 1,
        stderr: 'keystore tampered with, password store-pw rejected (key key-pw)',
      ),
    ]);

    final signer = AndroidNativeShellSigner(fileSystem: fs, processManager: pm);
    final AndroidShellSignResult res = signer.signAndVerify(
      projectDirectory: project,
      inputArchive: input,
      outputArchive: output,
      format: AndroidArchiveFormat.aab,
      tools: _tools,
    );
    expect(res.failure, AndroidShellSignFailure.signFailed);
    expect(res.detail, isNot(contains('store-pw')));
    expect(res.detail, isNot(contains('key-pw')));
    expect(output.readAsStringSync(), 'keep-me');
  });

  testWithoutContext('signAndVerify APK verify failure leaves output untouched', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(fs);
    final File input = fs.file('/out/unsigned.apk')
      ..createSync(recursive: true)
      ..writeAsStringSync('unsigned');
    final File output = fs.file('/out/app-release.apk')..writeAsStringSync('keep-apk');

    final pm = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: const <String>[
          '/sdk/build-tools/36.0.0/zipalign',
          '-f',
          '-P',
          '16',
          '4',
          '/out/unsigned.apk',
          '/out/.shorebird_android_sign_rand0/aligned.apk',
        ],
        onRun: (List<String> args) => writeFile(fs, args.last, 'aligned'),
      ),
      FakeCommand(
        command: const <String>[
          '/sdk/build-tools/36.0.0/apksigner',
          'sign',
          '--ks',
          '/proj/android/app/upload.jks',
          '--ks-key-alias',
          'upload',
          '--ks-pass',
          'env:SHOREBIRD_ANDROID_KS_PASS',
          '--key-pass',
          'env:SHOREBIRD_ANDROID_KEY_PASS',
          '--out',
          '/out/.shorebird_android_sign_rand0/signed.apk',
          '/out/.shorebird_android_sign_rand0/aligned.apk',
        ],
        onRun: (List<String> _) =>
            writeFile(fs, '/out/.shorebird_android_sign_rand0/signed.apk', 'bad-apk'),
      ),
      const FakeCommand(
        command: <String>[
          '/sdk/build-tools/36.0.0/apksigner',
          'verify',
          '/out/.shorebird_android_sign_rand0/signed.apk',
        ],
        exitCode: 1,
        stderr: 'DOES NOT VERIFY',
      ),
    ]);

    final signer = AndroidNativeShellSigner(fileSystem: fs, processManager: pm);
    final AndroidShellSignResult res = signer.signAndVerify(
      projectDirectory: project,
      inputArchive: input,
      outputArchive: output,
      format: AndroidArchiveFormat.apk,
      tools: _tools,
    );
    expect(res.failure, AndroidShellSignFailure.verifyFailed);
    expect(output.readAsStringSync(), 'keep-apk');
    expect(fs.directory('/out/.shorebird_android_sign_rand0').existsSync(), isFalse);
  });

  testWithoutContext('tamper-reject fails verify for APK and AAB', () {
    final fs = MemoryFileSystem.test();
    final File apk = fs.file('/out/tampered.apk')
      ..createSync(recursive: true)
      ..writeAsStringSync('bad');
    final File aab = fs.file('/out/tampered.aab')..writeAsStringSync('bad');

    final pm = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(
        command: <String>['/sdk/build-tools/36.0.0/apksigner', 'verify', '/out/tampered.apk'],
        exitCode: 1,
        stderr: 'DOES NOT VERIFY: SHA-256 digest mismatch',
      ),
      const FakeCommand(
        command: <String>['/jdk/bin/jarsigner', '-verify', '-strict', '/out/tampered.aab'],
        exitCode: 1,
        stderr: 'jarsigner: java.lang.SecurityException: invalid SHA-256 digest',
      ),
    ]);

    final signer = AndroidNativeShellSigner(fileSystem: fs, processManager: pm);
    expect(
      signer.verify(archive: apk, format: AndroidArchiveFormat.apk, tools: _tools).failure,
      AndroidShellSignFailure.verifyFailed,
    );
    expect(
      signer.verify(archive: aab, format: AndroidArchiveFormat.aab, tools: _tools).failure,
      AndroidShellSignFailure.verifyFailed,
    );
  });

  testWithoutContext('signAndVerify fails closed when input or required tool is missing', () {
    final fs = MemoryFileSystem.test();
    final Directory project = setupProject(fs);
    final signer = AndroidNativeShellSigner(
      fileSystem: fs,
      processManager: FakeProcessManager.empty(),
    );
    expect(
      signer
          .signAndVerify(
            projectDirectory: project,
            inputArchive: fs.file('/out/missing.apk'),
            outputArchive: fs.file('/out/out.apk'),
            format: AndroidArchiveFormat.apk,
            tools: _tools,
          )
          .failure,
      AndroidShellSignFailure.missingInput,
    );

    final File input = fs.file('/out/in.apk')
      ..createSync(recursive: true)
      ..writeAsStringSync('x');
    expect(
      signer
          .signAndVerify(
            projectDirectory: project,
            inputArchive: input,
            outputArchive: fs.file('/out/out.apk'),
            format: AndroidArchiveFormat.apk,
            tools: const AndroidSigningTools(apksignerPath: '/sdk/apksigner'),
          )
          .failure,
      AndroidShellSignFailure.missingTool,
    );
    expect(
      AndroidSigningTools.resolve(fileSystem: fs, platform: FakePlatform()).jarsignerPath,
      isNull,
    );
  });

  testWithoutContext('fails closed on build-tools older than 35 or zipalign rejecting -P', () {
    final fs = MemoryFileSystem.test();
    for (final v in const <String>['34.0.0', '35.0.0']) {
      writeFile(fs, '/sdk/build-tools/$v/zipalign', '');
      writeFile(fs, '/sdk/build-tools/$v/apksigner', '');
    }

    final AndroidSigningTools oldTools = AndroidSigningTools.resolve(
      fileSystem: fs,
      platform: FakePlatform(),
      androidSdk: _FakeAndroidSdk(Version(34, 0, 0)),
    );
    expect(oldTools.zipalignPath, isNull);
    expect(oldTools.apksignerPath, '/sdk/build-tools/34.0.0/apksigner');

    final AndroidSigningTools newTools = AndroidSigningTools.resolve(
      fileSystem: fs,
      platform: FakePlatform(),
      androidSdk: _FakeAndroidSdk(Version(35, 0, 0)),
    );
    expect(newTools.zipalignPath, '/sdk/build-tools/35.0.0/zipalign');

    final Directory project = setupProject(fs);
    final File input = fs.file('/out/unsigned.apk')
      ..createSync(recursive: true)
      ..writeAsStringSync('unsigned');
    final File output = fs.file('/out/app-release.apk')..writeAsStringSync('keep-apk');

    final signerNoTool = AndroidNativeShellSigner(
      fileSystem: fs,
      processManager: FakeProcessManager.empty(),
    );
    expect(
      signerNoTool
          .signAndVerify(
            projectDirectory: project,
            inputArchive: input,
            outputArchive: output,
            format: AndroidArchiveFormat.apk,
            tools: oldTools,
          )
          .failure,
      AndroidShellSignFailure.missingTool,
    );

    final pm = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(
        command: <String>[
          '/sdk/build-tools/34.0.0/zipalign',
          '-f',
          '-P',
          '16',
          '4',
          '/out/unsigned.apk',
          '/out/.shorebird_android_sign_rand0/aligned.apk',
        ],
        exitCode: 2,
        stderr: 'zipalign: illegal option -- P\nERROR: unknown flag -?',
      ),
    ]);
    final signerDirect = AndroidNativeShellSigner(fileSystem: fs, processManager: pm);
    expect(
      signerDirect
          .signAndVerify(
            projectDirectory: project,
            inputArchive: input,
            outputArchive: output,
            format: AndroidArchiveFormat.apk,
            tools: const AndroidSigningTools(
              zipalignPath: '/sdk/build-tools/34.0.0/zipalign',
              apksignerPath: '/sdk/build-tools/34.0.0/apksigner',
            ),
          )
          .failure,
      AndroidShellSignFailure.zipalignFailed,
    );
    expect(output.readAsStringSync(), 'keep-apk');
    expect(pm, hasNoRemainingExpectations);
  });
}

class _FakeAndroidSdk extends Fake implements AndroidSdk {
  _FakeAndroidSdk(Version buildToolsVersion)
    : latestVersion = _FakeAndroidSdkVersion(buildToolsVersion);

  @override
  final AndroidSdkVersion latestVersion;
}

class _FakeAndroidSdkVersion extends Fake implements AndroidSdkVersion {
  _FakeAndroidSdkVersion(this.buildToolsVersion);

  @override
  final Version buildToolsVersion;

  @override
  String getBuildToolsPath(String binaryName) => '/sdk/build-tools/$buildToolsVersion/$binaryName';
}
