// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/build_system/build_system.dart';
import 'package:flutter_tools/src/build_system/targets/dart_plugin_registrant.dart';
import 'package:flutter_tools/src/convert.dart';
import 'package:flutter_tools/src/project.dart';
import 'package:flutter_tools/src/shorebird/shorebird_driver.dart';
import 'package:flutter_tools/src/web/file_generators/main_dart.dart';
import 'package:package_config/package_config.dart';

import '../../src/common.dart';
import '../../src/context.dart';

const _registerCall = 'shorebird_driver.registerShorebirdDriver();';

void main() {
  late MemoryFileSystem fileSystem;
  late File appConfig;

  setUp(() {
    fileSystem = MemoryFileSystem.test();
    appConfig = fileSystem.file('.dart_tool/package_config.json')..createSync(recursive: true);
  });

  void writePackages(List<String> names) {
    appConfig.writeAsStringSync(
      json.encode(<String, Object?>{
        'configVersion': 2,
        'packages': <Object?>[
          <String, Object?>{'name': 'app', 'rootUri': '../', 'packageUri': 'lib/'},
          for (final name in names)
            <String, Object?>{
              'name': name,
              'rootUri': 'file:///flutter/packages/$name',
              'packageUri': 'lib/',
              'languageVersion': '3.13',
            },
        ],
      }),
    );
  }

  BuildInfo infoFor(BuildMode mode) => BuildInfo(
    mode,
    null,
    treeShakeIcons: false,
    packageConfigPath: appConfig.path,
    dartDefines: const <String>['A=1'],
  );

  Environment environmentFor(BuildInfo info) => Environment.test(
    fileSystem.currentDirectory,
    artifacts: Artifacts.test(),
    fileSystem: fileSystem,
    logger: BufferLogger.test(),
    processManager: FakeProcessManager.any(),
    generateDartPluginRegistry: true,
    defines: <String, String>{
      kBuildMode: info.mode.cliName,
      kDartDefines: encodeDartDefines(info.dartDefines),
    },
  );

  for (final mode in <BuildMode>[BuildMode.debug, BuildMode.profile]) {
    testWithoutContext("a ${mode.cliName} build can import flutter_driver, and the app's config "
        'is left alone', () async {
      writePackages(<String>['flutter_test']);
      final String before = appConfig.readAsStringSync();

      final BuildInfo info = await withShorebirdDriver(infoFor(mode), fileSystem);

      expect(hasShorebirdDriver(info), isTrue);
      expect(info.dartDefines, contains('A=1'));
      final PackageConfig config = await loadPackageConfig(
        fileSystem.file(info.packageConfigPath).absolute,
      );
      final Package driver = config['flutter_driver']!;
      expect(driver.root, Uri.parse('file:///flutter/packages/flutter_driver/'));
      expect(driver.languageVersion.toString(), '3.13');
      expect(info.packageConfig['flutter_driver'], isNotNull);
      // The app's relative root still resolves.
      expect(config['app']!.root, fileSystem.currentDirectory.uri);
      expect(appConfig.readAsStringSync(), before);
      expect(
        shorebirdDriverPackageConfig(environmentFor(info))!.path,
        fileSystem.file(info.packageConfigPath).absolute.path,
      );
    });
  }

  testWithoutContext('a release build never has the driver', () async {
    writePackages(<String>['flutter_test']);
    final BuildInfo release = infoFor(BuildMode.release);
    expect(await withShorebirdDriver(release, fileSystem), same(release));

    // Not even when Xcode still has the defines of the last `flutter run`.
    final BuildInfo debug = await withShorebirdDriver(infoFor(BuildMode.debug), fileSystem);
    final BuildInfo stale = release.copyWith(dartDefines: debug.dartDefines);
    expect(shorebirdDriverPackageConfig(environmentFor(stale)), isNull);
  });

  testWithoutContext('an app without flutter_test runs as before', () async {
    writePackages(<String>['flutter']);
    final BuildInfo info = infoFor(BuildMode.debug);
    expect(await withShorebirdDriver(info, fileSystem), same(info));
  });

  testWithoutContext("keeps the app's own flutter_driver", () async {
    writePackages(<String>['flutter_test', 'flutter_driver']);
    final BuildInfo info = await withShorebirdDriver(infoFor(BuildMode.debug), fileSystem);
    expect(
      '"name":"flutter_driver"'.allMatches(
        fileSystem.file(info.packageConfigPath).readAsStringSync(),
      ),
      hasLength(1),
    );
  });

  testWithoutContext('picks up a package added while the app runs', () async {
    writePackages(<String>['flutter_test']);
    final BuildInfo info = await withShorebirdDriver(infoFor(BuildMode.debug), fileSystem);
    writePackages(<String>['flutter_test', 'http']);
    refreshShorebirdDriverPackageConfig(info, fileSystem);
    final PackageConfig config = await loadPackageConfig(
      fileSystem.file(info.packageConfigPath).absolute,
    );
    expect(config['http'], isNotNull);
    expect(config['flutter_driver'], isNotNull);
  });

  testUsingContext(
    'the generated registrant registers the driver, plugins or not',
    () async {
      writePackages(<String>['flutter_test']);
      fileSystem.file('pubspec.yaml').writeAsStringSync('name: app\n');
      fileSystem.file('lib/main.dart').createSync(recursive: true);
      fileSystem
          .file('.dart_tool/package_graph.json')
          .writeAsStringSync(
            json.encode(<String, Object?>{
              'configVersion': 1,
              'packages': <Object?>[
                <String, Object?>{
                  'name': 'app',
                  'dependencies': <String>[],
                  'devDependencies': <String>[],
                },
              ],
            }),
          );
      final FlutterProject project = FlutterProject.fromDirectoryTest(fileSystem.currentDirectory);
      final target = DartPluginRegistrantTarget.test(project);

      final BuildInfo info = await withShorebirdDriver(infoFor(BuildMode.debug), fileSystem);
      await target.build(environmentFor(info));
      expect(project.dartPluginRegistrant.readAsStringSync(), contains(_registerCall));

      // `flutter build` in the same folder afterwards.
      await target.build(environmentFor(infoFor(BuildMode.release)));
      expect(project.dartPluginRegistrant.existsSync(), isFalse);
    },
    overrides: <Type, Generator>{
      FileSystem: () => fileSystem,
      ProcessManager: () => FakeProcessManager.any(),
    },
  );

  testWithoutContext("the web entry point registers the driver before the app's main", () {
    String generate({required bool driver}) => generateMainDartFile(
      'package:app/main.dart',
      pluginRegistrantEntrypoint: 'web_plugin_registrant.dart',
      shorebirdDriver: driver,
    );
    final String withDriver = generate(driver: true);
    expect(withDriver.indexOf(_registerCall), isPositive);
    expect(
      withDriver.indexOf(_registerCall),
      lessThan(withDriver.indexOf('entrypoint.main is _UnaryFunction')),
    );
    expect(generate(driver: false), isNot(contains('shorebird')));
  });
}
