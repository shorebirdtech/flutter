// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/shell/common/shorebird/launch_state.h"

namespace flutter {
namespace shorebird {

namespace {

using Phase = LaunchPhase;

// The report was already forwarded, or the launch has its outcome: stay, and
// forward nothing.
LaunchTransition AlreadyReported(const LaunchMachine& machine) {
  return {machine, kNoAction};
}

// Moves to `phase`, forwarding `forward`.
LaunchTransition MoveTo(const LaunchMachine& machine,
                        Phase phase,
                        uint32_t forward) {
  LaunchMachine next = machine;
  next.phase = phase;
  return {next, forward};
}

// Moves to `phase`, forwarding `report` (as `forward`), unless it was
// already forwarded.
LaunchTransition ForwardOnce(const LaunchMachine& machine,
                             Phase phase,
                             LaunchReport report,
                             uint32_t forward) {
  if (machine.Forwarded(report)) {
    return AlreadyReported(machine);
  }
  LaunchTransition result = MoveTo(machine, phase, forward);
  result.next.forwarded |= report;
  return result;
}

// Forwards the outcome, unless one was. After it only a start not yet
// forwarded still goes, so that is the only report kept.
LaunchTransition ForwardOutcome(const LaunchMachine& machine,
                                uint32_t forward) {
  if (machine.phase == Phase::kDone) {
    return AlreadyReported(machine);
  }
  LaunchTransition result = MoveTo(machine, Phase::kDone, forward);
  result.next.forwarded &= kStartForwarded;
  return result;
}

// The launch reports: what each event does in each phase.
LaunchTransition NextLaunchReports(const LaunchMachine& machine,
                                   LaunchEvent event) {
  const Phase phase = machine.phase;
  switch (event) {
    case LaunchEvent::kConfigure:
      // Only the `configured` latch, below.
      return AlreadyReported(machine);

    case LaunchEvent::kLaunchStart:
      // NotStarted -> Loading, forward start. In a later phase reached with
      // no start forwarded (off the engine's path), forward it now and stay,
      // even after the outcome. Otherwise it was already reported.
      return ForwardOnce(machine,
                         phase == Phase::kNotStarted ? Phase::kLoading : phase,
                         kStartForwarded, kForwardStart);

    case LaunchEvent::kShellBuilt:
      // NotStarted or Loading -> Paused, forward paused. In Launching (a run
      // began before any Shell was reported built) forward it and stay.
      if (phase == Phase::kDone) {
        return AlreadyReported(machine);
      }
      return ForwardOnce(
          machine,
          phase == Phase::kLaunching ? Phase::kLaunching : Phase::kPaused,
          kPausedForwarded, kForwardPaused);

    case LaunchEvent::kRunBegin:
      // Any phase before Launching -> Launching, forward resumed.
      if (phase == Phase::kLaunching || phase == Phase::kDone) {
        return AlreadyReported(machine);
      }
      return MoveTo(machine, Phase::kLaunching, kForwardResumed);

    case LaunchEvent::kRunSucceeded:
      // Any phase before Done -> Done, forward success.
      return ForwardOutcome(machine, kForwardSuccess);

    case LaunchEvent::kLaunchFailed:
    case LaunchEvent::kRunFailed:
      // Any phase before Done -> Done, forward failure.
      return ForwardOutcome(machine, kForwardFailure);
  }
  return AlreadyReported(machine);
}

}  // namespace

LaunchTransition NextLaunchState(const LaunchMachine& machine,
                                 LaunchEvent event) {
  LaunchTransition result = NextLaunchReports(machine, event);

  switch (event) {
    case LaunchEvent::kConfigure:
      result.next.configured = true;
      break;
    case LaunchEvent::kShellBuilt:
    case LaunchEvent::kRunSucceeded:
    case LaunchEvent::kRunFailed:
      // A built Shell starts the update thread, so an add-to-app engine that
      // is built and never run still checks for updates. Run outcomes start
      // it if no Shell did (the updater configured after it was built). All
      // three do so whatever the launch reports did: a base-code boot after a
      // patch failed to load is the launch that most needs a replacement
      // patch. An updater that never configured can't check, and must not use
      // up the one start on behalf of an engine that later does.
      if (!machine.configured) {
        result.actions |= kUpdaterNotConfigured;
      } else if (!machine.update_thread_started) {
        result.next.update_thread_started = true;
        result.actions |= kStartUpdateThread;
      }
      break;
    case LaunchEvent::kLaunchStart:
    case LaunchEvent::kLaunchFailed:
    case LaunchEvent::kRunBegin:
      break;
  }
  return result;
}

const char* LaunchPhaseName(LaunchPhase phase) {
  switch (phase) {
    case LaunchPhase::kNotStarted:
      return "NotStarted";
    case LaunchPhase::kLoading:
      return "Loading";
    case LaunchPhase::kPaused:
      return "Paused";
    case LaunchPhase::kLaunching:
      return "Launching";
    case LaunchPhase::kDone:
      return "Done";
  }
  return "?";
}

const char* LaunchEventName(LaunchEvent event) {
  switch (event) {
    case LaunchEvent::kConfigure:
      return "Configure";
    case LaunchEvent::kLaunchStart:
      return "LaunchStart";
    case LaunchEvent::kLaunchFailed:
      return "LaunchFailed";
    case LaunchEvent::kShellBuilt:
      return "ShellBuilt";
    case LaunchEvent::kRunBegin:
      return "RunBegin";
    case LaunchEvent::kRunSucceeded:
      return "RunSucceeded";
    case LaunchEvent::kRunFailed:
      return "RunFailed";
  }
  return "?";
}

}  // namespace shorebird
}  // namespace flutter
