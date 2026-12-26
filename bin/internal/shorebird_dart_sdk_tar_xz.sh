#!/usr/bin/env bash
# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Shorebird: fetches the Dart SDK as the .tar.xz published beside its zip
# (about 100 MB smaller) and extracts it, for update_dart_sdk.sh.
#
# Usage: bash shorebird_dart_sdk_tar_xz.sh <url> <storage path> <dest dir>
#
# Reads a curl config from stdin, empty or holding the download token's header:
# update_dart_sdk.sh decides when it is sent. Not an argument, which any user of
# the machine could list.
#
# Fails, leaving <dest dir> empty, when this host's tar can't read xz, the
# engine has no .tar.xz (engines built before it, or upstream's), or the
# download, its pinned sha256 or the extraction fails: the caller then
# downloads the zip, as before. Keep in step with
# shorebird_dart_sdk_tar_xz.ps1.

set -e

URL="$1"
STORAGE_PATH="$2"
DEST="$3"
FLUTTER_ROOT="$(dirname "$(dirname "$(dirname "${BASH_SOURCE[0]}")")")"

# bsdtar (macOS, Windows) reads xz itself when built with liblzma; GNU tar
# runs the xz tool.
TAR_VERSION="$(tar --version 2>/dev/null || true)"
case "$TAR_VERSION" in
  *liblzma*) ;;
  *"GNU tar"*) command -v xz > /dev/null 2>&1 || exit 1 ;;
  *) exit 1 ;;
esac

ARCHIVE="$DEST.tar.xz"
fail() {
  rm -f -- "$ARCHIVE"
  rm -rf -- "${DEST:?}"/*
  >&2 echo "$1 Downloading the zip instead."
  exit 1
}

# Check for the file too: curl 8.14.1 (macOS's) exits 0 on an HTTP error when
# given both --fail and --retry. An interrupted run may have left one.
rm -f -- "$ARCHIVE"
curl --config - --retry 3 --fail --location --output "$ARCHIVE" "$URL" 2>&1 && [ -f "$ARCHIVE" ] ||
  fail "Couldn't download a Dart SDK .tar.xz for this engine."
"$FLUTTER_ROOT/bin/internal/shorebird_check_sha256.sh" "$ARCHIVE" "$STORAGE_PATH" ||
  fail "The Dart SDK .tar.xz didn't match its pinned sha256."
tar -xJf "$ARCHIVE" -C "$DEST" || fail "Couldn't extract the Dart SDK .tar.xz."
rm -f -- "$ARCHIVE"
[ -d "$DEST/dart-sdk" ] || fail "The Dart SDK .tar.xz has no dart-sdk."
