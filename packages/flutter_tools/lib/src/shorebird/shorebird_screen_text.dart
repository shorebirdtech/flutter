// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:dtd/dtd.dart';
import 'package:meta/meta.dart';
import 'package:vm_service/vm_service.dart' as vm_service;

import '../artifacts.dart';
import '../base/common.dart';
import '../base/file_system.dart';
import '../base/logger.dart';
import '../base/process.dart';
import '../convert.dart';
import '../vmservice.dart';

const _kDriverExtension = 'ext.flutter.driver';

/// A running app: its VM service, and the folder `flutter run` was started in.
typedef RunningApp = ({Uri vmService, String workspaceRoot});

/// Reads what a running app has on screen, as text, for
/// `flutter screenshot --type=text`.
class ShorebirdScreenText {
  ShorebirdScreenText({
    required this._artifacts,
    required this._fileSystem,
    required this._logger,
    required this._processUtils,
    required this._connect,
    @visibleForTesting Future<List<Uri>> Function(Uri dtd)? appsOf,
  }) : _appsOf = appsOf ?? _connectedApps;

  final Artifacts _artifacts;
  final FileSystem _fileSystem;
  final Logger _logger;
  final ProcessUtils _processUtils;
  final VMServiceConnector _connect;
  final Future<List<Uri>> Function(Uri dtd) _appsOf;

  /// The screen of the app at [vmService], or else of the one running from the
  /// current folder.
  Future<String> read({Uri? vmService}) async {
    final Uri uri = vmService ?? await _findApp();
    final FlutterVmService service = await _connect(uri, logger: _logger);
    try {
      Object? error;
      for (final String isolateId in await _driverIsolates(service)) {
        final Map<String, Object?>? result = await service
            .invokeFlutterExtensionRpcRaw(
              _kDriverExtension,
              isolateId: isolateId,
              args: <String, String>{'command': 'get_screen_text'},
            )
            .timeout(
              const Duration(seconds: 15),
              onTimeout: () => throwToolExit(
                'The app did not answer in 15 seconds. It may be stopped at a breakpoint.',
              ),
            );
        if (result case {'isError': false, 'response': {'text': final String text}}) {
          return text;
        }
        // Perhaps an engine with no UI, which an app can run beside the one with.
        error ??= result?['response'];
      }
      throwToolExit('Could not read the screen: ${error ?? 'the app went away.'}');
    } finally {
      await service.dispose();
    }
  }

  /// The isolates with the driver. [FlutterVmService.findExtensionIsolate] finds
  /// only the first, and waits forever when there is none.
  Future<List<String>> _driverIsolates(FlutterVmService service) async {
    final vm_service.VM vm = await service.service.getVM();
    final found = <String>[
      for (final vm_service.IsolateRef ref in vm.isolates ?? <vm_service.IsolateRef>[])
        if ((await service.getIsolateOrNull(ref.id!))?.extensionRPCs?.contains(_kDriverExtension) ??
            false)
          ref.id!,
    ];
    if (found.isNotEmpty) {
      return found;
    }
    throwToolExit(
      'The app was started without Flutter Driver. Start it with "flutter run", in debug or '
      'profile mode, without "--no-driver". The app needs flutter_test in its dev_dependencies.',
    );
  }

  Future<Uri> _findApp() async {
    final List<RunningApp> apps = await _runningApps();
    final String here = _fileSystem.currentDirectory.resolveSymbolicLinksSync();
    final ours = <RunningApp>[
      for (final RunningApp app in apps)
        if (_fileSystem.path.equals(app.workspaceRoot, here)) app,
    ];
    if (ours.length == 1) {
      return ours.single.vmService;
    }
    final choices = ours.isEmpty ? apps : ours;
    if (choices.isEmpty) {
      throwToolExit('No running app found. Start one with "flutter run".');
    }
    throwToolExit(
      <String>[
        if (ours.isEmpty)
          'No app is running from this folder. Pass one of these as "--vm-service-url":'
        else
          'More than one app is running from this folder. Pass one as "--vm-service-url":',
        for (final RunningApp app in choices) '  ${app.vmService}  (${app.workspaceRoot})',
      ].join('\n'),
    );
  }

  /// Asks each Dart Tooling Daemon on this machine, one per `flutter run`,
  /// which apps it knows, as the Dart MCP server does.
  Future<List<RunningApp>> _runningApps() async {
    final RunResult list = await _processUtils.run(<String>[
      _artifacts.getArtifactPath(Artifact.engineDartBinary),
      'tooling-daemon',
      '--list',
      '--machine',
    ], throwOnError: true);
    final daemons = json.decode(list.stdout.trim()) as List<Object?>;
    final List<List<RunningApp>> apps = await Future.wait(<Future<List<RunningApp>>>[
      for (final Object? daemon in daemons)
        if (daemon case {'wsUri': final String wsUri, 'workspaceRoot': final String workspaceRoot})
          _appsIn(Uri.parse(wsUri), workspaceRoot),
    ]);
    return apps.expand((List<RunningApp> apps) => apps).toList();
  }

  Future<List<RunningApp>> _appsIn(Uri dtd, String workspaceRoot) async {
    try {
      return <RunningApp>[
        for (final Uri uri in await _appsOf(dtd)) (vmService: uri, workspaceRoot: workspaceRoot),
      ];
    } on Exception catch (error) {
      // One that is shutting down must not hide the others.
      _logger.printTrace('Could not ask the tooling daemon at $dtd for its apps: $error');
      return <RunningApp>[];
    }
  }

  static Future<List<Uri>> _connectedApps(Uri uri) async {
    final DartToolingDaemon dtd = await DartToolingDaemon.connect(uri);
    try {
      return <Uri>[
        for (final VmServiceInfo info in (await dtd.getVmServices()).vmServicesInfos)
          Uri.parse(info.uri),
      ];
    } finally {
      await dtd.close();
    }
  }
}
