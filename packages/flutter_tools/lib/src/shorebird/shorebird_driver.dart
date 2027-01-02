// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:package_config/package_config.dart';

import '../base/file_system.dart';
import '../build_info.dart';
import '../build_system/build_system.dart';
import '../convert.dart';
import '../dart/package_map.dart';

/// The `flutter run` flag that turns the driver off.
const kShorebirdDriverFlag = 'driver';

/// Marks a build whose generated entry point registers Flutter Driver.
///
/// A Dart define because those reach the Dart compile inside Gradle and Xcode.
const _kDriverDefine = 'flutter.shorebird_driver=true';

const _kAppPackageConfigName = 'package_config.json';
const _kPackageConfigName = 'shorebird_driver_package_config.json';

/// Turns Flutter Driver on in [buildInfo], so `flutter run` can be driven with
/// no change to the app: the entry point Flutter generates registers it before
/// the app's `main` (`registerShorebirdDriver` in `package:flutter_driver`).
///
/// Returns [buildInfo] as it is for a release build, and for an app that
/// doesn't depend on `flutter_test`, which the driver needs.
Future<BuildInfo> withShorebirdDriver(BuildInfo buildInfo, FileSystem fileSystem) async {
  final File appConfig = fileSystem.file(buildInfo.packageConfigPath);
  // Gradle and Xcode builds read only this name, whatever `--packages` says.
  if (buildInfo.isRelease || appConfig.basename != _kAppPackageConfigName) {
    return buildInfo;
  }
  final File? packageConfig = _writePackageConfig(appConfig);
  if (packageConfig == null) {
    return buildInfo;
  }
  return buildInfo.copyWith(
    dartDefines: <String>[...buildInfo.dartDefines, _kDriverDefine],
    packageConfigPath: packageConfig.path,
    packageConfig: await loadPackageConfig(packageConfig.absolute),
  );
}

/// Whether [withShorebirdDriver] turned the driver on in [buildInfo].
bool hasShorebirdDriver(BuildInfo buildInfo) => buildInfo.dartDefines.contains(_kDriverDefine);

/// The package config to compile the build in [environment] with if it has the
/// driver: the app's, and `flutter_driver`. Null if it doesn't have it.
File? shorebirdDriverPackageConfig(Environment environment) {
  final String? buildMode = environment.defines[kBuildMode];
  if (buildMode == null ||
      BuildMode.fromCliName(buildMode).isRelease ||
      !decodeDartDefines(environment.defines, kDartDefines).contains(_kDriverDefine)) {
    return null;
  }
  return _writePackageConfig(findPackageConfigFileOrDefault(environment.projectDir));
}

/// Rewrites the driver's package config if [buildInfo] has the driver and the
/// app's own has changed since, as after a `pub get` while the app runs.
void refreshShorebirdDriverPackageConfig(BuildInfo buildInfo, FileSystem fileSystem) {
  if (hasShorebirdDriver(buildInfo)) {
    _writePackageConfig(
      fileSystem.file(buildInfo.packageConfigPath).parent.childFile(_kAppPackageConfigName),
    );
  }
}

/// Writes [appConfig] plus `flutter_driver` beside it, where its relative URIs
/// still hold. The app's own file is pub's, which would undo a change to it.
File? _writePackageConfig(File appConfig) {
  if (!appConfig.existsSync()) {
    return null;
  }
  final Object? config = json.decode(appConfig.readAsStringSync());
  if (config case {'packages': final List<Object?> packages}) {
    final Map<String, Object?>? flutterTest = _named('flutter_test', packages);
    if (flutterTest == null) {
      return null;
    }
    if (_named('flutter_driver', packages) == null) {
      packages.add(<String, Object?>{
        ...flutterTest,
        'name': 'flutter_driver',
        'rootUri': (flutterTest['rootUri']! as String).replaceFirst(
          RegExp(r'flutter_test/?$'),
          'flutter_driver',
        ),
      });
    }
    final File file = appConfig.parent.childFile(_kPackageConfigName);
    final String contents = json.encode(config);
    // An unchanged file keeps its time, which hot reload checks.
    if (!file.existsSync() || file.readAsStringSync() != contents) {
      file.writeAsStringSync(contents);
    }
    return file;
  }
  return null;
}

Map<String, Object?>? _named(String name, List<Object?> packages) {
  for (final package in packages) {
    if (package is Map<String, Object?> && package['name'] == name) {
      return package;
    }
  }
  return null;
}
