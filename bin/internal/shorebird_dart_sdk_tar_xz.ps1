# Copyright 2014 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

# Shorebird: fetches the Dart SDK as the .tar.xz published beside its zip
# (about 100 MB smaller) and extracts it, for update_dart_sdk.ps1.
#
# Usage: shorebird_dart_sdk_tar_xz.ps1 <url> <storage path> <dest dir> [<headers>]
#
# <headers> is empty or holds the download token: update_dart_sdk.ps1 decides
# when it is sent.
#
# Throws, leaving <dest dir> empty, when Windows' tar.exe can't read xz, the
# engine has no .tar.xz (engines built before it, or upstream's), or the
# download, its pinned sha256 or the extraction fails: the caller then
# downloads the zip, as before. Keep in step with
# shorebird_dart_sdk_tar_xz.sh.

param(
    [Parameter(Mandatory = $true)][string]$Url,
    [Parameter(Mandatory = $true)][string]$StoragePath,
    [Parameter(Mandatory = $true)][string]$Dest,
    [hashtable]$Headers = @{}
)

$ErrorActionPreference = "Stop"

$flutterRoot = (Get-Item (Split-Path -parent $MyInvocation.MyCommand.Definition)).parent.parent.FullName

# Windows' own tar.exe (bsdtar, Windows 10 1803 and later) reads xz when it
# was built with liblzma. Not whichever tar is first on PATH: Git's GNU tar
# reads "C:\..." as a remote host.
$tar = "$env:SystemRoot\System32\tar.exe"
if (-not (Test-Path $tar)) {
    throw "No $tar."
}
if (-not ((& $tar --version 2>$null) -join ' ' -match 'liblzma')) {
    throw "$tar can't read .tar.xz."
}

$archive = "$Dest.tar.xz"
Try {
    Try {
        # Not every Windows we support has a BITS that can send a header.
        if ($Headers.Count -gt 0) {
            throw "BITS can't send the download token."
        }
        Import-Module BitsTransfer
        $ProgressPreference = 'SilentlyContinue'
        Start-BitsTransfer -Source $Url -Destination $archive -ErrorAction Stop
    }
    Catch {
        # Invoke-WebRequest is very slow when the progress bar is visible
        # (https://github.com/flutter/flutter/issues/37789).
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $Url -OutFile $archive -UseBasicParsing -Headers $Headers
    }
    & "$flutterRoot\bin\internal\shorebird_check_sha256.ps1" $archive $StoragePath
    Write-Host "Expanding downloaded archive with tar..."
    & $tar -xf $archive -C $Dest
    if ($LASTEXITCODE -ne 0) {
        throw "$tar exited with $LASTEXITCODE extracting $archive."
    }
    if (-not (Test-Path "$Dest\dart-sdk")) {
        throw "The Dart SDK .tar.xz has no dart-sdk."
    }
}
Catch {
    Get-ChildItem -Path $Dest -Force | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    throw
}
Finally {
    Remove-Item $archive -Force -ErrorAction SilentlyContinue
}
