# Working on Shorebird's Flutter fork

This repo is `shorebirdtech/flutter`, a fork of `flutter/flutter` that is
rebased onto upstream regularly. Its default branch is `shorebird/dev`; branch
from it and target PRs at it. Changes land on `shorebird/dev` first, then are
cherry-picked to a release line. Building the engine: `shorebird/docs/BUILDING.md`.

Upstream's guides apply to the whole repo, Shorebird files included:
`CONTRIBUTING.md`, `docs/`, the `GEMINI.md` files, `.gemini/styleguide.md`,
`.agents/rules/dart-editing.md`, and the skills in `.agents/skills/` (also
reached through `.claude/skills`). Skills that open, shepherd or cherry-pick
PRs (`shepherd-prs`, `flutter-cherry-pick`, `find-release`) are written for
`flutter/flutter` and its `master`/release branches, not for this fork.

## Keep the diff with upstream small

Most files here are upstream's, and every line we change in one is a conflict
on a future upstream rebase.

- Put changes in Shorebird-owned files: a `shorebird_` filename prefix
  (`fl_shorebird.{cc,h}`, `shorebird_trace_init.gradle`, ...) or a `shorebird`
  directory: `shorebird/` (`ci/`, `docs/`), `packages/shorebird_tests/`,
  `packages/flutter_tools/lib/src/shorebird/`,
  `engine/src/flutter/shell/common/shorebird/`,
  `engine/src/flutter/runtime/shorebird/`.
- A Shorebird hook inside an upstream file (`DEPS`, `assets.dart`,
  `FlutterPlugin.kt`, ...) is still an edit to an upstream file.
- `.github/workflows/shorebird_*.yml` are ours; the other workflows are
  upstream's. Don't edit those unless the change requires it.
- `DEPS` is upstream's, but we override `dart_sdk_git`, `dart_sdk_revision` and
  `dart_revision` (Shorebird's Dart SDK), add `updater_git`/`updater_rev`, set
  the `upstream_*` URLs the OSV scan reads, and fetch the prebuilt Dart SDKs
  from GCS. Expect conflicts there on every upstream rebase.
- When a change must touch an upstream file, prefer a small additive
  Shorebird-specific hook (an extra Gradle `@Input`, a call into a `shorebird_`
  file) over changing upstream behavior (e.g. changing when an upstream task
  runs or what it outputs). Follow precedents such as `shorebirdTraceFile` in
  `BaseFlutterTask`. Call out the future-conflict cost in the PR description.
- Mark each new edit to an upstream file with a comment saying it's Shorebird's,
  what upstream does instead, and why we differ, so whoever rebases the fork
  onto upstream knows what to keep.
- `.github/dependabot.yml` and the nested `engine/src/flutter/.github/workflows/`
  are upstream's and never run here (Dependabot doesn't run on the fork, and
  GitHub ignores nested workflow directories): leave them alone.

## Shorebird is a guest in the app

The engine and updater run inside every customer's app, beside code and plugins
we can't see. Shorebird never claims a resource that has one slot per process or
app where the last writer wins, such as Android's process state summary
(`setProcessStateSummary`): we'd overwrite the app's or a plugin's, or they
ours, and neither would know. A design that needs one finds another way or drops
the feature, and says so in the design. Signal handlers and uncaught-exception
or crash handlers have one slot too, but by convention they're chained, as crash
reporters do: keep the previous handler and call it, never replace it. Any we
add must chain.

## Test engine changes on the shards they touch

Don't run a full engine build to test a change unless the change touches every
shard; a full build costs about 5,000 vCPU-min. Name the shards the change
touches, with `<platform>/<shard>` names from `shorebird/ci/shards/*.json`:

```bash
gh workflow run --repo shorebirdtech/_build_engine build_engine.yaml \
  -f engine_revision=<sha> -f shards=macos/ios,linux/host
```

A build with `shards` publishes nothing. See "Test a change on the shards it
touches" in `_build_engine`'s `AGENTS.md`.

## The engine pin and rolls

`bin/internal/engine.version` names the engine the framework runs. It moves
when `_build_engine`'s `release_flutter.yaml` pins one, or by a hand
`chore: bump engine to <sha>` PR after a full `build_engine.yaml` build of that
sha. Either way, `bin/internal/shorebird_upstream_engine.json` must be updated
with it: web builds read it for the CanvasKit CDN URL (see "Web CanvasKit"). So:

- Roll Dart into `shorebird/dev` between releases with `_build_engine`'s
  `roll_dart.yaml`, not a hand `DEPS` edit: it publishes any missing Dart SDK
  prebuilts. A Dart roll changes `DEPS` only; the pinned engine still has the
  old Dart until the next release bumps it. A framework PR that passes a new
  `gen_snapshot` flag fails the Shorebird iOS tests ("Unrecognized flags")
  until then: label such a PR `ios-tests` so it finds out before landing.
- A Dart roll that changes the Shorebird link-table format also breaks the
  hand-built fixture in `shell/common/shorebird/patch_cache_unittests.cc`; fix
  it in the roll PR. If a bot roll PR breaks the engine build because a
  companion engine PR carries the same roll plus the fix, close the bot PR as
  replaced by the companion. The roll runs daily, so expect to close it again
  until the companion lands.
- After a rebase onto a new upstream base, `engine.version` is upstream's
  engine sha, which we never built, so Shorebird workflows are red until an
  engine we built is pinned (by the release, or a full build and hand bump).
- A rebase can silently revert our edits to upstream lines in `DEPS` (e.g. the
  `upstream_*` mappings the OSV scan reads). Diff `DEPS` against the
  pre-rebase `shorebird/dev` afterwards. Skipping a `chore: release Flutter`
  commit for its `engine.version` conflict also drops its `DEPS` pins:
  re-apply that half.
- Every upstream (non-`shorebird_*`) workflow is disabled in GitHub. A rebase
  that brings new ones needs them disabled and their action tags pinned.
- Before a rebase onto a new Flutter, `shorebird/dev` is saved as
  `shorebird/dev-<major.minor>`. A release of that older line cuts from its
  line branch (`release_flutter.yaml` uses it whenever it exists, else
  `shorebird/dev`), so a fix for that line lands there too.
- A release carries a fix only if it was built at a Flutter revision that has
  it. Name the revision in release notes, not the date. For an app's
  release, `shorebird releases info --release-version <v>` (run in the app's
  directory) shows the Flutter revision it was built with.

## CI

- Engine CI is part of the required `ci` check: on PRs touching `DEPS`,
  `engine/` or the engine workflows themselves, `shorebird_ci.yml` calls `shorebird_engine_tests.yml`,
  `shorebird_ios_engine_build.yml` and `shorebird_android_engine_build.yml`.
  Release PRs (head branch `release/*`) always run the engine unit tests, so
  the release gate reads them on the commit that ships, even when the release
  changes no `DEPS` or `engine/` (its roll already did).
  The Android build compiles `libflutter.so` (with the updater) and the Java
  embedding; the Android tests and smoke test use the prebuilt engine in
  `engine.version` and compile no engine sources.
- Mac jobs run only where a Mac is what's tested. Release PRs (head branch
  `release/*`) run every Mac test job; the iOS engine build runs on them by
  the engine filter, as they change `DEPS`. The iOS tests otherwise run
  only on PRs labeled `ios-tests`; the other Mac jobs, per PR (and per push
  to `shorebird/dev`), by the files it changed (a renamed file counts by both
  paths):

  | Job | Runner | Runs when |
  | --- | --- | --- |
  | iOS tests (`shorebird_tests/test/ios_test.dart`) | GitHub `macos-latest-xlarge` | release PRs; PRs labeled `ios-tests` (add it when your change is something an iOS build reads: `packages/`, `bin/`, the root `pubspec`; then "Re-run all jobs" on its run, as the other rerun buttons keep the old skip); PRs too big to list. Never on push to `shorebird/dev` |
  | iOS engine build | Namespace Mac | on PRs, an engine change outside `shell/platform/{android,linux,windows,fuchsia}`; on pushes, its own `paths:` (most are reuse hits) |
  | Android smoke test on a macOS host | GitHub `macos-latest` | `bin/internal/engine.version` changes (new darwin host artifacts), or the tool's host-artifact code does (`artifacts.dart`, `cache.dart`, `flutter_cache.dart`) |
  | flutter_tools `general.shard`, macOS leg | GitHub `macos-latest` | release PRs only: nearly all fake the host platform, so the Linux leg covers them; the few that need a real Mac (finding Xcode's clang for native assets) test upstream code we rarely change |

  The filter lists live in `shorebird_ci.yml`'s `changes` job. When you add a
  platform directory or move iOS code, update them.
- Engine jobs reuse a pass by inputs (`shorebird/ci/engine_pass.sh`, keyed on
  `DEPS`, `engine/`, the workflow and the script). On a hit the result job is
  green without running. A re-run attempt runs for real; otherwise delete the
  `shorebird-pass-<job>-<key>` artifact to force one.
- `shorebird_ci.yml` on a push skips its jobs when the PR's run passed them on
  the same tree (same script, keyed on the whole tree); `ci` is still green,
  and the `changes` job's summary links the run that passed.
- `_build_engine`'s engine builds cache compiles with sccache, which won't
  cache a compile carrying an `-Xclang` flag it doesn't know ("Can't handle
  UnknownFlag arguments with -Xclang"), so every such compile reruns. Spell a
  new flag as a driver flag where clang accepts it (as `-fno-cxx-modules` is in
  `engine/src/build/config/compiler/BUILD.gn`), or check sccache's list.
- gclient reads `custom_vars` only inside a solution; a top-level
  `custom_vars` in `.gclient` is silently ignored. Engine shards set them with
  `gclient_variables` in `shorebird/ci/shards/<platform>.json` (e.g. linux's
  `web` shard).

## Testing locally

- `flutter_tools` tests in a worktree: if `bin/flutter` can't fetch the fork's
  Dart SDK there, run `<a working checkout>/bin/cache/dart-sdk/bin/dart test
  <files>` from `packages/flutter_tools`.
- `bin/flutter` rebuilds its tool when the git revision changes, not when files
  do, so it silently ignores uncommitted `packages/flutter_tools/lib` edits.
  Delete `bin/cache/flutter_tools.snapshot` and `bin/cache/flutter_tools.stamp`
  after each edit, before you run it.
- On macOS, `preview_manifest_workspace_test.dart` (3 tests, in `flutter_tools`'
  `commands.shard/hermetic/widget_preview/`) fails with no change of ours: it
  compares `/var/...` with `/private/var/...`. Run it with
  `TMPDIR="$(cd "$TMPDIR" && pwd -P)"` and it passes.
  `preview_detector_workspace_test.dart` there has also hung once (2026-12-25, on
  b742d1dd4f9) and passed since; run it with `--timeout=60s`.
- To check engine formatting without a gclient sync: `cipd install` the `gn`
  and clang versions `DEPS` pins, then run `gn format` /
  `clang-format --style=file` over the files you changed. The full check is
  `engine/src/flutter/ci/format.sh` (the pre-push hook).
- `packages/shorebird_tests` on iOS needs the `xcodeproj` gem (for flavorizr)
  and `DEVELOPER_DIR` set to Xcode.
- Shorebird's e2e tests run published engines only. To run them against an
  unreleased engine: a full `build_engine.yaml` build of the sha
  (`-f engine_revision=<full sha> -f reason="<why>"`; a `shards` build
  publishes nothing), a branch here whose `bin/internal/engine.version`
  names it, then `gh workflow run e2e.yaml -R shorebirdtech/shorebird -f
  cli_ref=main -f flutter_version=<that branch's commit>`.

## Web CanvasKit

Web builds load CanvasKit from upstream's CDN at the upstream engine revision
in `bin/internal/shorebird_upstream_engine.json`, used only when its `engine`
matches `engine.version`. That's valid only while our CanvasKit is
byte-identical to upstream's; a change to CanvasKit, `web_ui`, skwasm or Skia
means hosting CanvasKit ourselves.

## There are two `shorebird.yaml` files

- **Source** (in the app's repo, listed as an asset): `app_id`, an optional
  `flavors:` map of flavor to `app_id`, and optionally `base_url`,
  `auto_update`, `patch_verification`.
- **Compiled** (bundled into the app, what the engine and updater read): a flat
  `app_id` for the active flavor, `base_url`/`auto_update`/`patch_verification`
  copied through when set, `patch_public_key` when set (read from the
  `SHOREBIRD_PUBLIC_KEY` environment variable by `flutter build`, which passes
  it to `flutter assemble` as the `ShorebirdPublicKey` define and records it
  in the generated Xcode and CMake configs; `flutter assemble` itself
  ignores the variable; the CLI passes base64 PKCS#1 and the compiled file
  holds base64 SubjectPublicKeyInfo DER, converted by `spkiPatchPublicKey`),
  and no `flavors:` map. It is written over the
  copied asset under the same name, `shorebird.yaml`.

The engine and the Rust updater have no concept of flavors; flavor resolution
happens at build time, in `compileShorebirdYaml` / `updateShorebirdYaml`
(`packages/flutter_tools/lib/src/shorebird/shorebird_yaml.dart`), called from
`build_system/targets/assets.dart` while copying assets, with the `kFlavor`
define. So the wrong flavor's `app_id` at runtime is usually a build-time bug.
Check that the flavor reached `assemble` (on iOS, `-dFlavor` comes from
`FLAVOR` in `Flutter/Generated.xcconfig`, written by the last `flutter` CLI
run, so an Xcode build can pick up a stale or missing one), that the build
wasn't a stale cached one, and what the bundled `shorebird.yaml` actually says.

## Shaping a PR

Keep PRs reviewable. A small PR can carry a little cleanup next to its change;
once a PR gets large, split it along its seams: a refactor with no behavior
change, general improvements (fixes, cleanups, tests of existing code,
simplifications), and each separate behavior change. Improvements land first: we
always want them, and may not want the feature. A change keeps its own tests and
fixture updates in its PR; a feature that needs an improvement builds on that
PR's branch. An improvement to an upstream file is fork diff like any other:
make it here only when we need it, as a small marked hook (see above). We generally don't send fixes to `flutter/flutter`
either: landing there is slow, and upstream moves fast enough to fix things
itself. Upstream PRs are welcome but not the default.

## Landing a PR

No review bot runs here. Land with `--admin` once these hold at the head commit:

- a separate agent's adversarial review is posted as a PR comment, blockers fixed or answered;
- a maintainer has LGTM'd (`lgtm` comment, approval, or opened it). Agents never post `lgtm` or approve;
- `gh pr checks <N> --required` is green, nothing pending, no open review thread. Check right before merging.

```sh
gh pr merge <N> --admin --squash --match-head-commit <full sha>
```
