#!/usr/bin/env python3
#
# Copyright 2013 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.
#
# Usage: scan_deps.py --deps <DEPS file> --output <parsed lockfile>
#
# This script extracts the dependencies provided from the DEPS file and
# finds the appropriate git commit hash per dependency for osv-scanner
# to use in checking for vulnerabilities.
# It is expected that the lockfile output of this script is then
# uploaded using GitHub actions to be used by the osv-scanner reusable action.

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from compatibility_helper import byte_str_decode

SCRIPT_DIR = os.path.dirname(sys.argv[0])
CHECKOUT_ROOT = os.path.realpath(os.path.join(SCRIPT_DIR, '..'))
CHROMIUM_README_FILE = 'third_party/accessibility/README.md'
CHROMIUM_README_COMMIT_LINE = 4  # The fifth line will always contain the commit hash.
CHROMIUM = 'https://chromium.googlesource.com/chromium/src'
DEP_CLONE_DIR = CHECKOUT_ROOT + '/clone-test'
DEPS = os.path.join(CHECKOUT_ROOT, 'DEPS')
UPSTREAM_PREFIX = 'upstream_'

# This scan covers code shipped inside customer apps: the engine runtime
# (libflutter.so, Flutter.framework, FlutterMacOS.framework,
# flutter_windows.dll, libflutter_linux_gtk.so). Host tools distributed with
# the SDK (impellerc, wasm-opt, the Dart SDK's dartdev packages) are out of
# scope; a few host-only deps that upstream's DEPS already maps, like shaderc,
# are scanned anyway.
#
# Git deps in DEPS that are not compiled into the engine runtime, keyed by DEPS
# path, each with why. Every other git dep needs an upstream_ var in DEPS; one
# with neither, or one whose upstream commit can't be resolved, fails this
# script, so a dep is scanned or left out on purpose, never skipped silently.
NOT_SHIPPED = {
    'engine/src/flutter/prebuilts/emsdk':
        'Emscripten toolchain for building CanvasKit; web only',
    'engine/src/flutter/third_party/ai':
        "Dart SDK's MCP server package; host tooling",
    'engine/src/flutter/third_party/dart/third_party/binaryen/src':
        "dart2wasm's optimizer; host tooling",
    'engine/src/flutter/third_party/dart/third_party/pkg/core':
        'Dart packages used by Dart SDK tools; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/ecosystem':
        'Dart packages used by Dart SDK tools; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/i18n':
        'Dart packages used by Dart SDK tools; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/native':
        'Dart packages used by Dart SDK tools; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/sync_http':
        'Dart package used by Dart SDK tests; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/tools':
        'Dart packages used by Dart SDK tools; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/web':
        'Dart package used by Dart SDK tools; not in any engine target',
    'engine/src/flutter/third_party/dart/third_party/pkg/webdriver':
        'Dart package used by Dart SDK tests; not in any engine target',
    'engine/src/flutter/third_party/depot_tools':
        'gclient and build scripts',
    'engine/src/flutter/third_party/pkg/io':
        "dependency override in engine/src/flutter/pubspec.yaml, the engine's Dart tooling",
    'engine/src/flutter/third_party/pkg/node_preamble':
        "dependency override in engine/src/flutter/pubspec.yaml, the engine's Dart tooling",
    'engine/src/flutter/third_party/pkg/vector_math':
        "engine/src/flutter/pubspec.yaml's tooling and the Fuchsia shell; apps get vector_math from pub",
    'engine/src/flutter/third_party/re2':
        'used only by tools/licenses_cpp, a host tool',
    'engine/src/flutter/third_party/sqlite':
        'fetched by DEPS, but no GN target depends on it, so it is in no engine binary',
    'engine/src/flutter/third_party/swiftshader':
        'software Vulkan for unit and golden tests (testonly targets)',
    'engine/src/flutter/third_party/updater':
        'shorebirdtech/updater, our own code; shorebird_third_party_scan.yml scans its Cargo.lock at updater_rev',
    'engine/src/flutter/third_party/vulkan-deps':
        'holds only the DEPS and READMEs for the vulkan-deps/* entries',
    'engine/src/flutter/third_party/vulkan-deps/glslang/src':
        'host shader compiler code for impellerc (through shaderc, which is scanned only because upstream maps it)',
    'engine/src/flutter/third_party/vulkan-deps/lunarg-vulkantools/src':
        "ANGLE's Vulkan debug tooling; not in ANGLE's library targets",
    'engine/src/flutter/third_party/vulkan-deps/spirv-cross/src':
        'impellerc, a host shader compiler',
    'engine/src/flutter/third_party/vulkan-deps/vulkan-loader/src':
        "ANGLE's libvulkan data_dep on Windows (a separate DLL we don't ship); devices use the system loader",
    'engine/src/flutter/third_party/vulkan-deps/vulkan-tools/src':
        "ANGLE's mock ICD data_dep, for tests",
}

# Forks whose pinned commit can't be cloned from CI (shorebirdtech/dart-sdk is
# private), mapped to the DEPS var naming the upstream commit the fork is based
# on.
UPSTREAM_REVISION_VARS = {
    'dart-sdk': 'dart_revision',
}


# Used in parsing the DEPS file.
class VarImpl:
  _env_vars = {
      'host_cpu': 'x64',
      'host_os': 'linux',
  }

  def __init__(self, local_scope):
    self._local_scope = local_scope

  def lookup(self, var_name):
    """Implements the Var syntax."""
    if var_name in self._local_scope.get('vars', {}):
      return self._local_scope['vars'][var_name]
    # Inject default values for env variables.
    if var_name in self._env_vars:
      return self._env_vars[var_name]
    raise Exception('Var is not defined: %s' % var_name)


def extract_deps(deps_file):
  local_scope = {}
  var = VarImpl(local_scope)
  global_scope = {
      'Var': var.lookup,
      'deps_os': {},
  }
  # Read the content.
  with open(deps_file, 'r') as file:
    deps_content = file.read()

  # Eval the content.
  exec(deps_content, global_scope, local_scope)

  if not os.path.exists(DEP_CLONE_DIR):
    os.mkdir(DEP_CLONE_DIR)  # Clone deps with upstream into temporary dir.

  # Extract the deps and filter.
  deps = local_scope.get('deps', {})
  deps_list = local_scope.get('vars')
  filtered_osv_deps = []
  problems = []
  for path in NOT_SHIPPED:
    if path not in deps:
      print(
          '::warning::NOT_SHIPPED in %s lists %s, which is not in DEPS. Remove it.' %
          (os.path.basename(__file__), path)
      )
  for path, dep in deps.items():
    # A git dep is a string, or a dict with a url (emsdk). CIPD and GCS
    # packages, dicts without one, are not supported.
    if isinstance(dep, dict):
      dep = dep.get('url')
    if not isinstance(dep, str):
      continue
    if path in NOT_SHIPPED:
      print('not shipped, not scanned: %s: %s' % (path, NOT_SHIPPED[path]))
      continue

    dep_split = dep.rsplit('@', 1)
    if UPSTREAM_PREFIX + get_dep_name(dep_split[0]) not in deps_list:
      problems.append(
          'DEPS entry %s has no upstream_ var in DEPS and is not in NOT_SHIPPED in %s. '
          'Add one or the other.' % (path, os.path.basename(__file__))
      )
      continue
    ancestor_result = get_common_ancestor([dep_split[0], dep_split[1]], deps_list)
    if ancestor_result:
      filtered_osv_deps.append({
          'package': {'name': ancestor_result[1], 'commit': ancestor_result[0]}
      })
    else:
      problems.append(
          'Could not resolve the upstream commit of DEPS entry %s (%s); it is not scanned. '
          'See the log above for the failed clone, fetch or merge-base.' % (path, dep)
      )

  try:
    # Clean up cloned upstream dependency directory.
    shutil.rmtree(DEP_CLONE_DIR)  # Use shutil.rmtree since dir could be non-empty.
  except OSError as clone_dir_error:
    print('Error cleaning up clone directory: %s : %s' % (DEP_CLONE_DIR, clone_dir_error.strerror))

  osv_result = {
      'packageSource': {'path': deps_file, 'type': 'lockfile'}, 'packages': filtered_osv_deps
  }
  return osv_result, problems


def parse_readme():
  """
  Opens the Flutter Accessibility Library README and uses the commit hash
  found in the README to check for viulnerabilities.
  The commit hash in this README will always be in the same format
  """
  file_path = os.path.join(CHECKOUT_ROOT, CHROMIUM_README_FILE)
  with open(file_path) as file:
    # Read the content of the file opened.
    content = file.readlines()
    commit_line = content[CHROMIUM_README_COMMIT_LINE]
    commit = re.search(r'(?<=\[).*(?=\])', commit_line)

    osv_result = {
        'packageSource': {'path': file_path, 'type': 'lockfile'},
        'packages': [{'package': {'name': CHROMIUM, 'commit': commit.group()}}]
    }

    return osv_result


def upstream_has_commit(upstream, commit):
  """
  Whether upstream serves commit. Fetches into an empty repo, because git
  skips the fetch of a commit it already has locally.

  GitHub serves any commit in a repo's fork network, so this catches a
  mistyped or missing commit but doesn't prove the commit is on upstream.
  """
  probe_dir = DEP_CLONE_DIR + '/.osv-probe'
  shutil.rmtree(probe_dir, ignore_errors=True)
  subprocess.check_output(['git', 'init', '--quiet', probe_dir])
  result = subprocess.run(
      ['git', 'fetch', '--quiet', '--depth=1', '--filter=blob:none', upstream, commit],
      cwd=probe_dir,
      stdout=subprocess.DEVNULL,
      stderr=subprocess.DEVNULL,
  )
  shutil.rmtree(probe_dir, ignore_errors=True)
  return result.returncode == 0


def git_output(dep_dir, args):
  result = subprocess.run(['git'] + args,
                          cwd=dep_dir,
                          stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL)
  return byte_str_decode(result.stdout) if result.returncode == 0 else ''


def get_recorded_upstream_commit(dep_dir, pinned, upstream):
  """
  Returns the upstream commit the mirror's pinned commit records it was
  built from, or None.

  Forks that share no history with upstream, so merge-base can't place them,
  record their upstream commit: llvm-project subtree splits (libcxx) in a
  GitOrigin-RevId trailer, Chromium's copies (zlib, abseil-cpp) as Revision:
  in README.chromium, Flutter's sqlite amalgamation in GIT_REVISION, and
  Chromium's icu only as Version: in README.chromium, which names a release
  tag upstream.
  """
  candidates = []
  message = git_output(dep_dir, ['log', '-1', '--format=%B', pinned])
  candidates += re.findall(r'^GitOrigin-RevId: ([0-9a-f]{40})\s*$', message, re.M)
  readme = git_output(dep_dir, ['show', pinned + ':README.chromium'])
  candidates += re.findall(r'^Revision: ([0-9a-f]{40})\s*$', readme, re.M)
  candidates += re.findall(
      r'^([0-9a-f]{40})\s*$', git_output(dep_dir, ['show', pinned + ':GIT_REVISION'])
  )
  for version in re.findall(r'^Version: ([0-9][0-9.-]*)\s*$', readme, re.M):
    # ICU tags 78 and later as release-78.2, earlier ones as release-77-1.
    for tag in {'refs/tags/release-' + version.replace(a, b) for a, b in (('-', '.'), ('.', '-'))}:
      refs = git_output(dep_dir, ['ls-remote', upstream, tag, tag + '^{}']).splitlines()
      if refs:
        # An annotated tag's peeled ref (^{}), the commit, is listed last.
        candidates.append(refs[-1].split()[0])
  for commit in candidates:
    if upstream_has_commit(upstream, commit):
      return commit
  return None


def get_pin_on_upstream(dep_dir, pinned):
  """
  Returns pinned as a full commit SHA when one of upstream's own branches or
  tags contains it, else None. Expects them in refs/remotes/upstream/ and
  refs/upstream-tags/, apart from the mirror's own refs.

  Shorebird's: flutter/flutter always takes the merge-base with upstream's
  default branch, which maps a pin on a release branch (brotli v1.2.1) back to
  where that branch forked, so osv-scanner reports CVEs the release fixed.

  The cost: OSV knows a commit is vulnerable only if it leads up to the
  recorded fix. A fix recorded only on the default branch doesn't match a
  release-branch pin that lacks it, where the merge-base would have.
  """
  containing_ref = git_output(
      dep_dir, [
          'for-each-ref', '--count=1', '--format=%(refname)', '--contains', pinned,
          'refs/remotes/upstream/', 'refs/upstream-tags/'
      ]
  ).strip()
  if not containing_ref:
    return None
  print('Pinned commit is on upstream, in ' + containing_ref)
  return git_output(dep_dir, ['rev-parse', pinned + '^{commit}']).strip()


def get_dep_name(url):
  """The name a dep's upstream_ var in DEPS uses: the URL's last path segment, up to any '.'."""
  return url.split('/')[-1].split('.')[0]


def get_common_ancestor(dep, deps_list):
  """
  Given an input of a mirrored dep,
  compare to the mapping of deps to their upstream
  in DEPS and find a common ancestor
  commit SHA value.

  This is done by first cloning the mirrored dep,
  then a branch which tracks the upstream.
  From there,  git merge-base operates using the HEAD
  commit SHA of the upstream branch and the pinned
  SHA value of the mirrored branch

  Two cases come first: a mirror that records the upstream commit it was built
  from maps to that commit, and a pin on an upstream branch or tag to itself.
  """
  # dep[0] contains the mirror repo.
  # dep[1] contains the mirror's pinned SHA.
  # upstream is the origin repo.
  dep_name = get_dep_name(dep[0])
  if UPSTREAM_PREFIX + dep_name not in deps_list:
    print('did not find dep: ' + dep_name)
    return None
  try:
    # Get the upstream URL from the mapping in DEPS file.
    upstream = deps_list.get(UPSTREAM_PREFIX + dep_name)
    if dep_name in UPSTREAM_REVISION_VARS:
      commit = deps_list.get(UPSTREAM_REVISION_VARS[dep_name])
      if not upstream_has_commit(upstream, commit):
        print('{upstream} does not serve {commit}'.format(upstream=upstream, commit=commit))
        return None
      print('Upstream commit: ' + commit)
      return commit, upstream
    temp_dep_dir = DEP_CLONE_DIR + '/' + dep_name
    # Clone dependency from mirror.
    subprocess.check_output(['git', 'clone', '--quiet', '--', dep[0], dep_name], cwd=DEP_CLONE_DIR)

    print('attempting to add upstream remote from: {upstream}'.format(upstream=upstream))
    recorded_commit = get_recorded_upstream_commit(temp_dep_dir, dep[1], upstream)
    if recorded_commit:
      print('Upstream commit: ' + recorded_commit)
      return recorded_commit, upstream

    # Fetch the upstream dep as a remote. Shorebird's: upstream's tags go in
    # their own namespace (flutter/flutter's plain fetch mixes them with the
    # mirror's), for get_pin_on_upstream.
    subprocess.check_output(['git', 'remote', 'add', 'upstream', upstream], cwd=temp_dep_dir)
    refspecs = ['+refs/heads/*:refs/remotes/upstream/*', '+refs/tags/*:refs/upstream-tags/*']
    subprocess.check_output(['git', 'fetch', '--quiet', 'upstream'] + refspecs, cwd=temp_dep_dir)
    upstream_pin = get_pin_on_upstream(temp_dep_dir, dep[1])
    if upstream_pin:
      print('Upstream commit: ' + upstream_pin)
      return upstream_pin, upstream

    # Get name of the default branch for upstream (e.g. main/master/etc.).
    default_branch = subprocess.check_output(
        'git remote show upstream ' + "| sed -n \'/HEAD branch/s/.*: //p\'",
        cwd=temp_dep_dir,
        shell=True
    )
    default_branch = byte_str_decode(default_branch)
    default_branch = default_branch.strip()

    # Get the most recent commit from default branch of upstream. Use the full
    # ref: some mirrors have their own upstream/* branches (libexpat's default
    # branch is upstream/master), which make a short name ambiguous.
    commit = subprocess.check_output(
        ['git', 'rev-parse', 'refs/remotes/upstream/' + default_branch],
        cwd=temp_dep_dir,
    )
    commit = byte_str_decode(commit)
    commit = commit.strip()

    # Perform merge-base on most recent default branch commit and pinned mirror commit.
    ancestor_commit = subprocess.check_output(
        'git merge-base {commit} {depUrl}'.format(commit=commit, depUrl=dep[1]),
        cwd=temp_dep_dir,
        shell=True
    )
    ancestor_commit = byte_str_decode(ancestor_commit)
    ancestor_commit = ancestor_commit.strip()
    print('Ancestor commit: ' + ancestor_commit)
    return ancestor_commit, upstream
  except subprocess.CalledProcessError as error:
    print(
        "Subprocess command '{0}' failed with exit code: {1}.".format(
            error.cmd, str(error.returncode)
        )
    )
    if error.output:
      print("Subprocess error output: '{0}'".format(error.output))
  return None


def parse_args(args):
  args = args[1:]
  parser = argparse.ArgumentParser(description='A script to find common ancestor commit SHAs')

  parser.add_argument(
      '--deps',
      '-d',
      type=str,
      help='Input DEPS file to extract.',
      default=os.path.join(CHECKOUT_ROOT, 'DEPS')
  )
  parser.add_argument(
      '--output',
      '-o',
      type=str,
      help='Output osv-scanner compatible deps file.',
      default=os.path.join(CHECKOUT_ROOT, 'osv-lockfile.json')
  )
  parser.add_argument(
      '--problems',
      type=str,
      help='File to write each dep that was not scanned, one per line, for CI to report.',
  )

  return parser.parse_args(args)


def write_manifest(deps, manifest_file):
  output = {'results': deps}
  print(json.dumps(output, indent=2))
  with open(manifest_file, 'w') as manifest:
    json.dump(output, manifest, indent=2)


def main(argv):
  args = parse_args(argv)
  deps, problems = extract_deps(args.deps)
  readme_deps = parse_readme()
  # Write the lockfile even when there are problems, so the deps that did
  # resolve are still scanned.
  write_manifest([deps, readme_deps], args.output)
  if args.problems:
    with open(args.problems, 'w') as problems_file:
      problems_file.writelines(problem + '\n' for problem in problems)
  for problem in problems:
    print('::error::' + problem)
  return 1 if problems else 0


if __name__ == '__main__':
  sys.exit(main(sys.argv))
