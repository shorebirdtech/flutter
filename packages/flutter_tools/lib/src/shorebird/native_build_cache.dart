// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import '../base/file_system.dart';
import '../base/logger.dart';
import '../base/platform.dart';
import 'native_shell_cache_store.dart';
import 'native_shell_manifest.dart';

/// Environment variables that disable the local native build cache when set
/// to a truthy or non-empty identifier value.
const List<String> kNativeCacheCiEnvVars = <String>[
  'CI',
  'GITHUB_ACTIONS',
  'BUILDKITE',
  'CODEMAGIC_PROJECT_ID',
  'BITRISE_IO',
  'GITLAB_CI',
];

final RegExp _kReasonPattern = RegExp(r'^[a-z0-9_]{1,64}$');

/// Outcome recorded under the `native_cache` key of the `flutter build` trace
/// umbrella span.
enum NativeBuildCacheOutcome {
  hit('hit'),
  miss('miss'),
  fallback('fallback'),
  bypassCi('bypass_ci'),
  disabled('disabled');

  const NativeBuildCacheOutcome(this.wireName);

  final String wireName;
}

/// Result returned by a platform-specific swap callback on a cache hit.
class NativeBuildCacheSwapResult<T> {
  const NativeBuildCacheSwapResult.hit(T this.value, {this.swapMs, this.signMs, this.assembleMs})
    : isHit = true,
      fallbackReason = null;

  const NativeBuildCacheSwapResult.fallback(
    String this.fallbackReason, {
    this.swapMs,
    this.signMs,
    this.assembleMs,
  }) : isHit = false,
       value = null;

  final bool isHit;
  final T? value;
  final String? fallbackReason;
  final int? swapMs;
  final int? signMs;
  final int? assembleMs;
}

/// Structured trace payload for a single native build cache evaluation.
class NativeBuildCacheRecord {
  const NativeBuildCacheRecord({
    required this.outcome,
    this.swapMs,
    this.signMs,
    this.assembleMs,
    this.fallbackReason,
  });

  final NativeBuildCacheOutcome outcome;
  final int? swapMs;
  final int? signMs;
  final int? assembleMs;
  final String? fallbackReason;

  /// Serializes this record for `flutter build` span `args['native_cache']`.
  /// Drops negative timings and non-snake-case reasons so callers cannot emit
  /// arbitrary strings into build traces.
  Map<String, Object?> toTraceArgs() {
    final String? reason = fallbackReason;
    final bool validReason = reason != null && _kReasonPattern.hasMatch(reason);
    return <String, Object?>{
      'outcome': outcome.wireName,
      if (swapMs != null && swapMs! >= 0) 'swapMs': swapMs,
      if (signMs != null && signMs! >= 0) 'signMs': signMs,
      if (assembleMs != null && assembleMs! >= 0) 'assembleMs': assembleMs,
      if (validReason) 'fallbackReason': reason,
    };
  }
}

/// Coordinates opt-in local native-shell reuse across Flutter build commands.
///
/// Auto-disables in CI environments, logs a single summary line per build when
/// enabled, records `native_cache` trace arguments, and fails closed by
/// running the full native build on any lookup or swap failure.
class ShorebirdNativeBuildCache {
  ShorebirdNativeBuildCache({
    required bool enabled,
    required Platform platform,
    required this._logger,
    required this._store,
    this._onTraceArgs,
  }) : _requested = enabled,
       _ciEnvVar = detectCiEnvVar(platform);

  static const String traceArgKey = 'native_cache';

  final bool _requested;
  final String? _ciEnvVar;
  final Logger _logger;
  final NativeShellCacheStore _store;
  final void Function(Map<String, Object?> nativeCacheArgs)? _onTraceArgs;

  NativeBuildCacheRecord? _lastRecord;

  /// Returns the first active CI environment variable name, or null locally.
  static String? detectCiEnvVar(Platform platform) {
    for (final String name in kNativeCacheCiEnvVars) {
      final String? raw = platform.environment[name]?.trim();
      if (raw == null || raw.isEmpty) {
        continue;
      }
      final String lower = raw.toLowerCase();
      if (lower == 'false' || lower == '0') {
        continue;
      }
      return name;
    }
    return null;
  }

  /// Whether `--shorebird-native-cache` is active for this build.
  bool get isEnabled => _requested && _ciEnvVar == null;

  /// Whether `--shorebird-native-cache` was requested but disabled due to CI.
  bool get isBypassedForCi => _requested && _ciEnvVar != null;

  /// The name of the CI variable that disabled the cache, if any.
  String? get detectedCiEnvVar => _ciEnvVar;

  /// The most recent outcome recorded for this coordinator.
  NativeBuildCacheRecord? get lastRecord => _lastRecord;

  /// Trace-arg map ready to merge into `flutter build` span `args`, or null
  /// before an outcome is recorded.
  Map<String, Object?>? get traceArgs {
    final NativeBuildCacheRecord? record = _lastRecord;
    if (record == null) {
      return null;
    }
    return <String, Object?>{traceArgKey: record.toTraceArgs()};
  }

  /// Records that caching was requested but disabled due to CI, logging one
  /// status line when bypassed.
  void recordBypassForCi() {
    if (!isBypassedForCi) {
      return;
    }
    _record(
      const NativeBuildCacheRecord(
        outcome: NativeBuildCacheOutcome.bypassCi,
        fallbackReason: 'ci_env',
      ),
      logLine: 'Native build cache: bypassed (CI environment detected: $_ciEnvVar).',
    );
  }

  /// Records a fallback before lookup (for example, unsupported build options)
  /// and logs one status line when caching was requested.
  void recordFallback(String reason, {int? swapMs, int? signMs, int? assembleMs}) {
    _record(
      NativeBuildCacheRecord(
        outcome: NativeBuildCacheOutcome.fallback,
        swapMs: swapMs,
        signMs: signMs,
        assembleMs: assembleMs,
        fallbackReason: reason,
      ),
      logLine: _requested ? 'Native build cache: fallback ($reason).' : null,
    );
  }

  /// Attempts to satisfy [key] via [restore] without running a fallback build.
  ///
  /// When [onHit] is provided, it is forwarded to [NativeShellCacheStore.lookup]
  /// and runs synchronously while the store holds the per-key lock. Returns the
  /// hit result, or null after recording disabled, CI bypass, miss, or fallback.
  Future<NativeBuildCacheSwapResult<T>?> tryRestore<T>({
    required String key,
    required Future<NativeBuildCacheSwapResult<T>> Function(Directory entryDir) restore,
    void Function(Directory entryDir, NativeShellManifest manifest)? onHit,
  }) async {
    if (!_requested) {
      _record(const NativeBuildCacheRecord(outcome: NativeBuildCacheOutcome.disabled));
      return null;
    }
    if (_ciEnvVar != null) {
      recordBypassForCi();
      return null;
    }

    var hitEntered = false;
    final NativeShellCacheLookup lookup;
    try {
      lookup = _store.lookup(
        key,
        onHit: onHit == null
            ? null
            : (Directory entryDir, NativeShellManifest manifest) {
                hitEntered = true;
                onHit(entryDir, manifest);
              },
      );
    } on Object {
      recordFallback(hitEntered ? 'swap_error' : 'lookup_error');
      return null;
    }

    switch (lookup.status) {
      case NativeShellCacheLookupStatus.miss:
        _record(
          const NativeBuildCacheRecord(outcome: NativeBuildCacheOutcome.miss),
          logLine: 'Native build cache: miss (building natively).',
        );
        return null;
      case NativeShellCacheLookupStatus.corrupted:
        recordFallback('corrupted_entry');
        return null;
      case NativeShellCacheLookupStatus.hit:
        final NativeBuildCacheSwapResult<T> swapResult;
        try {
          swapResult = await restore(lookup.entryDir!);
        } on Object {
          recordFallback('swap_error');
          return null;
        }
        if (swapResult.isHit) {
          final record = NativeBuildCacheRecord(
            outcome: NativeBuildCacheOutcome.hit,
            swapMs: swapResult.swapMs,
            signMs: swapResult.signMs,
            assembleMs: swapResult.assembleMs,
          );
          _record(record, logLine: _formatHitLine(record));
          return swapResult;
        }
        recordFallback(
          swapResult.fallbackReason ?? 'swap_failed',
          swapMs: swapResult.swapMs,
          signMs: swapResult.signMs,
          assembleMs: swapResult.assembleMs,
        );
        return null;
    }
  }

  /// Stores a freshly built native shell under [key] when caching is active.
  ///
  /// Best-effort: no-ops when disabled or bypassed for CI, and swallows errors
  /// so cache population never fails a build.
  void populateEntry(String key, void Function(Directory stagingDir) populate) {
    if (!isEnabled) {
      return;
    }
    try {
      final NativeShellCachePutStatus status = _store.put(key, populate);
      if (status != NativeShellCachePutStatus.stored) {
        _logger.printTrace('Native build cache: failed to store entry $key ($status).');
      }
    } on Object catch (error) {
      // Cache population is best-effort and must never fail a build.
      _logger.printTrace('Native build cache: failed to store entry $key ($error).');
    }
  }

  /// Attempts to satisfy [key] via [restore]; otherwise runs [buildFallback]
  /// and optionally populates the cache on success.
  Future<T> run<T>({
    required String key,
    required Future<NativeBuildCacheSwapResult<T>> Function(Directory entryDir) restore,
    required Future<T> Function() buildFallback,
    void Function(T result, Directory stagingDir)? populate,
  }) async {
    final NativeBuildCacheSwapResult<T>? hit = await tryRestore<T>(key: key, restore: restore);
    if (hit != null && hit.isHit) {
      return hit.value as T;
    }
    final T result = await buildFallback();
    if (populate != null) {
      populateEntry(key, (Directory stagingDir) => populate(result, stagingDir));
    }
    return result;
  }

  void _record(NativeBuildCacheRecord record, {String? logLine}) {
    _lastRecord = record;
    _onTraceArgs?.call(record.toTraceArgs());
    if (logLine != null) {
      _logger.printStatus(logLine);
    }
  }

  static String _formatHitLine(NativeBuildCacheRecord record) {
    final parts = <String>[
      if (record.assembleMs != null && record.assembleMs! >= 0) 'assemble: ${record.assembleMs}ms',
      if (record.swapMs != null && record.swapMs! >= 0) 'swap: ${record.swapMs}ms',
      if (record.signMs != null && record.signMs! >= 0) 'sign: ${record.signMs}ms',
    ];
    if (parts.isEmpty) {
      return 'Native build cache: hit.';
    }
    return 'Native build cache: hit (${parts.join(', ')}).';
  }
}
