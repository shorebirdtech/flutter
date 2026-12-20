// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/base/io.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/shorebird/apple_native_shell_swapper.dart';
import 'package:test/fake.dart';

import '../../src/common.dart';
import '../../src/fake_process_manager.dart';

const String _kFlutterRoot = '/flutter';
const String _kProjectDir = '/app';
const String _kSdkRoot = '/SDKs/iPhoneOS.sdk';
const String _kIdentity = 'Apple Distribution: Example';

void main() {
  void writeFile(FileSystem fs, String path, String content) {
    fs.file(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  String outputFlag(List<String> cmd) =>
      cmd.firstWhere((String a) => a.startsWith('--output=')).substring('--output='.length);

  AppleNativeShellSwapper makeSwapper(FileSystem fs, ProcessManager pm) =>
      AppleNativeShellSwapper(fileSystem: fs, processManager: pm);

  AppleNativeShellSwapRequest makeRequest(
    FileSystem fs, {
    required AppleNativeShellTarget target,
    required String cachedPath,
    required String outputPath,
    BuildInfo buildInfo = BuildInfo.release,
    bool codesign = true,
    String? identity = _kIdentity,
    String? sdkRoot = _kSdkRoot,
    List<String> archs = const <String>['arm64'],
    String? appBundleName,
  }) => AppleNativeShellSwapRequest(
    target: target,
    projectDir: fs.directory(_kProjectDir),
    cachedShell: fs.directory(cachedPath),
    outputDir: fs.directory(outputPath),
    buildInfo: buildInfo,
    targetFile: 'lib/main.dart',
    flutterRoot: _kFlutterRoot,
    codesign: codesign,
    codesignIdentity: identity,
    sdkRoot: sdkRoot,
    archs: archs,
    appBundleName: appBundleName,
  );

  String stagingFor(FileSystem fs, AppleNativeShellSwapRequest req) =>
      makeSwapper(fs, FakeProcessManager.empty()).stagingDirectoryFor(req).path;

  List<String> assembleCmd(String staging, {bool isMacOS = false, String archs = 'arm64'}) =>
      <String>[
        '$_kFlutterRoot/bin/flutter',
        'assemble',
        '--no-version-check',
        '--output=$staging',
        '-dTargetPlatform=${isMacOS ? 'darwin' : 'ios'}',
        '-dTargetFile=lib/main.dart',
        '-dBuildMode=release',
        '-dDartObfuscation=false',
        '-dTrackWidgetCreation=false',
        '-dTreeShakeIcons=true',
        if (!isMacOS) '-dSdkRoot=$_kSdkRoot',
        '-d${isMacOS ? 'DarwinArchs' : 'IosArchs'}=$archs',
        'release_${isMacOS ? 'macos' : 'ios'}_bundle_flutter_assets',
      ];

  FakeCommand copyCmd(FileSystem fs, String src, String dst) => FakeCommand(
    command: <String>['cp', '-cR', src, dst],
    onRun: (_) => copyDirectory(fs.directory(src), fs.directory(dst), followLinks: false),
  );

  List<FakeCommand> signCmds(String fwPath, String appPath) => <FakeCommand>[
    FakeCommand(command: <String>['codesign', '-d', '--entitlements', '-', '--xml', appPath]),
    FakeCommand(
      command: <String>[
        'codesign',
        '--force',
        '--preserve-metadata=identifier,flags,runtime',
        '--sign',
        _kIdentity,
        fwPath,
      ],
    ),
    FakeCommand(
      command: <String>[
        'codesign',
        '--force',
        '--preserve-metadata=identifier,flags,runtime',
        '--sign',
        _kIdentity,
        appPath,
      ],
    ),
    FakeCommand(command: <String>['codesign', '--verify', '--deep', '--strict', appPath]),
  ];

  testWithoutContext('swaps ios .app, preserves app.dill, signs, and removes staging', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.app';
    const out = '/app/build/ios/iphoneos/Runner.app';
    const dill = '/app/.dart_tool/flutter_build/hash_ios/app.dill';
    writeFile(fs, '$cached/Runner', 'native-bin');
    writeFile(fs, '$cached/Frameworks/App.framework/flutter_assets/old.txt', 'stale');

    final AppleNativeShellSwapRequest req = makeRequest(
      fs,
      target: AppleNativeShellTarget.ios,
      cachedPath: cached,
      outputPath: out,
    );
    final String staging = stagingFor(fs, req);

    final pm = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(staging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$staging/App.framework/App', 'new-aot');
          writeFile(fs, '$staging/.last_build_id', 'hash_ios');
          writeFile(fs, dill, 'dill-bytes');
        },
      ),
      copyCmd(fs, cached, out),
      copyCmd(fs, '$staging/App.framework', '$out/Frameworks/App.framework'),
      ...signCmds('$out/Frameworks/App.framework', out),
    ]);

    final AppleShellSwapResult res = await makeSwapper(fs, pm).swap(req);
    expect(res.isOk, isTrue);
    expect(res.outputDir?.path, out);
    expect(res.appBundle?.path, out);
    expect(res.appDill?.path, dill);
    expect(fs.file(dill).readAsStringSync(), 'dill-bytes');
    expect(fs.file('$out/Frameworks/App.framework/App').readAsStringSync(), 'new-aot');
    expect(fs.file('$out/Frameworks/App.framework/flutter_assets/old.txt').existsSync(), isFalse);
    expect(fs.directory(staging).existsSync(), isFalse);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('swaps macos .app without codesign using darwin target', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.app';
    const out = '/app/build/macos/Build/Products/Release/Runner.app';
    const dill = '/app/.dart_tool/flutter_build/hash_mac/app.dill';
    writeFile(fs, '$cached/Contents/MacOS/Runner', 'mac-bin');
    writeFile(fs, '$cached/Contents/Frameworks/App.framework/App', 'old-mac');

    final AppleNativeShellSwapRequest req = makeRequest(
      fs,
      target: AppleNativeShellTarget.macos,
      cachedPath: cached,
      outputPath: out,
      codesign: false,
      identity: null,
      sdkRoot: null,
      archs: const <String>['arm64', 'x86_64'],
    );
    final String staging = stagingFor(fs, req);

    final pm = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(staging, isMacOS: true, archs: 'arm64 x86_64'),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$staging/App.framework/Versions/A/App', 'new-mac');
          writeFile(fs, '$staging/.last_build_id', 'hash_mac');
          writeFile(fs, dill, 'mac-dill');
        },
      ),
      copyCmd(fs, cached, out),
      copyCmd(fs, '$staging/App.framework', '$out/Contents/Frameworks/App.framework'),
    ]);

    final AppleShellSwapResult res = await makeSwapper(fs, pm).swap(req);
    expect(res.isOk, isTrue);
    expect(res.appDill?.path, dill);
    expect(
      fs.file('$out/Contents/Frameworks/App.framework/Versions/A/App').readAsStringSync(),
      'new-mac',
    );
    expect(fs.directory(staging).existsSync(), isFalse);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('swaps ipa Runner.xcarchive and dSYM while preserving app.dill', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.xcarchive';
    const out = '/app/build/ios/archive/Runner.xcarchive';
    const appInArchive = '$out/Products/Applications/Runner.app';
    const dill = '/app/.dart_tool/flutter_build/hash_ipa/app.dill';
    writeFile(fs, '$cached/Info.plist', '<plist/>');
    writeFile(fs, '$cached/Products/Applications/Runner.app/Runner', 'bin');
    writeFile(fs, '$cached/dSYMs/App.framework.dSYM/Contents/Resources/DWARF/App', 'old-dsym');

    final AppleNativeShellSwapRequest req = makeRequest(
      fs,
      target: AppleNativeShellTarget.ipa,
      cachedPath: cached,
      outputPath: out,
    );
    final String staging = stagingFor(fs, req);

    final pm = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(staging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$staging/App.framework/App', 'ipa-aot');
          writeFile(fs, '$staging/App.framework.dSYM/Contents/Resources/DWARF/App', 'new-dsym');
          writeFile(fs, '$staging/.last_build_id', 'hash_ipa');
          writeFile(fs, dill, 'ipa-dill');
        },
      ),
      copyCmd(fs, cached, out),
      copyCmd(fs, '$staging/App.framework', '$appInArchive/Frameworks/App.framework'),
      copyCmd(fs, '$staging/App.framework.dSYM', '$out/dSYMs/App.framework.dSYM'),
      ...signCmds('$appInArchive/Frameworks/App.framework', appInArchive),
    ]);

    final AppleShellSwapResult res = await makeSwapper(fs, pm).swap(req);
    expect(res.isOk, isTrue);
    expect(res.outputDir?.path, out);
    expect(res.appBundle?.path, appInArchive);
    expect(res.appDill?.path, dill);
    expect(fs.file('$out/Info.plist').existsSync(), isTrue);
    expect(
      fs.file('$out/dSYMs/App.framework.dSYM/Contents/Resources/DWARF/App').readAsStringSync(),
      'new-dsym',
    );
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('isolates staging paths and flags by flavor and dart-defines', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.app';
    const out = '/app/build/ios/iphoneos/Runner.app';
    writeFile(fs, '$cached/Runner', 'bin');

    final captured = <List<String>>[];
    Future<String> runFor(String flavor, List<String> defines, String dillHash) async {
      final AppleNativeShellSwapRequest req = makeRequest(
        fs,
        target: AppleNativeShellTarget.ios,
        cachedPath: cached,
        outputPath: out,
        codesign: false,
        buildInfo: BuildInfo(
          BuildMode.release,
          flavor,
          treeShakeIcons: true,
          dartDefines: defines,
          packageConfigPath: '.dart_tool/package_config.json',
        ),
      );
      final pm = _RecordingProcessManager(
        onRun: (List<String> cmd) {
          captured.add(cmd);
          final String staging = outputFlag(cmd);
          writeFile(fs, '$staging/App.framework/App', dillHash);
          writeFile(fs, '$staging/.last_build_id', dillHash);
          writeFile(fs, '/app/.dart_tool/flutter_build/$dillHash/app.dill', dillHash);
          return ProcessResult(0, 0, '', '');
        },
        onRunSync: (List<String> cmd) {
          copyDirectory(fs.directory(cmd[2]), fs.directory(cmd[3]), followLinks: false);
          return ProcessResult(0, 0, '', '');
        },
      );
      final AppleShellSwapResult res = await makeSwapper(fs, pm).swap(req);
      expect(res.isOk, isTrue);
      expect(res.appDill?.path, '/app/.dart_tool/flutter_build/$dillHash/app.dill');
      return outputFlag(captured.last);
    }

    final String devA = await runFor('dev', const <String>['ENV=dev', 'API=1'], 'd1');
    final String devAReordered = await runFor('dev', const <String>['API=1', 'ENV=dev'], 'd2');
    final String prodA = await runFor('prod', const <String>['ENV=dev', 'API=1'], 'd3');
    final String devB = await runFor('dev', const <String>['ENV=dev', 'API=2'], 'd4');

    expect(devA, devAReordered);
    expect(<String>{devA, prodA, devB}, hasLength(3));
    expect(captured[0], contains('-dFlavor=dev'));
    expect(captured[2], contains('-dFlavor=prod'));
    expect(
      captured[0],
      contains('--DartDefines=${encodeDartDefines(const <String>['ENV=dev', 'API=1'])}'),
    );
    expect(
      captured[3],
      contains('--DartDefines=${encodeDartDefines(const <String>['ENV=dev', 'API=2'])}'),
    );
  });

  testWithoutContext('cleans partial output on failure, keeping cache and app.dill', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.xcarchive';
    const out = '/app/build/ios/archive/Runner.xcarchive';
    const dill = '/app/.dart_tool/flutter_build/hash_keep/app.dill';
    writeFile(fs, '$cached/Products/Applications/Runner.app/Runner', 'bin');

    final AppleNativeShellSwapRequest req = makeRequest(
      fs,
      target: AppleNativeShellTarget.ipa,
      cachedPath: cached,
      outputPath: out,
    );
    final String staging = stagingFor(fs, req);

    final pmSignFail = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(staging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$staging/App.framework/App', 'aot');
          writeFile(fs, '$staging/.last_build_id', 'hash_keep');
          writeFile(fs, dill, 'keep-me');
        },
      ),
      copyCmd(fs, cached, out),
      copyCmd(
        fs,
        '$staging/App.framework',
        '$out/Products/Applications/Runner.app/Frameworks/App.framework',
      ),
      const FakeCommand(
        command: <String>[
          'codesign',
          '-d',
          '--entitlements',
          '-',
          '--xml',
          '$out/Products/Applications/Runner.app',
        ],
        exitCode: 1,
        stderr: 'entitlements error',
      ),
    ]);

    final AppleShellSwapResult signFail = await makeSwapper(fs, pmSignFail).swap(req);
    expect(signFail.failure, AppleShellSwapFailure.signFailed);
    expect(fs.directory(out).existsSync(), isFalse);
    expect(fs.directory(staging).existsSync(), isFalse);
    expect(fs.file(dill).readAsStringSync(), 'keep-me');
    expect(fs.directory(cached).existsSync(), isTrue);
    expect(pmSignFail, hasNoRemainingExpectations);

    final AppleNativeShellSwapRequest overlapReq = makeRequest(
      fs,
      target: AppleNativeShellTarget.ipa,
      cachedPath: cached,
      outputPath: cached,
      codesign: false,
    );
    final String overlapStaging = stagingFor(fs, overlapReq);
    final pmOverlap = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(overlapStaging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$overlapStaging/App.framework/App', 'aot');
          writeFile(fs, '$overlapStaging/.last_build_id', 'hash_keep');
        },
      ),
    ]);
    final AppleShellSwapResult overlap = await makeSwapper(fs, pmOverlap).swap(overlapReq);
    expect(overlap.failure, AppleShellSwapFailure.restoreFailed);
    expect(fs.file('$cached/Products/Applications/Runner.app/Runner').existsSync(), isTrue);
    expect(pmOverlap, hasNoRemainingExpectations);
  });

  testWithoutContext('rejects invalid sdkRoot, missing app.dill, and bad appBundleName', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.xcarchive';
    const out = '/app/build/ios/archive/Runner.xcarchive';
    writeFile(fs, '$cached/Products/Applications/Runner.app/Runner', 'bin');

    final AppleShellSwapResult noSdk = await makeSwapper(fs, FakeProcessManager.empty()).swap(
      makeRequest(
        fs,
        target: AppleNativeShellTarget.ios,
        cachedPath: cached,
        outputPath: out,
        sdkRoot: null,
      ),
    );
    expect(noSdk.failure, AppleShellSwapFailure.invalidRequest);

    final AppleNativeShellSwapRequest asmFailReq = makeRequest(
      fs,
      target: AppleNativeShellTarget.ipa,
      cachedPath: cached,
      outputPath: out,
      codesign: false,
    );
    final String asmStaging = stagingFor(fs, asmFailReq);
    final pmAsmFail = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(asmStaging),
        workingDirectory: _kProjectDir,
        exitCode: 1,
        stderr: 'compile error',
        onRun: (_) => writeFile(fs, '$asmStaging/partial', 'x'),
      ),
    ]);
    final AppleShellSwapResult asmFail = await makeSwapper(fs, pmAsmFail).swap(asmFailReq);
    expect(asmFail.failure, AppleShellSwapFailure.assembleFailed);
    expect(fs.directory(asmStaging).existsSync(), isFalse);
    expect(fs.directory(out).existsSync(), isFalse);
    expect(pmAsmFail, hasNoRemainingExpectations);

    final AppleNativeShellSwapRequest traversalReq = makeRequest(
      fs,
      target: AppleNativeShellTarget.ipa,
      cachedPath: cached,
      outputPath: out,
      codesign: false,
      appBundleName: '../Runner.app',
    );
    final String staging = stagingFor(fs, traversalReq);
    final pmNoDill = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(staging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$staging/App.framework/App', 'aot');
          writeFile(fs, '$staging/.last_build_id', 'h');
        },
      ),
    ]);
    final AppleShellSwapResult noDill = await makeSwapper(fs, pmNoDill).swap(traversalReq);
    expect(noDill.failure, AppleShellSwapFailure.missingAppDill);
    expect(fs.directory(out).existsSync(), isFalse);

    writeFile(fs, '/app/.dart_tool/flutter_build/h/app.dill', 'dill');
    final pmTraversal = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(staging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$staging/App.framework/App', 'aot');
          writeFile(fs, '$staging/.last_build_id', 'h');
        },
      ),
      copyCmd(fs, cached, out),
    ]);
    final AppleShellSwapResult badBundle = await makeSwapper(fs, pmTraversal).swap(traversalReq);
    expect(badBundle.failure, AppleShellSwapFailure.missingAppBundle);
    expect(fs.directory(out).existsSync(), isFalse);
    expect(pmNoDill, hasNoRemainingExpectations);
    expect(pmTraversal, hasNoRemainingExpectations);

    // Rejects missing or traversal .last_build_id even when another app.dill exists.
    final AppleNativeShellSwapRequest plainReq = makeRequest(
      fs,
      target: AppleNativeShellTarget.ipa,
      cachedPath: cached,
      outputPath: out,
      codesign: false,
    );
    final String plainStaging = stagingFor(fs, plainReq);
    final pmMissingId = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(plainStaging),
        workingDirectory: _kProjectDir,
        onRun: (_) => writeFile(fs, '$plainStaging/App.framework/App', 'aot'),
      ),
    ]);
    expect(
      (await makeSwapper(fs, pmMissingId).swap(plainReq)).failure,
      AppleShellSwapFailure.missingAppDill,
    );
    expect(pmMissingId, hasNoRemainingExpectations);

    writeFile(fs, '/app/.dart_tool/evil/app.dill', 'evil');
    final pmTraversalId = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: assembleCmd(plainStaging),
        workingDirectory: _kProjectDir,
        onRun: (_) {
          writeFile(fs, '$plainStaging/App.framework/App', 'aot');
          writeFile(fs, '$plainStaging/.last_build_id', '../evil');
        },
      ),
    ]);
    expect(
      (await makeSwapper(fs, pmTraversalId).swap(plainReq)).failure,
      AppleShellSwapFailure.missingAppDill,
    );
    expect(pmTraversalId, hasNoRemainingExpectations);
  });

  testWithoutContext('returns cached config app.dill when another flavor ran later', () async {
    final fs = MemoryFileSystem.test();
    const cached = '/cache/Runner.app';
    const out = '/app/build/ios/iphoneos/Runner.app';
    const devDill = '/app/.dart_tool/flutter_build/hash_dev/app.dill';
    const prodDill = '/app/.dart_tool/flutter_build/hash_prod/app.dill';
    writeFile(fs, '$cached/Runner', 'bin');

    Future<AppleShellSwapResult> run(
      String flavor,
      String buildId, {
      required String? writeDillContent,
    }) {
      final AppleNativeShellSwapRequest req = makeRequest(
        fs,
        target: AppleNativeShellTarget.ios,
        cachedPath: cached,
        outputPath: out,
        codesign: false,
        buildInfo: BuildInfo(
          BuildMode.release,
          flavor,
          treeShakeIcons: true,
          packageConfigPath: '.dart_tool/package_config.json',
        ),
      );
      final pm = _RecordingProcessManager(
        onRun: (List<String> cmd) {
          final String staging = outputFlag(cmd);
          writeFile(fs, '$staging/App.framework/App', flavor);
          writeFile(fs, '$staging/.last_build_id', '$buildId\n');
          if (writeDillContent != null) {
            writeFile(fs, '/app/.dart_tool/flutter_build/$buildId/app.dill', writeDillContent);
          }
          return ProcessResult(0, 0, '', '');
        },
        onRunSync: (List<String> cmd) {
          copyDirectory(fs.directory(cmd[2]), fs.directory(cmd[3]), followLinks: false);
          return ProcessResult(0, 0, '', '');
        },
      );
      return makeSwapper(fs, pm).swap(req);
    }

    final AppleShellSwapResult devFirst = await run('dev', 'hash_dev', writeDillContent: 'dev-v1');
    expect(devFirst.isOk, isTrue);
    expect(devFirst.appDill?.path, devDill);

    final AppleShellSwapResult prod = await run('prod', 'hash_prod', writeDillContent: 'prod-v1');
    expect(prod.isOk, isTrue);
    expect(prod.appDill?.path, prodDill);

    // Repeat dev build skips KernelSnapshot and leaves dev's app.dill untouched.
    final AppleShellSwapResult devCached = await run('dev', 'hash_dev', writeDillContent: null);
    expect(devCached.isOk, isTrue);
    expect(devCached.appDill?.path, devDill);
    expect(fs.file(devDill).readAsStringSync(), 'dev-v1');
  });

  testWithoutContext(
    'omits -dCodesignIdentity during flutter assemble and disambiguates ambiguous iOS identity',
    () async {
      final fs = MemoryFileSystem.test();
      const cached = '/cache/Runner.app';
      const out = '/app/build/ios/iphoneos/Runner.app';
      const dill = '/app/.dart_tool/flutter_build/hash_ambig/app.dill';
      const genericIdentity = 'Apple Development';
      const exactIdentity = 'Apple Development: Jane Doe (ABCDE12345)';
      writeFile(fs, '$cached/Runner', 'native-bin');

      final AppleNativeShellSwapRequest req = makeRequest(
        fs,
        target: AppleNativeShellTarget.ios,
        cachedPath: cached,
        outputPath: out,
        identity: genericIdentity,
      );
      final String staging = stagingFor(fs, req);

      final List<String> expectedAssemble = assembleCmd(staging);
      expect(expectedAssemble.any((String a) => a.startsWith('-dCodesignIdentity=')), isFalse);

      final pm = FakeProcessManager.list(<FakeCommand>[
        FakeCommand(
          command: expectedAssemble,
          workingDirectory: _kProjectDir,
          onRun: (_) {
            writeFile(fs, '$staging/App.framework/App', 'new-aot');
            writeFile(fs, '$staging/.last_build_id', 'hash_ambig');
            writeFile(fs, dill, 'dill-bytes');
          },
        ),
        copyCmd(fs, cached, out),
        copyCmd(fs, '$staging/App.framework', '$out/Frameworks/App.framework'),
        const FakeCommand(command: <String>['codesign', '-d', '--entitlements', '-', '--xml', out]),
        const FakeCommand(
          command: <String>[
            'codesign',
            '--force',
            '--preserve-metadata=identifier,flags,runtime',
            '--sign',
            genericIdentity,
            '$out/Frameworks/App.framework',
          ],
          exitCode: 1,
          stderr: 'Apple Development: ambiguous (matches two certificates)',
        ),
        const FakeCommand(
          command: <String>['codesign', '-dvv', out],
          stderr:
              'Executable=$out/Runner\n'
              'Authority=$exactIdentity\n'
              'Authority=Apple Worldwide Developer Relations Certification Authority\n',
        ),
        const FakeCommand(
          command: <String>[
            'codesign',
            '--force',
            '--preserve-metadata=identifier,flags,runtime',
            '--sign',
            exactIdentity,
            '$out/Frameworks/App.framework',
          ],
        ),
        const FakeCommand(
          command: <String>[
            'codesign',
            '--force',
            '--preserve-metadata=identifier,flags,runtime',
            '--sign',
            exactIdentity,
            out,
          ],
        ),
        const FakeCommand(command: <String>['codesign', '--verify', '--deep', '--strict', out]),
      ]);

      final AppleShellSwapResult res = await makeSwapper(fs, pm).swap(req);
      expect(res.isOk, isTrue, reason: res.detail);
      expect(res.appBundle?.path, out);
      expect(res.appDill?.path, dill);
      expect(pm, hasNoRemainingExpectations);
    },
  );
}

class _RecordingProcessManager extends Fake implements ProcessManager {
  _RecordingProcessManager({required this.onRun, required this.onRunSync});

  final ProcessResult Function(List<String> command) onRun;
  final ProcessResult Function(List<String> command) onRunSync;

  @override
  Future<ProcessResult> run(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    covariant Object? stdoutEncoding,
    covariant Object? stderrEncoding,
  }) async => onRun(command.cast<String>());

  @override
  ProcessResult runSync(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    covariant Object? stdoutEncoding,
    covariant Object? stderrEncoding,
  }) => onRunSync(command.cast<String>());
}
