// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/shorebird/apple_native_shell_signer.dart';

import '../../src/common.dart';
import '../../src/fake_process_manager.dart';

const String _sampleEntitlements = '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>aps-environment</key><string>production</string></dict></plist>
''';

List<String> _signCmd(String id, String path, [String? ent]) => <String>[
  'codesign',
  '--force',
  '--preserve-metadata=identifier,flags,runtime',
  '--sign',
  id,
  if (ent != null) ...<String>['--entitlements', ent],
  path,
];

const List<String> _entCmd = <String>[
  'codesign',
  '-d',
  '--entitlements',
  '-',
  '--xml',
  '/app/Runner.app',
];

void main() {
  void writeFile(FileSystem fs, String path, String content) {
    fs.file(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  AppleNativeShellSigner signer(FileSystem fs, ProcessManager pm) =>
      AppleNativeShellSigner(fileSystem: fs, processManager: pm);

  testWithoutContext('restores shell via APFS cp -cR and falls back to cp -pR', () {
    final fs = MemoryFileSystem.test();
    writeFile(fs, '/cache/Runner.app/Runner', 'bin');
    final Directory src = fs.directory('/cache/Runner.app');
    final Directory dst = fs.directory('/out/Runner.app');

    final pmClone = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: const <String>['cp', '-cR', '/cache/Runner.app', '/out/Runner.app'],
        onRun: (_) => copyDirectory(src, dst, followLinks: false),
      ),
    ]);
    final AppleShellCopyResult cloneRes = signer(
      fs,
      pmClone,
    ).restoreShell(cachedShell: src, destination: dst);
    expect(cloneRes.isOk, isTrue);
    expect(cloneRes.method, AppleShellCopyMethod.apfsClone);

    final pmFallback = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: const <String>['cp', '-cR', '/cache/Runner.app', '/out/Runner.app'],
        exitCode: 1,
        stderr: 'cp: /out/Runner.app: Cross-device link',
        onRun: (_) => writeFile(fs, '/out/Runner.app/partial', 'stale'),
      ),
      FakeCommand(
        command: const <String>['cp', '-pR', '/cache/Runner.app', '/out/Runner.app'],
        onRun: (_) {
          expect(dst.existsSync(), isFalse);
          copyDirectory(src, dst, followLinks: false);
        },
      ),
    ]);
    final AppleShellCopyResult copyRes = signer(
      fs,
      pmFallback,
    ).restoreShell(cachedShell: src, destination: dst);
    expect(copyRes.isOk, isTrue);
    expect(copyRes.method, AppleShellCopyMethod.regularCopy);
    expect(fs.file('/out/Runner.app/partial').existsSync(), isFalse);
    expect(fs.file('/out/Runner.app/Runner').readAsStringSync(), 'bin');
    expect(pmClone, hasNoRemainingExpectations);
    expect(pmFallback, hasNoRemainingExpectations);
  });

  testWithoutContext('removes old App.framework before copying so deleted assets vanish', () {
    final fs = MemoryFileSystem.test();
    const fwPath = '/app/Runner.app/Frameworks/App.framework';
    writeFile(fs, '$fwPath/flutter_assets/deleted.png', 'old');
    writeFile(fs, '$fwPath/flutter_assets/kept.png', 'v1');
    writeFile(fs, '/new/App.framework/flutter_assets/kept.png', 'v2');
    writeFile(fs, '/new/App.framework/flutter_assets/added.png', 'new');

    final Directory oldFw = fs.directory(fwPath);
    final Directory newFw = fs.directory('/new/App.framework');
    final pm = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: const <String>['cp', '-cR', '/new/App.framework', fwPath],
        onRun: (_) {
          expect(oldFw.existsSync(), isFalse);
          copyDirectory(newFw, oldFw, followLinks: false);
        },
      ),
    ]);
    final AppleShellCopyResult res = signer(
      fs,
      pm,
    ).replaceAppFramework(appBundle: fs.directory('/app/Runner.app'), newAppFramework: newFw);
    expect(res.isOk, isTrue);
    expect(fs.file('$fwPath/flutter_assets/deleted.png').existsSync(), isFalse);
    expect(fs.file('$fwPath/flutter_assets/kept.png').readAsStringSync(), 'v2');
    expect(fs.file('$fwPath/flutter_assets/added.png').existsSync(), isTrue);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('preserves metadata and entitlements, signs inside-out, and verifies', () {
    final fs = MemoryFileSystem.test();
    writeFile(fs, '/app/Runner.app/Frameworks/App.framework/App', 'bin');
    String? capturedEntitlements;
    String? entitlementsPath;
    const id = 'Apple Distribution: Example';
    const tmpPlist = '/.tmp_rand0/shorebird_entitlements_rand0/entitlements.plist';

    final pm = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(command: _entCmd, stdout: _sampleEntitlements),
      FakeCommand(command: _signCmd(id, '/app/Runner.app/Frameworks/App.framework')),
      FakeCommand(
        command: _signCmd(id, '/app/Runner.app', tmpPlist),
        onRun: (List<String> cmd) {
          entitlementsPath = cmd[cmd.indexOf('--entitlements') + 1];
          capturedEntitlements = fs.file(entitlementsPath).readAsStringSync();
        },
      ),
      const FakeCommand(
        command: <String>['codesign', '--verify', '--deep', '--strict', '/app/Runner.app'],
      ),
    ]);
    final AppleShellSignResult res = signer(
      fs,
      pm,
    ).signAndVerify(appBundle: fs.directory('/app/Runner.app'), codesign: true, identity: id);
    expect(res.status, AppleShellSignStatus.signed);
    expect(res.preservedEntitlements, isTrue);
    expect(capturedEntitlements, _sampleEntitlements);
    expect(fs.file(entitlementsPath).existsSync(), isFalse);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('skips cleanly on --no-codesign without invoking codesign', () {
    final pm = FakeProcessManager.empty();
    final AppleShellSignResult res = signer(MemoryFileSystem.test(), pm).signAndVerify(
      appBundle: MemoryFileSystem.test().directory('/app/Runner.app'),
      codesign: false,
    );
    expect(res.status, AppleShellSignStatus.skippedNoCodesign);
    expect(res.isOk, isTrue);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('fails closed on revoked certificate and verify failure, cleaning temp', () {
    final fs = MemoryFileSystem.test();
    const macFw = '/app/Runner.app/Contents/Frameworks/App.framework';
    writeFile(fs, '$macFw/App', 'bin');

    final pmRevoked = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(command: _entCmd, stdout: _sampleEntitlements),
      FakeCommand(
        command: _signCmd('Apple Distribution: Revoked', macFw),
        exitCode: 1,
        stderr: 'CSSMERR_TP_CERT_REVOKED',
      ),
    ]);
    final AppleShellSignResult revoked = signer(fs, pmRevoked).signAndVerify(
      appBundle: fs.directory('/app/Runner.app'),
      codesign: true,
      identity: 'Apple Distribution: Revoked',
    );
    expect(revoked.failure, AppleShellSignFailure.signFrameworkFailed);
    expect(revoked.detail, contains('CSSMERR_TP_CERT_REVOKED'));
    expect(fs.systemTempDirectory.listSync(), isEmpty);

    final pmVerify = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(command: _entCmd),
      FakeCommand(command: _signCmd('-', macFw)),
      FakeCommand(command: _signCmd('-', '/app/Runner.app')),
      const FakeCommand(
        command: <String>['codesign', '--verify', '--deep', '--strict', '/app/Runner.app'],
        exitCode: 1,
        stderr: 'CSSMERR_TP_CERT_REVOKED',
      ),
    ]);
    final AppleShellSignResult verifyFail = signer(
      fs,
      pmVerify,
    ).signAndVerify(appBundle: fs.directory('/app/Runner.app'), codesign: true, identity: '-');
    expect(verifyFail.failure, AppleShellSignFailure.verifyFailed);
    expect(pmRevoked, hasNoRemainingExpectations);
    expect(pmVerify, hasNoRemainingExpectations);
  });

  testWithoutContext('disambiguates ambiguous signing identity via cached shell authority', () {
    final fs = MemoryFileSystem.test();
    const macFw = '/app/Runner.app/Contents/Frameworks/App.framework';
    writeFile(fs, '$macFw/App', 'bin');

    const exactIdentity = 'Apple Development: Jane Doe (ABCDE12345)';
    final pm = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(command: _entCmd),
      FakeCommand(
        command: _signCmd('Apple Development', macFw),
        exitCode: 1,
        stderr: 'Apple Development: ambiguous (matches two certificates)',
      ),
      const FakeCommand(
        command: <String>['codesign', '-dvv', '/app/Runner.app'],
        stderr:
            'Executable=/app/Runner.app/Contents/MacOS/Runner\n'
            'Authority=$exactIdentity\n'
            'Authority=Apple Worldwide Developer Relations Certification Authority\n',
      ),
      FakeCommand(command: _signCmd(exactIdentity, macFw)),
      FakeCommand(command: _signCmd(exactIdentity, '/app/Runner.app')),
      const FakeCommand(
        command: <String>['codesign', '--verify', '--deep', '--strict', '/app/Runner.app'],
      ),
    ]);
    final AppleShellSignResult result = signer(fs, pm).signAndVerify(
      appBundle: fs.directory('/app/Runner.app'),
      codesign: true,
      identity: 'Apple Development',
    );
    expect(result.isOk, isTrue, reason: result.detail);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('rejects dash-prefixed and mismatched authorities on disambiguation', () {
    final fs = MemoryFileSystem.test();
    const macFw = '/app/Runner.app/Contents/Frameworks/App.framework';
    writeFile(fs, '$macFw/App', 'bin');

    for (final badAuthority in const <String>[
      '-',
      '--options=runtime',
      'Developer ID Application: Other (ZZZZZ99999)',
    ]) {
      final pm = FakeProcessManager.list(<FakeCommand>[
        const FakeCommand(command: _entCmd),
        FakeCommand(
          command: _signCmd('Apple Development', macFw),
          exitCode: 1,
          stderr: 'Apple Development: ambiguous (matches two certificates)',
        ),
        FakeCommand(
          command: const <String>['codesign', '-dvv', '/app/Runner.app'],
          stderr: 'Authority=$badAuthority\n',
        ),
      ]);
      final AppleShellSignResult result = signer(fs, pm).signAndVerify(
        appBundle: fs.directory('/app/Runner.app'),
        codesign: true,
        identity: 'Apple Development',
      );
      expect(result.failure, AppleShellSignFailure.signFrameworkFailed);
      expect(pm, hasNoRemainingExpectations);
    }
  });

  testWithoutContext('accepts legacy Xcode identity alias during disambiguation', () {
    final fs = MemoryFileSystem.test();
    const macFw = '/app/Runner.app/Contents/Frameworks/App.framework';
    writeFile(fs, '$macFw/App', 'bin');

    const exactIdentity = 'Apple Development: Jane Doe (ABCDE12345)';
    final pm = FakeProcessManager.list(<FakeCommand>[
      const FakeCommand(command: _entCmd),
      FakeCommand(
        command: _signCmd('iPhone Developer', macFw),
        exitCode: 1,
        stderr: 'iPhone Developer: ambiguous (matches two certificates)',
      ),
      const FakeCommand(
        command: <String>['codesign', '-dvv', '/app/Runner.app'],
        stderr: 'Authority=$exactIdentity\n',
      ),
      FakeCommand(command: _signCmd(exactIdentity, macFw)),
      FakeCommand(command: _signCmd(exactIdentity, '/app/Runner.app')),
      const FakeCommand(
        command: <String>['codesign', '--verify', '--deep', '--strict', '/app/Runner.app'],
      ),
    ]);
    final AppleShellSignResult result = signer(fs, pm).signAndVerify(
      appBundle: fs.directory('/app/Runner.app'),
      codesign: true,
      identity: 'iPhone Developer',
    );
    expect(result.isOk, isTrue, reason: result.detail);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext('fails closed instead of running cp when destination delete fails', () {
    final fs = MemoryFileSystem.test(
      opHandle: (String context, FileSystemOp op) {
        if (op == FileSystemOp.delete && context == '/out/Runner.app') {
          throw const FileSystemException('Operation not permitted', '/out/Runner.app');
        }
      },
    );
    writeFile(fs, '/cache/Runner.app/Runner', 'new');
    writeFile(fs, '/out/Runner.app/Runner', 'old');
    final pmEmpty = FakeProcessManager.empty();
    final AppleShellCopyResult res = signer(fs, pmEmpty).restoreShell(
      cachedShell: fs.directory('/cache/Runner.app'),
      destination: fs.directory('/out/Runner.app'),
    );
    expect(res.failure, AppleShellSignFailure.copyFailed);
    expect(res.detail, contains('Operation not permitted'));
    expect(pmEmpty, hasNoRemainingExpectations);

    var blockDelete = false;
    final fsFb = MemoryFileSystem.test(
      opHandle: (String context, FileSystemOp op) {
        if (blockDelete && op == FileSystemOp.delete && context == '/out/Runner.app') {
          throw const FileSystemException('Permission denied', '/out/Runner.app');
        }
      },
    );
    writeFile(fsFb, '/cache/Runner.app/Runner', 'new');
    final pmFb = FakeProcessManager.list(<FakeCommand>[
      FakeCommand(
        command: const <String>['cp', '-cR', '/cache/Runner.app', '/out/Runner.app'],
        exitCode: 1,
        onRun: (_) {
          writeFile(fsFb, '/out/Runner.app/partial', 'stale');
          blockDelete = true;
        },
      ),
    ]);
    final AppleShellCopyResult fbRes = signer(fsFb, pmFb).restoreShell(
      cachedShell: fsFb.directory('/cache/Runner.app'),
      destination: fsFb.directory('/out/Runner.app'),
    );
    expect(fbRes.failure, AppleShellSignFailure.copyFailed);
    expect(fbRes.detail, contains('Permission denied'));
    expect(pmFb, hasNoRemainingExpectations);
  });

  testWithoutContext('rejects symlink-aliased, overlapping, and symlinked-source paths', () {
    final fs = MemoryFileSystem.test();
    writeFile(fs, '/private/tmp/outer/inner/victim.txt', 'keep');
    fs.link('/tmp').createSync('/private/tmp');
    fs.link('/cache/link').createSync('/private/tmp/outer', recursive: true);
    final pm = FakeProcessManager.empty();
    final AppleNativeShellSigner s = signer(fs, pm);

    expect(
      s
          .restoreShell(
            cachedShell: fs.directory('/private/tmp/outer'),
            destination: fs.directory('/tmp/outer'),
          )
          .failure,
      AppleShellSignFailure.samePath,
    );
    expect(
      s
          .restoreShell(
            cachedShell: fs.directory('/private/tmp/outer'),
            destination: fs.directory('/tmp/outer/inner/deep'),
          )
          .failure,
      AppleShellSignFailure.samePath,
    );
    expect(
      s
          .restoreShell(
            cachedShell: fs.directory('/private/tmp/outer/inner'),
            destination: fs.directory('/tmp/outer'),
          )
          .failure,
      AppleShellSignFailure.samePath,
    );
    expect(
      s
          .restoreShell(
            cachedShell: fs.directory('/cache/link'),
            destination: fs.directory('/out/Runner.app'),
          )
          .failure,
      AppleShellSignFailure.copyFailed,
    );
    expect(fs.file('/private/tmp/outer/inner/victim.txt').existsSync(), isTrue);
    expect(pm, hasNoRemainingExpectations);
  });

  testWithoutContext(
    'normalizes trailing slash on symlinked destination without deleting target',
    () {
      final fs = MemoryFileSystem.test();
      writeFile(fs, '/cache/Runner.app/Runner', 'new');
      writeFile(fs, '/real/target/victim.txt', 'keep');
      fs.link('/out/link').createSync('/real/target', recursive: true);
      final pm = FakeProcessManager.list(<FakeCommand>[
        FakeCommand(
          command: const <String>['cp', '-cR', '/cache/Runner.app', '/out/link'],
          onRun: (_) {
            expect(fs.typeSync('/out/link', followLinks: false), FileSystemEntityType.notFound);
            expect(fs.file('/real/target/victim.txt').existsSync(), isTrue);
          },
        ),
      ]);
      final AppleShellCopyResult res = signer(fs, pm).restoreShell(
        cachedShell: fs.directory('/cache/Runner.app/'),
        destination: fs.directory('/out/link/'),
      );
      expect(res.isOk, isTrue);
      expect(pm, hasNoRemainingExpectations);
    },
  );
}
