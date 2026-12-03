# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Shorebird: checks a downloaded file against the sha256 pinned for its
# storage path in bin/internal/shorebird_engine.sha256sums.
#
# Usage: shorebird_check_sha256.ps1 <file> <storage path>
#
# Returns without checking when there is no pinned file (Flutter versions
# released before it existed) or the path isn't listed; throws on a mismatch.
# Keep in step with shorebird_check_sha256.sh.

param(
    [Parameter(Mandatory = $true)][string]$File,
    [Parameter(Mandatory = $true)][string]$StoragePath
)

$ErrorActionPreference = "Stop"

$flutterRoot = (Get-Item (Split-Path -parent $MyInvocation.MyCommand.Definition)).parent.parent.FullName
$pins = "$flutterRoot\bin\internal\shorebird_engine.sha256sums"
if (-not (Test-Path $pins)) {
    return
}

# sha256sum lines: "<hash>  <path>", or "<hash> *<path>" in binary mode.
# A malformed line fails the check: a bad pin stops the download.
$expected = $null
$lineNumber = 0
foreach ($line in Get-Content $pins) {
    $lineNumber++
    if ($line -match '^\s*$') {
        continue
    }
    if ($line -cnotmatch '^([0-9a-f]{64}) [ *](\S.*)$') {
        throw "Line $lineNumber of bin/internal/shorebird_engine.sha256sums is not a sha256sum line."
    }
    $path = $Matches[2]
    if (-not $expected -and ($path -eq $StoragePath)) {
        $expected = $Matches[1]
    }
}
if (-not $expected) {
    return
}

$actual = (Get-FileHash -Algorithm SHA256 -Path $File).Hash.ToLowerInvariant()
if ($actual -ne $expected) {
    throw "Expected $StoragePath to have sha256 $expected (pinned in bin/internal/shorebird_engine.sha256sums), but was $actual. The download was corrupted or altered in transit."
}
