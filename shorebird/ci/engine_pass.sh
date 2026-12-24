#!/usr/bin/env bash
# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Finds an earlier pass of a CI job on the same inputs, so a run whose
# inputs already passed doesn't build and test them again.
#
#   bash shorebird/ci/engine_pass.sh <job> [<variant>]
#
# <job> is the workflow's name less its prefix (shorebird_<job>.yml), and
# <variant> tells apart passes of one job that ran different sets of tests.
#
# engine_tests, ios_engine_build and android_engine_build read DEPS (which
# pins the Dart SDK, the toolchains and every third_party dep), engine/,
# their workflow and this script, and nothing else in the repo, so the git
# hashes of those four are the key. The common hit: a PR's
# run tests its merge with shorebird/dev, and when nothing that changes
# DEPS or engine/ lands before it is squashed, the push of that squash has
# the same inputs and needn't run again.
#
# ci (shorebird_ci.yml) reads files all over the repo, so its key is the
# whole tree. Only a push looks up its passes: a PR's run records one, but
# can need jobs a pass doesn't cover (the iOS tests, the tools' macOS leg).
#
# Once a job passes, its workflow's record job uploads an artifact named
# shorebird-pass-<job>[-<variant>]-<key> holding the run's URL. This looks
# one up and writes, to $GITHUB_OUTPUT:
#   artifact  the name the job uploads when it passes
#   run       the URL of a run that passed on these inputs, or empty
#
# Only runs of this repo's own branches count: a fork PR's run can upload
# any artifact it likes, since it runs the PR's copy of the workflow.
# Lookup errors print a warning and leave `run` empty, so the job runs.
set -euo pipefail

job="$1"
variant="${2:-}"
workflow=".github/workflows/shorebird_$job.yml"
# ls-tree lists a missing path as nothing, so a wrong <job> would still
# make a key. (cat-file would fetch the file: a sparse checkout lacks it.)
[[ -n "$(git ls-tree HEAD "$workflow")" ]] || { echo "::error::No $workflow"; exit 1; }
if [[ "$job" == ci ]]; then
  key=$(git rev-parse 'HEAD^{tree}')
else
  key=$(git ls-tree HEAD DEPS engine "$workflow" shorebird/ci/engine_pass.sh | sha256sum | cut -c1-40)
fi
artifact="shorebird-pass-$job${variant:+-$variant}-$key"
echo "artifact=$artifact" >> "$GITHUB_OUTPUT"

# A re-run attempt runs the job for real: someone re-ran it on purpose
# (a new runner image or Xcode, which the key doesn't cover).
if [[ "${GITHUB_RUN_ATTEMPT:-1}" -gt 1 ]]; then
  echo "run=" >> "$GITHUB_OUTPUT"
  echo "Re-run attempt $GITHUB_RUN_ATTEMPT; running the job."
  exit 0
fi

if [[ "$job" == ci && "$GITHUB_EVENT_NAME" != push ]]; then
  echo "run=" >> "$GITHUB_OUTPUT"
  exit 0
fi

if ! id=$(gh api "repos/$GITHUB_REPOSITORY/actions/artifacts?name=$artifact&per_page=100" \
    --jq "[.artifacts[] | select((.expired | not) and .workflow_run.head_repository_id == $GITHUB_REPOSITORY_ID)][0].workflow_run.id // empty"); then
  echo "::warning::Couldn't look up $artifact; running the job."
  id=""
fi

if [[ -n "$id" ]]; then
  url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$id"
  echo "run=$url" >> "$GITHUB_OUTPUT"
  echo "Passed on these inputs (key $key) in $url; not running it again." | tee -a "$GITHUB_STEP_SUMMARY"
else
  echo "run=" >> "$GITHUB_OUTPUT"
  echo "No pass on these inputs (key $key); running the job."
fi
