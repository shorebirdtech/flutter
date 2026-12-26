#!/usr/bin/env bash
# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.


# ---------------------------------- NOTE ---------------------------------- #
#
# Please keep the logic in this file consistent with the logic in the
# `update_dart_sdk.ps1` script in the same directory to ensure that Flutter
# continues to work across all platforms!
#
# -------------------------------------------------------------------------- #

set -e

FLUTTER_ROOT="$(dirname "$(dirname "$(dirname "${BASH_SOURCE[0]}")")")"

DART_SDK_PATH="$FLUTTER_ROOT/bin/cache/dart-sdk"
DART_SDK_PATH_OLD="$DART_SDK_PATH.old"
ENGINE_STAMP="$FLUTTER_ROOT/bin/cache/engine-dart-sdk.stamp"
OS="$(uname -s)"

ENGINE_VERSION=$(< "$FLUTTER_ROOT/bin/cache/engine.stamp")
ENGINE_REALM=$(< "$FLUTTER_ROOT/bin/cache/engine.realm")
ENGINE_REALM="${ENGINE_REALM//[[:space:]]/}"

if [ ! -f "$ENGINE_STAMP" ] || [ "$ENGINE_VERSION" != "$(< "$ENGINE_STAMP")" ]; then
  command -v curl > /dev/null 2>&1 || {
    >&2 echo
    >&2 echo 'Missing "curl" tool. Unable to download Dart SDK.'
    case "$OS" in
      Darwin)
        >&2 echo 'Consider running "brew install curl".'
        ;;
      Linux)
        >&2 echo 'Consider running "sudo apt-get install curl".'
        ;;
      *)
        >&2 echo "Please install curl."
        ;;
    esac
    echo
    exit 1
  }
  command -v unzip > /dev/null 2>&1 || {
    >&2 echo
    >&2 echo 'Missing "unzip" tool. Unable to extract Dart SDK.'
    case "$OS" in
      Darwin)
        echo 'Consider running "brew install unzip".'
        ;;
      Linux)
        echo 'Consider running "sudo apt-get install unzip".'
        ;;
      *)
        echo "Please install unzip."
        ;;
    esac
    echo
    exit 1
  }

  if [ -n "$FLUTTER_HOST_ARCH" ]; then
    # FLUTTER_HOST_ARCH can be set to override the host architecture detection.
    ARCH="$FLUTTER_HOST_ARCH"
  elif [ "$OS" = 'Darwin' ]; then
    # `uname -m` may be running in Rosetta mode, instead query sysctl
    # Allow non-zero exit so we can do control flow
    set +e
    # -n means only print value, not key
    QUERY="sysctl -n hw.optional.arm64"
    # Do not wrap $QUERY in double quotes, otherwise the args will be treated as
    # part of the command
    QUERY_RESULT=$($QUERY 2>/dev/null)
    if [ $? -eq 1 ]; then
      # If this command fails, we're certainly not on ARM
      ARCH='x64'
    elif [ "$QUERY_RESULT" = '0' ]; then
      # If this returns 0, we are also not on ARM
      ARCH='x64'
    elif [ "$QUERY_RESULT" = '1' ]; then
      ARCH='arm64'
    else
      >&2 echo "'$QUERY' returned unexpected output: '$QUERY_RESULT'"
      exit 1
    fi
    set -e
  else
    # On x64 stdout is "uname -m: x86_64"
    # On arm64 stdout is "uname -m: aarch64, arm64_v8a"
    case "$(uname -m)" in
      x86_64)
        ARCH="x64"
        ;;
      riscv64)
        ARCH="riscv64"
        ;;
      *)
        ARCH="arm64"
        ;;
    esac
  fi

  case "$OS" in
    Darwin)
      DART_ZIP_NAME="dart-sdk-darwin-${ARCH}.zip"
      IS_USER_EXECUTABLE="-perm +100"
      ;;
    Linux)
      DART_ZIP_NAME="dart-sdk-linux-${ARCH}.zip"
      IS_USER_EXECUTABLE="-perm /u+x"
      ;;
    MINGW* | MSYS* )
      DART_ZIP_NAME="dart-sdk-windows-x64.zip"
      IS_USER_EXECUTABLE="-perm /u+x"
      ;;
    *)
      echo "Unknown operating system. Cannot install Dart SDK."
      exit 1
      ;;
  esac

  >&2 echo "Downloading $OS $ARCH Dart SDK from Flutter engine $ENGINE_VERSION..."

  # Use the default find if possible.
  if [ -e /usr/bin/find ]; then
    FIND=/usr/bin/find
  else
    FIND=find
  fi

  DART_SDK_BASE_URL="${FLUTTER_STORAGE_BASE_URL:-https://download.shorebird.dev}${ENGINE_REALM:+/$ENGINE_REALM}"
  DART_SDK_URL="$DART_SDK_BASE_URL/flutter_infra_release/flutter/$ENGINE_VERSION/$DART_ZIP_NAME"

  # Create a temporary directory for extraction to ensure atomicity
  DART_SDK_PATH_TEMP="$FLUTTER_ROOT/bin/cache/dart-sdk.tmp"
  rm -rf -- "$DART_SDK_PATH_TEMP"
  mkdir -m 755 -p -- "$DART_SDK_PATH_TEMP"

  DART_SDK_ZIP="$FLUTTER_ROOT/bin/cache/$DART_ZIP_NAME"

  # Conditionally set verbose flag for LUCI
  verbose_curl=""
  if [[ -n "$LUCI_CI" ]]; then
    verbose_curl="--verbose"
  fi

  # Shorebird: send SHOREBIRD_DOWNLOAD_TOKEN, when set, to the storage host.
  # Upstream sends no credentials. curl reads the header from stdin so that the
  # token isn't in its arguments, which any user of the machine can list, and
  # drops it when redirected to another host. (Not a here-string: bash 3.2 puts
  # those in a temporary file.)
  download_token_config=""
  download_token_fail=""
  if [[ -n "$SHOREBIRD_DOWNLOAD_TOKEN" && "$DART_SDK_BASE_URL" == https://* ]]; then
    download_token_pattern='^[A-Za-z0-9._~+/=-]+$'
    if [[ ! "$SHOREBIRD_DOWNLOAD_TOKEN" =~ $download_token_pattern ]]; then
      >&2 echo "SHOREBIRD_DOWNLOAD_TOKEN is not a valid token."
      exit 1
    fi
    verbose_curl="" # It prints the header.
    download_token_fail="--fail" # Or a 401's body is saved as the zip.
    download_token_config="header = \"Authorization: Bearer $SHOREBIRD_DOWNLOAD_TOKEN\""
    # A zip an interrupted run left would hide a refused token: the check below
    # is for the file.
    rm -f -- "$DART_SDK_ZIP"
  fi

  # Shorebird: each curl for the zip below writes its HTTP status here, for the
  # 401/403 check after them. Upstream doesn't look at the status. (Its progress
  # and errors, on stderr, still go to stdout.)
  download_status_file="$DART_SDK_PATH_TEMP/http_status"

  # Shorebird: try the .tar.xz published beside the zip first (about 100 MB
  # smaller). Without one (older engines), or on any failure, fall through to
  # upstream's zip download below, not re-indented, which runs
  # up to "end of the zip fallback". Upstream publishes only the zip.
  if ! printf '%s\n' "$download_token_config" | bash "$FLUTTER_ROOT/bin/internal/shorebird_dart_sdk_tar_xz.sh" "${DART_SDK_URL%.zip}.tar.xz" "flutter_infra_release/flutter/$ENGINE_VERSION/${DART_ZIP_NAME%.zip}.tar.xz" "$DART_SDK_PATH_TEMP"; then
  printf '%s\n' "$download_token_config" | curl --config - ${verbose_curl} ${download_token_fail} --write-out '%{http_code}' --retry 3 --continue-at - --location --output "$DART_SDK_ZIP" "$DART_SDK_URL" 2>&1 >"$download_status_file" && [[ -z "$download_token_config" || -f "$DART_SDK_ZIP" ]] || {
    curlExitCode=$?
    # Shorebird: check for the file, as curl 8.14.1 (macOS's) exits 0 on an HTTP
    # error when given both --fail and --retry.
    if [[ -n "$download_token_config" && ! -f "$DART_SDK_ZIP" ]]; then
      >&2 echo "Failed to download the Dart SDK with SHOREBIRD_DOWNLOAD_TOKEN from: $DART_SDK_URL"
      >&2 echo "If the error above is 401 or 403, the token has expired or has no access to this version."
    fi
    # Handle range errors specially: retry again with disabled ranges (`--continue-at -` argument)
    # When this could happen:
    # - missing support of ranges in proxy servers
    # - curl with broken handling of completed downloads
    #   This is not a proper fix, but doesn't require any user input
    # - mirror of flutter storage without support of ranges
    #
    # 33  HTTP range error. The range "command" didn't work.
    # https://man7.org/linux/man-pages/man1/curl.1.html#EXIT_CODES
    if [ "$curlExitCode" -ne 33 ]; then
      exit "$curlExitCode"
    fi
    printf '%s\n' "$download_token_config" | curl --config - ${verbose_curl} ${download_token_fail} --write-out '%{http_code}' --retry 3 --location --output "$DART_SDK_ZIP" "$DART_SDK_URL" 2>&1 >"$download_status_file"
  } || {
    >&2 echo
    >&2 echo "Failed to retrieve the Dart SDK from: $DART_SDK_URL"
    >&2 echo "If you're located in China, please see this page:"
    >&2 echo "  https://flutter.dev/community/china"
    >&2 echo
    rm -f -- "$DART_SDK_ZIP"
    rm -rf -- "$DART_SDK_PATH_TEMP"
    exit 1
  }
  # Shorebird: without a token curl runs without --fail, as upstream's does, so
  # a refusal's error page was saved as the zip. Say what was refused; upstream
  # goes on to call the zip corrupt.
  download_status="$(< "$download_status_file")"
  if [[ -z "$SHOREBIRD_DOWNLOAD_TOKEN" && ( "$download_status" == 401 || "$download_status" == 403 ) ]]; then
    >&2 echo
    >&2 echo "The server refused the Dart SDK download (HTTP $download_status): $DART_SDK_URL"
    >&2 echo "Some versions of Flutter need a signed-in Shorebird account with access to them."
    >&2 echo "For one of those, update the Shorebird CLI, run \"shorebird login\", and try again with \"shorebird\"."
    >&2 echo
    rm -f -- "$DART_SDK_ZIP"
    rm -rf -- "$DART_SDK_PATH_TEMP"
    exit 1
  fi
  rm -f -- "$download_status_file"
  # Shorebird: check the zip against the sha256 pinned in
  # bin/internal/shorebird_engine.sha256sums. Upstream doesn't check the Dart
  # SDK download; ours is checked against the Flutter commit, not the server.
  "$FLUTTER_ROOT/bin/internal/shorebird_check_sha256.sh" "$DART_SDK_ZIP" "flutter_infra_release/flutter/$ENGINE_VERSION/$DART_ZIP_NAME" || {
    rm -f -- "$DART_SDK_ZIP"
    rm -rf -- "$DART_SDK_PATH_TEMP"
    exit 1
  }
  unzip -o -q "$DART_SDK_ZIP" -d "$DART_SDK_PATH_TEMP" || {
    >&2 echo
    >&2 echo "It appears that the downloaded file is corrupt; please try again."
    >&2 echo "If this problem persists, please report the problem at:"
    >&2 echo "  https://github.com/flutter/flutter/issues/new?template=01_activation.yml"
    >&2 echo
    rm -f -- "$DART_SDK_ZIP"
    rm -rf -- "$DART_SDK_PATH_TEMP"
    exit 1
  }
  rm -f -- "$DART_SDK_ZIP"
  # Shorebird: end of the zip fallback.
  fi

  if [ ! -d "$DART_SDK_PATH_TEMP/dart-sdk" ]; then
    >&2 echo "Dart SDK extraction failed: '$DART_SDK_PATH_TEMP/dart-sdk' not found."
    rm -rf -- "$DART_SDK_PATH_TEMP"
    exit 1
  fi

  # The unzip might have extracted LICENSE.dart_sdk_archive.md to the temp dir
  if [ -f "$DART_SDK_PATH_TEMP/LICENSE.dart_sdk_archive.md" ]; then
    mv "$DART_SDK_PATH_TEMP/LICENSE.dart_sdk_archive.md" "$FLUTTER_ROOT/bin/cache/LICENSE.dart_sdk_archive.md"
  fi

  $FIND "$DART_SDK_PATH_TEMP/dart-sdk" -type d -exec chmod 755 {} +
  $FIND "$DART_SDK_PATH_TEMP/dart-sdk" -type f $IS_USER_EXECUTABLE -exec chmod a+x,a+r {} +

  # Move old SDK to a temporary location in case it is still in use (e.g. by an IDE).
  if [ -d "$DART_SDK_PATH" ]; then
    rm -rf "$DART_SDK_PATH_OLD"
    mv "$DART_SDK_PATH" "$DART_SDK_PATH_OLD"
  fi

  # Move the extracted SDK to the final location
  mv "$DART_SDK_PATH_TEMP/dart-sdk" "$DART_SDK_PATH" || {
    >&2 echo "Failed to move Dart SDK to final destination."
    rm -rf -- "$DART_SDK_PATH_TEMP"
    exit 1
  }
  rm -rf -- "$DART_SDK_PATH_TEMP"

  echo "$ENGINE_VERSION" > "$ENGINE_STAMP"

  # delete any temporary sdk path
  if [ -d "$DART_SDK_PATH_OLD" ]; then
    rm -rf "$DART_SDK_PATH_OLD"
  fi
fi
