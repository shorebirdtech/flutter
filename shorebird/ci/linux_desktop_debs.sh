#!/usr/bin/env bash
# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Installs (or, with download, only downloads) linux_desktop_packages.txt
# through apt with its .deb cache in $1, which shorebird_apt_cache.yml fills
# and shorebird_release_tests.yml restores.
#
# apt takes a .deb already in its cache folder when its size matches the
# index, without checking its hash, and dpkg checks no signature. So before
# apt sees the folder, each cached .deb is kept only if the signed index
# apt-get update just fetched lists its package and version with that
# SHA256; the rest (tampered, or a version the mirror no longer has) are
# deleted, and apt downloads them.
#
#   linux_desktop_debs.sh install|download <cache dir>
set -euo pipefail

mode=$1
dir=$2
list="$(dirname "$0")/linux_desktop_packages.txt"
# One package per line; blank lines, # comments and CRs are ignored.
mapfile -t packages < <(sed -e 's/\r$//' -e 's/#.*//' -e 's/[[:space:]]*$//' "$list" | grep -v '^$')

sudo apt-get update

mkdir -p "$dir/partial"
kept=0
dropped=0
shopt -s nullglob
for deb in "$dir"/*.deb; do
  pkg=$(dpkg-deb -f "$deb" Package)
  ver=$(dpkg-deb -f "$deb" Version)
  sha=$(sha256sum "$deb" | cut -d' ' -f1)
  if grep -qx "SHA256: $sha" < <(apt-cache show "$pkg=$ver" 2>/dev/null); then
    kept=$((kept + 1))
  else
    rm -f "$deb"
    dropped=$((dropped + 1))
  fi
done
echo "Cached .debs: $kept match the index, $dropped dropped."

case $mode in
  install)
    sudo apt-get install -y -o Dir::Cache::Archives="$dir" "${packages[@]}"
    ;;
  download)
    sudo apt-get install -y --download-only -o Dir::Cache::Archives="$dir" "${packages[@]}"
    sudo rm -rf "$dir/partial" "$dir/lock"
    sudo chown -R "$USER" "$dir"
    echo "$(find "$dir" -name '*.deb' | wc -l) .debs, $(du -sh "$dir" | cut -f1)" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
    ;;
  *)
    echo "usage: $0 install|download <cache dir>" >&2
    exit 64
    ;;
esac
