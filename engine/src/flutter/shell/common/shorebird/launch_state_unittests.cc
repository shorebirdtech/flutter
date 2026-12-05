// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/shell/common/shorebird/launch_state.h"

#include <deque>
#include <set>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "gtest/gtest.h"

namespace flutter {
namespace shorebird {
namespace testing {

namespace {

std::vector<LaunchState> AllStates() {
  std::vector<LaunchState> states;
  states.reserve(kLaunchStateCount);
  for (int i = 0; i < kLaunchStateCount; ++i) {
    states.push_back(static_cast<LaunchState>(i));
  }
  return states;
}

std::vector<LaunchEvent> AllEvents() {
  std::vector<LaunchEvent> events;
  events.reserve(kLaunchEventCount);
  for (int i = 0; i < kLaunchEventCount; ++i) {
    events.push_back(static_cast<LaunchEvent>(i));
  }
  return events;
}

std::string ActionsToString(uint32_t actions) {
  static const std::pair<uint32_t, const char*> kNames[] = {
      {kForwardStart, "start"},
      {kForwardPaused, "paused"},
      {kForwardResumed, "resumed"},
      {kForwardSuccess, "success"},
      {kForwardFailure, "failure"},
      {kStartUpdateThread, "thread"},
      {kUpdaterNotConfigured, "not-configured"},
  };
  std::string result;
  for (const auto& [bit, name] : kNames) {
    if (actions & bit) {
      result += result.empty() ? "" : " ";
      result += name;
    }
  }
  return result.empty() ? "-" : result;
}

// The six once-per-process guards the machine replaced, as they were in
// updater.cc, reduced to plain bools. The reference the machine must match.
struct GuardModel {
  bool launch_started = false;
  bool launch_completed = false;
  bool launch_paused = false;
  bool launch_resumed = false;
  bool initialized = false;
  bool update_thread_started = false;

  auto Tie() const {
    return std::tie(launch_started, launch_completed, launch_paused,
                    launch_resumed, initialized, update_thread_started);
  }
  bool operator<(const GuardModel& other) const { return Tie() < other.Tie(); }

  uint32_t MaybeStartUpdateThread() {
    if (!initialized) {
      return kUpdaterNotConfigured;
    }
    if (update_thread_started) {
      return kNoAction;
    }
    update_thread_started = true;
    return kStartUpdateThread;
  }

  uint32_t Apply(LaunchEvent event) {
    switch (event) {
      case LaunchEvent::kConfigure:
        initialized = true;
        return kNoAction;
      case LaunchEvent::kLaunchStart:
        if (launch_started) {
          return kNoAction;
        }
        launch_started = true;
        return kForwardStart;
      case LaunchEvent::kRunSucceeded: {
        uint32_t actions = kNoAction;
        if (!launch_completed) {
          launch_completed = true;
          actions |= kForwardSuccess;
        }
        return actions | MaybeStartUpdateThread();
      }
      case LaunchEvent::kLaunchFailed:
        if (launch_completed) {
          return kNoAction;
        }
        launch_completed = true;
        return kForwardFailure;
      case LaunchEvent::kRunFailed:
        return Apply(LaunchEvent::kLaunchFailed) | MaybeStartUpdateThread();
      case LaunchEvent::kShellBuilt:
        if (launch_paused) {
          return kNoAction;
        }
        launch_paused = true;
        return launch_completed ? kNoAction : kForwardPaused;
      case LaunchEvent::kRunBegin:
        if (launch_resumed) {
          return kNoAction;
        }
        launch_resumed = true;
        return launch_completed ? kNoAction : kForwardResumed;
    }
    return kNoAction;
  }
};

struct MachineLess {
  bool operator()(const LaunchMachine& a, const LaunchMachine& b) const {
    return std::make_tuple(a.launch, a.configured, a.update_thread_started) <
           std::make_tuple(b.launch, b.configured, b.update_thread_started);
  }
};

// Every machine state reachable from a fresh process.
std::vector<LaunchMachine> ReachableMachines() {
  std::set<LaunchMachine, MachineLess> seen = {LaunchMachine{}};
  std::deque<LaunchMachine> queue = {LaunchMachine{}};
  while (!queue.empty()) {
    LaunchMachine machine = queue.front();
    queue.pop_front();
    for (LaunchEvent event : AllEvents()) {
      LaunchMachine next = NextLaunchState(machine, event).next;
      if (seen.insert(next).second) {
        queue.push_back(next);
      }
    }
  }
  return {seen.begin(), seen.end()};
}

}  // namespace

// The launch reports, for every (state, event) pair. A change to the
// machine's behavior shows up here as a changed row. The update-thread
// column is the same in every launch state, so this table holds it fixed
// (configured, no thread yet) and UpdateThreadTable covers it.
TEST(LaunchStateTest, GoldenTable) {
  std::string table;
  for (LaunchState state : AllStates()) {
    for (LaunchEvent event : AllEvents()) {
      LaunchMachine machine;
      machine.launch = state;
      machine.configured = true;
      LaunchTransition transition = NextLaunchState(machine, event);
      table += std::string(LaunchStateName(state)) + " + " +
               LaunchEventName(event) + " -> " +
               LaunchStateName(transition.next.launch) + " [" +
               ActionsToString(transition.actions) + "]\n";
    }
  }
  EXPECT_EQ(table,
            // The engine's path.
            "NotStarted + Configure -> NotStarted [-]\n"
            "NotStarted + LaunchStart -> Loading [start]\n"
            "NotStarted + LaunchFailed -> OutcomeReportedNoStart [failure]\n"
            "NotStarted + ShellBuilt -> PausedNoStart [paused]\n"
            "NotStarted + RunBegin -> RunBeganNoStartNoPause [resumed]\n"
            "NotStarted + RunSucceeded -> OutcomeReportedNoStart "
            "[success thread]\n"
            "NotStarted + RunFailed -> OutcomeReportedNoStart "
            "[failure thread]\n"
            "Loading + Configure -> Loading [-]\n"
            "Loading + LaunchStart -> Loading [-]\n"
            "Loading + LaunchFailed -> OutcomeReported [failure]\n"
            "Loading + ShellBuilt -> Paused [paused]\n"
            "Loading + RunBegin -> RunBeganNoPause [resumed]\n"
            "Loading + RunSucceeded -> OutcomeReported [success thread]\n"
            "Loading + RunFailed -> OutcomeReported [failure thread]\n"
            "Paused + Configure -> Paused [-]\n"
            "Paused + LaunchStart -> Paused [-]\n"
            "Paused + LaunchFailed -> OutcomeReported [failure]\n"
            "Paused + ShellBuilt -> Paused [-]\n"
            "Paused + RunBegin -> Launching [resumed]\n"
            "Paused + RunSucceeded -> OutcomeReported [success thread]\n"
            "Paused + RunFailed -> OutcomeReported [failure thread]\n"
            "Launching + Configure -> Launching [-]\n"
            "Launching + LaunchStart -> Launching [-]\n"
            "Launching + LaunchFailed -> OutcomeReported [failure]\n"
            "Launching + ShellBuilt -> Launching [-]\n"
            "Launching + RunBegin -> Launching [-]\n"
            "Launching + RunSucceeded -> OutcomeReported [success thread]\n"
            "Launching + RunFailed -> OutcomeReported [failure thread]\n"
            "OutcomeReported + Configure -> OutcomeReported [-]\n"
            "OutcomeReported + LaunchStart -> OutcomeReported [-]\n"
            "OutcomeReported + LaunchFailed -> OutcomeReported [-]\n"
            "OutcomeReported + ShellBuilt -> OutcomeReported [-]\n"
            "OutcomeReported + RunBegin -> OutcomeReported [-]\n"
            "OutcomeReported + RunSucceeded -> OutcomeReported [thread]\n"
            "OutcomeReported + RunFailed -> OutcomeReported [thread]\n"
            // Off the engine's path: no launch start, or no Shell build
            // before the run.
            "PausedNoStart + Configure -> PausedNoStart [-]\n"
            "PausedNoStart + LaunchStart -> Paused [start]\n"
            "PausedNoStart + LaunchFailed -> OutcomeReportedNoStart "
            "[failure]\n"
            "PausedNoStart + ShellBuilt -> PausedNoStart [-]\n"
            "PausedNoStart + RunBegin -> LaunchingNoStart [resumed]\n"
            "PausedNoStart + RunSucceeded -> OutcomeReportedNoStart "
            "[success thread]\n"
            "PausedNoStart + RunFailed -> OutcomeReportedNoStart "
            "[failure thread]\n"
            "LaunchingNoStart + Configure -> LaunchingNoStart [-]\n"
            "LaunchingNoStart + LaunchStart -> Launching [start]\n"
            "LaunchingNoStart + LaunchFailed -> OutcomeReportedNoStart "
            "[failure]\n"
            "LaunchingNoStart + ShellBuilt -> LaunchingNoStart [-]\n"
            "LaunchingNoStart + RunBegin -> LaunchingNoStart [-]\n"
            "LaunchingNoStart + RunSucceeded -> OutcomeReportedNoStart "
            "[success thread]\n"
            "LaunchingNoStart + RunFailed -> OutcomeReportedNoStart "
            "[failure thread]\n"
            "RunBeganNoStartNoPause + Configure -> RunBeganNoStartNoPause "
            "[-]\n"
            "RunBeganNoStartNoPause + LaunchStart -> RunBeganNoPause "
            "[start]\n"
            "RunBeganNoStartNoPause + LaunchFailed -> OutcomeReportedNoStart "
            "[failure]\n"
            "RunBeganNoStartNoPause + ShellBuilt -> LaunchingNoStart "
            "[paused]\n"
            "RunBeganNoStartNoPause + RunBegin -> RunBeganNoStartNoPause "
            "[-]\n"
            "RunBeganNoStartNoPause + RunSucceeded -> OutcomeReportedNoStart "
            "[success thread]\n"
            "RunBeganNoStartNoPause + RunFailed -> OutcomeReportedNoStart "
            "[failure thread]\n"
            "RunBeganNoPause + Configure -> RunBeganNoPause [-]\n"
            "RunBeganNoPause + LaunchStart -> RunBeganNoPause [-]\n"
            "RunBeganNoPause + LaunchFailed -> OutcomeReported [failure]\n"
            "RunBeganNoPause + ShellBuilt -> Launching [paused]\n"
            "RunBeganNoPause + RunBegin -> RunBeganNoPause [-]\n"
            "RunBeganNoPause + RunSucceeded -> OutcomeReported "
            "[success thread]\n"
            "RunBeganNoPause + RunFailed -> OutcomeReported [failure thread]\n"
            "OutcomeReportedNoStart + Configure -> OutcomeReportedNoStart "
            "[-]\n"
            "OutcomeReportedNoStart + LaunchStart -> OutcomeReported "
            "[start]\n"
            "OutcomeReportedNoStart + LaunchFailed -> OutcomeReportedNoStart "
            "[-]\n"
            "OutcomeReportedNoStart + ShellBuilt -> OutcomeReportedNoStart "
            "[-]\n"
            "OutcomeReportedNoStart + RunBegin -> OutcomeReportedNoStart "
            "[-]\n"
            "OutcomeReportedNoStart + RunSucceeded -> OutcomeReportedNoStart "
            "[thread]\n"
            "OutcomeReportedNoStart + RunFailed -> OutcomeReportedNoStart "
            "[thread]\n");
}

// The `Init` and update-thread latches, for every event. Only the run
// outcomes touch the thread, and only Configure touches `configured`.
TEST(LaunchStateTest, UpdateThreadTable) {
  struct Phase {
    const char* name;
    bool configured;
    bool update_thread_started;
  };
  const Phase kPhases[] = {
      {"Unconfigured", false, false},
      {"Configured", true, false},
      {"ThreadStarted", true, true},
  };
  std::string table;
  for (const Phase& phase : kPhases) {
    for (LaunchEvent event : AllEvents()) {
      // The thread column doesn't depend on the launch state; check that,
      // then print it from one of them.
      uint32_t thread_actions = 0;
      LaunchMachine after;
      for (LaunchState state : AllStates()) {
        LaunchMachine machine;
        machine.launch = state;
        machine.configured = phase.configured;
        machine.update_thread_started = phase.update_thread_started;
        LaunchTransition transition = NextLaunchState(machine, event);
        uint32_t actions =
            transition.actions & (kStartUpdateThread | kUpdaterNotConfigured);
        if (state == LaunchState::kNotStarted) {
          thread_actions = actions;
          after = transition.next;
        }
        EXPECT_EQ(actions, thread_actions) << LaunchStateName(state);
        EXPECT_EQ(transition.next.configured, after.configured);
        EXPECT_EQ(transition.next.update_thread_started,
                  after.update_thread_started);
      }
      table += std::string(phase.name) + " + " + LaunchEventName(event) +
               " -> " +
               (after.update_thread_started
                    ? "ThreadStarted"
                    : (after.configured ? "Configured" : "Unconfigured")) +
               " [" + ActionsToString(thread_actions) + "]\n";
    }
  }
  EXPECT_EQ(table,
            "Unconfigured + Configure -> Configured [-]\n"
            "Unconfigured + LaunchStart -> Unconfigured [-]\n"
            "Unconfigured + LaunchFailed -> Unconfigured [-]\n"
            "Unconfigured + ShellBuilt -> Unconfigured [-]\n"
            "Unconfigured + RunBegin -> Unconfigured [-]\n"
            "Unconfigured + RunSucceeded -> Unconfigured [not-configured]\n"
            "Unconfigured + RunFailed -> Unconfigured [not-configured]\n"
            "Configured + Configure -> Configured [-]\n"
            "Configured + LaunchStart -> Configured [-]\n"
            "Configured + LaunchFailed -> Configured [-]\n"
            "Configured + ShellBuilt -> Configured [-]\n"
            "Configured + RunBegin -> Configured [-]\n"
            "Configured + RunSucceeded -> ThreadStarted [thread]\n"
            "Configured + RunFailed -> ThreadStarted [thread]\n"
            "ThreadStarted + Configure -> ThreadStarted [-]\n"
            "ThreadStarted + LaunchStart -> ThreadStarted [-]\n"
            "ThreadStarted + LaunchFailed -> ThreadStarted [-]\n"
            "ThreadStarted + ShellBuilt -> ThreadStarted [-]\n"
            "ThreadStarted + RunBegin -> ThreadStarted [-]\n"
            "ThreadStarted + RunSucceeded -> ThreadStarted [-]\n"
            "ThreadStarted + RunFailed -> ThreadStarted [-]\n");
}

// The machine does exactly what the six guards it replaced did, for every
// order of events, not just the ones tried here: walks every (machine,
// guards) pair reachable from a fresh process and checks that each event
// does the same thing to both. Both have finitely many states, so this
// covers every sequence of any length.
TEST(LaunchStateTest, MatchesTheGuardsItReplaced) {
  using Pair = std::pair<LaunchMachine, GuardModel>;
  struct PairLess {
    bool operator()(const Pair& a, const Pair& b) const {
      if (MachineLess()(a.first, b.first)) {
        return true;
      }
      if (MachineLess()(b.first, a.first)) {
        return false;
      }
      return a.second < b.second;
    }
  };
  std::set<Pair, PairLess> seen = {Pair()};
  std::deque<Pair> queue = {Pair()};
  while (!queue.empty()) {
    Pair pair = queue.front();
    queue.pop_front();
    for (LaunchEvent event : AllEvents()) {
      LaunchTransition transition = NextLaunchState(pair.first, event);
      GuardModel guards = pair.second;
      uint32_t expected = guards.Apply(event);
      ASSERT_EQ(ActionsToString(transition.actions), ActionsToString(expected))
          << LaunchStateName(pair.first.launch) << " + "
          << LaunchEventName(event);
      Pair next = {transition.next, guards};
      if (seen.insert(next).second) {
        queue.push_back(next);
      }
    }
  }
  // 10 launch states, unconfigured or configured, and the two outcome
  // states once the thread has started (only an outcome starts it).
  std::set<LaunchMachine, MachineLess> machines;
  for (const Pair& pair : seen) {
    machines.insert(pair.first);
  }
  EXPECT_EQ(machines.size(), 2u * kLaunchStateCount + 2u);
}

// No state is redundant: any two reachable states differ in what some
// sequence of events forwards. So the off-path states the design's table
// leaves out are distinctions the guards made, not ones this adds.
TEST(LaunchStateTest, EveryStateIsNeeded) {
  std::vector<LaunchMachine> machines = ReachableMachines();
  for (size_t i = 0; i < machines.size(); ++i) {
    for (size_t j = i + 1; j < machines.size(); ++j) {
      using Pair = std::pair<LaunchMachine, LaunchMachine>;
      auto less = [](const Pair& a, const Pair& b) {
        MachineLess m;
        if (m(a.first, b.first)) {
          return true;
        }
        if (m(b.first, a.first)) {
          return false;
        }
        return m(a.second, b.second);
      };
      std::set<Pair, decltype(less)> seen(less);
      std::deque<Pair> queue = {{machines[i], machines[j]}};
      seen.insert(queue.front());
      bool distinguished = false;
      while (!queue.empty() && !distinguished) {
        Pair pair = queue.front();
        queue.pop_front();
        for (LaunchEvent event : AllEvents()) {
          LaunchTransition a = NextLaunchState(pair.first, event);
          LaunchTransition b = NextLaunchState(pair.second, event);
          if (a.actions != b.actions) {
            distinguished = true;
            break;
          }
          Pair next = {a.next, b.next};
          if (seen.insert(next).second) {
            queue.push_back(next);
          }
        }
      }
      EXPECT_TRUE(distinguished)
          << LaunchStateName(machines[i].launch) << " vs "
          << LaunchStateName(machines[j].launch);
    }
  }
}

// `Updater` skips the lock when the state it read says an event has nothing
// to do. That is only safe if the event still has nothing to do in every
// state the machine could have moved on to since.
TEST(LaunchStateTest, NothingToDoStaysNothingToDo) {
  for (const LaunchMachine& start : ReachableMachines()) {
    for (LaunchEvent event : AllEvents()) {
      LaunchTransition here = NextLaunchState(start, event);
      if (here.actions != kNoAction || here.next != start) {
        continue;
      }
      std::set<LaunchMachine, MachineLess> seen = {start};
      std::deque<LaunchMachine> queue = {start};
      while (!queue.empty()) {
        LaunchMachine machine = queue.front();
        queue.pop_front();
        LaunchTransition later = NextLaunchState(machine, event);
        EXPECT_EQ(later.actions, kNoAction)
            << LaunchStateName(start.launch) << " -> "
            << LaunchStateName(machine.launch) << " + "
            << LaunchEventName(event);
        EXPECT_TRUE(later.next == machine);
        for (LaunchEvent other : AllEvents()) {
          LaunchMachine next = NextLaunchState(machine, other).next;
          if (seen.insert(next).second) {
            queue.push_back(next);
          }
        }
      }
    }
  }
}

}  // namespace testing
}  // namespace shorebird
}  // namespace flutter
