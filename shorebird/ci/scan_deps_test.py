#!/usr/bin/env python3
# Copyright 2026 Shorebird. All rights reserved.
"""Tests for the engine's ci/scan_deps.py. Run: python3 shorebird/ci/scan_deps_test.py"""

import os
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(REPO_ROOT, 'engine', 'src', 'flutter', 'ci'))
import scan_deps  # pylint: disable=wrong-import-position


def git(repo, *args):
  return subprocess.check_output(
      ['git', '-c', 'user.name=test', '-c', 'user.email=test@example.com', *args],
      cwd=repo, text=True, stderr=subprocess.DEVNULL,
  ).strip()


def commit(repo, message):
  git(repo, 'commit', '--quiet', '--allow-empty', '-m', message)
  return git(repo, 'rev-parse', 'HEAD')


class GetCommonAncestorTest(unittest.TestCase):
  """An upstream with a release branch forked from main, and a mirror of it."""

  def setUp(self):
    temp = tempfile.TemporaryDirectory()
    self.addCleanup(temp.cleanup)
    self.upstream = os.path.join(temp.name, 'upstream')
    self.mirror = os.path.join(temp.name, 'lib.git')
    clones = os.path.join(temp.name, 'clones')
    os.mkdir(clones)
    self.addCleanup(setattr, scan_deps, 'DEP_CLONE_DIR', scan_deps.DEP_CLONE_DIR)
    scan_deps.DEP_CLONE_DIR = clones

    git(temp.name, 'init', '--quiet', '-b', 'main', self.upstream)
    self.fork_point = commit(self.upstream, 'v1.2.0')
    git(self.upstream, 'checkout', '--quiet', '-b', 'release')
    self.release = commit(self.upstream, 'v1.2.1')
    git(self.upstream, 'checkout', '--quiet', 'main')
    commit(self.upstream, 'later work')
    git(temp.name, 'clone', '--quiet', self.upstream, self.mirror)
    git(self.mirror, 'checkout', '--quiet', 'release')

  def resolve(self, pin):
    found = scan_deps.get_common_ancestor([self.mirror, pin], {'upstream_lib': self.upstream})
    self.assertEqual(found[1], self.upstream)
    return found[0]

  def test_pin_on_an_upstream_release_branch_is_itself(self):
    self.assertEqual(self.resolve(self.release), self.release)

  def test_pin_only_on_an_upstream_tag_is_itself(self):
    git(self.upstream, 'tag', '-a', '-m', 'v1.2.1', 'v1.2.1', self.release)
    git(self.upstream, 'branch', '--quiet', '-D', 'release')
    self.assertEqual(self.resolve(self.release), self.release)

  def test_pin_on_the_default_branch_is_itself(self):
    self.assertEqual(self.resolve(self.fork_point), self.fork_point)

  def test_mirror_only_commit_maps_to_the_merge_base(self):
    # The mirror's own branch and tag hold the pin; upstream's don't.
    git(self.mirror, 'checkout', '--quiet', '-b', 'local', self.fork_point)
    pin = commit(self.mirror, 'mirror patch')
    git(self.mirror, 'tag', 'v1.2.1-mirror')
    self.assertEqual(self.resolve(pin), self.fork_point)


if __name__ == '__main__':
  unittest.main()
