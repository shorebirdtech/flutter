// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/build.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/base/io.dart';
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/macos/xcode.dart';
import 'package:flutter_tools/src/shorebird/shorebird_aot_tools.dart';

import '../../src/common.dart';
import '../../src/fake_process_manager.dart';

// Shorebird link info arguments added for iOS/macOS builds.
// These correspond to the dumpLinkInfoArgs in AOTSnapshotter.build().
const kLinkInfoArgs = <String>[
  '--print_class_table_link_debug_info_to=build/App.class_table.json',
  '--print_class_table_link_info_to=build/App.ct.link',
  '--print_field_table_link_debug_info_to=build/App.field_table.json',
  '--print_field_table_link_info_to=build/App.ft.link',
  '--print_dispatch_table_link_debug_info_to=build/App.dispatch_table.json',
  '--print_dispatch_table_link_info_to=build/App.dt.link',
  '--print_stack_map_order_to=build/App.sm.link',
  '--print_ref_order_to=build/App.ref.link',
  '--print_object_pool_keys_to=build/App.pool.link',
];

// macOS arm64 writes the same link files as iOS, into its own per-arch output
// directory.
List<String> macOSLinkInfoArgs(String linkDir) =>
    kLinkInfoArgs.map((String arg) => arg.replaceFirst('=build/', '=$linkDir/')).toList();

const _kFakeDwarf = 'fake-macho-dsym';

void _writeFakeDwarf(FileSystem fileSystem, String dsymBundle) {
  fileSystem.file(fileSystem.path.join(dsymBundle, 'Contents', 'Resources', 'DWARF', 'App'))
    ..createSync(recursive: true)
    ..writeAsStringSync(_kFakeDwarf);
}

void main() {
  const kWhichSysctlCommand = FakeCommand(command: <String>['which', 'sysctl']);

  // x64 host.
  const kx64CheckCommand = FakeCommand(
    command: <String>['sysctl', 'hw.optional.arm64'],
    exitCode: 1,
  );
  group('GenSnapshot', () {
    late GenSnapshot genSnapshot;
    late Artifacts artifacts;
    late FakeProcessManager processManager;
    late BufferLogger logger;

    setUp(() async {
      artifacts = Artifacts.test();
      logger = BufferLogger.test();
      processManager = FakeProcessManager.list(<FakeCommand>[]);
      genSnapshot = GenSnapshot(
        artifacts: artifacts,
        logger: logger,
        processManager: processManager,
        fileSystem: MemoryFileSystem.test(),
      );
    });

    testWithoutContext('android_x64', () async {
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_x64,
              mode: BuildMode.release,
            ),
            '--additional_arg',
          ],
        ),
      );

      final int result = await genSnapshot.run(
        snapshotType: SnapshotType(TargetPlatform.android_x64, BuildMode.release),
        additionalArgs: <String>['--additional_arg'],
      );
      expect(result, 0);
    });

    testWithoutContext('iOS arm64', () async {
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommand(
        FakeCommand(command: <String>[genSnapshotPath, '--additional_arg']),
      );

      final int result = await genSnapshot.run(
        snapshotType: SnapshotType(TargetPlatform.ios, BuildMode.release),
        cpuArch: CpuArch.arm64,
        additionalArgs: <String>['--additional_arg'],
      );
      expect(result, 0);
    });

    // Shorebird-specific.
    testWithoutContext('runs gen_snapshot through aot_tools given a link dir', () async {
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(Artifact.engineDartBinary),
            shorebirdAotToolsPath(artifacts, MemoryFileSystem.test()),
            'gen-snapshot',
            '--gen-snapshot=$genSnapshotPath',
            '--link-dir=build',
            '--',
            '--additional_arg',
          ],
        ),
      );

      final int result = await genSnapshot.run(
        snapshotType: SnapshotType(TargetPlatform.ios, BuildMode.release),
        cpuArch: CpuArch.arm64,
        additionalArgs: <String>['--additional_arg'],
        shorebirdLinkDir: 'build',
      );
      expect(result, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('--strip filters error output from gen_snapshot', () async {
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_x64,
              mode: BuildMode.release,
            ),
            '--strip',
          ],
          stderr: 'ABC\n${GenSnapshot.kIgnoredWarnings.join('\n')}\nXYZ\n',
        ),
      );

      final int result = await genSnapshot.run(
        snapshotType: SnapshotType(TargetPlatform.android_x64, BuildMode.release),
        additionalArgs: <String>['--strip'],
      );

      expect(result, 0);
      expect(logger.errorText, contains('ABC'));
      for (final String ignoredWarning in GenSnapshot.kIgnoredWarnings) {
        expect(logger.errorText, isNot(contains(ignoredWarning)));
      }
      expect(logger.errorText, contains('XYZ'));
    });
  });

  group('AOTSnapshotter', () {
    late MemoryFileSystem fileSystem;
    late AOTSnapshotter snapshotter;
    late Artifacts artifacts;
    late FakeProcessManager processManager;
    late BufferLogger logger;

    // Shorebird-specific: aot_tools runs gen_snapshot for iOS builds.
    List<String> aotToolsPrefix(String genSnapshotPath) => shorebirdAotToolsGenSnapshotCommand(
      artifacts,
      fileSystem,
      genSnapshotPath: genSnapshotPath,
      linkDir: 'build',
      genSnapshotArgs: const <String>[],
    );

    setUp(() async {
      fileSystem = MemoryFileSystem.test();
      artifacts = Artifacts.test();
      processManager = FakeProcessManager.empty();
      logger = BufferLogger.test();
      snapshotter = AOTSnapshotter(
        fileSystem: fileSystem,
        logger: logger,
        xcode: Xcode.test(processManager: processManager),
        artifacts: artifacts,
        processManager: processManager,
      );
    });

    testWithoutContext('does not build iOS with debug build mode', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');

      expect(
        await snapshotter.build(
          platform: TargetPlatform.ios,
          cpuArch: CpuArch.arm64,
          sdkRoot: 'path/to/sdk',
          buildMode: BuildMode.debug,
          mainPath: 'main.dill',
          outputPath: outputPath,
          dartObfuscation: false,
        ),
        isNot(equals(0)),
      );
    });

    testWithoutContext('does not build android-arm with debug build mode', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');

      expect(
        await snapshotter.build(
          platform: TargetPlatform.android_arm,
          buildMode: BuildMode.debug,
          mainPath: 'main.dill',
          outputPath: outputPath,
          dartObfuscation: false,
        ),
        isNot(0),
      );
    });

    testWithoutContext('does not build android-arm64 with debug build mode', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');

      expect(
        await snapshotter.build(
          platform: TargetPlatform.android_arm64,
          buildMode: BuildMode.debug,
          mainPath: 'main.dill',
          outputPath: outputPath,
          dartObfuscation: false,
        ),
        isNot(0),
      );
    });

    testWithoutContext('builds iOS snapshot with dwarfStackTraces', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String debugPath = fileSystem.path.join('foo', 'app.ios-arm64.symbols');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.profile,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        FakeCommand(
          command: const <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
          onRun: (_) => _writeFakeDwarf(fileSystem, 'build/foo/App.framework.dSYM'),
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.profile,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        splitDebugInfo: 'foo',
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(fileSystem.file(debugPath).readAsStringSync(), _kFakeDwarf);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('builds iOS snapshot with obfuscate', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.profile,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--obfuscate',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.profile,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        dartObfuscation: true,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('builds iOS snapshot', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(fileSystem.directory('foo').existsSync(), isFalse);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('builds iOS snapshot with obfuscate and dwarfStackTraces', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String debugPath = fileSystem.path.join('foo', 'app.ios-arm64.symbols');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            '--obfuscate',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        FakeCommand(
          command: const <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
          onRun: (_) => _writeFakeDwarf(fileSystem, 'build/foo/App.framework.dSYM'),
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        splitDebugInfo: 'foo',
        dartObfuscation: true,
      );

      expect(genSnapshotExitCode, 0);
      expect(fileSystem.file(debugPath).readAsStringSync(), _kFakeDwarf);
      expect(processManager, hasNoRemainingExpectations);
    });

    // macos.dart forwards --split-debug-info into the same Apple branches, and
    // the companion is named per-arch. arm64 is linked as on iOS, so it runs
    // through aot_tools and writes its link files to its own output directory.
    testWithoutContext('builds macOS snapshot with dwarfStackTraces', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String debugPath = fileSystem.path.join('foo', 'app.darwin-arm64.symbols');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.darwin,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...shorebirdAotToolsGenSnapshotCommand(
              artifacts,
              fileSystem,
              genSnapshotPath: genSnapshotPath,
              linkDir: 'build/foo',
              genSnapshotArgs: const <String>[],
            ),
            '--deterministic',
            ...macOSLinkInfoArgs('build/foo'),
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=12.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        FakeCommand(
          command: const <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
          onRun: (_) => _writeFakeDwarf(fileSystem, 'build/foo/App.framework.dSYM'),
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.darwin,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        splitDebugInfo: 'foo',
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(fileSystem.file(debugPath).readAsStringSync(), _kFakeDwarf);
      expect(processManager, hasNoRemainingExpectations);
    });

    // Shorebird-specific: macOS x86_64 patches load their snapshot directly,
    // so its build writes no link files and doesn't run through aot_tools.
    testWithoutContext('builds macOS x86_64 snapshot without link files', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotX64,
        platform: TargetPlatform.darwin,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            genSnapshotPath,
            '--deterministic',
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=12.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.darwin,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.x64,
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    // Shorebird-specific: only macOS release builds are patched, and only the
    // release artifacts ship the analyze_snapshot_arm64 aot_tools needs.
    testWithoutContext('builds macOS arm64 profile snapshot without link files', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.darwin,
        mode: BuildMode.profile,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            genSnapshotPath,
            '--deterministic',
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=12.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.darwin,
        buildMode: BuildMode.profile,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    // The argv `shorebird release ios --obfuscate` produces. Forwarding --strip
    // to gen_snapshot here would leave dsymutil no DWARF to work from, and the
    // companion would ship empty.
    testWithoutContext('iOS split debug info keeps DWARF when --strip is passed', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String debugPath = fileSystem.path.join('foo', 'app.ios-arm64.symbols');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            '--obfuscate',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        FakeCommand(
          command: const <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
          onRun: (_) => _writeFakeDwarf(fileSystem, 'build/foo/App.framework.dSYM'),
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        splitDebugInfo: 'foo',
        extraGenSnapshotOptions: const <String>['--strip'],
        dartObfuscation: true,
      );

      expect(genSnapshotExitCode, 0);
      expect(fileSystem.file(debugPath).readAsStringSync(), _kFakeDwarf);
      expect(logger.traceText, contains('Ignoring --strip'));
      expect(processManager, hasNoRemainingExpectations);
    });

    // Without --split-debug-info there is no companion to protect, so --strip
    // still reaches gen_snapshot.
    testWithoutContext('iOS forwards --strip when not splitting debug info', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--strip',
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
        ),
        const FakeCommand(
          command: <String>[
            'xcrun',
            'strip',
            '-x',
            'build/foo/App.framework/App',
            '-o',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        extraGenSnapshotOptions: const <String>['--strip'],
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    // Xcode._run passes throwOnError, so dsymutil throws rather than returning
    // non-zero.
    testWithoutContext('iOS split debug info fails when dsymutil fails', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
          exitCode: 1,
        ),
      ]);

      await expectLater(
        snapshotter.build(
          platform: TargetPlatform.ios,
          buildMode: BuildMode.release,
          mainPath: 'main.dill',
          outputPath: outputPath,
          cpuArch: CpuArch.arm64,
          sdkRoot: 'path/to/sdk',
          splitDebugInfo: 'foo',
          dartObfuscation: false,
        ),
        throwsA(isA<ProcessException>()),
      );

      expect(
        fileSystem.file(fileSystem.path.join('foo', 'app.ios-arm64.symbols')).existsSync(),
        isFalse,
      );
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('iOS split debug info fails when dsymutil writes no DWARF', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String genSnapshotPath = artifacts.getArtifactPath(
        Artifact.genSnapshotArm64,
        platform: TargetPlatform.ios,
        mode: BuildMode.release,
      );
      processManager.addCommands(<FakeCommand>[
        FakeCommand(
          command: <String>[
            ...aotToolsPrefix(genSnapshotPath),
            '--deterministic',
            ...kLinkInfoArgs,
            '--snapshot_kind=app-aot-macho-dylib',
            '--macho=build/foo/App.framework/App',
            '--macho-object=build/foo/app.o',
            '--macho-min-os-version=15.0',
            '--macho-rpath=@executable_path/Frameworks,@loader_path/Frameworks',
            '--macho-install-name=@rpath/App.framework/App',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            'main.dill',
          ],
        ),
        kWhichSysctlCommand,
        kx64CheckCommand,
        const FakeCommand(
          command: <String>[
            'xcrun',
            'dsymutil',
            '-o',
            'build/foo/App.framework.dSYM',
            'build/foo/App.framework/App',
          ],
        ),
      ]);

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.ios,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        cpuArch: CpuArch.arm64,
        sdkRoot: 'path/to/sdk',
        splitDebugInfo: 'foo',
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 1);
      expect(logger.errorText, contains('wrote no DWARF'));
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('builds shared library for android-arm (32bit)', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_arm,
              mode: BuildMode.release,
            ),
            '--deterministic',
            '--snapshot_kind=app-aot-elf',
            '--elf=build/foo/app.so',
            '--no-use-integer-division',
            'main.dill',
          ],
        ),
      );

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.android_arm,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('builds shared library for android-arm with dwarf stack traces', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      final String debugPath = fileSystem.path.join('foo', 'app.android-arm.symbols');
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_arm,
              mode: BuildMode.release,
            ),
            '--deterministic',
            '--snapshot_kind=app-aot-elf',
            '--elf=build/foo/app.so',
            '--no-use-integer-division',
            '--dwarf-stack-traces',
            '--resolve-dwarf-paths',
            '--save-debugging-info=$debugPath',
            'main.dill',
          ],
        ),
      );

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.android_arm,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        splitDebugInfo: 'foo',
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('builds shared library for android-arm with obfuscate', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_arm,
              mode: BuildMode.release,
            ),
            '--deterministic',
            '--snapshot_kind=app-aot-elf',
            '--elf=build/foo/app.so',
            '--no-use-integer-division',
            '--obfuscate',
            'main.dill',
          ],
        ),
      );

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.android_arm,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        dartObfuscation: true,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext(
      'builds shared library for android-arm without dwarf stack traces due to empty string',
      () async {
        final String outputPath = fileSystem.path.join('build', 'foo');
        processManager.addCommand(
          FakeCommand(
            command: <String>[
              artifacts.getArtifactPath(
                Artifact.genSnapshot,
                platform: TargetPlatform.android_arm,
                mode: BuildMode.release,
              ),
              '--deterministic',
              '--snapshot_kind=app-aot-elf',
              '--elf=build/foo/app.so',
              '--no-use-integer-division',
              'main.dill',
            ],
          ),
        );

        final int genSnapshotExitCode = await snapshotter.build(
          platform: TargetPlatform.android_arm,
          buildMode: BuildMode.release,
          mainPath: 'main.dill',
          outputPath: outputPath,
          splitDebugInfo: '',
          dartObfuscation: false,
        );

        expect(genSnapshotExitCode, 0);
        expect(processManager, hasNoRemainingExpectations);
      },
    );

    testWithoutContext('builds shared library for android-arm64', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_arm64,
              mode: BuildMode.release,
            ),
            '--deterministic',
            '--snapshot_kind=app-aot-elf',
            '--elf=build/foo/app.so',
            'main.dill',
          ],
        ),
      );

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.android_arm64,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('strips during build for linux-x64 by default', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.linux_x64,
              mode: BuildMode.release,
            ),
            '--deterministic',
            '--snapshot_kind=app-aot-elf',
            '--elf=build/foo/app.so',
            '--strip',
            'main.dill',
          ],
        ),
      );

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.linux_x64,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        dartObfuscation: false,
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });

    testWithoutContext('--no-strip in extraGenSnapshotOptions suppresses --strip', () async {
      final String outputPath = fileSystem.path.join('build', 'foo');
      processManager.addCommand(
        FakeCommand(
          command: <String>[
            artifacts.getArtifactPath(
              Artifact.genSnapshot,
              platform: TargetPlatform.android_arm64,
              mode: BuildMode.release,
            ),
            '--deterministic',
            '--snapshot_kind=app-aot-elf',
            '--elf=build/foo/app.so',
            'main.dill',
          ],
        ),
      );

      final int genSnapshotExitCode = await snapshotter.build(
        platform: TargetPlatform.android_arm64,
        buildMode: BuildMode.release,
        mainPath: 'main.dill',
        outputPath: outputPath,
        dartObfuscation: false,
        extraGenSnapshotOptions: const <String>['--no-strip'],
      );

      expect(genSnapshotExitCode, 0);
      expect(processManager, hasNoRemainingExpectations);
    });
  });
}
