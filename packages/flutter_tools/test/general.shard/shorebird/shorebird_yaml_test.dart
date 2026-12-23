// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:flutter_tools/src/shorebird/shorebird_yaml.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  group('ShorebirdYaml', () {
    test('yaml ignores comments', () {
      const yamlContents = '''
# This file is used to configure the Shorebird updater used by your app.
app_id: 6160a7d8-cc18-4928-1233-05b51c0bb02c

# auto_update controls if Shorebird should automatically update in the background on launch.
auto_update: false
''';
      final YamlDocument input = loadYamlDocument(yamlContents);
      final yamlMap = input.contents as YamlMap;
      final Map<String, dynamic> compiled = compileShorebirdYaml(
        yamlMap,
        flavor: null,
        publicKey: null,
      );
      expect(compiled, <String, dynamic>{
        'app_id': '6160a7d8-cc18-4928-1233-05b51c0bb02c',
        'auto_update': false,
      });
    });
    test('flavors', () {
      // These are invalid app_ids but make for easy testing.
      const yamlContents = '''
app_id: 1-a
auto_update: false
flavors:
  foo: 2-a
  bar: 3-a
''';
      final YamlDocument input = loadYamlDocument(yamlContents);
      final yamlMap = input.contents as YamlMap;
      expect(appIdForFlavor(yamlMap, flavor: null), '1-a');
      expect(appIdForFlavor(yamlMap, flavor: 'foo'), '2-a');
      expect(appIdForFlavor(yamlMap, flavor: 'bar'), '3-a');
      expect(() => appIdForFlavor(yamlMap, flavor: 'unknown'), throwsException);
    });
    test('all values', () {
      // These are invalid app_ids but make for easy testing.
      const yamlContents = '''
app_id: 1-a
auto_update: false
flavors:
  foo: 2-a
  bar: 3-a
base_url: https://example.com
patch_verification: strict
''';
      final YamlDocument input = loadYamlDocument(yamlContents);
      final yamlMap = input.contents as YamlMap;
      final Map<String, dynamic> compiled1 = compileShorebirdYaml(
        yamlMap,
        flavor: null,
        publicKey: null,
      );
      expect(compiled1, <String, dynamic>{
        'app_id': '1-a',
        'auto_update': false,
        'base_url': 'https://example.com',
        'patch_verification': 'strict',
      });
      final Map<String, dynamic> compiled2 = compileShorebirdYaml(
        yamlMap,
        flavor: 'foo',
        publicKey: 'MAYCAQcCAQM=',
      );
      expect(compiled2, <String, dynamic>{
        'app_id': '2-a',
        'auto_update': false,
        'base_url': 'https://example.com',
        'patch_verification': 'strict',
        'patch_public_key': 'MBowDQYJKoZIhvcNAQEBBQADCQAwBgIBBwIBAw==',
      });
    });
    test('edit in place', () {
      const yamlContents = '''
app_id: 1-a
auto_update: false
flavors:
  foo: 2-a
  bar: 3-a
base_url: https://example.com
''';
      // Make a temporary file to test editing in place.
      final Directory tempDir = Directory.systemTemp.createTempSync('shorebird_yaml_test.');
      final tempFile = File('${tempDir.path}/shorebird.yaml');
      tempFile.writeAsStringSync(yamlContents);
      updateShorebirdYaml('foo', tempFile.path, publicKey: 'MAYCAQcCAQM=');
      final String updatedContents = tempFile.readAsStringSync();
      // Order is not guaranteed, so parse as YAML to compare.
      final YamlDocument updated = loadYamlDocument(updatedContents);
      final yamlMap = updated.contents as YamlMap;
      expect(yamlMap['app_id'], '2-a');
      expect(yamlMap['auto_update'], false);
      expect(yamlMap['base_url'], 'https://example.com');
    });
    test('copies crash_reporting true and false and omits when unset', () {
      final YamlDocument withTrue = loadYamlDocument('''
app_id: 1-a
crash_reporting: true
''');
      expect(
        compileShorebirdYaml(withTrue.contents as YamlMap, flavor: null, publicKey: null),
        <String, dynamic>{'app_id': '1-a', 'crash_reporting': true},
      );

      final YamlDocument withFalse = loadYamlDocument('''
app_id: 1-a
crash_reporting: false
''');
      expect(
        compileShorebirdYaml(withFalse.contents as YamlMap, flavor: null, publicKey: null),
        <String, dynamic>{'app_id': '1-a', 'crash_reporting': false},
      );

      final YamlDocument withoutKey = loadYamlDocument('''
app_id: 1-a
''');
      final Map<String, dynamic> compiledUnset = compileShorebirdYaml(
        withoutKey.contents as YamlMap,
        flavor: null,
        publicKey: null,
      );
      expect(compiledUnset, <String, dynamic>{'app_id': '1-a'});
      expect(compiledUnset.containsKey('crash_reporting'), isFalse);
    });
    test('updateShorebirdYaml preserves crash_reporting in place', () {
      final Directory tempDir = Directory.systemTemp.createTempSync('shorebird_yaml_test.');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final tempFile = File('${tempDir.path}/shorebird.yaml');

      for (final value in <bool>[true, false]) {
        tempFile.writeAsStringSync('''
app_id: 1-a
crash_reporting: $value
''');
        updateShorebirdYaml(null, tempFile.path, publicKey: null);
        final YamlDocument updated = loadYamlDocument(tempFile.readAsStringSync());
        final yamlMap = updated.contents as YamlMap;
        expect(yamlMap['app_id'], '1-a');
        expect(yamlMap['crash_reporting'], value);
      }
    });
  });
}
