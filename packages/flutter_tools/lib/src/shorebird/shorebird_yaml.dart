// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

import '../base/file_system.dart';
import '../globals.dart' as globals;
import 'shorebird_public_key.dart';

void updateShorebirdYaml(
  String? flavor,
  String shorebirdYamlPath, {
  required String? publicKey,
  String? releaseVersion,
  String? appId,
}) {
  final File shorebirdYaml = globals.fs.file(shorebirdYamlPath);
  if (!shorebirdYaml.existsSync()) {
    throw Exception('shorebird.yaml not found at $shorebirdYamlPath');
  }
  final YamlDocument input = loadYamlDocument(shorebirdYaml.readAsStringSync());
  final yamlMap = input.contents as YamlMap;
  final Map<String, dynamic> compiled = compileShorebirdYaml(
    yamlMap,
    flavor: flavor,
    publicKey: publicKey,
    releaseVersion: releaseVersion,
    appId: appId,
  );
  // Currently we write out over the same yaml file, we should fix this to
  // write to a new .json file instead and avoid naming confusion between the
  // input and compiled files.
  final yamlEditor = YamlEditor('');
  yamlEditor.update(<Object?>[], compiled);
  shorebirdYaml.writeAsStringSync(yamlEditor.toString(), flush: true);
}

String appIdForFlavor(YamlMap yamlMap, {required String? flavor}) {
  if (flavor == null || flavor.isEmpty) {
    final defaultAppId = yamlMap['app_id'] as String?;
    if (defaultAppId == null || defaultAppId.isEmpty) {
      throw Exception('Cannot find "app_id" in shorebird.yaml');
    }
    return defaultAppId;
  }

  final yamlFlavors = yamlMap['flavors'] as YamlMap?;
  if (yamlFlavors == null) {
    throw Exception('Cannot find "flavors" in shorebird.yaml.');
  }
  final flavorAppId = yamlFlavors[flavor] as String?;
  if (flavorAppId == null || flavorAppId.isEmpty) {
    throw Exception('Cannot find "app_id" for $flavor in shorebird.yaml');
  }
  return flavorAppId;
}

Map<String, dynamic> compileShorebirdYaml(
  YamlMap yamlMap, {
  required String? flavor,
  required String? publicKey,
  String? releaseVersion,
  String? appId,
}) {
  // An add-to-app module released with a Shorebird flavor gets that flavor's
  // app ID from the shorebird CLI, since a module can't be built with
  // Flutter's --flavor.
  final compiled = <String, dynamic>{'app_id': appId ?? appIdForFlavor(yamlMap, flavor: flavor)};
  void copyIfSet(String key) {
    if (yamlMap[key] != null) {
      compiled[key] = yamlMap[key];
    }
  }

  copyIfSet('base_url');
  copyIfSet('auto_update');
  copyIfSet('patch_verification');
  copyIfSet('crash_reporting');
  if (publicKey != null) {
    compiled['patch_public_key'] = spkiPatchPublicKey(publicKey);
  }
  // An add-to-app module's own version, which the updater sends as
  // release_version in place of the host app's version.
  if (releaseVersion != null) {
    compiled['release_version'] = releaseVersion;
  }
  return compiled;
}
