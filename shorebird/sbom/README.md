# shorebird/sbom

Writes CycloneDX 1.6 SBOMs for the engine artifacts built into customers'
apps, published beside each artifact on download.shorebird.dev as
`<artifact>.cdx.json`, plus one per engine at
`shorebird/<engine>/sbom.cdx.json`.
Design: https://app.notion.com/p/429f369b53c981a78406cd9519986389

- **What gets an SBOM:** each artifact entry in `shorebird/ci/shards/*.json`
  and `compose.json` with an `sbom` list. The list names the specs it's built
  from (the macOS framework is two: arm64 and x64).
- **Specs:** a shard's `sbom` list. Each spec has `builds` (an out dir and the
  GN targets linked into the artifact) or `paths` (source directories, for
  artifacts that are source, such as `sky_engine.zip`).
- **`sbom.py collect --shard <platform>/<shard>`** runs in the shard after
  ninja. It walks `gn gen --ide=json`'s graph from each root and follows only
  linked targets in the target toolchain, so build tools stay out. It names
  packages the way `licenses_cpp` does (the directory after `third_party/`),
  maps each file to its DEPS checkout, and lists the Rust updater's crates
  with `cargo tree`.
- **`sbom.py emit`** runs once after all shards. It joins the collected files
  with DEPS (url@rev, and upstream ancestry through `ci/scan_deps.py`) and
  with `licenses_cpp --package_licenses_path` output. It then writes the
  CycloneDX files.
- **Licenses:** `spdx_ids.json` maps `licenses_cpp` matcher names
  (`tools/licenses_cpp/data/licenses/*`, first line) to SPDX ids. A matcher
  missing from it becomes `LicenseRef-flutter-<matcher>`; that's left out on
  purpose where the matcher's license has no clear SPDX id.

Test: `python3 shorebird/sbom/sbom_test.py`.
