// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/shell/common/shorebird/updater.h"

#include <algorithm>
#include <array>
#include <cstdio>

#include "gtest/gtest.h"

namespace flutter {
namespace shorebird {
namespace testing {

class UpdaterTest : public ::testing::Test {
 protected:
  void SetUp() override {
    // Install a mock for each test and reset the once-per-process guards
    // so each test starts with a clean slate.
    auto mock = std::make_unique<MockUpdater>();
    mock_ = mock.get();
    Updater::SetInstanceForTesting(std::move(mock));
    Updater::ResetLaunchStateForTesting();
  }

  void TearDown() override {
    mock_ = nullptr;
    Updater::ResetInstanceForTesting();
    Updater::ResetLaunchStateForTesting();
  }

  MockUpdater* mock_ = nullptr;
};

// ReportLaunchStart is guarded to run at most once per process.
// The second call should be silently ignored.
TEST_F(UpdaterTest, ReportLaunchStartOnlyCallsOnce) {
  EXPECT_EQ(mock_->launch_start_count(), 0);

  Updater::Instance().ReportLaunchStart();
  EXPECT_EQ(mock_->launch_start_count(), 1);

  // Second call is a no-op due to the once-per-process guard.
  Updater::Instance().ReportLaunchStart();
  EXPECT_EQ(mock_->launch_start_count(), 1);
}

TEST_F(UpdaterTest, ReportLaunchSuccessOnlyCallsOnce) {
  EXPECT_EQ(mock_->launch_success_count(), 0);

  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(mock_->launch_success_count(), 1);

  // Second call is a no-op.
  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(mock_->launch_success_count(), 1);
}

TEST_F(UpdaterTest, ReportLaunchFailureOnlyCallsOnce) {
  EXPECT_EQ(mock_->launch_failure_count(), 0);

  Updater::Instance().ReportLaunchFailure();
  EXPECT_EQ(mock_->launch_failure_count(), 1);

  // Second call is a no-op.
  Updater::Instance().ReportLaunchFailure();
  EXPECT_EQ(mock_->launch_failure_count(), 1);
}

TEST_F(UpdaterTest, MockUpdaterTracksShouldAutoUpdate) {
  mock_->set_should_auto_update(false);
  EXPECT_FALSE(Updater::Instance().ShouldAutoUpdate());

  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().ShouldAutoUpdate());
}

TEST_F(UpdaterTest, MockUpdaterTracksStartUpdateThreadCalls) {
  EXPECT_EQ(mock_->start_update_thread_count(), 0);

  Updater::Instance().StartUpdateThread();
  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

TEST_F(UpdaterTest, MockUpdaterCallLogRecordsSequence) {
  EXPECT_TRUE(mock_->call_log().empty());

  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ShouldAutoUpdate();
  Updater::Instance().ReportLaunchSuccess();

  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 3u);
  EXPECT_EQ(log[0], "ReportLaunchStart");
  EXPECT_EQ(log[1], "ShouldAutoUpdate");
  EXPECT_EQ(log[2], "ReportLaunchSuccess");
}

TEST_F(UpdaterTest, MockUpdaterTracksNextBootPatchAssetsDirSeparately) {
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");

  EXPECT_EQ(Updater::Instance().NextBootPatchPath(), "/patches/1/dlc.vmcode");
  EXPECT_EQ(Updater::Instance().NextBootPatchAssetsDir(), "/patches/1/assets");

  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 2u);
  EXPECT_EQ(log[0], "NextBootPatchPath");
  EXPECT_EQ(log[1], "NextBootPatchAssetsDir");

  mock_->Reset();
  EXPECT_EQ(Updater::Instance().NextBootPatchPath(), "");
  EXPECT_EQ(Updater::Instance().NextBootPatchAssetsDir(), "");
}

// An engine may run long after its patch's code was loaded. An update or a
// rollback that moves next boot in between must not swap its assets.
TEST_F(UpdaterTest, BootPatchIsChosenOnce) {
  ASSERT_TRUE(Updater::Instance().Init(AppConfig{}));
  EXPECT_EQ(Updater::BootPatchAssetsDir(), "");
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");
  Updater::Instance().ChooseBootPatch();

  mock_->set_next_boot_patch_path("/patches/2/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/2/assets");

  EXPECT_EQ(Updater::BootPatchAssetsDir(), "/patches/1/assets");
  BootPatch second = Updater::Instance().ChooseBootPatch();
  EXPECT_EQ(second.code_path, "/patches/1/dlc.vmcode");
  EXPECT_EQ(second.assets_dir, "/patches/1/assets");
}

// Choosing the release sticks too: an update installed later waits for the
// next process.
TEST_F(UpdaterTest, ChoosingTheReleaseSticks) {
  ASSERT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ChooseBootPatch();
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");

  EXPECT_EQ(Updater::Instance().ChooseBootPatch().code_path, "");
  EXPECT_EQ(Updater::BootPatchAssetsDir(), "");
}

// After a patch fails to load, the process runs the release's code, so it
// gets the release's assets, even once next boot falls back to another patch.
TEST_F(UpdaterTest, FailedPatchLoadLeavesNoPatch) {
  mock_->set_next_boot_patch_path("/patches/2/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/2/assets");
  ASSERT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ChooseBootPatch();
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchFailure();
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");

  EXPECT_EQ(Updater::BootPatchAssetsDir(), "");
  EXPECT_EQ(Updater::Instance().ChooseBootPatch().code_path, "");
}

// A host builds an engine, the update thread that starts installs a newer
// patch, and then the host runs the engine and builds another: both run the
// patch the process loaded.
TEST_F(UpdaterTest, InstallBeforeTheFirstRunChangesNoEngine) {
  mock_->set_should_auto_update(true);
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");
  ASSERT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ChooseBootPatch();
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchPaused();
  ASSERT_EQ(mock_->start_update_thread_count(), 1);
  mock_->set_next_boot_patch_path("/patches/2/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/2/assets");

  // The run configuration reads the assets, then the engine runs.
  EXPECT_EQ(Updater::BootPatchAssetsDir(), "/patches/1/assets");
  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(Updater::Instance().ChooseBootPatch().code_path,
            "/patches/1/dlc.vmcode");
}

// Engine::Run failed as the launch's outcome: the updater deleted the patch,
// so later engines run the release.
TEST_F(UpdaterTest, RunFailureLeavesNoPatch) {
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");
  ASSERT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ChooseBootPatch();
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchPaused();
  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportRunFailure();

  EXPECT_EQ(Updater::Instance().ChooseBootPatch().code_path, "");
  EXPECT_EQ(Updater::BootPatchAssetsDir(), "");
}

// A later engine's run failure, after the launch succeeded, deletes nothing.
TEST_F(UpdaterTest, RunFailureAfterSuccessKeepsThePatch) {
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");
  ASSERT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ChooseBootPatch();
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();
  Updater::Instance().ReportRunFailure();

  EXPECT_EQ(Updater::Instance().ChooseBootPatch().code_path,
            "/patches/1/dlc.vmcode");
  EXPECT_EQ(Updater::BootPatchAssetsDir(), "/patches/1/assets");
}

// An iOS launch before the device's first unlock can't read the updater's
// state: Init fails and there is no patch to choose. The process keeps running
// the release once the state can be read.
TEST_F(UpdaterTest, ChoiceSticksWhenInitFailed) {
  mock_->set_init_result(false);
  ASSERT_FALSE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ChooseBootPatch();
  mock_->set_next_boot_patch_path("/patches/1/dlc.vmcode");
  mock_->set_next_boot_patch_assets_dir("/patches/1/assets");

  EXPECT_EQ(Updater::Instance().ChooseBootPatch().code_path, "");
  EXPECT_EQ(Updater::BootPatchAssetsDir(), "");
}

TEST_F(UpdaterTest, MockUpdaterResetClearsState) {
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();
  mock_->set_should_auto_update(true);

  EXPECT_EQ(mock_->launch_start_count(), 1);
  EXPECT_EQ(mock_->launch_success_count(), 1);
  EXPECT_TRUE(mock_->ShouldAutoUpdate());

  mock_->Reset();

  EXPECT_EQ(mock_->launch_start_count(), 0);
  EXPECT_EQ(mock_->launch_success_count(), 0);
  // Check call_log before ShouldAutoUpdate() since the method adds to call_log
  EXPECT_TRUE(mock_->call_log().empty());
  EXPECT_FALSE(mock_->ShouldAutoUpdate());
}

// ReportLaunchStart and ReportLaunchSuccess are paired once per process.
// The Rust updater no-ops both when no patch is booting.
TEST_F(UpdaterTest, LaunchStartAndSuccessArePairedOncePerProcess) {
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->launch_start_count(), 1);
  EXPECT_EQ(mock_->launch_success_count(), 1);
  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 2u);
  EXPECT_EQ(log[0], "ReportLaunchStart");
  EXPECT_EQ(log[1], "ReportLaunchSuccess");
}

// ReportLaunchStart and ReportLaunchFailure are paired once per process.
TEST_F(UpdaterTest, LaunchStartAndFailureArePairedOncePerProcess) {
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchFailure();

  EXPECT_EQ(mock_->launch_start_count(), 1);
  EXPECT_EQ(mock_->launch_failure_count(), 1);
  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 2u);
  EXPECT_EQ(log[0], "ReportLaunchStart");
  EXPECT_EQ(log[1], "ReportLaunchFailure");
}

// Simulates the add-to-app scenario: multiple engines call ReportLaunchStart
// and ReportLaunchSuccess, but only the first should actually reach the
// updater. This prevents the Rust updater from promoting a newly-downloaded
// patch to "current_boot" when subsequent engines are still running the
// original snapshot.
TEST_F(UpdaterTest, MultipleEnginesOnlyReportOnce) {
  // First engine boots.
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  // Second engine boots — these should be no-ops.
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->launch_start_count(), 1);
  EXPECT_EQ(mock_->launch_success_count(), 1);

  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 2u);
  EXPECT_EQ(log[0], "ReportLaunchStart");
  EXPECT_EQ(log[1], "ReportLaunchSuccess");
}

// ResetLaunchStateForTesting re-enables the guards, allowing tests to
// verify launch calls on a fresh state.
TEST_F(UpdaterTest, ResetLaunchStateReenablesGuards) {
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(mock_->launch_start_count(), 1);
  EXPECT_EQ(mock_->launch_success_count(), 1);

  Updater::ResetLaunchStateForTesting();

  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(mock_->launch_start_count(), 2);
  EXPECT_EQ(mock_->launch_success_count(), 2);
}

// The update thread starts once the Shell is built, after the launch start
// told the updater which patch is running, and the run that follows starts no
// second one. See the Updater class comment for why it must not start earlier.
TEST_F(UpdaterTest, ShellBuiltStartsUpdateThreadAfterPausedIsForwarded) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  EXPECT_EQ(mock_->start_update_thread_count(), 0);

  Updater::Instance().ReportLaunchPaused();

  const std::vector<std::string> expected = {
      "Init", "ReportLaunchStart", "ReportLaunchPaused", "ShouldAutoUpdate",
      "StartUpdateThread"};
  EXPECT_EQ(mock_->call_log(), expected);

  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(mock_->launch_success_count(), 1);
  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

TEST_F(UpdaterTest, ShellBuiltHonorsAutoUpdateDisabled) {
  mock_->set_should_auto_update(false);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchPaused();

  EXPECT_EQ(mock_->start_update_thread_count(), 0);
}

// A run outcome starts the thread if no Shell did, once the boot is recorded.
TEST_F(UpdaterTest, LaunchSuccessStartsUpdateThreadAfterBootIsRecorded) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  EXPECT_EQ(mock_->start_update_thread_count(), 0);

  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 5u);
  EXPECT_EQ(log[0], "Init");
  EXPECT_EQ(log[1], "ReportLaunchStart");
  EXPECT_EQ(log[2], "ReportLaunchSuccess");
  EXPECT_EQ(log[3], "ShouldAutoUpdate");
  EXPECT_EQ(log[4], "StartUpdateThread");
}

TEST_F(UpdaterTest, LaunchSuccessHonorsAutoUpdateDisabled) {
  mock_->set_should_auto_update(false);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 0);
}

TEST_F(UpdaterTest, LaunchSuccessDoesNotStartUpdateThreadWhenInitFailed) {
  mock_->set_should_auto_update(true);
  mock_->set_init_result(false);
  EXPECT_FALSE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 0);
  // An unconfigured updater is never even asked.
  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 3u);
  EXPECT_EQ(log[2], "ReportLaunchSuccess");
}

TEST_F(UpdaterTest, LaunchSuccessWithoutInitDoesNotStartUpdateThread) {
  mock_->set_should_auto_update(true);
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 0);
}

// An engine that never configured must not consume the update-thread guard on
// behalf of one that did. The transition checks `configured` before it
// latches `update_thread_started`, so a later configured engine in the same
// process still starts the thread.
TEST_F(UpdaterTest, UnconfiguredEngineDoesNotClaimUpdateThreadGuard) {
  mock_->set_should_auto_update(true);
  Updater::Instance().ReportLaunchSuccess();
  ASSERT_EQ(mock_->start_update_thread_count(), 0);

  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

TEST_F(UpdaterTest, LaunchFailureDoesNotStartUpdateThread) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchFailure();

  EXPECT_EQ(mock_->start_update_thread_count(), 0);
}

// A failed Engine::Run reports the failure, and the thread its Shell started
// is the only one.
TEST_F(UpdaterTest, RunFailureReportsFailureAndKeepsOneUpdateThread) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchPaused();
  Updater::Instance().ReportLaunchResumed();

  Updater::Instance().ReportRunFailure();

  const auto& log = mock_->call_log();
  ASSERT_EQ(log.size(), 7u);
  EXPECT_EQ(log[0], "Init");
  EXPECT_EQ(log[1], "ReportLaunchStart");
  EXPECT_EQ(log[2], "ReportLaunchPaused");
  EXPECT_EQ(log[3], "ShouldAutoUpdate");
  EXPECT_EQ(log[4], "StartUpdateThread");
  EXPECT_EQ(log[5], "ReportLaunchResumed");
  EXPECT_EQ(log[6], "ReportLaunchFailure");

  // A later engine runs: no second outcome, no second thread.
  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportLaunchSuccess();
  EXPECT_EQ(mock_->launch_success_count(), 0);
  EXPECT_EQ(mock_->launch_resumed_count(), 1);
  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

// A run failure starts the thread if no Shell did: the process may run
// another engine, and must get a fixed patch.
TEST_F(UpdaterTest, RunFailureStartsUpdateThreadIfNotStarted) {
  mock_->set_should_auto_update(true);
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchPaused();
  EXPECT_EQ(mock_->start_update_thread_count(), 0);

  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportRunFailure();

  EXPECT_EQ(mock_->launch_failure_count(), 1);
  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

// Paused and resumed are forwarded once each per process: later engines are
// built and run without re-arming the patch.
TEST_F(UpdaterTest, PausedAndResumedOnlyCallOnce) {
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchPaused();
  Updater::Instance().ReportLaunchPaused();
  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportLaunchSuccess();
  Updater::Instance().ReportLaunchPaused();
  Updater::Instance().ReportLaunchResumed();

  EXPECT_EQ(mock_->launch_paused_count(), 1);
  EXPECT_EQ(mock_->launch_resumed_count(), 1);
  EXPECT_EQ(mock_->launch_success_count(), 1);
}

// After a patch fails to load (TryLoadPatch reports the failure before any
// Shell exists), the process runs the release: paused and resumed must not
// arm anything that no success would clear, and the base boot's Shell still
// starts the update thread, run or not.
TEST_F(UpdaterTest, PausedAndResumedAfterFailedPatchLoadForwardNothing) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchFailure();
  EXPECT_EQ(mock_->start_update_thread_count(), 0);

  Updater::Instance().ReportLaunchPaused();
  EXPECT_EQ(mock_->start_update_thread_count(), 1);
  Updater::Instance().ReportLaunchResumed();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->launch_paused_count(), 0);
  EXPECT_EQ(mock_->launch_resumed_count(), 0);
  EXPECT_EQ(mock_->launch_success_count(), 0);
  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

// Add-to-app: every engine reports success, but the process gets one update
// thread, not one per engine.
TEST_F(UpdaterTest, MultipleEnginesStartOneUpdateThread) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

// Add-to-app calls Init once per engine. A later failure does not undo an
// earlier success: the process is still configured.
TEST_F(UpdaterTest, InitSuccessIsLatchedAcrossLaterFailure) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  mock_->set_init_result(false);
  EXPECT_FALSE(Updater::Instance().Init(AppConfig{}));
  EXPECT_TRUE(Updater::IsInitialized());
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

// A patch that fails to load reports failure before any Shell exists, then
// the base-code boot that follows reports success. That launch is the one
// that needs a replacement patch, so it still starts the update thread.
TEST_F(UpdaterTest, LaunchFailureThenSuccessStartsUpdateThread) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchFailure();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
  // The boot outcome is already recorded, so the success is not forwarded.
  EXPECT_EQ(mock_->launch_failure_count(), 1);
  EXPECT_EQ(mock_->launch_success_count(), 0);
}

// The thread start is guarded on its own, so a failure followed by several
// engines reporting success still yields one thread.
TEST_F(UpdaterTest, LaunchFailureThenMultipleEnginesStartOneUpdateThread) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchFailure();
  Updater::Instance().ReportLaunchSuccess();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
}

// The guard sits ahead of ShouldAutoUpdate, so the virtual call stays one per
// process rather than one per engine reporting success.
TEST_F(UpdaterTest, UpdateThreadGuardPrecedesShouldAutoUpdate) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchStart();
  Updater::Instance().ReportLaunchSuccess();
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 1);
  const auto& log = mock_->call_log();
  EXPECT_EQ(std::count(log.begin(), log.end(), "ShouldAutoUpdate"), 1);
}

// ResetLaunchStateForTesting also forgets that the thread already started.
TEST_F(UpdaterTest, ResetLaunchStateForgetsUpdateThreadGuard) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchSuccess();
  ASSERT_EQ(mock_->start_update_thread_count(), 1);

  Updater::ResetLaunchStateForTesting();
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 2);
}

// ResetLaunchStateForTesting also forgets the Init outcome.
TEST_F(UpdaterTest, ResetLaunchStateForgetsInit) {
  mock_->set_should_auto_update(true);
  EXPECT_TRUE(Updater::Instance().Init(AppConfig{}));
  Updater::ResetLaunchStateForTesting();
  EXPECT_FALSE(Updater::IsInitialized());
  Updater::Instance().ReportLaunchSuccess();

  EXPECT_EQ(mock_->start_update_thread_count(), 0);
}

TEST_F(UpdaterTest, MockUpdaterRecordsCrashReportsAndResets) {
  EXPECT_FALSE(Updater::Instance().IsCrashReportingEnabled());
  EXPECT_EQ(Updater::Instance().CurrentBootPatchNumber(), 0u);
  EXPECT_TRUE(mock_->crash_reports().empty());

  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(3);
  EXPECT_TRUE(Updater::Instance().IsCrashReportingEnabled());
  EXPECT_EQ(Updater::Instance().CurrentBootPatchNumber(), 3u);

  const uint8_t kinds[] = {kCrashImageVmcode, kCrashImageRelease};
  const uint64_t pcs[] = {0x1234, 0x5678};
  Updater::Instance().ReportCrash(0, 0, 2, kinds, pcs);
  Updater::Instance().ReportCrash(0, 0, 0, nullptr, nullptr);

  ASSERT_EQ(mock_->crash_reports().size(), 2u);
  EXPECT_EQ(mock_->crash_reports()[0].image_kinds,
            (std::vector<uint8_t>{kCrashImageVmcode, kCrashImageRelease}));
  EXPECT_EQ(mock_->crash_reports()[0].pc_offsets,
            (std::vector<uint64_t>{0x1234, 0x5678}));
  EXPECT_TRUE(mock_->crash_reports()[1].pc_offsets.empty());

  mock_->Reset();
  EXPECT_FALSE(Updater::Instance().IsCrashReportingEnabled());
  EXPECT_EQ(Updater::Instance().CurrentBootPatchNumber(), 0u);
  EXPECT_TRUE(mock_->crash_reports().empty());
}

TEST(SelectCrashFramesTest, NoImageFramesDoNotUseUpReportedSlots) {
  // Stub frames (image 0) near the top, then more Dart frames than a report
  // holds: the report is filled with the Dart frames, in order.
  std::vector<uint8_t> raw_images = {0, 0, 0, 0};
  std::vector<uint64_t> raw_offsets = {0, 0, 0, 0};
  for (size_t i = 0; i < kMaxCrashFrames + 4; ++i) {
    raw_images.push_back(kDartFrameImageIsolate);
    raw_offsets.push_back(0x1000 + i);
  }
  std::array<uint8_t, kMaxCrashFrames> kinds;
  std::array<uint64_t, kMaxCrashFrames> offsets;

  const uint8_t count = SelectCrashFrames(
      raw_images.data(), raw_offsets.data(), raw_images.size(),
      /*patch_booted=*/false, kinds.data(), offsets.data());

  ASSERT_EQ(count, kMaxCrashFrames);
  for (size_t i = 0; i < kMaxCrashFrames; ++i) {
    EXPECT_EQ(kinds[i], kCrashImageRelease);
    EXPECT_EQ(offsets[i], 0x1000u + i);
  }
}

TEST(SelectCrashFramesTest, MapsImagesAndDropsUnknownOnes) {
  const std::vector<uint8_t> raw_images = {kDartFrameImageIsolate, 0,
                                           kDartFrameImageBase, 7,
                                           kDartFrameImageIsolate};
  const std::vector<uint64_t> raw_offsets = {0x10, 0, 0x20, 0x99, 0x30};
  std::array<uint8_t, kMaxCrashFrames> kinds;
  std::array<uint64_t, kMaxCrashFrames> offsets;

  uint8_t count = SelectCrashFrames(raw_images.data(), raw_offsets.data(),
                                    raw_images.size(), /*patch_booted=*/true,
                                    kinds.data(), offsets.data());
  ASSERT_EQ(count, 3);
  EXPECT_EQ(kinds[0], kCrashImageVmcode);
  EXPECT_EQ(kinds[1], kCrashImageRelease);
  EXPECT_EQ(kinds[2], kCrashImageVmcode);
  EXPECT_EQ(offsets[0], 0x10u);
  EXPECT_EQ(offsets[1], 0x20u);
  EXPECT_EQ(offsets[2], 0x30u);

  count = SelectCrashFrames(raw_images.data(), raw_offsets.data(),
                            raw_images.size(), /*patch_booted=*/false,
                            kinds.data(), offsets.data());
  ASSERT_EQ(count, 3);
  EXPECT_EQ(kinds[0], kCrashImageRelease);
  EXPECT_EQ(kinds[1], kCrashImageRelease);
  EXPECT_EQ(kinds[2], kCrashImageRelease);
  EXPECT_EQ(offsets[0], 0x10u);
  EXPECT_EQ(offsets[1], 0x20u);
  EXPECT_EQ(offsets[2], 0x30u);
}

TEST(SelectCrashFramesTest, AllFramesInNoImageReportNone) {
  // A JIT build: every frame is Dart_StackFrameImage_None.
  const std::vector<uint8_t> raw_images(5, 0);
  const std::vector<uint64_t> raw_offsets(5, 0);
  std::array<uint8_t, kMaxCrashFrames> kinds;
  std::array<uint64_t, kMaxCrashFrames> offsets;
  EXPECT_EQ(SelectCrashFrames(raw_images.data(), raw_offsets.data(),
                              raw_images.size(), /*patch_booted=*/false,
                              kinds.data(), offsets.data()),
            0);
}

TEST(ParseVirtPcOffsetsTest, ParsesStandardAndCapsAtMaxFrames) {
  std::string trace =
      "*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***\n"
      "pid: 1, tid: 2, name 1.ui\n"
      "ignored header virt deadbeef\n";
  for (size_t i = 0; i < kMaxCrashFrames + 4; ++i) {
    char buf[128];
    std::snprintf(buf, sizeof(buf),
                  "    #%02zu abs 0000007f0000%04zx virt 000000000001%04zx "
                  "_kDartIsolateSnapshotInstructions+0x%zx\r\n",
                  i, i, i + 1, i);
    trace += buf;
  }

  const std::vector<uint64_t> offsets = ParseVirtPcOffsets(trace);
  ASSERT_EQ(offsets.size(), kMaxCrashFrames);
  for (size_t i = 0; i < kMaxCrashFrames; ++i) {
    EXPECT_EQ(offsets[i], 0x10000u + i + 1);
  }
}

TEST(ParseVirtPcOffsetsTest, IgnoresSymbolicAndMalformedFrames) {
  const std::string trace =
      "#0      foo (file:///app/main.dart:10:5)\n"
      "    #00 abs 0000000000001000 virt 0x0000abcd\n"
      "    #01 abs 0000000000002000 virt nothex\n"
      "    #02 abs 0000000000003000 virt 1234567890abcdef0\n"
      "    #03 abs 0000000000004000 virt 000000000000BEEF _kDart+0x1\n";

  const std::vector<uint64_t> offsets = ParseVirtPcOffsets(trace);
  EXPECT_EQ(offsets, (std::vector<uint64_t>{0xabcd, 0xbeef}));
}

}  // namespace testing
}  // namespace shorebird
}  // namespace flutter
