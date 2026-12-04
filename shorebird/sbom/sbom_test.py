#!/usr/bin/env python3
# Copyright 2026 Shorebird. All rights reserved.
"""Tests for sbom.py. Run: python3 shorebird/sbom/sbom_test.py"""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sbom  # pylint: disable=wrong-import-position

DEPS = '''
vars = {
  'skia_git': 'https://skia.googlesource.com',
  'skia_revision': 'aaaa',
  'dart_sdk_git': 'git@github.com:shorebirdtech/dart-sdk.git',
  'dart_sdk_revision': 'dddd',
}
deps = {
  'engine/src/flutter/third_party/skia': Var('skia_git') + '/skia.git' + '@' + Var('skia_revision'),
  'engine/src/flutter/third_party/dart': Var('dart_sdk_git') + '@' + Var('dart_sdk_revision'),
  'engine/src/third_party/abseil-cpp': {
    'url': 'https://flutter.googlesource.com/mirrors/abseil-cpp@bbbb',
    'condition': 'True',
  },
  'engine/src/flutter/third_party/vulkan-deps/vulkan-headers/src':
    'https://flutter.googlesource.com/mirrors/Vulkan-Headers@cccc',
  'engine/src/flutter/third_party/updater': 'https://github.com/shorebirdtech/updater.git@eeee',
  'engine/src/flutter/prebuilts/linux-x64/dart-sdk': {
    'dep_type': 'gcs', 'bucket': 'b', 'objects': [],
  },
  'engine/src/flutter/buildtools/linux-x64/clang': {
    'dep_type': 'cipd', 'packages': [],
  },
  'flutter_tools_outside_engine': 'https://example.com/x.git@ffff',
}
'''

TOOLCHAIN = '//build/toolchain/android:clang_arm64'
HOST = '//build/toolchain/linux:clang_x64'

PROJECT = {
    'build_settings': {
        'build_dir': '//out/ci/android_release_arm64/',
        'default_toolchain': TOOLCHAIN,
    },
    'targets': {
        '//flutter/shell/platform/android:flutter_shell_native': {
            'type': 'shared_library',
            'toolchain': TOOLCHAIN,
            'sources': [
                '//flutter/shell/platform/android/library_loader.cc',
                '//out/ci/android_release_arm64/gen/generated.cc',
            ],
            'deps': [
                '//flutter/third_party/skia:skia',
                '//flutter/shell/common/shorebird:updater',
                '//flutter/third_party/flatbuffers:flatc(%s)' % HOST,
                '//flutter/lib/snapshot:generate_snapshot_bins',
                '//flutter/third_party/dart/runtime:libdart',
            ],
        },
        '//flutter/third_party/skia:skia': {
            'type': 'static_library',
            'toolchain': TOOLCHAIN,
            'sources': ['//flutter/third_party/skia/src/core/SkCanvas.cpp'],
            'public': ['//flutter/third_party/vulkan-deps/vulkan-headers/src/include/vulkan.h'],
            'deps': ['//third_party/abseil-cpp/absl/base:base'],
        },
        '//third_party/abseil-cpp/absl/base:base': {
            'type': 'source_set',
            'toolchain': TOOLCHAIN,
            'sources': ['//third_party/abseil-cpp/absl/base/log_severity.cc'],
            'public': '*',
        },
        '//flutter/third_party/dart/runtime:libdart': {
            'type': 'source_set',
            'toolchain': TOOLCHAIN,
            'sources': [
                '//flutter/third_party/dart/runtime/vm/dart.cc',
                '//flutter/third_party/dart/third_party/double-conversion/src/strtod.cc',
            ],
        },
        '//flutter/shell/common/shorebird:updater': {
            'type': 'source_set',
            'toolchain': TOOLCHAIN,
            'sources': ['//flutter/shell/common/shorebird/updater.cc'],
            'deps': ['//flutter/shell/common/shorebird:build_rust_updater'],
        },
        '//flutter/shell/common/shorebird:build_rust_updater': {
            'type': 'action',
            'toolchain': TOOLCHAIN,
            'args': [
                '--rust-target',
                'aarch64-linux-android',
                '--manifest-dir',
                '../../../flutter/third_party/updater',
            ],
        },
        '//flutter/third_party/flatbuffers:flatc(%s)' % HOST: {
            'type': 'executable',
            'toolchain': HOST,
            'sources': ['//flutter/third_party/flatbuffers/src/flatc.cpp'],
        },
        '//flutter/lib/snapshot:generate_snapshot_bins': {
            'type': 'action',
            'toolchain': TOOLCHAIN,
            'deps': ['//flutter/third_party/sqlite:sqlite'],
        },
        '//flutter/third_party/sqlite:sqlite': {
            'type': 'source_set',
            'toolchain': TOOLCHAIN,
            'sources': ['//flutter/third_party/sqlite/sqlite3.c'],
        },
    },
}


class SbomTest(unittest.TestCase):

  def setUp(self):
    self.tmp = tempfile.TemporaryDirectory()
    self.deps_file = os.path.join(self.tmp.name, 'DEPS')
    with open(self.deps_file, 'w') as f:
      f.write(DEPS)
    self.git_deps, self.vars = sbom.read_deps(self.deps_file)

  def tearDown(self):
    self.tmp.cleanup()

  def test_read_deps_keeps_git_deps_under_engine_src(self):
    self.assertEqual(
        self.git_deps, {
            'engine/src/flutter/third_party/skia': ('https://skia.googlesource.com/skia.git', 'aaaa'),
            'engine/src/flutter/third_party/dart': ('git@github.com:shorebirdtech/dart-sdk.git', 'dddd'),
            'engine/src/third_party/abseil-cpp':
                ('https://flutter.googlesource.com/mirrors/abseil-cpp', 'bbbb'),
            'engine/src/flutter/third_party/vulkan-deps/vulkan-headers/src':
                ('https://flutter.googlesource.com/mirrors/Vulkan-Headers', 'cccc'),
            'engine/src/flutter/third_party/updater':
                ('https://github.com/shorebirdtech/updater.git', 'eeee'),
        }
    )

  def test_package_of_matches_licenses_cpp(self):
    self.assertEqual(sbom.package_of('flutter/lib/ui/painting.cc'), ('flutter', ''))
    self.assertEqual(
        sbom.package_of('flutter/third_party/skia/src/core/SkCanvas.cpp'),
        ('skia', 'flutter/third_party/skia')
    )
    self.assertEqual(
        sbom.package_of('flutter/third_party/dart/third_party/double-conversion/src/strtod.cc'),
        ('double-conversion', 'flutter/third_party/dart/third_party/double-conversion')
    )
    # vulkan-deps and pkg are skipped as package names (kThirdPartyIgnore).
    self.assertEqual(
        sbom.package_of('flutter/third_party/vulkan-deps/vulkan-headers/src/include/vulkan.h'),
        ('vulkan-headers', 'flutter/third_party/vulkan-deps/vulkan-headers')
    )
    self.assertEqual(
        sbom.package_of('flutter/third_party/dart/third_party/pkg/args/lib/args.dart'),
        ('args', 'flutter/third_party/dart/third_party/pkg/args')
    )

  def test_walk_follows_links_not_tools(self):
    paths, updater_args = sbom.walk_project(
        PROJECT, ['//flutter/shell/platform/android:flutter_shell_native']
    )
    self.assertEqual(
        paths, {
            'flutter/shell/platform/android/library_loader.cc',
            'flutter/third_party/skia/src/core/SkCanvas.cpp',
            'flutter/third_party/vulkan-deps/vulkan-headers/src/include/vulkan.h',
            'third_party/abseil-cpp/absl/base/log_severity.cc',
            'flutter/third_party/dart/runtime/vm/dart.cc',
            'flutter/third_party/dart/third_party/double-conversion/src/strtod.cc',
            'flutter/shell/common/shorebird/updater.cc',
        }
    )
    self.assertEqual(
        [sbom.parse_updater_args(a) for a in updater_args],
        [('aarch64-linux-android', '../../../flutter/third_party/updater')],
    )

  def test_walk_skips_separately_shipped_files(self):
    root = '//flutter/shell/platform/windows:flutter_windows'
    icd = '//flutter/third_party/swiftshader/src/Vulkan'
    project = {
        'build_settings': {'build_dir': '//out/ci/host_release/', 'default_toolchain': TOOLCHAIN},
        'targets': {
            root: {
                'type': 'shared_library',
                'toolchain': TOOLCHAIN,
                'sources': ['//flutter/shell/platform/windows/flutter_windows.cc'],
                'deps': ['//flutter/third_party/angle:libEGL_static'],
            },
            '//flutter/third_party/angle:libEGL_static': {
                'type': 'static_library',
                'toolchain': TOOLCHAIN,
                'sources': ['//flutter/third_party/angle/src/libEGL/libEGL.cpp'],
                # data_deps, which gn's JSON lists as deps.
                'deps': [icd + ':swiftshader_libvulkan', icd + ':icd_file'],
            },
            icd + ':swiftshader_libvulkan': {
                'type': 'shared_library',
                'toolchain': TOOLCHAIN,
                'sources': ['//flutter/third_party/swiftshader/src/Vulkan/main.cpp'],
                'deps': ['//flutter/third_party/swiftshader/third_party/marl:marl'],
            },
            icd + ':icd_file': {
                'type': 'copy',
                'toolchain': TOOLCHAIN,
                'sources': ['//flutter/third_party/swiftshader/src/Vulkan/vk_swiftshader_icd.json'],
            },
            '//flutter/third_party/swiftshader/third_party/marl:marl': {
                'type': 'source_set',
                'toolchain': TOOLCHAIN,
                'sources': ['//flutter/third_party/swiftshader/third_party/marl/src/scheduler.cpp'],
            },
        },
    }
    paths, _ = sbom.walk_project(project, [root])
    self.assertEqual(
        paths, {
            'flutter/shell/platform/windows/flutter_windows.cc',
            'flutter/third_party/angle/src/libEGL/libEGL.cpp',
        }
    )

  def test_walk_rejects_unknown_root(self):
    with self.assertRaises(SystemExit):
      sbom.walk_project(PROJECT, ['//nope:nope'])

  def test_components_map_files_to_deps_checkouts(self):
    paths, _ = sbom.walk_project(PROJECT, ['//flutter/shell/platform/android:flutter_shell_native'])
    self.assertEqual(
        sbom.components_for_paths(sorted(paths), self.git_deps), [
            {
                'package': 'abseil-cpp', 'repo': 'engine/src/third_party/abseil-cpp', 'subpath': ''
            },
            {
                'package': 'dart', 'repo': 'engine/src/flutter/third_party/dart', 'subpath': ''
            },
            {
                'package': 'double-conversion', 'repo': 'engine/src/flutter/third_party/dart',
                'subpath': 'third_party/double-conversion'
            },
            {'package': 'flutter', 'repo': '', 'subpath': ''},
            {'package': 'skia', 'repo': 'engine/src/flutter/third_party/skia', 'subpath': ''},
            {
                'package': 'vulkan-headers',
                'repo': 'engine/src/flutter/third_party/vulkan-deps/vulkan-headers/src',
                'subpath': ''
            },
        ]
    )

  def test_parse_cargo_tree(self):
    output = '\n'.join([
        'updater v0.1.0 (/x/library)|Apache-2.0 OR MIT',
        'anyhow v1.0.104|MIT OR Apache-2.0',
        'aho-corasick v1.1.4|Unlicense OR MIT',
        'aho-corasick v1.1.4|Unlicense OR MIT (*)',
        'bipatch v1.0.0 (https://github.com/x/bipatch#abc)|Apache-2.0 OR MIT',
        'log-panics v2.1.0|MIT/Apache-2.0',
    ])
    self.assertEqual(
        sbom.parse_cargo_tree(output), [
            {'name': 'aho-corasick', 'version': '1.1.4', 'license': 'Unlicense OR MIT',
             'registry': True},
            {'name': 'anyhow', 'version': '1.0.104', 'license': 'MIT OR Apache-2.0',
             'registry': True},
            {'name': 'bipatch', 'version': '1.0.0', 'license': 'Apache-2.0 OR MIT',
             'registry': False},
            {'name': 'log-panics', 'version': '2.1.0', 'license': 'MIT OR Apache-2.0',
             'registry': True},
        ]
    )

  def test_cargo_crates_disables_color(self):
    # CI sets CARGO_TERM_COLOR=always, which colors the `(*)` marker so it
    # leaks into the license field.
    calls = []
    original = sbom.subprocess.check_output
    sbom.subprocess.check_output = lambda cmd, **_: calls.append(cmd) or ''
    try:
      sbom.cargo_crates('/x', 'aarch64-linux-android')
    finally:
      sbom.subprocess.check_output = original
    self.assertIn(['--color', 'never'], [calls[0][i:i + 2] for i in range(len(calls[0]))])

  def test_purls(self):
    self.assertEqual(
        sbom.purl_for('git@github.com:shorebirdtech/dart-sdk.git', 'dddd'),
        'pkg:github/shorebirdtech/dart-sdk@dddd'
    )
    self.assertEqual(
        sbom.purl_for('https://skia.googlesource.com/skia.git', 'aaaa'),
        'pkg:generic/skia@aaaa?vcs_url=git%2Bhttps://skia.googlesource.com/skia.git%40aaaa'
    )
    self.assertEqual(
        sbom.purl_for('https://chromium.googlesource.com/external/github.com/google/re2', 'rrrr'),
        'pkg:github/google/re2@rrrr'
    )
    self.assertEqual(
        sbom.purl_for('git@github.com:shorebirdtech/dart-sdk.git', 'dddd', 'third_party/x'),
        'pkg:github/shorebirdtech/dart-sdk@dddd#third_party/x'
    )

  def test_license_expression(self):
    ids = sbom.load_spdx_ids()
    self.assertEqual(sbom.license_expression(['bsd3_clause', 'chromium'], ids), 'BSD-3-Clause')
    self.assertEqual(
        sbom.license_expression(['apache2 or mit', 'MIT'], ids), '(Apache-2.0 OR MIT) AND MIT'
    )
    self.assertEqual(
        sbom.license_expression(['gifencode'], ids), 'LicenseRef-flutter-gifencode'
    )
    self.assertIsNone(sbom.license_expression([], ids))

  def test_spdx_ids_name_real_matchers(self):
    matchers_dir = os.path.join(
        sbom.REPO_ROOT, 'engine', 'src', 'flutter', 'tools', 'licenses_cpp', 'data', 'licenses'
    )
    names = set()
    for name in os.listdir(matchers_dir):
      with open(os.path.join(matchers_dir, name)) as f:
        names.add(f.readline().rstrip('\n'))
    self.assertEqual(set(sbom.load_spdx_ids()) - names, set())

  def test_artifact_bom(self):
    paths, _ = sbom.walk_project(PROJECT, ['//flutter/shell/platform/android:flutter_shell_native'])
    collected = {
        'id': 'android-arm64-release',
        'components': sbom.components_for_paths(sorted(paths), self.git_deps),
        'updater': {
            'rust_targets': ['aarch64-linux-android'],
            'crates': [{'name': 'anyhow', 'version': '1.0.104', 'license': 'MIT OR Apache-2.0',
                        'registry': True}],
            'rustc': '1.99.1',
        },
        'dart_version': '3.14.1',
    }
    collected['components'].append({
        'package': 'txt', 'repo': '', 'subpath': 'engine/src/flutter/third_party/txt'
    })
    emitter = sbom.Emitter(
        'e1', self.git_deps, {'skia': ['bsd3_clause']}, sbom.load_spdx_ids(), {
            'engine/src/third_party/abseil-cpp':
                ('https://github.com/abseil/abseil-cpp', 'upstream1')
        },
        upstream_engine='u2'
    )
    dst = 'flutter_infra_release/flutter/e1/android-arm64-release/artifacts.zip'
    bom = emitter.artifact_bom(dst, [collected])
    self.assertEqual(bom['specVersion'], '1.6')
    self.assertEqual(bom['metadata']['component']['bom-ref'], 'artifact:' + dst)
    by_name = {c['name']: c for c in bom['components']}
    self.assertEqual(
        sorted(by_name), [
            'abseil-cpp', 'anyhow', 'dart', 'double-conversion', 'flutter', 'rust-std', 'skia',
            'txt', 'updater', 'vulkan-headers'
        ]
    )
    self.assertEqual(
        by_name['txt']['purl'],
        'pkg:github/shorebirdtech/flutter@e1#engine/src/flutter/third_party/txt'
    )
    self.assertEqual(
        by_name['dart']['pedigree']['ancestors'][0]['purl'], 'pkg:github/dart-lang/sdk@3.14.1'
    )
    self.assertNotIn('pedigree', by_name['double-conversion'])
    self.assertEqual(
        by_name['flutter']['pedigree']['ancestors'][0]['purl'], 'pkg:github/flutter/flutter@u2'
    )
    self.assertEqual(by_name['flutter']['purl'], 'pkg:github/shorebirdtech/flutter@e1')
    self.assertEqual(by_name['skia']['licenses'], [{'expression': 'BSD-3-Clause'}])
    self.assertEqual(by_name['anyhow']['purl'], 'pkg:cargo/anyhow@1.0.104')
    self.assertEqual(
        by_name['abseil-cpp']['pedigree']['ancestors'][0]['purl'],
        'pkg:github/abseil/abseil-cpp@upstream1'
    )
    deps = {d['ref']: d['dependsOn'] for d in bom['dependencies']}
    self.assertIn(by_name['updater']['bom-ref'], deps['artifact:' + dst])
    self.assertEqual(
        deps[by_name['updater']['bom-ref']],
        ['pkg:cargo/anyhow@1.0.104', 'pkg:generic/rust-std@1.99.1']
    )
    refs = [c['bom-ref'] for c in bom['components']]
    self.assertEqual(len(refs), len(set(refs)))

    release = emitter.release_bom([bom])
    release_deps = {d['ref']: d['dependsOn'] for d in release['dependencies']}
    self.assertEqual(release_deps['release:e1'], ['artifact:' + dst])
    release_refs = [c['bom-ref'] for c in release['components']]
    self.assertEqual(len(release_refs), len(set(release_refs)))
    self.assertNotIn('release:e1', release_refs)
    self.assertNotEqual(release['serialNumber'], bom['serialNumber'])


class ConfigTest(unittest.TestCase):
  """The real shorebird/ci config."""

  def test_every_artifact_sbom_names_a_spec(self):
    spec_ids = set()
    for path in os.listdir(os.path.join(sbom.CI_DIR, 'shards')):
      with open(os.path.join(sbom.CI_DIR, 'shards', path)) as f:
        for shard in json.load(f).values():
          for spec in shard.get('sbom', []):
            self.assertNotIn(spec['id'], spec_ids)
            spec_ids.add(spec['id'])
            self.assertTrue(spec.get('builds') or spec.get('paths'), spec['id'])
            for build in spec.get('builds', []):
              self.assertTrue(build['out_dir'] and build['roots'], spec['id'])
    artifacts = sbom.artifact_specs()
    self.assertTrue(artifacts)
    for dst, ids in artifacts:
      for spec_id in ids:
        self.assertIn(spec_id, spec_ids, dst)

  def test_sbom_paths_in_the_fork_exist(self):
    # Paths in DEPS checkouts (Dart's sdk/lib) aren't in this checkout
    # without a gclient sync.
    git_deps, _ = sbom.read_deps(os.path.join(sbom.REPO_ROOT, 'DEPS'))
    for path in os.listdir(os.path.join(sbom.CI_DIR, 'shards')):
      with open(os.path.join(sbom.CI_DIR, 'shards', path)) as f:
        for shard in json.load(f).values():
          for spec in shard.get('sbom', []):
            for p in spec.get('paths', []):
              if sbom.repo_for(p + '/_', git_deps):
                continue
              self.assertTrue(
                  os.path.isdir(os.path.join(sbom.REPO_ROOT, 'engine', 'src', p)),
                  '%s: %s' % (spec['id'], p),
              )


if __name__ == '__main__':
  unittest.main()
