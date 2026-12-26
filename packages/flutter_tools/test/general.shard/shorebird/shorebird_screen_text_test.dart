// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/io.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/process.dart';
import 'package:flutter_tools/src/convert.dart';
import 'package:flutter_tools/src/shorebird/shorebird_screen_text.dart';
import 'package:flutter_tools/src/vmservice.dart';
import 'package:test/fake.dart';
import 'package:vm_service/vm_service.dart' as vm_service;

import '../../src/common.dart';
import '../../src/fake_process_manager.dart';

void main() {
  late MemoryFileSystem fileSystem;
  late List<Uri> connected;

  setUp(() {
    fileSystem = MemoryFileSystem.test();
    fileSystem.currentDirectory = fileSystem.directory('/app')..createSync();
    connected = <Uri>[];
  });

  /// [apps] maps a folder to the VM services of the apps run from it.
  ShorebirdScreenText reader(Map<String, List<String>> apps, {_FakeVmService? service}) {
    final artifacts = Artifacts.test();
    return ShorebirdScreenText(
      artifacts: artifacts,
      fileSystem: fileSystem,
      logger: BufferLogger.test(),
      processUtils: ProcessUtils(
        logger: BufferLogger.test(),
        processManager: FakeProcessManager.list(<FakeCommand>[
          FakeCommand(
            command: <String>[
              artifacts.getArtifactPath(Artifact.engineDartBinary),
              'tooling-daemon',
              '--list',
              '--machine',
            ],
            stdout: json.encode(<Object?>[
              for (final String folder in apps.keys)
                <String, Object?>{'wsUri': 'ws://dtd$folder', 'workspaceRoot': folder},
            ]),
          ),
        ]),
      ),
      connect:
          (
            Uri uri, {
            reloadSources,
            restart,
            compileExpression,
            flutterProject,
            printStructuredErrorLogMethod,
            compression = CompressionOptions.compressionDefault,
            device,
            required Logger logger,
          }) async {
            connected.add(uri);
            return service ?? _FakeVmService();
          },
      appsOf: (Uri dtd) async => apps[dtd.path]!.map(Uri.parse).toList(),
    );
  }

  testWithoutContext('reads the app running from this folder', () async {
    final apps = <String, List<String>>{
      '/other': <String>['ws://other'],
      '/app': <String>['ws://ours'],
    };
    expect(await reader(apps).read(), 'button "Add"');
    expect(connected, <Uri>[Uri.parse('ws://ours')]);
  });

  testWithoutContext('reads the app it is given, without looking for one', () async {
    expect(
      await reader(<String, List<String>>{}).read(vmService: Uri.parse('ws://given')),
      'button "Add"',
    );
    expect(connected, <Uri>[Uri.parse('ws://given')]);
  });

  testWithoutContext('never guesses: lists the apps when none or two are from here', () async {
    await expectLater(
      reader(<String, List<String>>{
        '/other': <String>['ws://other'],
      }).read(),
      throwsToolExit(message: 'No app is running from this folder'),
    );
    await expectLater(
      reader(<String, List<String>>{
        '/app': <String>['ws://a', 'ws://b'],
      }).read(),
      throwsToolExit(message: RegExp(r'More than one app.*ws://a.*ws://b', dotAll: true)),
    );
    await expectLater(
      reader(<String, List<String>>{}).read(),
      throwsToolExit(message: 'Start one with "flutter run"'),
    );
    expect(connected, isEmpty);
  });

  testWithoutContext('skips an engine that has no UI', () async {
    final service = _FakeVmService(headless: 1, isolates: 2);
    final apps = <String, List<String>>{
      '/app': <String>['ws://ours'],
    };
    expect(await reader(apps, service: service).read(), 'button "Add"');
    await expectLater(
      reader(apps, service: _FakeVmService(headless: 1)).read(),
      throwsToolExit(message: 'Could not read the screen: no UI'),
    );
  });

  testWithoutContext('says how to get the driver when the app has none', () async {
    final service = _FakeVmService(extensions: <String>[]);
    await expectLater(
      reader(<String, List<String>>{
        '/app': <String>['ws://ours'],
      }, service: service).read(),
      throwsToolExit(message: 'started without Flutter Driver'),
    );
    expect(service.disposed, isTrue);
  });
}

class _FakeVmService extends Fake implements FlutterVmService {
  _FakeVmService({
    this.extensions = const <String>['ext.flutter.driver'],
    this.headless = 0,
    this.isolates = 1,
  });

  /// How many isolates there are, and how many of the first have no UI.
  final int isolates;
  final int headless;

  final List<String> extensions;
  bool disposed = false;

  @override
  late final vm_service.VmService service = _FakeRawService(isolates);

  @override
  Future<vm_service.Isolate?> getIsolateOrNull(String isolateId) async =>
      vm_service.Isolate(id: isolateId, extensionRPCs: extensions);

  @override
  Future<Map<String, Object?>?> invokeFlutterExtensionRpcRaw(
    String method, {
    required String? isolateId,
    Map<String, Object?>? args,
  }) async {
    expect(method, 'ext.flutter.driver');
    expect(args, <String, String>{'command': 'get_screen_text'});
    if (int.parse(isolateId!.split('/').last) < headless) {
      return <String, Object?>{'isError': true, 'response': 'no UI'};
    }
    return <String, Object?>{
      'isError': false,
      'response': <String, Object?>{'text': 'button "Add"'},
    };
  }

  @override
  Future<void> dispose() async => disposed = true;
}

class _FakeRawService extends Fake implements vm_service.VmService {
  _FakeRawService(this.isolates);

  final int isolates;

  @override
  Future<vm_service.VM> getVM() async => vm_service.VM(
    isolates: <vm_service.IsolateRef>[
      for (var i = 0; i < isolates; i++) vm_service.IsolateRef(id: 'isolates/$i'),
    ],
  );
}
