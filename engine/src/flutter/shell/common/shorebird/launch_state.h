// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef FLUTTER_SHELL_COMMON_SHOREBIRD_LAUNCH_STATE_H_
#define FLUTTER_SHELL_COMMON_SHOREBIRD_LAUNCH_STATE_H_

#include <atomic>
#include <cstdint>

namespace flutter {
namespace shorebird {

/// How far this process's launch has got, as far as the launch reports to
/// the Rust updater go. The engine's path, one report forwarded per step:
///
///   NotStarted --LaunchStart--> Loading --ShellBuilt--> Paused
///                (start)                   (paused)       |
///                                                         | RunBegin
///                                                         v (resumed)
///   Done <--RunSucceeded (success) or RunFailed (failure)-- Launching
///
/// Any outcome goes to Done from whatever phase the launch is in, not only
/// from Launching: LaunchFailed (a patch that won't load, or no VM) forwards
/// failure, RunSucceeded success, RunFailed failure. An add-to-app engine that
/// is built and never run stays in Paused for the life of the process; building
/// it started the update thread, so it still checks for updates.
///
/// Each report is forwarded at most once per process, and none after Done
/// but a start not yet forwarded. Off the engine's path (a build that reports
/// no start, `DART_SNAPSHOT_STATIC_LINK`; tests calling reports directly), a
/// phase can be reached with an earlier report never forwarded, so
/// `LaunchMachine` keeps which of those were.
enum class LaunchPhase : uint8_t {
  /// Nothing reported yet.
  kNotStarted,
  /// Launch start forwarded: the patch is armed while its snapshot is
  /// resolved and loaded.
  kLoading,
  /// The Shell is built and the breadcrumb cleared.
  kPaused,
  /// `Engine::Run` began (resumed forwarded): the patch is armed again while
  /// the root isolate launches.
  kLaunching,
  /// An outcome (success or failure) is forwarded.
  kDone,
};

/// The reports a phase doesn't imply were forwarded, as bits of
/// `LaunchMachine::forwarded`. (Resumed is forwarded once the phase is
/// Launching, and an outcome exactly when it is Done.) The rules rely on the
/// phases that do imply one: Loading means start was forwarded, Paused that
/// paused was; launch_state_unittests.cc checks every reachable state.
enum LaunchReport : uint8_t {
  kStartForwarded = 1 << 0,
  /// Kept only before Done: after the outcome, paused is never forwarded.
  kPausedForwarded = 1 << 1,
};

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

/// The whole per-process machine: the launch's phase, the reports forwarded
/// on the way, and two latches beside them. `configured` and
/// `update_thread_started` are not part of the launch: the launch reports
/// advance whether or not `Init` succeeded, and the thread starts at most once
/// whatever the launch did.
struct alignas(4) LaunchMachine {
  LaunchPhase phase = LaunchPhase::kNotStarted;
  /// `LaunchReport` bits.
  uint8_t forwarded = 0;
  /// Some `Init` in this process succeeded.
  bool configured = false;
  /// The update thread was started (or auto-update was asked and was off).
  bool update_thread_started = false;

  bool Forwarded(LaunchReport report) const {
    return (forwarded & report) != 0;
  }

  bool operator==(const LaunchMachine& other) const {
    return phase == other.phase && forwarded == other.forwarded &&
           configured == other.configured &&
           update_thread_started == other.update_thread_started;
  }
  bool operator!=(const LaunchMachine& other) const {
    return !(*this == other);
  }
};

// The Updater keeps one in a std::atomic and reads it without its lock, so the
// atomic must not hide a lock of its own.
static_assert(sizeof(LaunchMachine) == 4);
static_assert(std::atomic<LaunchMachine>::is_always_lock_free);

struct LaunchTransition {
  LaunchMachine next;
  uint32_t actions = kNoAction;
};

/// The machine's transition function. Pure: no I/O, no globals. Every
/// (machine, event) pair is defined; a pair with nothing to do returns the
/// same machine and no actions.
LaunchTransition NextLaunchState(const LaunchMachine& machine,
                                 LaunchEvent event);

const char* LaunchPhaseName(LaunchPhase phase);
const char* LaunchEventName(LaunchEvent event);

}  // namespace shorebird
}  // namespace flutter

#endif  // FLUTTER_SHELL_COMMON_SHOREBIRD_LAUNCH_STATE_H_
