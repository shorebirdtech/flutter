// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file/memory.dart';
import 'package:flutter_tools/src/android/android_sdk.dart';
import 'package:flutter_tools/src/base/config.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/base/io.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_info.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_signer.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_swapper.dart';
import 'package:flutter_tools/src/shorebird/android_native_shell_zip.dart';
import 'package:process/process.dart';
import 'package:test/fake.dart';

import '../../src/common.dart';

const String _kFlutterRoot = '/flutter';
const String _kProjectDir = '/app';
const String _kObjcopy = '/sdk/ndk/28.0.0/toolchains/llvm/prebuilt/darwin-x86_64/bin/llvm-objcopy';
const AndroidSigningTools _kTools = AndroidSigningTools(
  zipalignPath: '/sdk/build-tools/36.0.0/zipalign',
  apksignerPath: '/sdk/build-tools/36.0.0/apksigner',
  jarsignerPath: '/jdk/bin/jarsigner',
  environment: <String, String>{'JAVA_HOME': '/jdk'},
);

const String _kBuildGradle = '''
def props = new Properties()
props.load(new FileInputStream(rootProject.file('key.properties')))
android {
    signingConfigs {
        release {
            keyAlias props['keyAlias']
            keyPassword props['keyPassword']
            storeFile file(props['storeFile'])
            storePassword props['storePassword']
        }
    }
    buildTypes {
        release {
            signingConfig signingConfigs.release
        }
    }
}
''';

void main() {
  Uint8List encodeZip(Map<String, List<int>> files) {
    final archive = Archive();
    for (final MapEntry<String, List<int>> entry in files.entries) {
      archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return Uint8List.fromList(ZipEncoder().encode(archive)!);
  }

  void writeBytes(FileSystem fs, String path, List<int> bytes) {
    fs.file(path)
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
  }

  void writeText(FileSystem fs, String path, String text) =>
      writeBytes(fs, path, utf8.encode(text));

  Directory setupProject(
    FileSystem fs, {
    String projectDir = _kProjectDir,
    String buildGradle = _kBuildGradle,
    bool withKeyProps = true,
  }) {
    final Directory dir = fs.directory(projectDir)..createSync(recursive: true);
    dir.childDirectory('android').childDirectory('app').childFile('build.gradle')
      ..createSync(recursive: true)
      ..writeAsStringSync(buildGradle);
    if (withKeyProps) {
      dir.childDirectory('android').childFile('key.properties')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'storeFile=upload.jks\nstorePassword=s3cr3t\nkeyAlias=upload\nkeyPassword=k3ypw\n',
        );
      dir.childDirectory('android').childDirectory('app').childFile('upload.jks')
        ..createSync(recursive: true)
        ..writeAsStringSync('ks-bytes');
    }
    return dir;
  }

  File writeCachedShell(
    FileSystem fs,
    String path,
    AndroidArchiveFormat format, {
    List<String> abis = const <String>['arm64-v8a'],
  }) {
    final String lib = format.libPrefix;
    final String assets = format.assetsPrefix;
    writeBytes(
      fs,
      path,
      encodeZip(<String, List<int>>{
        for (final String abi in abis) '$lib$abi/libflutter.so': utf8.encode('engine-$abi'),
        '${lib}arm64-v8a/libapp.so': utf8.encode('old-app'),
        '${assets}stale.txt': utf8.encode('stale'),
        'META-INF/CERT.SF': utf8.encode('old-sig'),
        if (format == AndroidArchiveFormat.aab) ...<String, List<int>>{
          'base/dex/classes.dex': utf8.encode('dex'),
          'BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym': utf8
              .encode('old-sym'),
        } else
          'classes.dex': utf8.encode('dex'),
      }),
    );
    return fs.file(path);
  }

  AndroidNativeShellSwapRequest makeReq(
    FileSystem fs, {
    required AndroidArchiveFormat format,
    required File cachedShell,
    required String outputPath,
    BuildInfo buildInfo = BuildInfo.release,
    List<CpuArch> archs = const <CpuArch>[CpuArch.arm64],
    bool splitPerAbi = false,
    bool stripDebugSymbols = true,
    bool extractDebugSymbols = true,
    bool deferredComponents = false,
    String? llvmObjcopyPath = _kObjcopy,
    AndroidSigningTools tools = _kTools,
    String projectDir = _kProjectDir,
    String targetFile = 'lib/main.dart',
    String flutterRoot = _kFlutterRoot,
    String? minSdkVersion,
    String? shorebirdTraceFile,
    Set<String> noCompress = const <String>{},
  }) => AndroidNativeShellSwapRequest(
    format: format,
    projectDir: fs.directory(projectDir),
    cachedShell: cachedShell,
    outputArchive: fs.file(outputPath),
    androidBuildInfo: AndroidBuildInfo(buildInfo, targetArchs: archs, splitPerAbi: splitPerAbi),
    targetFile: targetFile,
    flutterRoot: flutterRoot,
    signingTools: tools,
    llvmObjcopyPath: llvmObjcopyPath,
    stripDebugSymbols: stripDebugSymbols,
    extractDebugSymbols: extractDebugSymbols,
    deferredComponents: deferredComponents,
    minSdkVersion: minSdkVersion,
    shorebirdTraceFile: shorebirdTraceFile,
    noCompress: noCompress,
  );

  String flagValue(List<String> cmd, String prefix) =>
      cmd.firstWhere((String a) => a.startsWith(prefix)).substring(prefix.length);

  void emitAssembleOutputs(
    FileSystem fs,
    String staging, {
    String projectDir = _kProjectDir,
    List<String> abis = const <String>['armeabi-v7a', 'arm64-v8a', 'x86_64'],
    bool withAssets = true,
    bool withDill = true,
    String buildId = 'build_hash_1',
  }) {
    final Directory stage = fs.directory(staging);
    for (final abi in abis) {
      stage.childDirectory(abi).childFile('app.so')
        ..createSync(recursive: true)
        ..writeAsStringSync('raw-$abi');
    }
    if (withAssets) {
      stage.childDirectory('flutter_assets').childFile('AssetManifest.bin')
        ..createSync(recursive: true)
        ..writeAsStringSync('manifest');
      stage.childDirectory('flutter_assets').childFile('audio.mp3')
        ..createSync(recursive: true)
        ..writeAsStringSync(List<String>.filled(200, 'a').join());
    }
    if (withDill) {
      stage.childFile('.last_build_id')
        ..createSync(recursive: true)
        ..writeAsStringSync(buildId);
      fs
          .directory(projectDir)
          .childDirectory('.dart_tool')
          .childDirectory('flutter_build')
          .childDirectory(buildId)
          .childFile('app.dill')
        ..createSync(recursive: true)
        ..writeAsStringSync('dill-bytes');
    }
  }

  // Captures dynamic temp paths created by signAndVerify.
  _RecordingProcessManager recordingPm(
    FileSystem fs, {
    int assembleExit = 0,
    int objcopyExit = 0,
    String? failObjcopyFlag,
    int zipalignExit = 0,
    int signExit = 0,
    String signStderr = '',
    int verifyExit = 0,
    List<String> assembledAbis = const <String>['armeabi-v7a', 'arm64-v8a', 'x86_64'],
    bool withAssets = true,
    bool withDill = true,
    String projectDir = _kProjectDir,
    Set<String> missingTools = const <String>{},
  }) => _RecordingProcessManager(
    fs: fs,
    missingTools: missingTools,
    onRun: (List<String> cmd, Map<String, String>? env) {
      final String exe = cmd.first;
      if (exe.endsWith('/flutter') || exe.endsWith(r'\flutter.bat')) {
        if (assembleExit == 0) {
          emitAssembleOutputs(
            fs,
            flagValue(cmd, '--output='),
            projectDir: projectDir,
            abis: assembledAbis,
            withAssets: withAssets,
            withDill: withDill,
          );
        }
        return _RecordingProcessManager.res(assembleExit, assembleExit == 0 ? '' : 'asm err');
      }
      if (exe == _kObjcopy) {
        final bool fail =
            objcopyExit != 0 && (failObjcopyFlag == null || cmd[1] == failObjcopyFlag);
        if (!fail) {
          final String input = fs.file(cmd[2]).readAsStringSync();
          final prefix = cmd[1] == '--only-keep-debug' ? 'sym:' : 'stripped:';
          writeText(fs, cmd[3], '$prefix$input');
        }
        return _RecordingProcessManager.res(fail ? objcopyExit : 0, fail ? 'objcopy err' : '');
      }
      if (exe == _kTools.zipalignPath) {
        if (zipalignExit == 0) {
          fs.file(cmd[5]).copySync(cmd[6]);
        }
        return _RecordingProcessManager.res(zipalignExit, zipalignExit == 0 ? '' : 'align err');
      }
      if (exe == _kTools.apksignerPath) {
        if (cmd[1] == 'sign') {
          if (signExit == 0) {
            final int outIdx = cmd.indexOf('--out');
            fs.file(cmd[outIdx + 2]).copySync(cmd[outIdx + 1]);
          }
          return _RecordingProcessManager.res(signExit, signStderr);
        }
        return _RecordingProcessManager.res(verifyExit, verifyExit == 0 ? '' : 'verify err');
      }
      if (exe == _kTools.jarsignerPath) {
        if (cmd.contains('-signedjar')) {
          if (signExit == 0) {
            final int idx = cmd.indexOf('-signedjar');
            fs.file(cmd[idx + 2]).copySync(cmd[idx + 1]);
          }
          return _RecordingProcessManager.res(signExit, signStderr);
        }
        return _RecordingProcessManager.res(verifyExit, verifyExit == 0 ? '' : 'verify err');
      }
      throw StateError('Unexpected command: $cmd');
    },
  );

  testWithoutContext(
    'AAB multi-ABI release assembles, strips, extracts syms, rewrites, signs',
    () async {
      final fs = MemoryFileSystem.test();
      setupProject(fs);
      final File cached = writeCachedShell(
        fs,
        '/cache/shell.aab',
        AndroidArchiveFormat.aab,
        abis: const <String>['armeabi-v7a', 'arm64-v8a', 'x86_64'],
      );
      final _RecordingProcessManager pm = recordingPm(fs);
      final swapper = AndroidNativeShellSwapper(
        fileSystem: fs,
        processManager: pm,
        platform: FakePlatform(operatingSystem: 'macos'),
      );
      // Unsorted + duplicate archs should be deduplicated and sorted canonically.
      final AndroidNativeShellSwapRequest req = makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '$_kProjectDir/build/app/outputs/bundle/release/app-release.aab',
        archs: const <CpuArch>[CpuArch.x64, CpuArch.armv7, CpuArch.arm64, CpuArch.arm64],
        minSdkVersion: '24',
        shorebirdTraceFile: '/tmp/trace.json',
        noCompress: const <String>{'.mp3'},
      );

      final AndroidShellSwapResult result = await swapper.swap(req);

      expect(result.isOk, isTrue, reason: result.detail);
      expect(result.appDill?.path, '$_kProjectDir/.dart_tool/flutter_build/build_hash_1/app.dill');
      expect(result.assembleMs, greaterThanOrEqualTo(0));
      expect(result.swapMs, greaterThanOrEqualTo(0));
      expect(result.signMs, greaterThanOrEqualTo(0));
      expect(swapper.stagingDirectoryFor(req).existsSync(), isFalse);

      // 1 assemble + 3 * (only-keep-debug + strip-unneeded) + jarsigner sign + verify = 9.
      expect(pm.commands.length, 9);
      final List<String> asmCmd = pm.commands.first;
      expect(asmCmd.first, '$_kFlutterRoot/bin/flutter');
      expect(
        asmCmd,
        containsAll(<String>[
          '-dTargetPlatform=android',
          '-dTargetFile=lib/main.dart',
          '-dBuildMode=release',
          '-dAndroidArchs=android-arm android-arm64 android-x64',
          '-dMinSdkVersion=24',
          '--shorebird-trace-file=/tmp/trace.json',
          'android_aot_bundle_release_android-arm',
          'android_aot_bundle_release_android-arm64',
          'android_aot_bundle_release_android-x64',
        ]),
      );

      final Archive out = ZipDecoder().decodeBytes(
        result.outputArchive!.readAsBytesSync(),
        verify: true,
      );
      final byName = <String, ArchiveFile>{for (final ArchiveFile f in out.files) f.name: f};
      expect(
        byName.keys,
        containsAll(<String>[
          'base/dex/classes.dex',
          'base/lib/arm64-v8a/libflutter.so',
          'base/lib/armeabi-v7a/libapp.so',
          'base/lib/arm64-v8a/libapp.so',
          'base/lib/x86_64/libapp.so',
          'base/assets/flutter_assets/AssetManifest.bin',
          'base/assets/flutter_assets/audio.mp3',
          'BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym',
          'BUNDLE-METADATA/com.android.tools.build.debugsymbols/armeabi-v7a/libapp.so.sym',
          'BUNDLE-METADATA/com.android.tools.build.debugsymbols/x86_64/libapp.so.sym',
        ]),
      );
      expect(byName.containsKey('META-INF/CERT.SF'), isFalse);
      expect(byName.containsKey('base/assets/flutter_assets/stale.txt'), isFalse);
      expect(
        utf8.decode(byName['base/lib/arm64-v8a/libapp.so']!.content as List<int>),
        'stripped:raw-arm64-v8a',
      );
      expect(
        utf8.decode(
          byName['BUNDLE-METADATA/com.android.tools.build.debugsymbols/arm64-v8a/libapp.so.sym']!
                  .content
              as List<int>,
        ),
        'sym:raw-arm64-v8a',
      );
      expect(byName['base/assets/flutter_assets/audio.mp3']!.compress, isFalse);
    },
  );

  testWithoutContext('APK multi-ABI release skips symbol extraction, aligns, and signs', () async {
    final fs = MemoryFileSystem.test();
    setupProject(fs);
    final File cached = writeCachedShell(
      fs,
      '/cache/shell.apk',
      AndroidArchiveFormat.apk,
      abis: const <String>['armeabi-v7a', 'arm64-v8a'],
    );
    final _RecordingProcessManager pm = recordingPm(fs);
    final swapper = AndroidNativeShellSwapper(
      fileSystem: fs,
      processManager: pm,
      platform: FakePlatform(),
    );
    final AndroidNativeShellSwapRequest req = makeReq(
      fs,
      format: AndroidArchiveFormat.apk,
      cachedShell: cached,
      outputPath: '$_kProjectDir/build/app/outputs/flutter-apk/app-release.apk',
      archs: const <CpuArch>[CpuArch.armv7, CpuArch.arm64],
    );

    final AndroidShellSwapResult result = await swapper.swap(req);

    expect(result.isOk, isTrue, reason: result.detail);
    expect(pm.commands.any((List<String> c) => c.contains('--only-keep-debug')), isFalse);
    // 1 assemble + 2 strip-unneeded + zipalign + apksigner sign + verify = 6.
    expect(pm.commands.length, 6);
    expect(
      pm.commands[3],
      containsAllInOrder(<String>[_kTools.zipalignPath!, '-f', '-P', '16', '4']),
    );

    final Archive out = ZipDecoder().decodeBytes(
      result.outputArchive!.readAsBytesSync(),
      verify: true,
    );
    final ArchiveFile libApp = out.files.singleWhere(
      (ArchiveFile f) => f.name == 'lib/arm64-v8a/libapp.so',
    );
    expect(libApp.compress, isFalse);
    expect(utf8.decode(libApp.content as List<int>), 'stripped:raw-arm64-v8a');
  });

  testWithoutContext('AAB with extractDebugSymbols false skips only-keep-debug', () async {
    final fs = MemoryFileSystem.test();
    setupProject(fs);
    final File cached = writeCachedShell(fs, '/cache/shell.aab', AndroidArchiveFormat.aab);
    final _RecordingProcessManager pm = recordingPm(fs, assembledAbis: const <String>['arm64-v8a']);
    final swapper = AndroidNativeShellSwapper(
      fileSystem: fs,
      processManager: pm,
      platform: FakePlatform(operatingSystem: 'macos'),
    );
    final AndroidShellSwapResult result = await swapper.swap(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/app.aab',
        extractDebugSymbols: false,
      ),
    );
    expect(result.isOk, isTrue, reason: result.detail);
    expect(pm.commands.any((List<String> c) => c.contains('--only-keep-debug')), isFalse);
    expect(pm.commands.any((List<String> c) => c.contains('--strip-unneeded')), isTrue);
    final Archive out = ZipDecoder().decodeBytes(result.outputArchive!.readAsBytesSync());
    final ArchiveFile sym = out.files.singleWhere(
      (ArchiveFile f) => f.name.endsWith('libapp.so.sym'),
    );
    expect(utf8.decode(sym.content as List<int>), 'old-sym');
  });

  testWithoutContext('bails cleanly to Gradle on --split-per-abi without running tools', () async {
    final fs = MemoryFileSystem.test();
    setupProject(fs);
    final File cached = writeCachedShell(fs, '/cache/shell.apk', AndroidArchiveFormat.apk);
    final File existing = fs.file('/out/app-release.apk')
      ..createSync(recursive: true)
      ..writeAsStringSync('keep-me');
    final _RecordingProcessManager pm = recordingPm(fs);
    final swapper = AndroidNativeShellSwapper(
      fileSystem: fs,
      processManager: pm,
      platform: FakePlatform(operatingSystem: 'macos'),
    );

    final AndroidShellSwapResult result = await swapper.swap(
      makeReq(
        fs,
        format: AndroidArchiveFormat.apk,
        cachedShell: cached,
        outputPath: existing.path,
        splitPerAbi: true,
      ),
    );

    expect(result.isOk, isFalse);
    expect(result.failure, AndroidShellSwapFailure.splitPerAbi);
    expect(result.failure!.reason, 'split_per_abi');
    expect(pm.commands, isEmpty);
    expect(existing.readAsStringSync(), 'keep-me');
  });

  testWithoutContext(
    'profile mode, flavor, dart-defines, and multi-options isolate staging',
    () async {
      final fs = MemoryFileSystem.test();
      setupProject(fs);
      final File cached = writeCachedShell(fs, '/cache/shell.apk', AndroidArchiveFormat.apk);
      final _RecordingProcessManager pm = recordingPm(
        fs,
        assembledAbis: const <String>['arm64-v8a'],
      );
      final swapper = AndroidNativeShellSwapper(
        fileSystem: fs,
        processManager: pm,
        platform: FakePlatform(operatingSystem: 'macos'),
      );
      const infoA = BuildInfo(
        BuildMode.profile,
        'prod',
        treeShakeIcons: false,
        dartDefines: <String>['FOO=1'],
        extraGenSnapshotOptions: <String>['--dwarf-stack-traces'],
        packageConfigPath: '.dart_tool/package_config.json',
      );
      const infoB = BuildInfo(
        BuildMode.profile,
        'staging',
        treeShakeIcons: false,
        dartDefines: <String>['FOO=1'],
        packageConfigPath: '.dart_tool/package_config.json',
      );
      final AndroidNativeShellSwapRequest reqA = makeReq(
        fs,
        format: AndroidArchiveFormat.apk,
        cachedShell: cached,
        outputPath: '/out/prod.apk',
        buildInfo: infoA,
        stripDebugSymbols: false,
        llvmObjcopyPath: null,
      );
      final AndroidNativeShellSwapRequest reqB = makeReq(
        fs,
        format: AndroidArchiveFormat.apk,
        cachedShell: cached,
        outputPath: '/out/prod.apk',
        buildInfo: infoB,
        stripDebugSymbols: false,
        llvmObjcopyPath: null,
      );
      expect(swapper.stagingDirectoryFor(reqA).path, isNot(swapper.stagingDirectoryFor(reqB).path));

      final AndroidShellSwapResult result = await swapper.swap(reqA);
      expect(result.isOk, isTrue, reason: result.detail);
      expect(
        pm.commands.first,
        containsAll(<String>[
          '-dBuildMode=profile',
          '-dFlavor=prod',
          '--DartDefines=${encodeDartDefines(const <String>['FOO=1'])}',
          '--ExtraGenSnapshotOptions=--dwarf-stack-traces',
          'android_aot_bundle_profile_android-arm64',
        ]),
      );
      expect(pm.commands.any((List<String> c) => c.first.contains('objcopy')), isFalse);
    },
  );

  testWithoutContext('preflight rejects unsupported mode, deferred components, invalid req, missing tools, bad signing', () async {
    final fs = MemoryFileSystem.test();
    setupProject(fs);
    final File cached = writeCachedShell(fs, '/cache/shell.aab', AndroidArchiveFormat.aab);
    final _RecordingProcessManager pm = recordingPm(fs);
    final swapper = AndroidNativeShellSwapper(
      fileSystem: fs,
      processManager: pm,
      platform: FakePlatform(operatingSystem: 'macos'),
    );

    Future<void> expectFail(
      AndroidNativeShellSwapRequest req,
      AndroidShellSwapFailure expected, {
      AndroidShellSignFailure? signFailure,
      AndroidNativeShellSwapper? customSwapper,
    }) async {
      final AndroidShellSwapResult res = await (customSwapper ?? swapper).swap(req);
      expect(res.isOk, isFalse);
      expect(res.failure, expected, reason: res.detail);
      if (signFailure != null) {
        expect(res.signFailure, signFailure);
      }
    }

    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/a.aab',
        buildInfo: BuildInfo.debug,
      ),
      AndroidShellSwapFailure.unsupportedBuildMode,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/a.aab',
        deferredComponents: true,
      ),
      AndroidShellSwapFailure.deferredComponents,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/a.aab',
        archs: const <CpuArch>[],
      ),
      AndroidShellSwapFailure.invalidRequest,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/a.aab',
        archs: const <CpuArch>[CpuArch.x86],
      ),
      AndroidShellSwapFailure.invalidRequest,
    );
    await expectFail(
      makeReq(fs, format: AndroidArchiveFormat.aab, cachedShell: cached, outputPath: cached.path),
      AndroidShellSwapFailure.invalidRequest,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: fs.file('/cache/missing.aab'),
        outputPath: '/out/a.aab',
      ),
      AndroidShellSwapFailure.missingCachedShell,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/a.aab',
        llvmObjcopyPath: null,
      ),
      AndroidShellSwapFailure.missingObjcopy,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.apk,
        cachedShell: cached,
        outputPath: '/out/a.apk',
        tools: const AndroidSigningTools(apksignerPath: '/a'),
      ),
      AndroidShellSwapFailure.signingDiscoveryFailed,
      signFailure: AndroidShellSignFailure.missingTool,
    );
    await expectFail(
      makeReq(
        fs,
        format: AndroidArchiveFormat.aab,
        cachedShell: cached,
        outputPath: '/out/a.aab',
        tools: const AndroidSigningTools(),
      ),
      AndroidShellSwapFailure.signingDiscoveryFailed,
      signFailure: AndroidShellSignFailure.missingTool,
    );

    fs.file('$_kProjectDir/android/key.properties').deleteSync();
    await expectFail(
      makeReq(fs, format: AndroidArchiveFormat.aab, cachedShell: cached, outputPath: '/out/a.aab'),
      AndroidShellSwapFailure.signingDiscoveryFailed,
      signFailure: AndroidShellSignFailure.missingKeyProperties,
    );
    expect(pm.commands, isEmpty);
  });

  testWithoutContext(
    'mid-pipeline failures leave output untouched, clean staging, redact secrets',
    () async {
      Future<void> runCase({
        required AndroidShellSwapFailure expected,
        int assembleExit = 0,
        int objcopyExit = 0,
        String? failObjcopyFlag,
        int signExit = 0,
        String signStderr = '',
        int verifyExit = 0,
        List<String> assembledAbis = const <String>['arm64-v8a'],
        bool withAssets = true,
        bool withDill = true,
        bool corruptZip = false,
        List<String> shellAbis = const <String>['arm64-v8a'],
        AndroidShellSignFailure? expectedSignFailure,
      }) async {
        final fs = MemoryFileSystem.test();
        setupProject(fs);
        final File cached = corruptZip
            ? (fs.file('/cache/shell.aab')
                ..createSync(recursive: true)
                ..writeAsStringSync('not-a-zip'))
            : writeCachedShell(fs, '/cache/shell.aab', AndroidArchiveFormat.aab, abis: shellAbis);
        final File existing = fs.file('/out/app-release.aab')
          ..createSync(recursive: true)
          ..writeAsStringSync('previous-good');
        final _RecordingProcessManager pm = recordingPm(
          fs,
          assembleExit: assembleExit,
          objcopyExit: objcopyExit,
          failObjcopyFlag: failObjcopyFlag,
          signExit: signExit,
          signStderr: signStderr,
          verifyExit: verifyExit,
          assembledAbis: assembledAbis,
          withAssets: withAssets,
          withDill: withDill,
        );
        final swapper = AndroidNativeShellSwapper(
          fileSystem: fs,
          processManager: pm,
          platform: FakePlatform(operatingSystem: 'macos'),
        );
        final AndroidNativeShellSwapRequest req = makeReq(
          fs,
          format: AndroidArchiveFormat.aab,
          cachedShell: cached,
          outputPath: existing.path,
        );

        final AndroidShellSwapResult res = await swapper.swap(req);
        expect(res.isOk, isFalse);
        expect(res.failure, expected, reason: res.detail);
        if (expectedSignFailure != null) {
          expect(res.signFailure, expectedSignFailure);
        }
        if (signStderr.contains('s3cr3t')) {
          expect(res.detail, isNot(contains('s3cr3t')));
        }
        expect(existing.readAsStringSync(), 'previous-good');
        expect(swapper.stagingDirectoryFor(req).existsSync(), isFalse);
      }

      await runCase(expected: AndroidShellSwapFailure.assembleFailed, assembleExit: 1);
      await runCase(expected: AndroidShellSwapFailure.missingFlutterAssets, withAssets: false);
      await runCase(expected: AndroidShellSwapFailure.missingAppDill, withDill: false);
      await runCase(
        expected: AndroidShellSwapFailure.missingLibApp,
        assembledAbis: const <String>[],
      );
      await runCase(
        expected: AndroidShellSwapFailure.stripFailed,
        objcopyExit: 2,
        failObjcopyFlag: '--only-keep-debug',
      );
      await runCase(
        expected: AndroidShellSwapFailure.stripFailed,
        objcopyExit: 2,
        failObjcopyFlag: '--strip-unneeded',
      );
      await runCase(expected: AndroidShellSwapFailure.zipFailed, corruptZip: true);
      await runCase(
        expected: AndroidShellSwapFailure.zipFailed,
        shellAbis: const <String>['armeabi-v7a'],
      );
      await runCase(
        expected: AndroidShellSwapFailure.signFailed,
        expectedSignFailure: AndroidShellSignFailure.signFailed,
        signExit: 1,
        signStderr: 'jarsigner error: bad password s3cr3t',
      );
      await runCase(
        expected: AndroidShellSwapFailure.signFailed,
        expectedSignFailure: AndroidShellSignFailure.verifyFailed,
        verifyExit: 1,
      );
    },
  );

  testWithoutContext('Windows uses flutter.bat and resolveLlvmObjcopy checks NDK', () async {
    final fs = MemoryFileSystem.test(style: FileSystemStyle.windows);
    setupProject(fs, projectDir: r'C:\app');
    final File cached = writeCachedShell(fs, r'C:\cache\shell.aab', AndroidArchiveFormat.aab);
    final _RecordingProcessManager pm = recordingPm(fs, projectDir: r'C:\app');
    final swapper = AndroidNativeShellSwapper(
      fileSystem: fs,
      processManager: pm,
      platform: FakePlatform(operatingSystem: 'windows'),
    );
    final AndroidNativeShellSwapRequest req = makeReq(
      fs,
      format: AndroidArchiveFormat.aab,
      projectDir: r'C:\app',
      cachedShell: cached,
      outputPath: r'C:\out\app.aab',
      flutterRoot: r'C:\flutter',
      stripDebugSymbols: false,
      llvmObjcopyPath: null,
    );
    final AndroidShellSwapResult winRes = await swapper.swap(req);
    expect(winRes.isOk, isTrue, reason: winRes.detail);
    expect(pm.commands.first.first, r'C:\flutter\bin\flutter.bat');

    final sdk = _FakeAndroidSdk(r'C:\sdk\ndk\28\llvm-objcopy.exe');
    expect(
      AndroidNativeShellSwapper.resolveLlvmObjcopy(
        platform: FakePlatform(operatingSystem: 'windows'),
        androidSdk: sdk,
      ),
      r'C:\sdk\ndk\28\llvm-objcopy.exe',
    );
    expect(sdk.lastBinary, 'llvm-objcopy.exe');
    expect(
      AndroidNativeShellSwapper.resolveLlvmObjcopy(
        platform: FakePlatform(operatingSystem: 'macos'),
      ),
      isNull,
    );
  });
}

class _FakeAndroidSdk extends Fake implements AndroidSdk {
  _FakeAndroidSdk(this.result);
  final String? result;
  String? lastBinary;

  @override
  String? getNdkBinaryPath(String binaryName, {Platform? platform, Config? config}) {
    lastBinary = binaryName;
    return result;
  }
}

class _RecordingProcessManager extends Fake implements ProcessManager {
  _RecordingProcessManager({
    required this.fs,
    required this.onRun,
    this.missingTools = const <String>{},
  });

  final FileSystem fs;
  final ProcessResult Function(List<String> cmd, Map<String, String>? env) onRun;
  final Set<String> missingTools;
  final List<List<String>> commands = <List<String>>[];

  static ProcessResult res(int exitCode, String stderr) => ProcessResult(0, exitCode, '', stderr);

  @override
  bool canRun(Object? executable, {String? workingDirectory}) =>
      executable is String && !missingTools.contains(executable);

  @override
  Future<ProcessResult> run(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    Encoding? stdoutEncoding = systemEncoding,
    Encoding? stderrEncoding = systemEncoding,
  }) async => runSync(command, environment: environment);

  @override
  ProcessResult runSync(
    List<Object> command, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    bool runInShell = false,
    Encoding? stdoutEncoding = systemEncoding,
    Encoding? stderrEncoding = systemEncoding,
  }) {
    final List<String> cmd = command.map((Object o) => o.toString()).toList();
    commands.add(cmd);
    return onRun(cmd, environment);
  }
}
