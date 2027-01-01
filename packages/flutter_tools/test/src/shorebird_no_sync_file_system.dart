// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' as io;

import 'package:file/file.dart';
import 'package:file/local.dart';

/// The local file system, except that `flush: true` on a file's synchronous
/// writes doesn't wait for the disk.
///
/// The native build cache syncs each manifest and salt it writes, so that a
/// crash can't leave a torn one. A test deletes its files when it ends, and
/// one sync can take 0.5s on a busy CI disk, a quarter of general.shard's
/// 2-second per-test limit.
///
/// Files from a directory listing are plain local files, which do sync.
class NoSyncLocalFileSystem extends LocalFileSystem {
  const NoSyncLocalFileSystem();

  @override
  File file(dynamic path) => _NoSyncFile(this, super.file(path));
}

class _NoSyncFile extends ForwardingFileSystemEntity<File, io.File> with ForwardingFile {
  _NoSyncFile(this.fileSystem, this.delegate);

  @override
  final NoSyncLocalFileSystem fileSystem;

  @override
  final io.File delegate;

  @override
  File wrapFile(io.File delegate) => _NoSyncFile(fileSystem, delegate);

  @override
  Directory wrapDirectory(io.Directory delegate) => fileSystem.directory(delegate);

  @override
  Link wrapLink(io.Link delegate) => fileSystem.link(delegate);

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    io.FileMode mode = io.FileMode.write,
    bool flush = false,
  }) {
    super.writeAsBytesSync(bytes, mode: mode);
  }

  @override
  void writeAsStringSync(
    String contents, {
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    super.writeAsStringSync(contents, mode: mode, encoding: encoding);
  }

  @override
  String toString() => "NoSyncFile: '$path'";
}
