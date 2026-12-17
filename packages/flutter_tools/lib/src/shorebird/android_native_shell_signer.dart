// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:process/process.dart';

import '../android/android_sdk.dart';
import '../android/java.dart';
import '../base/file_system.dart';
import '../base/io.dart';
import '../base/platform.dart';
import 'android_native_shell_zip.dart';

const String _storePassEnv = 'SHOREBIRD_ANDROID_KS_PASS';
const String _keyPassEnv = 'SHOREBIRD_ANDROID_KEY_PASS';
const List<String> _requiredKeys = <String>[
  'storeFile',
  'storePassword',
  'keyAlias',
  'keyPassword',
];

final RegExp _commentOrString = RegExp(
  r'''("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|//[^\n]*|/\*[\s\S]*?\*/''',
);
final RegExp _keyPropsRef = RegExp(r'''['"]key\.properties['"]''');
final RegExp _customSecret = RegExp(
  r'\b(?:System\.getenv|environmentVariable|System\.getProperty|'
  r'findProperty|gradleProperty|hasProperty|readLine)\b',
);
final RegExp _namedBlock = RegExp(
  r'''(?:(?:create|register|named|getByName|maybeCreate)\s*\(\s*['"](\w+)['"]\s*\)|(\w+))\s*\{''',
);
final RegExp _signingAssign = RegExp(r'\bsigningConfig\b[^\n;]*');

/// Failure reason when discovering, signing, or verifying an Android archive.
enum AndroidShellSignFailure {
  missingKeyProperties,
  invalidKeyProperties,
  customGradleSigning,
  missingKeystore,
  missingInput,
  missingTool,
  zipalignFailed,
  signFailed,
  verifyFailed,
  ioFailed,
}

/// Ephemeral credentials read from `android/key.properties`. Never cache or log.
class AndroidSigningConfig {
  const AndroidSigningConfig({
    required this.storeFile,
    required this.storePassword,
    required this.keyAlias,
    required this.keyPassword,
  });

  final File storeFile;
  final String storePassword;
  final String keyAlias;
  final String keyPassword;

  @override
  String toString() =>
      'AndroidSigningConfig(storeFile: ${storeFile.path}, keyAlias: $keyAlias, '
      'storePassword: <redacted>, keyPassword: <redacted>)';
}

/// Resolved Android signing executables and base process environment.
class AndroidSigningTools {
  const AndroidSigningTools({
    this.zipalignPath,
    this.apksignerPath,
    this.jarsignerPath,
    this.environment = const <String, String>{},
  });

  final String? zipalignPath;
  final String? apksignerPath;
  final String? jarsignerPath;
  final Map<String, String> environment;

  static AndroidSigningTools resolve({
    required FileSystem fileSystem,
    required Platform platform,
    AndroidSdk? androidSdk,
    Java? java,
  }) {
    String? firstFile(List<String> paths) {
      for (final p in paths) {
        if (fileSystem.isFileSync(p)) {
          return p;
        }
      }
      return null;
    }

    final AndroidSdkVersion? sdk = androidSdk?.latestVersion;
    final bool win = platform.isWindows;
    String? buildTool(String name, String ext) => sdk == null
        ? null
        : firstFile(<String>[
            if (win) sdk.getBuildToolsPath('$name.$ext'),
            sdk.getBuildToolsPath(name),
          ]);
    final String? javaBin = java == null
        ? null
        : (java.javaHome != null
              ? fileSystem.path.join(java.javaHome!, 'bin')
              : fileSystem.path.dirname(java.binaryPath));
    // zipalign -P (16 KB page alignment) was added in Android build-tools 35.
    final bool has16KbZipalign = sdk != null && sdk.buildToolsVersion.major >= 35;
    return AndroidSigningTools(
      zipalignPath: has16KbZipalign ? buildTool('zipalign', 'exe') : null,
      apksignerPath: buildTool('apksigner', 'bat'),
      jarsignerPath: javaBin == null
          ? null
          : firstFile(<String>[fileSystem.path.join(javaBin, win ? 'jarsigner.exe' : 'jarsigner')]),
      environment: java?.environment ?? const <String, String>{},
    );
  }
}

class AndroidSigningDiscoveryResult {
  const AndroidSigningDiscoveryResult.ok(this.config) : failure = null, detail = null;
  const AndroidSigningDiscoveryResult.failed(this.failure, this.detail) : config = null;

  final AndroidSigningConfig? config;
  final AndroidShellSignFailure? failure;
  final String? detail;
  bool get isOk => config != null;
}

class AndroidShellSignResult {
  const AndroidShellSignResult.ok() : failure = null, detail = null;
  const AndroidShellSignResult.failed(this.failure, this.detail);

  final AndroidShellSignFailure? failure;
  final String? detail;
  bool get isOk => failure == null;
}

/// Discovers `android/key.properties` signing settings on demand without
/// caching credentials, signs APK/AAB archives, and verifies them strictly.
class AndroidNativeShellSigner {
  const AndroidNativeShellSigner({required FileSystem fileSystem, required this._processManager})
    : _fs = fileSystem;

  final FileSystem _fs;
  final ProcessManager _processManager;

  /// Reads `android/key.properties` and verifies standard release signing in
  /// `android/app/build.gradle(.kts)`. Relative `storeFile` resolves against
  /// `android/app/`.
  AndroidSigningDiscoveryResult discover({required Directory projectDirectory}) {
    final Directory androidDir = projectDirectory.childDirectory('android');
    final File propsFile = androidDir.childFile('key.properties');
    if (!_fs.isFileSync(propsFile.path)) {
      return AndroidSigningDiscoveryResult.failed(
        AndroidShellSignFailure.missingKeyProperties,
        'Missing ${propsFile.path}.',
      );
    }
    final String? gradleError = _checkGradleSigning(androidDir);
    if (gradleError != null) {
      return AndroidSigningDiscoveryResult.failed(
        AndroidShellSignFailure.customGradleSigning,
        gradleError,
      );
    }
    final Map<String, String> props;
    try {
      props = _parseProperties(propsFile.readAsStringSync());
    } on FileSystemException catch (e) {
      return AndroidSigningDiscoveryResult.failed(
        AndroidShellSignFailure.ioFailed,
        'Failed to read ${propsFile.path}: ${e.message}',
      );
    }
    final missing = <String>[
      for (final String k in _requiredKeys)
        if ((props[k] ?? '').isEmpty) k,
    ];
    if (missing.isNotEmpty) {
      return AndroidSigningDiscoveryResult.failed(
        AndroidShellSignFailure.invalidKeyProperties,
        'Missing or empty keys in ${propsFile.path}: ${missing.join(', ')}.',
      );
    }
    final String rawStore = props['storeFile']!.trim();
    final File storeFile = _fs.path.isAbsolute(rawStore)
        ? _fs.file(rawStore)
        : androidDir.childDirectory('app').childFile(rawStore);
    if (!_fs.isFileSync(storeFile.path)) {
      return AndroidSigningDiscoveryResult.failed(
        AndroidShellSignFailure.missingKeystore,
        'Keystore not found at ${storeFile.path}.',
      );
    }
    return AndroidSigningDiscoveryResult.ok(
      AndroidSigningConfig(
        storeFile: storeFile,
        storePassword: props['storePassword']!,
        keyAlias: props['keyAlias']!.trim(),
        keyPassword: props['keyPassword']!,
      ),
    );
  }

  /// Signs [inputArchive] and writes the verified archive to [outputArchive].
  ///
  /// Passwords travel via child-process environment variables, never argv.
  /// Leaves [outputArchive] untouched on failure.
  AndroidShellSignResult signAndVerify({
    required Directory projectDirectory,
    required File inputArchive,
    required File outputArchive,
    required AndroidArchiveFormat format,
    required AndroidSigningTools tools,
  }) {
    if (!_fs.isFileSync(inputArchive.path)) {
      return AndroidShellSignResult.failed(
        AndroidShellSignFailure.missingInput,
        'Input archive not found at ${inputArchive.path}.',
      );
    }
    final isApk = format == AndroidArchiveFormat.apk;
    if (isApk && !_canRun(tools.zipalignPath)) {
      return const AndroidShellSignResult.failed(
        AndroidShellSignFailure.missingTool,
        'zipalign executable not found (requires Android build-tools 35+ for 16 KB page alignment).',
      );
    }
    if (isApk ? !_canRun(tools.apksignerPath) : !_canRun(tools.jarsignerPath)) {
      return AndroidShellSignResult.failed(
        AndroidShellSignFailure.missingTool,
        '${isApk ? 'apksigner' : 'jarsigner'} executable not found.',
      );
    }
    final AndroidSigningDiscoveryResult discovery = discover(projectDirectory: projectDirectory);
    if (!discovery.isOk) {
      return AndroidShellSignResult.failed(discovery.failure, discovery.detail);
    }
    final AndroidSigningConfig cfg = discovery.config!;
    final secrets = <String>[cfg.storePassword, cfg.keyPassword];
    final signEnv = <String, String>{
      ...tools.environment,
      _storePassEnv: cfg.storePassword,
      _keyPassEnv: cfg.keyPassword,
    };

    Directory? tempDir;
    try {
      outputArchive.parent.createSync(recursive: true);
      tempDir = outputArchive.parent.createTempSync('.shorebird_android_sign_');
      final File signed = tempDir.childFile(isApk ? 'signed.apk' : 'signed.aab');
      if (isApk) {
        final File aligned = tempDir.childFile('aligned.apk');
        // -P 16 aligns uncompressed .so files on 16 KB boundaries (also satisfies 4 KB);
        // -p only aligns to 4 KB and cannot be combined with -P.
        final ProcessResult? alignRes = _run(<String>[
          tools.zipalignPath!,
          '-f',
          '-P',
          '16',
          '4',
          inputArchive.path,
          aligned.path,
        ], tools.environment);
        if (alignRes == null || alignRes.exitCode != 0) {
          return _fail(
            AndroidShellSignFailure.zipalignFailed,
            'zipalign failed',
            alignRes,
            secrets,
          );
        }
        final ProcessResult? signRes = _run(<String>[
          tools.apksignerPath!,
          'sign',
          '--ks',
          cfg.storeFile.path,
          '--ks-key-alias',
          cfg.keyAlias,
          '--ks-pass',
          'env:$_storePassEnv',
          '--key-pass',
          'env:$_keyPassEnv',
          '--out',
          signed.path,
          aligned.path,
        ], signEnv);
        if (signRes == null || signRes.exitCode != 0) {
          return _fail(
            AndroidShellSignFailure.signFailed,
            'apksigner sign failed',
            signRes,
            secrets,
          );
        }
      } else {
        final ProcessResult? signRes = _run(<String>[
          tools.jarsignerPath!,
          '-keystore',
          cfg.storeFile.path,
          '-storepass:env',
          _storePassEnv,
          '-keypass:env',
          _keyPassEnv,
          '-signedjar',
          signed.path,
          inputArchive.path,
          cfg.keyAlias,
        ], signEnv);
        if (signRes == null || signRes.exitCode != 0) {
          return _fail(
            AndroidShellSignFailure.signFailed,
            'jarsigner sign failed',
            signRes,
            secrets,
          );
        }
      }
      final AndroidShellSignResult verified = verify(
        archive: signed,
        format: format,
        tools: tools,
        config: cfg,
      );
      if (!verified.isOk) {
        return verified;
      }
      final FileSystemEntityType outType = _fs.typeSync(outputArchive.path, followLinks: false);
      if (outType == FileSystemEntityType.file) {
        outputArchive.deleteSync();
      } else if (outType == FileSystemEntityType.link) {
        _fs.link(outputArchive.path).deleteSync();
      }
      signed.renameSync(outputArchive.path);
      return const AndroidShellSignResult.ok();
    } on FileSystemException catch (e) {
      return AndroidShellSignResult.failed(
        AndroidShellSignFailure.ioFailed,
        'Failed to write signed archive: ${e.message}',
      );
    } finally {
      try {
        if (tempDir != null && tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      } on FileSystemException {
        // Best-effort temp cleanup.
      }
    }
  }

  /// Strictly verifies a signed APK or AAB. Pass [config] for AABs so
  /// self-signed upload keys in that keystore pass `jarsigner -verify -strict`.
  AndroidShellSignResult verify({
    required File archive,
    required AndroidArchiveFormat format,
    required AndroidSigningTools tools,
    AndroidSigningConfig? config,
  }) {
    if (!_fs.isFileSync(archive.path)) {
      return AndroidShellSignResult.failed(
        AndroidShellSignFailure.missingInput,
        'Archive not found at ${archive.path}.',
      );
    }
    if (format == AndroidArchiveFormat.apk) {
      if (!_canRun(tools.apksignerPath)) {
        return const AndroidShellSignResult.failed(
          AndroidShellSignFailure.missingTool,
          'apksigner executable not found.',
        );
      }
      final ProcessResult? res = _run(<String>[
        tools.apksignerPath!,
        'verify',
        archive.path,
      ], tools.environment);
      return (res != null && res.exitCode == 0)
          ? const AndroidShellSignResult.ok()
          : _fail(
              AndroidShellSignFailure.verifyFailed,
              'apksigner verify failed',
              res,
              const <String>[],
            );
    }
    if (!_canRun(tools.jarsignerPath)) {
      return const AndroidShellSignResult.failed(
        AndroidShellSignFailure.missingTool,
        'jarsigner executable not found.',
      );
    }
    final env = <String, String>{
      ...tools.environment,
      if (config != null) _storePassEnv: config.storePassword,
    };
    final ProcessResult? res = _run(<String>[
      tools.jarsignerPath!,
      '-verify',
      '-strict',
      if (config != null) ...<String>[
        '-keystore',
        config.storeFile.path,
        '-storepass:env',
        _storePassEnv,
      ],
      archive.path,
      if (config != null) config.keyAlias,
    ], env);
    return (res != null && res.exitCode == 0)
        ? const AndroidShellSignResult.ok()
        : _fail(AndroidShellSignFailure.verifyFailed, 'jarsigner verify failed', res, <String>[
            if (config != null) config.storePassword,
          ]);
  }

  bool _canRun(String? path) =>
      path != null && path.trim().isNotEmpty && _processManager.canRun(path);

  String? _checkGradleSigning(Directory androidDir) {
    final Directory appDir = androidDir.childDirectory('app');
    final File kts = appDir.childFile('build.gradle.kts');
    final File groovy = appDir.childFile('build.gradle');
    final File? buildFile = _fs.isFileSync(kts.path)
        ? kts
        : (_fs.isFileSync(groovy.path) ? groovy : null);
    if (buildFile == null) {
      return 'Missing ${groovy.path} or ${kts.path}.';
    }
    final String stripped;
    try {
      stripped = buildFile.readAsStringSync().replaceAllMapped(
        _commentOrString,
        (Match m) => m.group(1) ?? '',
      );
    } on FileSystemException catch (e) {
      return 'Failed to read ${buildFile.path}: ${e.message}';
    }
    if (!_keyPropsRef.hasMatch(stripped)) {
      return '${buildFile.basename} does not reference key.properties.';
    }
    final String? scBody = _singleBlock(stripped, 'signingConfigs');
    if (scBody == null || _customSecret.hasMatch(scBody)) {
      return '${buildFile.basename} uses custom Gradle signing.';
    }
    final Map<String, String> configs = _topLevelBlocks(scBody);
    final List<String> nonDebug = configs.keys.where((String k) => k != 'debug').toList();
    if (nonDebug.length != 1 || nonDebug.single != 'release') {
      return '${buildFile.basename} must define only a single release signingConfig.';
    }
    final String relCfg = configs['release']!;
    for (final String k in _requiredKeys) {
      if (!relCfg.contains(k)) {
        return '${buildFile.basename} release signingConfig does not reference $k.';
      }
    }
    for (final RegExpMatch m in RegExp(r'\bproductFlavors\s*\{').allMatches(stripped)) {
      final String? body = _braceBlock(stripped, m.end - 1);
      if (body == null || _signingAssign.hasMatch(body)) {
        return '${buildFile.basename} defines flavor-specific signingConfig.';
      }
    }
    final String? btBody = _singleBlock(stripped, 'buildTypes');
    final String? relType = btBody == null ? null : _topLevelBlocks(btBody)['release'];
    final List<String> assigns = relType == null
        ? const <String>[]
        : _signingAssign.allMatches(relType).map((RegExpMatch m) => m.group(0)!).toList();
    if (assigns.length != 1 ||
        RegExp(r'\bdebug\b').hasMatch(assigns.single) ||
        !RegExp(r'\brelease\b').hasMatch(assigns.single)) {
      return '${buildFile.basename} release buildType does not use release signingConfig.';
    }
    return null;
  }

  ProcessResult? _run(List<String> cmd, Map<String, String> env) {
    try {
      return _processManager.runSync(cmd, environment: env);
    } on ProcessException {
      return null;
    }
  }

  AndroidShellSignResult _fail(
    AndroidShellSignFailure failure,
    String prefix,
    ProcessResult? res,
    List<String> secrets,
  ) {
    if (res == null) {
      return AndroidShellSignResult.failed(failure, '$prefix: process execution failed.');
    }
    final String err = (res.stderr as String).trim();
    String msg = err.isNotEmpty ? err : (res.stdout as String).trim();
    for (final s in secrets) {
      if (s.isNotEmpty) {
        msg = msg.replaceAll(s, '<redacted>');
      }
    }
    return AndroidShellSignResult.failed(
      failure,
      msg.isEmpty ? '$prefix (exit ${res.exitCode}).' : '$prefix: $msg',
    );
  }
}

Map<String, String> _parseProperties(String content) {
  final out = <String, String>{};
  for (final String raw in content.split(RegExp(r'\r?\n'))) {
    final String line = raw.trimLeft();
    if (line.isEmpty || line.startsWith('#') || line.startsWith('!')) {
      continue;
    }
    final key = StringBuffer();
    final val = StringBuffer();
    var i = 0;
    while (i < line.length && !'=: \t'.contains(line[i])) {
      i = _readChar(line, i, key);
    }
    while (i < line.length && ' \t'.contains(line[i])) {
      i++;
    }
    if (i < line.length && '=:'.contains(line[i])) {
      i++;
    }
    while (i < line.length && ' \t'.contains(line[i])) {
      i++;
    }
    while (i < line.length) {
      i = _readChar(line, i, val);
    }
    if (key.isNotEmpty) {
      out[key.toString()] = val.toString();
    }
  }
  return out;
}

int _readChar(String s, int i, StringBuffer buf) {
  if (s[i] == r'\' && i + 1 < s.length) {
    buf.write(s[i + 1]);
    return i + 2;
  }
  buf.write(s[i]);
  return i + 1;
}

String? _singleBlock(String src, String name) {
  final List<RegExpMatch> m = RegExp('\\b$name\\s*\\{').allMatches(src).toList();
  return m.length == 1 ? _braceBlock(src, m.single.end - 1) : null;
}

String? _braceBlock(String src, int open) {
  var depth = 0;
  String? quote;
  for (var i = open; i < src.length; i++) {
    final String ch = src[i];
    if (quote != null) {
      if (ch == r'\') {
        i++;
      } else if (ch == quote) {
        quote = null;
      }
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
    } else if (ch == '{') {
      depth++;
    } else if (ch == '}' && --depth == 0) {
      return src.substring(open + 1, i);
    }
  }
  return null;
}

Map<String, String> _topLevelBlocks(String body) {
  final blocks = <String, String>{};
  var depth = 0;
  String? quote;
  for (var i = 0; i < body.length; i++) {
    final String ch = body[i];
    if (quote != null) {
      if (ch == r'\') {
        i++;
      } else if (ch == quote) {
        quote = null;
      }
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      continue;
    }
    if (depth == 0 && (i == 0 || !RegExp(r'\w').hasMatch(body[i - 1]))) {
      final Match? m = _namedBlock.matchAsPrefix(body, i);
      final String? inner = m == null ? null : _braceBlock(body, m.end - 1);
      if (m != null && inner != null) {
        blocks[(m.group(1) ?? m.group(2))!] = inner;
        i = m.end + inner.length;
        continue;
      }
    }
    if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
    }
  }
  return blocks;
}
