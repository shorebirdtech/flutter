// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef FLUTTER_SHELL_COMMON_SHOREBIRD_UPDATER_H_
#define FLUTTER_SHELL_COMMON_SHOREBIRD_UPDATER_H_

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "flutter/shell/common/shorebird/launch_state.h"

namespace flutter {
namespace shorebird {

inline constexpr uint8_t kCrashImageRelease = 1;
inline constexpr uint8_t kCrashImageVmcode = 2;
inline constexpr uint8_t kCrashImageEngine = 3;
inline constexpr size_t kMaxCrashFrames = 64;

/// Frames read from `Dart_GetStackTracePcOffsets` per crash. Frames in no
/// image (VM stubs, deferred units) are dropped, so this reads more than
/// `kMaxCrashFrames` to fill the report. It is a bound, not a guarantee: a
/// stack with more such frames than that near the top reports fewer.
inline constexpr size_t kMaxRawCrashFrames = 4 * kMaxCrashFrames;
static_assert(kMaxRawCrashFrames > kMaxCrashFrames);
static_assert(kMaxCrashFrames <=
              UINT8_MAX);  // SelectCrashFrames returns a uint8_t.

/// `Dart_StackFrameImage` values, mirrored here so the selection below can be
/// tested without the Dart VM. dart_vm_initializer.cc asserts they match.
inline constexpr uint8_t kDartFrameImageIsolate = 1;
inline constexpr uint8_t kDartFrameImageBase = 2;

/// Picks the frames a Dart crash report carries from the `raw_count` frames
/// `Dart_GetStackTracePcOffsets` returned, keeping their order: drops frames
/// in no image and stops once `kMaxCrashFrames` are kept. Base frames are the
/// release; isolate frames are the patch when one is booted, else the
/// release. Writes up to `kMaxCrashFrames` entries to `out_kinds` and
/// `out_offsets` and returns how many.
uint8_t SelectCrashFrames(const uint8_t* raw_images,
                          const uint64_t* raw_offsets,
                          size_t raw_count,
                          bool patch_booted,
                          uint8_t* out_kinds,
                          uint64_t* out_offsets);

/// Extracts up to `kMaxCrashFrames` virtual PC offsets from a Dart
/// non-symbolic stack trace (`#NN ... virt <hex>`).
std::vector<uint64_t> ParseVirtPcOffsets(std::string_view stack_trace);

/// File callbacks for iOS patch loading.
/// Mirrors the FileCallbacks struct from the Rust updater.
struct FileCallbacks {
  void* (*open)(void);
  uintptr_t (*read)(void* file_handle, uint8_t* buffer, uintptr_t count);
  int64_t (*seek)(void* file_handle, int64_t offset, int32_t whence);
  void (*close)(void* file_handle);
};

/// Configuration for initializing the Shorebird updater.
struct AppConfig {
  /// Version string for this release (e.g., "1.0.0+1").
  std::string release_version;

  /// Paths to the original AOT libraries (libapp.so on Android, App.framework
  /// on iOS).
  std::vector<std::string> original_libapp_paths;

  /// Directory for persistent updater state (survives app updates).
  std::string app_storage_dir;

  /// Directory for cached artifacts (cleared on app updates).
  std::string code_cache_dir;

  /// Callbacks for iOS patch file access (can be null callbacks on Android).
  FileCallbacks file_callbacks;

  /// YAML configuration from shorebird.yaml.
  std::string yaml_config;

  /// The host app's bundle identifier (Android package name, iOS bundle ID).
  /// Empty when the platform doesn't pass one; the updater then sends none.
  std::string host_bundle_id;
};

/// The patch a process runs: its code and its assets, chosen together.
struct BootPatch {
  /// Path to the patch's code. Empty for the release's own code, whether
  /// there is no patch or it only changes assets.
  std::string code_path;
  /// Path to the patch's assets directory, or empty if it has none.
  std::string assets_dir;
};

/// Abstract interface for the Shorebird updater.
///
/// This abstraction allows for:
/// 1. Mocking in tests without requiring the real Rust library
/// 2. Future migration from Rust to C++ implementation
/// 3. Test instrumentation (call counting, logging)
///
/// ## Launch lifecycle (start/success/failure)
///
/// The Rust updater uses a start/success/failure protocol to detect crashes:
/// - `ReportLaunchStart` copies `next_boot` → `current_boot` in the Rust
///   state. If the app crashes before `ReportLaunchSuccess`, the updater
///   assumes the patch caused the crash and rolls back on the next launch.
/// - `IsolateSnapshotFromSettings` reports the start, before the VM and the
///   root isolate load the patch's snapshots.
/// - The Shell constructor reports paused: the Shell is built, but an engine
///   can be built and never run (add-to-app), so the updater clears its boot
///   breadcrumb without promoting the patch. A process that ends here does
///   not blame the patch.
/// - `Shell::RunEngine` reports resumed just before `Engine::Run`, which arms
///   the breadcrumb again, and then the outcome: success when `Engine::Run`
///   launched the root isolate (the isolate group was created from the
///   snapshot and its entrypoint invoked), failure when it didn't. A patch
///   whose snapshot aborts the process while loading never reports either,
///   so the next launch's `Init` finds the boot unfinished, marks the patch
///   bad, and falls back. The patch's `main` runs on a later UI task, after
///   the outcome; only Dart plugins' `registerWith` runs inside
///   `Engine::Run`, while armed.
///
/// Each of these reaches the Rust updater at most once per process, because:
/// 1. The Rust updater is a process-global singleton — calling
///    `report_launch_start` multiple times would repeatedly copy `next_boot`
///    → `current_boot`, which could promote a newly-downloaded (but not yet
///    booted) patch to "current" even though the running engine loaded the
///    old snapshot.
/// 2. In add-to-app, multiple FlutterEngines may be created and destroyed
///    within a single process. Each engine creation resolves snapshots and
///    constructs a Shell, but we must only report launch start/success once
///    — for the first engine that actually boots. Without this guard, a
///    background update that completes between engine creations would get
///    promoted to "current" by the second engine's `ReportLaunchStart`,
///    even though that engine is still running the old snapshot.
///
/// ## Update thread
///
/// The first Shell built starts the background update thread (when `Init`
/// succeeded and auto-update is enabled), whether or not an engine ever runs
/// in it: an add-to-app host may build an engine and never run it, and must
/// still check for updates and rollbacks.
///
/// The thread must not start before `ReportLaunchStart`. Nothing here enforces
/// that: the engine provides it, by reporting the start while it resolves the
/// snapshot, before it builds a Shell (except JIT builds on Windows and
/// Android, which boot no patch). Three things rest on that order, and on
/// `ChooseBootPatch` having fixed the patch before it:
/// - The patch check names the running patch, which the Rust updater learns
///   at the start. Sent earlier, it omits `current_patch_number`, and the
///   server cannot attribute the device to a patch.
/// - An install may finish before the root isolate launches. The Rust updater
///   never retires the running patch, and resumed arms the breadcrumb for it,
///   not for the patch just installed, so the outcome that follows is
///   recorded against the patch that ran.
/// - Every engine still runs that patch's code with that patch's assets,
///   however long after the install it runs.
///
/// An updater crash on this thread while the root isolate launches is blamed
/// on the patch, since the breadcrumb is armed then.
///
/// The start has its own once-per-process latch rather than riding on a
/// report. A patch that fails to load reports launch failure from
/// `TryLoadPatch`, before any Shell exists, so the Shell of the base-code
/// boot that follows forwards nothing, but that launch is precisely the one
/// that needs a replacement patch. `ReportLaunchSuccess` and
/// `ReportRunFailure` start the thread too, if no Shell did.
///
/// ## The launch state machine
///
/// All of the above is one machine per process (`launch_state.h`): the
/// launch's `LaunchPhase` and the reports forwarded on the way, the `Init` and
/// update-thread latches beside them, and a pure transition function,
/// `NextLaunchState`, whose rules say what each report does in each phase. Each
/// public report below is one event: it takes the state under a lock, applies
/// the transition, and forwards what the transition says to, in order. A report
/// the state says has nothing to do returns without taking the lock, so it
/// never waits on another engine's report.
///
/// Tests can call `ResetLaunchStateForTesting()` to start the machine over.
class Updater {
 public:
  virtual ~Updater() = default;

  /// Initialize the updater with configuration. Remembers a success so
  /// `ReportLaunchPaused` knows whether it may start the update thread; a
  /// later failed call (add-to-app calls this once per engine) does not
  /// forget an earlier success.
  /// @param config Configuration containing release version, paths, and
  /// callbacks
  /// @return true if initialization succeeded
  bool Init(const AppConfig& config);

  /// Whether any `Init` in this process has succeeded. A later `Init` (one
  /// per engine) fails with AlreadyInitialized while the updater is still
  /// configured, so callers ask this rather than trusting that result alone.
  static bool IsInitialized();

  /// Validate the next boot patch. If invalid, falls back to last good state.
  virtual void ValidateNextBootPatch() = 0;

  /// Get the path to the patch that will boot on next run.
  /// @return Path to patch, or empty string if no patch available
  virtual std::string NextBootPatchPath() = 0;

  /// Get the path to the patched assets directory for the patch that will boot
  /// on next run.
  /// @return Path to patched assets directory, or empty string if none
  virtual std::string NextBootPatchAssetsDir() = 0;

  /// The patch this process runs. The first call validates the next boot patch
  /// and chooses it; later calls (add-to-app and desktop windows configure once
  /// per engine) return the same one. An update installed meanwhile moves
  /// `NextBootPatchPath`, but every engine in the process must run the patch
  /// its launch reports are about.
  BootPatch ChooseBootPatch();

  /// The assets of the patch `ChooseBootPatch` chose, or empty. Engines read
  /// their assets from here when they run, which can be long after the code
  /// was loaded, and never from `NextBootPatchAssetsDir`.
  static std::string BootPatchAssetsDir();

  // Boot lifecycle methods. The reports themselves run at most once per
  // process, and later calls are silently ignored. `ReportLaunchPaused`,
  // `ReportLaunchSuccess` and `ReportRunFailure` still attempt the
  // update-thread start on every call, which has its own once-per-process
  // latch. See the class comment.
  void ReportLaunchStart();
  void ReportLaunchSuccess();
  /// The patch failed to load, so this engine runs the release, and so does
  /// every later one: they get no patch code or assets.
  void ReportLaunchFailure();

  /// `Engine::Run` failed to launch the root isolate: reports the failure,
  /// unless an outcome was already reported.
  void ReportRunFailure();

  /// The Shell is built. Clears the boot breadcrumb without promoting the
  /// patch, so an engine that is built and never run doesn't leave it armed.
  /// Once per process; nothing once the outcome is reported. Then starts the
  /// update thread.
  void ReportLaunchPaused();

  /// An engine is about to launch its root isolate. Arms the boot breadcrumb
  /// again for the patch this process loaded. Once per process; nothing once
  /// the outcome is reported.
  void ReportLaunchResumed();

  // Update checking
  virtual bool ShouldAutoUpdate() = 0;
  virtual void StartUpdateThread() = 0;

  /// Tells the updater the app's protected files are readable (iOS posted
  /// UIApplicationProtectedDataDidBecomeAvailable, or the app entered the
  /// foreground). If it couldn't read its state earlier in this process, as
  /// on a launch before the device's first unlock, it reports that now.
  /// Cheap when there is nothing to report.
  virtual void ProtectedDataAvailable() {}

  /// Returns the currently running patch number, or 0 for the base release.
  virtual uintptr_t CurrentBootPatchNumber() { return 0; }

  /// Returns whether crash reporting is currently armed for this process.
  virtual bool IsCrashReportingEnabled() { return false; }

  /// Records an unhandled Dart exception or engine crash to the updater.
  /// `image_kinds` and `pc_offsets` must have at least `frame_count` entries
  /// when `frame_count > 0`.
  virtual void ReportCrash(int32_t exception_class_id,
                           uint8_t signal,
                           uint8_t frame_count,
                           const uint8_t* image_kinds,
                           const uint64_t* pc_offsets) {}

  // Singleton access
  static Updater& Instance();

  // Test support - allows injecting a mock implementation
  static void SetInstanceForTesting(std::unique_ptr<Updater> instance);
  static void ResetInstanceForTesting();

  /// Starts the launch state machine over: no reports, no update thread, no
  /// chosen boot patch, and no remembered `Init` outcome, so tests can verify
  /// start/success/failure calls on fresh Updater instances.
  static void ResetLaunchStateForTesting();

 protected:
  Updater() = default;

  // Subclass hooks — called by the public guarded methods above.
  virtual bool DoInit(const AppConfig& config) = 0;
  virtual void DoReportLaunchStart() = 0;
  virtual void DoReportLaunchSuccess() = 0;
  virtual void DoReportLaunchFailure() = 0;
  virtual void DoReportLaunchPaused() = 0;
  virtual void DoReportLaunchResumed() = 0;

 private:
  // Applies `event` to the launch state machine and performs the actions
  // its transition names: the forwards to the Rust updater under
  // `launch_mutex_`, then the update-thread start outside it.
  void HandleLaunchEvent(LaunchEvent event);

  // Leaves later engines the release, if a patch was chosen.
  static void ForgetBootPatch();

  // What `ChooseBootPatch` chose; unset until then.
  static std::mutex boot_patch_mutex_;
  static std::optional<BootPatch> boot_patch_;

  static std::unique_ptr<Updater> instance_;
  static std::mutex instance_mutex_;
  // Held while a transition is applied and its reports forwarded, so the
  // reports reach the Rust updater in the order of the transitions. Without
  // it, two engines running at once could forward one's success before the
  // other's resumed, leaving the breadcrumb armed after the launch
  // succeeded.
  static std::mutex launch_mutex_;

  // The launch state machine. Written only under `launch_mutex_`; read
  // without it for the no-op fast path and `IsInitialized`.
  static std::atomic<LaunchMachine> launch_machine_;
};

/// No-op implementation for unsupported platforms.
/// All methods are safe to call but do nothing.
class NoOpUpdater : public Updater {
 public:
  NoOpUpdater() = default;
  ~NoOpUpdater() override = default;

  bool DoInit(const AppConfig& config) override { return true; }
  void ValidateNextBootPatch() override {}
  std::string NextBootPatchPath() override { return ""; }
  std::string NextBootPatchAssetsDir() override { return ""; }
  void DoReportLaunchStart() override {}
  void DoReportLaunchSuccess() override {}
  void DoReportLaunchFailure() override {}
  void DoReportLaunchPaused() override {}
  void DoReportLaunchResumed() override {}
  bool ShouldAutoUpdate() override { return false; }
  void StartUpdateThread() override {}
};

#if SHOREBIRD_PLATFORM_SUPPORTED
/// Production implementation that wraps the Rust updater C API.
/// Only available on supported platforms (Android, iOS, macOS, Windows, Linux).
class RealUpdater : public Updater {
 public:
  RealUpdater() = default;
  ~RealUpdater() override = default;

  bool DoInit(const AppConfig& config) override;
  void ValidateNextBootPatch() override;
  std::string NextBootPatchPath() override;
  std::string NextBootPatchAssetsDir() override;
  void DoReportLaunchStart() override;
  void DoReportLaunchSuccess() override;
  void DoReportLaunchFailure() override;
  void DoReportLaunchPaused() override;
  void DoReportLaunchResumed() override;
  bool ShouldAutoUpdate() override;
  void StartUpdateThread() override;
  void ProtectedDataAvailable() override;
  uintptr_t CurrentBootPatchNumber() override;
  bool IsCrashReportingEnabled() override;
  void ReportCrash(int32_t exception_class_id,
                   uint8_t signal,
                   uint8_t frame_count,
                   const uint8_t* image_kinds,
                   const uint64_t* pc_offsets) override;
};
#endif  // SHOREBIRD_PLATFORM_SUPPORTED

struct CrashReport {
  int32_t exception_class_id = 0;
  uint8_t signal = 0;
  std::vector<uint8_t> image_kinds;
  std::vector<uint64_t> pc_offsets;
};

/// Mock implementation for testing.
/// Tracks call counts and can be queried to verify behavior.
class MockUpdater : public Updater {
 public:
  MockUpdater() = default;
  ~MockUpdater() override = default;

  bool DoInit(const AppConfig& config) override;
  void ValidateNextBootPatch() override;
  std::string NextBootPatchPath() override;
  std::string NextBootPatchAssetsDir() override;
  void DoReportLaunchStart() override;
  void DoReportLaunchSuccess() override;
  void DoReportLaunchFailure() override;
  void DoReportLaunchPaused() override;
  void DoReportLaunchResumed() override;
  bool ShouldAutoUpdate() override;
  void StartUpdateThread() override;
  uintptr_t CurrentBootPatchNumber() override;
  bool IsCrashReportingEnabled() override;
  void ReportCrash(int32_t exception_class_id,
                   uint8_t signal,
                   uint8_t frame_count,
                   const uint8_t* image_kinds,
                   const uint64_t* pc_offsets) override;

  // Test accessors
  int init_count() const { return init_count_; }
  int validate_count() const { return validate_count_; }
  int launch_start_count() const { return launch_start_count_; }
  int launch_success_count() const { return launch_success_count_; }
  int launch_failure_count() const { return launch_failure_count_; }
  int launch_paused_count() const { return launch_paused_count_; }
  int launch_resumed_count() const { return launch_resumed_count_; }
  int start_update_thread_count() const { return start_update_thread_count_; }
  const std::vector<CrashReport>& crash_reports() const {
    return crash_reports_;
  }
  const std::vector<std::string>& call_log() const { return call_log_; }

  // Last init parameters (for verification)
  const std::string& last_release_version() const {
    return last_release_version_;
  }
  const std::string& last_yaml_config() const { return last_yaml_config_; }
  const AppConfig& last_config() const { return last_config_; }

  // Test configuration
  void set_init_result(bool value) { init_result_ = value; }
  void set_should_auto_update(bool value) { should_auto_update_ = value; }
  void set_current_boot_patch_number(uintptr_t patch_number) {
    current_boot_patch_number_ = patch_number;
  }
  void set_crash_reporting_enabled(bool value) {
    crash_reporting_enabled_ = value;
  }
  void set_next_boot_patch_path(const std::string& path) {
    next_boot_patch_path_ = path;
  }
  void set_next_boot_patch_assets_dir(const std::string& dir) {
    next_boot_patch_assets_dir_ = dir;
  }

  // Reset all counters and logs
  void Reset();

 private:
  int init_count_ = 0;
  int validate_count_ = 0;
  int launch_start_count_ = 0;
  int launch_success_count_ = 0;
  int launch_failure_count_ = 0;
  int launch_paused_count_ = 0;
  int launch_resumed_count_ = 0;
  int start_update_thread_count_ = 0;
  bool init_result_ = true;
  bool should_auto_update_ = false;
  uintptr_t current_boot_patch_number_ = 0;
  bool crash_reporting_enabled_ = false;
  std::string next_boot_patch_path_;
  std::string next_boot_patch_assets_dir_;
  std::string last_release_version_;
  std::string last_yaml_config_;
  AppConfig last_config_;
  std::vector<CrashReport> crash_reports_;
  std::vector<std::string> call_log_;
};

}  // namespace shorebird
}  // namespace flutter

#endif  // FLUTTER_SHELL_COMMON_SHOREBIRD_UPDATER_H_
