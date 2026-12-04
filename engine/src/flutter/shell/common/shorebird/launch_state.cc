// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/shell/common/shorebird/launch_state.h"

namespace flutter {
namespace shorebird {

namespace {

struct Cell {
  LaunchState next;
  uint32_t actions;
};

using S = LaunchState;

// Short names so each row of the table fits on a line.
constexpr S kNot = S::kNotStarted;
constexpr S kLoad = S::kLoading;
constexpr S kPause = S::kPaused;
constexpr S kLaunch = S::kLaunching;
constexpr S kDone = S::kOutcomeReported;
constexpr S kPauseNS = S::kPausedNoStart;
constexpr S kLaunchNS = S::kLaunchingNoStart;
constexpr S kRunNSNP = S::kRunBeganNoStartNoPause;
constexpr S kRunNP = S::kRunBeganNoPause;
constexpr S kDoneNS = S::kOutcomeReportedNoStart;

constexpr uint32_t kFwdStart = kForwardStart;
constexpr uint32_t kFwdPause = kForwardPaused;
constexpr uint32_t kFwdResume = kForwardResumed;
constexpr uint32_t kFwdOk = kForwardSuccess;
constexpr uint32_t kFwdFail = kForwardFailure;

// The launch reports. Row: current state. Column: event, in LaunchEvent
// order. A cell that keeps the state with no forward is "already reported,
// stay": each report goes to the Rust updater at most once per process, and
// after an outcome only a start not yet reported still goes. The update
// thread is not in this table; NextLaunchState adds it for kRunSucceeded and
// kRunFailed in every state.
//
// clang-format off
constexpr Cell kTable[kLaunchStateCount][kLaunchEventCount] = {
//                  Configure       LaunchStart            LaunchFailed          ShellBuilt              RunBegin                RunSucceeded          RunFailed
/* NotStarted   */ {{kNot, 0},      {kLoad, kFwdStart},    {kDoneNS, kFwdFail},  {kPauseNS, kFwdPause},  {kRunNSNP, kFwdResume}, {kDoneNS, kFwdOk},    {kDoneNS, kFwdFail}},
/* Loading      */ {{kLoad, 0},     {kLoad, 0},            {kDone, kFwdFail},    {kPause, kFwdPause},    {kRunNP, kFwdResume},   {kDone, kFwdOk},      {kDone, kFwdFail}},
/* Paused       */ {{kPause, 0},    {kPause, 0},           {kDone, kFwdFail},    {kPause, 0},            {kLaunch, kFwdResume},  {kDone, kFwdOk},      {kDone, kFwdFail}},
/* Launching    */ {{kLaunch, 0},   {kLaunch, 0},          {kDone, kFwdFail},    {kLaunch, 0},           {kLaunch, 0},           {kDone, kFwdOk},      {kDone, kFwdFail}},
/* Outcome      */ {{kDone, 0},     {kDone, 0},            {kDone, 0},           {kDone, 0},             {kDone, 0},             {kDone, 0},           {kDone, 0}},
/* PausedNS     */ {{kPauseNS, 0},  {kPause, kFwdStart},   {kDoneNS, kFwdFail},  {kPauseNS, 0},          {kLaunchNS, kFwdResume},{kDoneNS, kFwdOk},    {kDoneNS, kFwdFail}},
/* LaunchingNS  */ {{kLaunchNS, 0}, {kLaunch, kFwdStart},  {kDoneNS, kFwdFail},  {kLaunchNS, 0},         {kLaunchNS, 0},         {kDoneNS, kFwdOk},    {kDoneNS, kFwdFail}},
/* RunNSNP      */ {{kRunNSNP, 0},  {kRunNP, kFwdStart},   {kDoneNS, kFwdFail},  {kLaunchNS, kFwdPause}, {kRunNSNP, 0},          {kDoneNS, kFwdOk},    {kDoneNS, kFwdFail}},
/* RunNP        */ {{kRunNP, 0},    {kRunNP, 0},           {kDone, kFwdFail},    {kLaunch, kFwdPause},   {kRunNP, 0},            {kDone, kFwdOk},      {kDone, kFwdFail}},
/* OutcomeNS    */ {{kDoneNS, 0},   {kDone, kFwdStart},    {kDoneNS, 0},         {kDoneNS, 0},           {kDoneNS, 0},           {kDoneNS, 0},         {kDoneNS, 0}},
};
// clang-format on

static_assert(static_cast<int>(LaunchState::kOutcomeReportedNoStart) + 1 ==
              kLaunchStateCount);
static_assert(static_cast<int>(LaunchEvent::kRunFailed) + 1 ==
              kLaunchEventCount);

}  // namespace

LaunchTransition NextLaunchState(const LaunchMachine& machine,
                                 LaunchEvent event) {
  const Cell& cell =
      kTable[static_cast<int>(machine.launch)][static_cast<int>(event)];
  LaunchTransition result;
  result.next = machine;
  result.next.launch = cell.next;
  result.actions = cell.actions;

  switch (event) {
    case LaunchEvent::kConfigure:
      result.next.configured = true;
      break;
    case LaunchEvent::kRunSucceeded:
    case LaunchEvent::kRunFailed:
      // Every run outcome may start the update thread, whatever the launch
      // reports did: a base-code boot after a patch failed to load is the
      // launch that most needs a replacement patch, and a failed run may be
      // followed by another engine or a long native session. An updater
      // that never configured can't check, and must not use up the one
      // start on behalf of an engine that later does.
      if (!machine.configured) {
        result.actions |= kUpdaterNotConfigured;
      } else if (!machine.update_thread_started) {
        result.next.update_thread_started = true;
        result.actions |= kStartUpdateThread;
      }
      break;
    case LaunchEvent::kLaunchStart:
    case LaunchEvent::kLaunchFailed:
    case LaunchEvent::kShellBuilt:
    case LaunchEvent::kRunBegin:
      break;
  }
  return result;
}

const char* LaunchStateName(LaunchState state) {
  switch (state) {
    case LaunchState::kNotStarted:
      return "NotStarted";
    case LaunchState::kLoading:
      return "Loading";
    case LaunchState::kPaused:
      return "Paused";
    case LaunchState::kLaunching:
      return "Launching";
    case LaunchState::kOutcomeReported:
      return "OutcomeReported";
    case LaunchState::kPausedNoStart:
      return "PausedNoStart";
    case LaunchState::kLaunchingNoStart:
      return "LaunchingNoStart";
    case LaunchState::kRunBeganNoStartNoPause:
      return "RunBeganNoStartNoPause";
    case LaunchState::kRunBeganNoPause:
      return "RunBeganNoPause";
    case LaunchState::kOutcomeReportedNoStart:
      return "OutcomeReportedNoStart";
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
