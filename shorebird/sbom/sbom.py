#!/usr/bin/env python3
# Copyright 2026 Shorebird. All rights reserved.
"""Build-time CycloneDX SBOMs for the engine artifacts built into apps.

Design: https://app.notion.com/p/429f369b53c981a78406cd9519986389

Two steps, run by _build_engine:

  collect  In a shard, after ninja. For each SBOM spec the shard declares
           (`sbom` in shorebird/ci/shards/*.json), walks GN's target graph
           (`gn gen --ide=json`) from the spec's roots through what gets
           linked, maps every source file to its package (named the way
           licenses_cpp names packages) and to the DEPS checkout it comes
           from, and lists the Rust updater's crates (`cargo tree`). Writes
           <id>.json per spec.

  emit     Once, after all shards. Joins the collected files with DEPS
           (url@rev, upstream ancestry via ci/scan_deps.py) and licenses_cpp's
           --package_licenses_path output, and writes <dst>.cdx.json beside
           every artifact that names specs in its `sbom` field, plus one
           release SBOM, shorebird/<engine>/sbom.cdx.json.
"""

import argparse
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse
import uuid

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.realpath(os.path.join(SCRIPT_DIR, '..', '..'))
CI_DIR = os.path.join(REPO_ROOT, 'shorebird', 'ci')
ENGINE_SRC_PREFIX = 'engine/src/'

FORK_PURL = 'pkg:github/shorebirdtech/flutter'
DOWNLOAD_URL = 'https://download.shorebird.dev/'

# Mirrors GetPackage in tools/licenses_cpp/src/license_checker.cc, run as
# ci/licenses_cpp.sh runs it: working dir engine/src, root package "flutter".
ROOT_PACKAGE = 'flutter'
THIRD_PARTY_IGNORE = ('pkg', 'vulkan-deps')

# Only these are linked into (or bundled by) the target that depends on them.
# Actions and executables reached as deps are build tools: their outputs may
# be embedded (a snapshot, generated code), but their own deps aren't.
#
# Shared libraries, loadable modules and copies are left out too: each makes a
# file of its own, which an artifact holds only when it is the spec's root
# (every root is the one shared library its artifact ships). gn's JSON lists
# data_deps under `deps`, so without this ANGLE's runtime-only deps on the
# SwiftShader Vulkan ICD and the Vulkan loader (separate DLLs that
# windows-x64-flutter.zip doesn't ship) listed SwiftShader, Subzero, LLVM and
# marl in the Windows SBOMs.
FOLLOWED_TYPES = {
    'group',
    'source_set',
    'static_library',
    'rust_library',
    'bundle_data',
    'create_bundle',
}

# What collect names licenses_cpp's --package_licenses_path output (the
# shard with `sbom_licenses` writes it); _build_engine passes it to emit.
PACKAGE_LICENSES = 'package_licenses.json'

UPDATER_ACTION = '//flutter/shell/common/shorebird:build_rust_updater'
UPDATER_DEPS_PATH = 'engine/src/flutter/third_party/updater'
DART_DEPS_PATH = 'engine/src/flutter/third_party/dart'


# ---------------------------------------------------------------------------
# DEPS


class _Var:
  # gclient's built-in variables, as ci/scan_deps.py sets them. They name
  # host-specific checkouts (prebuilts, toolchains), none of them git deps
  # linked into an artifact.
  _BUILTINS = {'host_os': 'linux', 'host_cpu': 'x64'}

  def __init__(self, scope):
    self._scope = scope

  def __call__(self, name):
    deps_vars = self._scope.get('vars', {})
    return deps_vars[name] if name in deps_vars else self._BUILTINS[name]


def read_deps(deps_file):
  """Returns ({path: (url, rev)} for git deps under engine/src, vars)."""
  scope = {}
  with open(deps_file) as f:
    content = f.read()
  exec(content, {'Var': _Var(scope), 'deps_os': {}, 'Str': str}, scope)
  git_deps = {}
  for path, dep in scope.get('deps', {}).items():
    if isinstance(dep, dict):
      if dep.get('dep_type', 'git') != 'git' or 'url' not in dep:
        continue
      dep = dep['url']
    if not isinstance(dep, str) or '@' not in dep or not path.startswith(ENGINE_SRC_PREFIX):
      continue
    url, rev = dep.rsplit('@', 1)
    git_deps[path] = (url, rev)
  return git_deps, scope.get('vars', {})


def repo_for(path, deps_paths):
  """The DEPS checkout holding `path` (relative to engine/src), or '' for the
  fork itself."""
  full = ENGINE_SRC_PREFIX + path
  best = ''
  for dep_path in deps_paths:
    if (full == dep_path or full.startswith(dep_path + '/')) and len(dep_path) > len(best):
      best = dep_path
  return best


# ---------------------------------------------------------------------------
# Packages


def package_of(path):
  """(name, dir) of the package a file belongs to, relative to engine/src."""
  parts = path.split('/')[:-1]
  name, pkg_dir = ROOT_PACKAGE, ''
  after_third_party = False
  after_ignored = False
  for i, part in enumerate(parts):
    if after_ignored:
      after_ignored = False
      name, pkg_dir = part, '/'.join(parts[:i + 1])
    elif after_third_party:
      if part in THIRD_PARTY_IGNORE:
        after_ignored = True
      after_third_party = False
      name, pkg_dir = part, '/'.join(parts[:i + 1])
    elif part == 'third_party':
      after_third_party = True
  return name, pkg_dir


def components_for_paths(paths, deps_paths):
  """Distinct {package, repo, subpath} for source paths (relative to
  engine/src)."""
  seen = {}
  for path in paths:
    name, pkg_dir = package_of(path)
    repo = repo_for(path, deps_paths)
    repo_dir = repo[len(ENGINE_SRC_PREFIX):] if repo else ''
    subpath = ''
    if pkg_dir and pkg_dir != repo_dir:
      if not repo_dir:
        # The fork's own repo root is two levels above engine/src.
        subpath = ENGINE_SRC_PREFIX + pkg_dir
      elif pkg_dir.startswith(repo_dir + '/'):
        subpath = pkg_dir[len(repo_dir) + 1:]
    key = (name, repo, subpath)
    seen[key] = {'package': name, 'repo': repo, 'subpath': subpath}
  return [seen[k] for k in sorted(seen)]


# ---------------------------------------------------------------------------
# collect


def _toolchain(label):
  m = re.search(r'\(([^)]*)\)$', label)
  return m.group(1) if m else None


def _strip_toolchain(label):
  return re.sub(r'\([^)]*\)$', '', label)


def walk_project(project, roots):
  """Source paths (relative to the source root) of everything linked into
  `roots`, and the updater action's args if it's reached."""
  settings = project.get('build_settings', {})
  default_toolchain = settings.get('default_toolchain')
  build_dir = settings.get('build_dir', '//out/').rstrip('/') + '/'
  targets = project['targets']

  def find(label):
    if label in targets:
      return label
    if _toolchain(label) == default_toolchain and _strip_toolchain(label) in targets:
      return _strip_toolchain(label)
    if _toolchain(label) is None and default_toolchain and (
        label + '(' + default_toolchain + ')') in targets:
      return label + '(' + default_toolchain + ')'
    return None

  def in_default_toolchain(label, target):
    toolchain = target.get('toolchain') or _toolchain(label)
    return toolchain is None or toolchain == default_toolchain

  paths = set()
  updater_args = []
  stack = []
  for root in roots:
    found = find(root)
    if found is None:
      raise SystemExit('sbom: root %s is not in project.json' % root)
    stack.append(found)
  root_labels = set(stack)
  seen = set()
  while stack:
    label = stack.pop()
    if label in seen:
      continue
    seen.add(label)
    target = targets[label]
    if _strip_toolchain(label) == UPDATER_ACTION:
      updater_args.append(target.get('args', []))
      continue
    if label not in root_labels and (target.get('type') not in FOLLOWED_TYPES or
                        not in_default_toolchain(label, target)):
      continue
    files = list(target.get('sources', []))
    public = target.get('public')
    if isinstance(public, list):
      files += public
    for f in files:
      if f.startswith('//') and not f.startswith(build_dir):
        paths.add(f[2:])
    for dep in target.get('deps', []):
      found = find(dep)
      if found is not None:
        stack.append(found)
  return paths, updater_args


def parse_updater_args(args):
  parsed = {}
  for i in range(len(args) - 1):
    if args[i] in ('--rust-target', '--manifest-dir'):
      parsed[args[i]] = args[i + 1]
  return parsed.get('--rust-target'), parsed.get('--manifest-dir')


def cargo_license(expr):
  """Cargo's license field as an SPDX expression: crates still using the
  deprecated `MIT/Apache-2.0` form mean OR."""
  return ' OR '.join(part.strip() for part in expr.strip().split('/'))


def parse_cargo_tree(output):
  """Crates from `cargo tree --prefix none --format '{p}|{l}'`."""
  crates = {}
  for line in output.splitlines():
    line = line.replace(' (*)', '').strip()
    if not line or '|' not in line:
      continue
    pkg, license_expr = line.split('|', 1)
    pkg = pkg.strip()
    fields = pkg.split(' ', 2)
    if len(fields) < 2:
      continue
    name, version = fields[0], fields[1].lstrip('v')
    source = fields[2].strip('()') if len(fields) > 2 else ''
    if name == 'updater':
      continue
    crates[(name, version)] = {
        'name': name,
        'version': version,
        'license': cargo_license(license_expr),
        'registry': not source,
    }
  return [crates[k] for k in sorted(crates)]


def cargo_crates(manifest_dir, rust_target):
  output = subprocess.check_output([
      'cargo',
      'tree',
      '--locked',
      '--color',
      'never',
      '--manifest-path',
      os.path.join(manifest_dir, 'Cargo.toml'),
      '-p',
      'updater',
      '--target',
      rust_target,
      '-e',
      'normal,no-proc-macro',
      '--prefix',
      'none',
      '--format',
      '{p}|{l}',
  ],
                                   text=True)
  return parse_cargo_tree(output)


def rustc_version():
  """`rustc --version`'s version, e.g. 1.99.1."""
  return subprocess.check_output(['rustc', '--version'], text=True).split()[1]


def read_dart_version(engine_src):
  """The Dart version the fork is based on, from its tools/VERSION (the
  form dart-lang/sdk tags releases with: 3.14.1, 3.15.0-12.0.dev)."""
  path = os.path.join(engine_src, 'flutter', 'third_party', 'dart', 'tools', 'VERSION')
  if not os.path.exists(path):
    return None
  fields = {}
  with open(path) as f:
    for line in f:
      parts = line.split()
      if len(parts) == 2:
        fields[parts[0]] = parts[1]
  version = '%s.%s.%s' % (fields['MAJOR'], fields['MINOR'], fields['PATCH'])
  if fields.get('CHANNEL') not in (None, 'stable'):
    version += '-%s.%s.%s' % (fields['PRERELEASE'], fields['PRERELEASE_PATCH'], fields['CHANNEL'])
  return version


def shard_config(shard):
  platform, name = shard.split('/', 1)
  with open(os.path.join(CI_DIR, 'shards', platform + '.json')) as f:
    return json.load(f)[name]


def exe(path):
  return path + '.exe' if sys.platform == 'win32' else path


def run_licenses_cpp(engine_src, out_dir, out):
  """Runs licenses_cpp as ci/licenses_cpp.sh does, with Shorebird's
  --package_licenses_path, and writes PACKAGE_LICENSES into `out`."""
  output = os.path.join(out, PACKAGE_LICENSES)
  with tempfile.TemporaryDirectory() as tmp:
    result = subprocess.run([
        exe(os.path.join(engine_src, 'out', out_dir, 'licenses_cpp')),
        '--working_dir',
        engine_src,
        '--data_dir',
        os.path.join(engine_src, 'flutter', 'tools', 'licenses_cpp', 'data'),
        '--licenses_path',
        os.path.join(tmp, 'LICENSE'),
        '--root_package',
        ROOT_PACKAGE,
        '--package_licenses_path',
        output,
    ])
  # licenses_cpp exits 1 when a file has no license it recognizes (upstream's
  # CI gate, which the fork doesn't run). It still writes what it matched.
  if not os.path.exists(output) or os.path.getsize(output) == 0:
    raise SystemExit('sbom: licenses_cpp (exit %d) wrote no %s' % (result.returncode, output))
  if result.returncode != 0:
    print('sbom: licenses_cpp exited %d; using what it matched' % result.returncode)


def collect(args):
  engine_src = os.path.abspath(args.engine_src)
  deps_paths, _ = read_deps(os.path.join(engine_src, '..', '..', 'DEPS'))
  gn = args.gn or exe(os.path.join(engine_src, 'flutter', 'third_party', 'gn', 'gn'))
  os.makedirs(args.out, exist_ok=True)
  config = shard_config(args.shard)
  if 'sbom_licenses' in config:
    run_licenses_cpp(engine_src, config['sbom_licenses']['out_dir'], args.out)
  for spec in config.get('sbom', []):
    paths = set(spec.get('paths', []))
    # Each path in `paths` names a directory: give it a file so package_of
    # places the directory itself.
    paths = {p.rstrip('/') + '/_' for p in paths}
    rust_targets = set()
    manifest_dirs = set()
    for build in spec.get('builds', []):
      out_dir = os.path.join(engine_src, 'out', build['out_dir'])
      subprocess.check_call([gn, 'gen', out_dir, '--ide=json'], cwd=engine_src)
      with open(os.path.join(out_dir, 'project.json')) as f:
        project = json.load(f)
      build_paths, updater_args = walk_project(project, build['roots'])
      paths |= build_paths
      for a in updater_args:
        rust_target, manifest_dir = parse_updater_args(a)
        if rust_target:
          rust_targets.add(rust_target)
          manifest_dirs.add(os.path.normpath(os.path.join(out_dir, manifest_dir)))
    result = {
        'id': spec['id'],
        'components': components_for_paths(sorted(paths), deps_paths),
    }
    if rust_targets:
      crates = {}
      for manifest_dir in sorted(manifest_dirs):
        for rust_target in sorted(rust_targets):
          for crate in cargo_crates(manifest_dir, rust_target):
            crates[(crate['name'], crate['version'])] = crate
      result['updater'] = {
          'rust_targets': sorted(rust_targets),
          'crates': [crates[k] for k in sorted(crates)],
          # libupdater.a links Rust's standard library statically.
          'rustc': rustc_version(),
      }
    if any(c['package'] == 'dart' for c in result['components']):
      dart_version = read_dart_version(engine_src)
      if dart_version:
        result['dart_version'] = dart_version
    with open(os.path.join(args.out, spec['id'] + '.json'), 'w') as f:
      json.dump(result, f, indent=2, sort_keys=True)
      f.write('\n')
    print('sbom: %s: %d components%s' % (
        spec['id'], len(result['components']),
        ', %d crates' % len(result['updater']['crates']) if 'updater' in result else ''))


# ---------------------------------------------------------------------------
# emit


def purl_for(url, rev, subpath=''):
  # GitHub repos, and googlesource mirrors of them (.../external/github.com/
  # <owner>/<repo>), which keep upstream's commits: scanners know GitHub purls.
  m = re.match(r'^(?:https://|git@|ssh://git@)github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?/?$', url)
  if not m:
    m = re.match(r'^https://[a-z]+\.googlesource\.com/external/github\.com/([^/]+)/([^/]+?)(?:\.git)?/?$', url)
  if m:
    purl = 'pkg:github/%s/%s@%s' % (m.group(1).lower(), m.group(2).lower(), rev)
  else:
    name = url.rstrip('/').split('/')[-1]
    if name.endswith('.git'):
      name = name[:-4]
    vcs_url = urllib.parse.quote('git+%s@%s' % (url, rev), safe='/:')
    purl = 'pkg:generic/%s@%s?vcs_url=%s' % (name.lower(), rev, vcs_url)
  if subpath:
    purl += '#' + subpath
  return purl


def https_url(url):
  m = re.match(r'^git@github\.com:(.+?)(?:\.git)?$', url)
  if m:
    return 'https://github.com/' + m.group(1)
  return url


def load_spdx_ids():
  with open(os.path.join(SCRIPT_DIR, 'spdx_ids.json')) as f:
    return json.load(f)


def license_expression(matchers, spdx_ids):
  """SPDX expression for a package's licenses_cpp matchers, or None."""
  ids = []
  for matcher in matchers:
    spdx = spdx_ids.get(matcher)
    if spdx is None:
      spdx = 'LicenseRef-flutter-' + re.sub(r'[^A-Za-z0-9.]+', '-', matcher).strip('-')
    if ' ' in spdx:
      spdx = '(' + spdx + ')'
    if spdx not in ids:
      ids.append(spdx)
  return ' AND '.join(sorted(ids)) if ids else None


def resolve_upstreams(repos, git_deps, deps_vars):
  """{repo: (upstream url, ancestor commit)} via ci/scan_deps.py."""
  sys.path.insert(0, os.path.join(REPO_ROOT, 'engine', 'src', 'flutter', 'ci'))
  import scan_deps  # pylint: disable=import-outside-toplevel
  result = {}
  with tempfile.TemporaryDirectory() as clone_dir:
    scan_deps.DEP_CLONE_DIR = clone_dir
    for repo in sorted(repos):
      if repo not in git_deps:
        continue
      url, rev = git_deps[repo]
      found = scan_deps.get_common_ancestor([url, rev], deps_vars)
      if found:
        commit, upstream = found
        result[repo] = (upstream, commit)
  return result


class Emitter:

  def __init__(self, engine, git_deps, package_licenses, spdx_ids, upstreams,
               upstream_engine=None):
    self.engine = engine
    # flutter/flutter's engine revision this fork's engine is based on, the
    # one the artifacts manifest maps it to (emit's --upstream-engine).
    self.upstream_engine = upstream_engine
    self.git_deps = git_deps
    self.package_licenses = package_licenses
    self.spdx_ids = spdx_ids
    self.upstreams = upstreams

  def component(self, c):
    repo = c['repo']
    if repo:
      url, rev = self.git_deps[repo]
    else:
      url, rev = 'https://github.com/shorebirdtech/flutter', self.engine
    purl = purl_for(url, rev, c['subpath'])
    out = {
        'type': 'library',
        'bom-ref': purl,
        'name': c['package'],
        'version': rev,
        'purl': purl,
        'externalReferences': [{'type': 'vcs', 'url': https_url(url)}],
    }
    expression = license_expression(self.package_licenses.get(c['package'], []), self.spdx_ids)
    if expression:
      out['licenses'] = [{'expression': expression}]
    ancestor = None
    if repo in self.upstreams:
      upstream, commit = self.upstreams[repo]
      ancestor = purl_for(upstream, commit, c['subpath'])
    elif repo == DART_DEPS_PATH and c.get('dart_version') and not c['subpath']:
      commit = c['dart_version']
      ancestor = 'pkg:github/dart-lang/sdk@' + commit
    elif not repo and self.upstream_engine:
      commit = self.upstream_engine
      ancestor = purl_for('https://github.com/flutter/flutter', commit, c['subpath'])
    if ancestor:
      out['pedigree'] = {
          'ancestors': [{
              'type': 'library',
              'bom-ref': 'ancestor:' + purl,
              'name': c['package'],
              'version': commit,
              'purl': ancestor,
          }]
      }
    return out

  def crate(self, crate):
    if crate['registry']:
      purl = 'pkg:cargo/%s@%s' % (crate['name'], crate['version'])
    else:
      purl = 'pkg:generic/%s@%s' % (crate['name'], crate['version'])
    out = {
        'type': 'library',
        'bom-ref': purl,
        'name': crate['name'],
        'version': crate['version'],
        'purl': purl,
    }
    if crate['license']:
      out['licenses'] = [{'expression': crate['license']}]
    return out

  def updater_component(self):
    url, rev = self.git_deps.get(UPDATER_DEPS_PATH,
                                 ('https://github.com/shorebirdtech/updater', 'unknown'))
    purl = purl_for(url, rev)
    return {
        'type': 'library',
        'bom-ref': purl,
        'name': 'updater',
        'version': rev,
        'purl': purl,
        'licenses': [{'expression': 'Apache-2.0 OR MIT'}],
        'externalReferences': [{'type': 'vcs', 'url': https_url(url)}],
    }

  def contents(self, collected):
    """(components by bom-ref, refs the artifact depends on, dependencies)."""
    components = {}
    direct = []
    dependencies = []
    for c in collected['components']:
      comp = self.component(dict(c, dart_version=collected.get('dart_version')))
      components[comp['bom-ref']] = comp
      direct.append(comp['bom-ref'])
    if 'updater' in collected:
      updater = self.updater_component()
      components[updater['bom-ref']] = updater
      direct.append(updater['bom-ref'])
      crate_refs = []
      rustc = collected['updater'].get('rustc')
      if rustc:
        std = {
            'type': 'library',
            'bom-ref': 'pkg:generic/rust-std@' + rustc,
            'name': 'rust-std',
            'version': rustc,
            'purl': 'pkg:generic/rust-std@' + rustc,
            'licenses': [{'expression': 'MIT OR Apache-2.0'}],
            'externalReferences': [{'type': 'vcs', 'url': 'https://github.com/rust-lang/rust'}],
        }
        components[std['bom-ref']] = std
        crate_refs.append(std['bom-ref'])
      for crate in collected['updater']['crates']:
        comp = self.crate(crate)
        components[comp['bom-ref']] = comp
        crate_refs.append(comp['bom-ref'])
      dependencies.append({'ref': updater['bom-ref'], 'dependsOn': sorted(set(crate_refs))})
    return components, sorted(set(direct)), dependencies

  def bom(self, serial_key, subject, components, dependencies):
    return {
        'bomFormat': 'CycloneDX',
        'specVersion': '1.6',
        'serialNumber': 'urn:uuid:' + str(uuid.uuid5(uuid.NAMESPACE_URL, serial_key)),
        'version': 1,
        'metadata': {
            'tools': {
                'components': [{
                    'type': 'application',
                    'name': 'shorebird/sbom',
                    'version': self.engine,
                }]
            },
            'component': subject,
            'supplier': {'name': 'Shorebird', 'url': ['https://shorebird.dev']},
        },
        'components': [components[k] for k in sorted(components)],
        'dependencies': _merge_dependencies(dependencies),
    }

  def artifact_bom(self, dst, collected_list):
    subject = self.artifact_subject(dst)
    components, direct, dependencies = {}, [], []
    for collected in collected_list:
      c, d, deps = self.contents(collected)
      components.update(c)
      direct += d
      dependencies += deps
    dependencies.append({'ref': subject['bom-ref'], 'dependsOn': sorted(set(direct))})
    return self.bom(DOWNLOAD_URL + dst, subject, components, dependencies)

  def artifact_subject(self, dst):
    return {
        'type': 'library',
        'bom-ref': 'artifact:' + dst,
        'name': dst.split('/')[-1],
        'version': self.engine,
        'externalReferences': [{'type': 'distribution', 'url': DOWNLOAD_URL + dst}],
    }

  def release_bom(self, artifact_boms):
    subject = {
        'type': 'framework',
        # Not the purl: the fork's own `flutter` component has that ref.
        'bom-ref': 'release:' + self.engine,
        'name': 'Shorebird Flutter engine',
        'version': self.engine,
        'purl': FORK_PURL + '@' + self.engine,
    }
    components, dependencies, artifacts = {}, [], []
    for bom in artifact_boms:
      artifact = bom['metadata']['component']
      components[artifact['bom-ref']] = artifact
      artifacts.append(artifact['bom-ref'])
      for c in bom['components']:
        components[c['bom-ref']] = c
      dependencies += bom['dependencies']
    dependencies.append({'ref': subject['bom-ref'], 'dependsOn': sorted(artifacts)})
    return self.bom(DOWNLOAD_URL + 'shorebird/%s/sbom.cdx.json' % self.engine, subject,
                    components, dependencies)


def _merge_dependencies(dependencies):
  merged = {}
  for d in dependencies:
    merged.setdefault(d['ref'], set()).update(d['dependsOn'])
  return [{'ref': ref, 'dependsOn': sorted(merged[ref])} for ref in sorted(merged)]


def artifact_specs():
  """[(dst, [spec ids])] for every shard and compose artifact with `sbom`."""
  result = []
  for path in sorted(glob.glob(os.path.join(CI_DIR, 'shards', '*.json'))):
    with open(path) as f:
      for shard in json.load(f).values():
        for artifact in shard.get('artifacts', []):
          if artifact.get('sbom'):
            result.append((artifact['dst'], artifact['sbom']))
  with open(os.path.join(CI_DIR, 'compose.json')) as f:
    for compose in json.load(f).values():
      for artifact in compose.get('artifacts', []):
        if artifact.get('sbom'):
          result.append((artifact['dst'], artifact['sbom']))
  return result


def write_json(path, data):
  os.makedirs(os.path.dirname(path), exist_ok=True)
  with open(path, 'w') as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write('\n')


def emit(args):
  git_deps, deps_vars = read_deps(os.path.join(REPO_ROOT, 'DEPS'))
  with open(args.package_licenses) as f:
    package_licenses = json.load(f)
  specs = artifact_specs()
  collected = {}
  for _, ids in specs:
    for spec_id in ids:
      if spec_id not in collected:
        path = os.path.join(args.collected, spec_id + '.json')
        if not os.path.exists(path):
          raise SystemExit('sbom: no collected %s (expected %s)' % (spec_id, path))
        with open(path) as f:
          collected[spec_id] = json.load(f)
  repos = {c['repo'] for spec in collected.values() for c in spec['components'] if c['repo']}
  upstreams = {} if args.no_upstream else resolve_upstreams(repos, git_deps, deps_vars)
  emitter = Emitter(args.engine, git_deps, package_licenses, load_spdx_ids(), upstreams,
                    args.upstream_engine)
  boms = []
  for dst, ids in specs:
    dst = dst.replace('$engine', args.engine)
    bom = emitter.artifact_bom(dst, [collected[i] for i in ids])
    write_json(os.path.join(args.out, dst + '.cdx.json'), bom)
    boms.append(bom)
  release_path = 'shorebird/%s/sbom.cdx.json' % args.engine
  write_json(os.path.join(args.out, release_path), emitter.release_bom(boms))
  print('sbom: wrote %d artifact SBOMs and %s' % (len(boms), release_path))


def main(argv):
  parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
  sub = parser.add_subparsers(dest='command', required=True)

  p = sub.add_parser('collect', help='In a shard: what each of its SBOM specs links.')
  p.add_argument('--shard', required=True, help='<platform>/<shard>, e.g. linux/android-arm64')
  p.add_argument('--engine-src', required=True, help='The checkout\'s engine/src')
  p.add_argument('--out', required=True, help='Directory to write <id>.json to')
  p.add_argument('--gn', help='gn binary (default: flutter/third_party/gn/gn)')
  p.set_defaults(func=collect)

  p = sub.add_parser('emit', help='After all shards: write the CycloneDX files.')
  p.add_argument('--engine', required=True, help='Engine revision')
  p.add_argument('--collected', required=True, help='Directory of collected <id>.json')
  p.add_argument(
      '--package-licenses',
      required=True,
      help='licenses_cpp --package_licenses_path output',
  )
  p.add_argument('--out', required=True, help='Root to write <dst>.cdx.json under')
  # Passed in rather than read from bin/internal/shorebird_upstream_engine.json:
  # the release writes that file in the commit after the engine it names, so
  # the engine's own checkout never has it.
  p.add_argument(
      '--upstream-engine',
      help='flutter/flutter engine revision this engine is based on, recorded '
      'as the flutter component\'s pedigree',
  )
  p.add_argument(
      '--no-upstream',
      action='store_true',
      help='Skip upstream ancestry (it clones each upstream repo)',
  )
  p.set_defaults(func=emit)

  args = parser.parse_args(argv)
  args.func(args)
  return 0


if __name__ == '__main__':
  sys.exit(main(sys.argv[1:]))
