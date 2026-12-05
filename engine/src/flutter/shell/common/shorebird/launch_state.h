// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef FLUTTER_SHELL_COMMON_SHOREBIRD_LAUNCH_STATE_H_
#define FLUTTER_SHELL_COMMON_SHOREBIRD_LAUNCH_STATE_H_

#include <atomic>
#include <cstdint>

namespace flutter {
namespace shorebird {

/// Where this process is in its launch, as far as the launch reports to the
/// Rust updater go. One per process, held by `Updater`.
///
/// The first five are the path the engine takes. The rest are reached only
/// out of that order: a build with no launch start (`DART_SNAPSHOT_STATIC_LINK`
/// builds report none), or calls made directly, as tests do. Each report is
/// forwarded at most once per process, so a state is the set of reports
/// already forwarded, and every one of these behaves differently from the
/// others for some later event.
enum class LaunchState : uint8_t {
  /// Nothing reported yet.
  kNotStarted,
  /// Launch start reported: the patch is armed while its snapshot is
  /// resolved and loaded.
  kLoading,
  /// The Shell is built and the breadcrumb cleared. An add-to-app engine may
  /// stay here for the life of the process, never run.
  kPaused,
  /// `Engine::Run` began: the patch is armed again while the root isolate
  /// launches.
  kLaunching,
  /// An outcome (success or failure) is reported. Nothing further is
  /// forwarded except the update-thread start.
  kOutcomeReported,

  // Off the engine's path: no launch start was reported first, or the Shell
  // was not reported built before `Engine::Run` began.

  /// Shell built with no launch start.
  kPausedNoStart,
  /// `Engine::Run` began with no launch start.
  kLaunchingNoStart,
  /// `Engine::Run` began before any start or Shell build was reported.
  kRunBeganNoStartNoPause,
  /// `Engine::Run` began after the start but before the Shell build was
  /// reported.
  kRunBeganNoPause,
  /// An outcome is reported with no launch start; a start may still be
  /// forwarded.
  kOutcomeReportedNoStart,
};

inline constexpr int kLaunchStateCount = 10;

/// What happened, one per public `Updater` report (plus `Init` succeeding).
enum class LaunchEvent : uint8_t {
  /// `Init` succeeded (`ConfigureShorebird`).
  kConfigure,
  /// `ReportLaunchStart`: `IsolateSnapshotFromSettings`, or just before a
  /// patch load failure is reported.
  kLaunchStart,
  /// `ReportLaunchFailure`: the patch failed to load, or the Shell was built
  /// with no VM.
  kLaunchFailed,
  /// `ReportLaunchPaused`: the Shell is built.
  kShellBuilt,
  /// `ReportLaunchResumed`: `Shell::RunEngine`, before `Engine::Run`.
  kRunBegin,
  /// `ReportLaunchSuccess`: `Engine::Run` launched the root isolate.
  kRunSucceeded,
  /// `ReportRunFailure`: `Engine::Run` failed.
  kRunFailed,
};

inline constexpr int kLaunchEventCount = 7;

/// What a transition does, as bits. `Updater` performs them in this order:
/// the forwards (each a call into the Rust updater), then the update thread.
enum LaunchAction : uint32_t {
  kNoAction = 0,
  kForwardStart = 1 << 0,
  kForwardPaused = 1 << 1,
  kForwardResumed = 1 << 2,
  kForwardSuccess = 1 << 3,
  kForwardFailure = 1 << 4,
  /// Start the update thread (if auto-update is on): the process is
  /// configured and no thread has started.
  kStartUpdateThread = 1 << 5,
  /// The event would start the update thread, but no `Init` has succeeded.
  kUpdaterNotConfigured = 1 << 6,
};

/// The whole per-process machine. `configured` and `update_thread_started`
/// are latches beside `launch`, not part of it: the launch reports advance
/// whether or not `Init` succeeded, and the thread starts at most once
/// whatever the launch did.
struct alignas(4) LaunchMachine {
  LaunchState launch = LaunchState::kNotStarted;
  /// Some `Init` in this process succeeded.
  bool configured = false;
  /// The update thread was started (or auto-update was asked and was off).
  bool update_thread_started = false;

  bool operator==(const LaunchMachine& other) const {
    return launch == other.launch && configured == other.configured &&
           update_thread_started == other.update_thread_started;
  }
  bool operator!=(const LaunchMachine& other) const {
    return !(*this == other);
  }
};

// The Updater keeps one in a std::atomic and reads it without its lock, so the
// atomic must not hide a lock of its own.
static_assert(std::atomic<LaunchMachine>::is_always_lock_free);

struct LaunchTransition {
  LaunchMachine next;
  uint32_t actions = kNoAction;
};

/// The machine's transition function. Pure: no I/O, no globals. Every
/// (state, event) pair is defined; a pair with nothing to do returns the
/// same state and no actions.
LaunchTransition NextLaunchState(const LaunchMachine& machine,
                                 LaunchEvent event);

const char* LaunchStateName(LaunchState state);
const char* LaunchEventName(LaunchEvent event);

}  // namespace shorebird
}  // namespace flutter

#endif  // FLUTTER_SHELL_COMMON_SHOREBIRD_LAUNCH_STATE_H_
