// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include <atomic>
#include <memory>
#include <string>
#include <vector>

#include "flutter/fml/synchronization/waitable_event.h"
#include "flutter/runtime/dart_vm.h"
#include "flutter/shell/common/shell_test.h"
#include "flutter/shell/common/shorebird/updater.h"
#include "third_party/tonic/converter/dart_converter.h"

// CREATE_NATIVE_ENTRY is leaky by design.
// NOLINTBEGIN(clang-analyzer-core.StackAddressEscape)

namespace flutter {
namespace testing {

class ShorebirdCrashReportingTest : public ShellTest {
 protected:
  void SetUp() override {
    ShellTest::SetUp();
    auto mock = std::make_unique<shorebird::MockUpdater>();
    mock_ = mock.get();
    shorebird::Updater::SetInstanceForTesting(std::move(mock));
    shorebird::Updater::ResetLaunchStateForTesting();
  }

  void TearDown() override {
    mock_ = nullptr;
    shorebird::Updater::ResetInstanceForTesting();
    shorebird::Updater::ResetLaunchStateForTesting();
    ShellTest::TearDown();
  }

  void RunEntrypointUntilUnhandled(const std::string& entrypoint) {
    fml::AutoResetWaitableEvent latch;
    Settings settings = CreateSettingsForFixture();
    settings.unhandled_exception_callback = [&latch](const std::string&,
                                                     const std::string&) {
      latch.Signal();
      return true;
    };
    std::unique_ptr<Shell> shell = CreateShell(settings);
    ASSERT_TRUE(shell->IsSetup());
    auto config = RunConfiguration::InferFromSettings(settings);
    config.SetEntrypoint(entrypoint);
    RunEngine(shell.get(), std::move(config));
    latch.Wait();
    DestroyShell(std::move(shell));
  }

  // Only frames in a snapshot image have an offset to symbolicate, so a JIT
  // run (debug) reports none. Returns whether the run should have frames.
  static bool ExpectFrames(const shorebird::CrashReport& report) {
    if (DartVM::IsRunningPrecompiledCode()) {
      return true;
    }
    EXPECT_TRUE(report.pc_offsets.empty());
    EXPECT_TRUE(report.image_kinds.empty());
    return false;
  }

  shorebird::MockUpdater* mock_ = nullptr;
};

TEST_F(ShorebirdCrashReportingTest, DisabledSkipsReporting) {
  mock_->set_crash_reporting_enabled(false);
  RunEntrypointUntilUnhandled("shorebirdThrowDeepStackTrace");
  EXPECT_TRUE(mock_->crash_reports().empty());
}

TEST_F(ShorebirdCrashReportingTest, DartExceptionTagsReleaseAndCapsFrames) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);
  RunEntrypointUntilUnhandled("shorebirdThrowDeepStackTrace");

  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  const auto& report = mock_->crash_reports()[0];
  EXPECT_GT(report.exception_class_id, 0);
  EXPECT_EQ(report.signal, 0);
  if (!ExpectFrames(report)) {
    return;
  }
  ASSERT_EQ(report.pc_offsets.size(), shorebird::kMaxCrashFrames);
  ASSERT_EQ(report.image_kinds.size(), shorebird::kMaxCrashFrames);
  for (size_t i = 0; i < shorebird::kMaxCrashFrames; ++i) {
    EXPECT_EQ(report.image_kinds[i], shorebird::kCrashImageRelease);
    EXPECT_NE(report.pc_offsets[i], 0u);
  }
}

TEST_F(ShorebirdCrashReportingTest, PatchedDartExceptionTagsVmcode) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(7);
  RunEntrypointUntilUnhandled("shorebirdThrowDeepStackTrace");

  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  const auto& report = mock_->crash_reports()[0];
  EXPECT_GT(report.exception_class_id, 0);
  if (!ExpectFrames(report)) {
    return;
  }
  ASSERT_EQ(report.pc_offsets.size(), shorebird::kMaxCrashFrames);
  ASSERT_EQ(report.image_kinds.size(), shorebird::kMaxCrashFrames);
  for (size_t i = 0; i < shorebird::kMaxCrashFrames; ++i) {
    EXPECT_EQ(report.image_kinds[i], shorebird::kCrashImageVmcode);
    EXPECT_NE(report.pc_offsets[i], 0u);
  }
}

TEST_F(ShorebirdCrashReportingTest, AssetErrorReportsCrash) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(2);
  RunEntrypointUntilUnhandled("shorebirdThrowAssetError");

  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  const auto& report = mock_->crash_reports()[0];
  EXPECT_GT(report.exception_class_id, 0);
  EXPECT_EQ(report.signal, 0);
  if (!ExpectFrames(report)) {
    return;
  }
  ASSERT_FALSE(report.pc_offsets.empty());
  EXPECT_LE(report.pc_offsets.size(), shorebird::kMaxCrashFrames);
  ASSERT_EQ(report.image_kinds.size(), report.pc_offsets.size());
  for (size_t i = 0; i < report.pc_offsets.size(); ++i) {
    EXPECT_EQ(report.image_kinds[i], shorebird::kCrashImageVmcode);
    EXPECT_NE(report.pc_offsets[i], 0u);
  }
}

TEST_F(ShorebirdCrashReportingTest, PluginErrorReportsCrash) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);
  RunEntrypointUntilUnhandled("shorebirdThrowPluginError");

  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  const auto& report = mock_->crash_reports()[0];
  EXPECT_GT(report.exception_class_id, 0);
  EXPECT_EQ(report.signal, 0);
  if (!ExpectFrames(report)) {
    return;
  }
  ASSERT_FALSE(report.pc_offsets.empty());
  EXPECT_LE(report.pc_offsets.size(), shorebird::kMaxCrashFrames);
  ASSERT_EQ(report.image_kinds.size(), report.pc_offsets.size());
  for (size_t i = 0; i < report.pc_offsets.size(); ++i) {
    EXPECT_EQ(report.image_kinds[i], shorebird::kCrashImageRelease);
    EXPECT_NE(report.pc_offsets[i], 0u);
  }
}

TEST_F(ShorebirdCrashReportingTest, ReportsBeforePlatformDispatcherOnError) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  std::atomic<bool> unhandled_called{false};
  size_t reports_seen_in_on_error = 0;
  std::string on_error_message;

  AddNativeCallback(
      "PassMessage", CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments args) {
        on_error_message = tonic::DartConverter<std::string>::FromDart(
            Dart_GetNativeArgument(args, 0));
        reports_seen_in_on_error = mock_->crash_reports().size();
        latch.Signal();
      })));

  Settings settings = CreateSettingsForFixture();
  settings.unhandled_exception_callback =
      [&unhandled_called](const std::string&, const std::string&) {
        unhandled_called.store(true);
        return true;
      };
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdThrowWithOnErrorHandled");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  EXPECT_EQ(on_error_message, "onError:Bad state: coexist");
  EXPECT_EQ(reports_seen_in_on_error, 1u);
  EXPECT_FALSE(unhandled_called.load());
  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  const auto& report = mock_->crash_reports()[0];
  EXPECT_GT(report.exception_class_id, 0);
  if (!ExpectFrames(report)) {
    return;
  }
  ASSERT_FALSE(report.pc_offsets.empty());
  EXPECT_LE(report.pc_offsets.size(), shorebird::kMaxCrashFrames);
  for (uint64_t offset : report.pc_offsets) {
    EXPECT_NE(offset, 0u);
  }
}

TEST_F(ShorebirdCrashReportingTest, ReportFlutterErrorBridgesToUpdater) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  AddNativeCallback(
      "PassMessage",
      CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments) { latch.Signal(); })));

  Settings settings = CreateSettingsForFixture();
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdReportFlutterError");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  ASSERT_EQ(mock_->crash_reports().size(), 2u);
  EXPECT_GT(mock_->crash_reports()[0].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[0].signal, 0);
  EXPECT_GT(mock_->crash_reports()[1].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[1].signal, 0);
  EXPECT_TRUE(mock_->crash_reports()[1].pc_offsets.empty());
}

TEST_F(ShorebirdCrashReportingTest, BackgroundIsolateExceptionReportsOnce) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  AddNativeCallback(
      "PassMessage",
      CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments) { latch.Signal(); })));

  Settings settings = CreateSettingsForFixture();
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdThrowInBackgroundIsolate");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  EXPECT_GT(mock_->crash_reports()[0].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[0].signal, 0);
}

TEST_F(ShorebirdCrashReportingTest,
       BackgroundIsolateWithErrorListenerSkipsCallback) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  AddNativeCallback(
      "PassMessage",
      CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments) { latch.Signal(); })));

  Settings settings = CreateSettingsForFixture();
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdThrowInBackgroundIsolateWithErrorListener");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  EXPECT_TRUE(mock_->crash_reports().empty());
}

TEST_F(ShorebirdCrashReportingTest, RootIsolateWithErrorListenerReportsOnce) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  std::string message;
  AddNativeCallback("PassMessage",
                    CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments args) {
                      message = tonic::DartConverter<std::string>::FromDart(
                          Dart_GetNativeArgument(args, 0));
                      latch.Signal();
                    })));

  Settings settings = CreateSettingsForFixture();
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdThrowInRootIsolateWithErrorListener");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  EXPECT_EQ(message, "error_listener");
  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  EXPECT_GT(mock_->crash_reports()[0].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[0].signal, 0);
}

TEST_F(ShorebirdCrashReportingTest, RunZonedGuardedReportsSyncAndAsyncOnce) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  std::string message;
  AddNativeCallback("PassMessage",
                    CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments args) {
                      message = tonic::DartConverter<std::string>::FromDart(
                          Dart_GetNativeArgument(args, 0));
                      latch.Signal();
                    })));

  Settings settings = CreateSettingsForFixture();
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdThrowInRunZonedGuarded");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  EXPECT_EQ(message, "sync:true,async:Bad state: guarded_async");
  ASSERT_EQ(mock_->crash_reports().size(), 2u);
  EXPECT_GT(mock_->crash_reports()[0].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[0].signal, 0);
  EXPECT_GT(mock_->crash_reports()[1].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[1].signal, 0);
}

TEST_F(ShorebirdCrashReportingTest, RunZonedGuardedForwardedToRootReportsOnce) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);
  RunEntrypointUntilUnhandled("shorebirdThrowInRunZonedGuardedForwardedToRoot");

  ASSERT_EQ(mock_->crash_reports().size(), 1u);
  EXPECT_GT(mock_->crash_reports()[0].exception_class_id, 0);
  EXPECT_EQ(mock_->crash_reports()[0].signal, 0);
}

TEST_F(ShorebirdCrashReportingTest, HandledIsolateRunSkipsReporting) {
  mock_->set_crash_reporting_enabled(true);
  mock_->set_current_boot_patch_number(0);

  fml::AutoResetWaitableEvent latch;
  std::string message;
  AddNativeCallback("PassMessage",
                    CREATE_NATIVE_ENTRY(([&](Dart_NativeArguments args) {
                      message = tonic::DartConverter<std::string>::FromDart(
                          Dart_GetNativeArgument(args, 0));
                      latch.Signal();
                    })));

  Settings settings = CreateSettingsForFixture();
  std::unique_ptr<Shell> shell = CreateShell(settings);
  ASSERT_TRUE(shell->IsSetup());
  auto config = RunConfiguration::InferFromSettings(settings);
  config.SetEntrypoint("shorebirdHandledIsolateRun");
  RunEngine(shell.get(), std::move(config));

  latch.Wait();
  DestroyShell(std::move(shell));

  EXPECT_EQ(message, "caught");
  EXPECT_TRUE(mock_->crash_reports().empty());
}

}  // namespace testing
}  // namespace flutter

// NOLINTEND(clang-analyzer-core.StackAddressEscape)
