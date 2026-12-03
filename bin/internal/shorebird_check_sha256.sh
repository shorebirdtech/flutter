#!/usr/bin/env bash
# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Shorebird: checks a downloaded file against the sha256 pinned for its
# storage path in bin/internal/shorebird_engine.sha256sums.
#
# Usage: shorebird_check_sha256.sh <file> <storage path>
#
# Succeeds without checking when there is no pinned file (Flutter versions
# released before it existed) or the path isn't listed. Keep in step with
# shorebird_check_sha256.ps1.

set -e

FILE="$1"
STORAGE_PATH="$2"
FLUTTER_ROOT="$(dirname "$(dirname "$(dirname "${BASH_SOURCE[0]}")")")"
PINS="$FLUTTER_ROOT/bin/internal/shorebird_engine.sha256sums"

if [ ! -f "$PINS" ]; then
  exit 0
fi

# sha256sum lines: "<hash>  <path>", or "<hash> *<path>" in binary mode. A
# malformed line fails the check (exit 2): a bad pin stops the download. A
# checkout made by Windows git may have CRLF line endings.
EXPECTED="$(awk -v p="$STORAGE_PATH" '
  { sub(/\r$/, "") }
  NF == 0 { next }
  # No regex intervals ({64}): mawk, the default awk on some Linux, lacks them.
  NF != 2 || length($1) != 64 || $1 ~ /[^0-9a-f]/ { bad = NR; exit }
  ($2 == p || $2 == "*" p) && found == "" { found = $1 }
  END {
    if (bad) { print "malformed line " bad > "/dev/stderr"; exit 2 }
    print found
  }' "$PINS")" || {
  >&2 echo "bin/internal/shorebird_engine.sha256sums is malformed."
  exit 1
}
if [ -z "$EXPECTED" ]; then
  exit 0
fi

if command -v sha256sum > /dev/null 2>&1; then
  ACTUAL="$(sha256sum "$FILE" | awk '{ print $1 }')"
else
  ACTUAL="$(shasum -a 256 "$FILE" | awk '{ print $1 }')"
fi

if [ "$ACTUAL" != "$EXPECTED" ]; then
  >&2 echo
  >&2 echo "Expected $STORAGE_PATH to have sha256 $EXPECTED (pinned in"
  >&2 echo "bin/internal/shorebird_engine.sha256sums), but was $ACTUAL."
  >&2 echo "The download was corrupted or altered in transit."
  >&2 echo
  exit 1
fi
