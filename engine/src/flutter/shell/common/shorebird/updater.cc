// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/shell/common/shorebird/updater.h"

#include <limits>

#include "flutter/fml/logging.h"

#if SHOREBIRD_PLATFORM_SUPPORTED
#include "flutter/shell/common/shorebird/engine_callbacks.h"
#include "third_party/updater/library/include/updater_dart.h"
#include "third_party/updater/library/include/updater_engine.h"
#endif

namespace flutter {
namespace shorebird {

uint8_t SelectCrashFrames(const uint8_t* raw_images,
                          const uint64_t* raw_offsets,
                          size_t raw_count,
                          bool patch_booted,
                          uint8_t* out_kinds,
                          uint64_t* out_offsets) {
  uint8_t count = 0;
  for (size_t i = 0; i < raw_count && count < kMaxCrashFrames; ++i) {
    uint8_t kind;
    switch (raw_images[i]) {
      case kDartFrameImageBase:
        kind = kCrashImageRelease;
        break;
      case kDartFrameImageIsolate:
        kind = patch_booted ? kCrashImageVmcode : kCrashImageRelease;
        break;
      default:
        continue;
    }
    out_kinds[count] = kind;
    out_offsets[count] = raw_offsets[i];
    ++count;
  }
  return count;
}

std::vector<uint64_t> ParseVirtPcOffsets(std::string_view stack_trace) {
  std::vector<uint64_t> offsets;
  size_t pos = 0;
  while (pos < stack_trace.size() && offsets.size() < kMaxCrashFrames) {
    size_t line_end = stack_trace.find('\n', pos);
    if (line_end == std::string_view::npos) {
      line_end = stack_trace.size();
    }
    std::string_view line = stack_trace.substr(pos, line_end - pos);
    pos = line_end < stack_trace.size() ? line_end + 1 : stack_trace.size();

    size_t first = line.find_first_not_of(" \t");
    if (first == std::string_view::npos || line[first] != '#' ||
        first + 1 >= line.size() || line[first + 1] < '0' ||
        line[first + 1] > '9') {
      continue;
    }

    constexpr std::string_view kVirtToken = " virt ";
    size_t virt_pos = line.find(kVirtToken, first);
    if (virt_pos == std::string_view::npos) {
      continue;
    }
    size_t hex_start = virt_pos + kVirtToken.size();
    while (hex_start < line.size() &&
           (line[hex_start] == ' ' || line[hex_start] == '\t')) {
      ++hex_start;
    }
    if (hex_start + 2 <= line.size() && line[hex_start] == '0' &&
        (line[hex_start + 1] == 'x' || line[hex_start + 1] == 'X')) {
      hex_start += 2;
    }

    size_t hex_end = hex_start;
    while (hex_end < line.size() && line[hex_end] != ' ' &&
           line[hex_end] != '\t' && line[hex_end] != '\r') {
      ++hex_end;
    }
    if (hex_end == hex_start) {
      continue;
    }

    uint64_t value = 0;
    bool valid = true;
    for (size_t i = hex_start; i < hex_end; ++i) {
      char c = line[i];
      uint64_t digit = 0;
      if (c >= '0' && c <= '9') {
        digit = static_cast<uint64_t>(c - '0');
      } else if (c >= 'a' && c <= 'f') {
        digit = static_cast<uint64_t>(c - 'a' + 10);
      } else if (c >= 'A' && c <= 'F') {
        digit = static_cast<uint64_t>(c - 'A' + 10);
      } else {
        valid = false;
        break;
      }
      if (value > (std::numeric_limits<uint64_t>::max() >> 4)) {
        valid = false;
        break;
      }
      value = (value << 4) | digit;
    }
    if (valid) {
      offsets.push_back(value);
    }
  }
  return offsets;
}

// Static member definitions
std::unique_ptr<Updater> Updater::instance_;
std::mutex Updater::instance_mutex_;
std::mutex Updater::boot_patch_mutex_;
std::optional<BootPatch> Updater::boot_patch_;
std::mutex Updater::launch_mutex_;
std::atomic<LaunchMachine> Updater::launch_machine_{LaunchMachine{}};

Updater& Updater::Instance() {
  std::lock_guard<std::mutex> lock(instance_mutex_);
  if (!instance_) {
#if SHOREBIRD_PLATFORM_SUPPORTED
    instance_ = std::make_unique<RealUpdater>();
#else
    instance_ = std::make_unique<NoOpUpdater>();
#endif
  }
  return *instance_;
}

void Updater::SetInstanceForTesting(std::unique_ptr<Updater> instance) {
  std::lock_guard<std::mutex> lock(instance_mutex_);
  instance_ = std::move(instance);
}

void Updater::ResetInstanceForTesting() {
  std::lock_guard<std::mutex> lock(instance_mutex_);
  instance_.reset();
}

void Updater::ResetLaunchStateForTesting() {
  {
    std::lock_guard<std::mutex> lock(boot_patch_mutex_);
    boot_patch_.reset();
  }
  std::lock_guard<std::mutex> lock(launch_mutex_);
  launch_machine_.store(LaunchMachine{});
}

bool Updater::Init(const AppConfig& config) {
  bool result = DoInit(config);
  // Latch rather than assign: add-to-app calls Init once per engine, and a
  // later failure must not forget that the process already configured. A
  // failed Init is no event at all.
  if (result) {
    HandleLaunchEvent(LaunchEvent::kConfigure);
  }
  return result;
}

bool Updater::IsInitialized() {
  return launch_machine_.load().configured;
}

BootPatch Updater::ChooseBootPatch() {
  std::lock_guard<std::mutex> lock(boot_patch_mutex_);
  if (boot_patch_) {
    return *boot_patch_;
  }
  ValidateNextBootPatch();
  // Kept even if Init failed: an iOS launch before the device's first unlock
  // can't read the updater's state, and runs the release for the life of the
  // process, whatever a later engine could read.
  boot_patch_ = BootPatch{NextBootPatchPath(), NextBootPatchAssetsDir()};
  return *boot_patch_;
}

void Updater::ForgetBootPatch() {
  std::lock_guard<std::mutex> lock(boot_patch_mutex_);
  if (boot_patch_) {
    boot_patch_ = BootPatch{};
  }
}

std::string Updater::BootPatchAssetsDir() {
  // Desktop embedders run the release when Init fails.
  if (!IsInitialized()) {
    return "";
  }
  std::lock_guard<std::mutex> lock(boot_patch_mutex_);
  return boot_patch_ ? boot_patch_->assets_dir : "";
}

void Updater::ReportLaunchStart() {
  // Only the first engine in a process promotes next_boot -> current_boot in
  // the Rust updater. See the class comment.
  HandleLaunchEvent(LaunchEvent::kLaunchStart);
}

void Updater::ReportLaunchSuccess() {
  // Forwarded only if no outcome was reported: later engines reuse the same
  // patch, and a boot already reported as failed keeps that outcome. Still
  // starts the update thread after a failed patch load, since the base-code
  // boot reaching here is the launch that most needs a replacement patch.
  HandleLaunchEvent(LaunchEvent::kRunSucceeded);
}

void Updater::ReportLaunchFailure() {
  // Even if an outcome was already reported: a later window's load can fail.
  ForgetBootPatch();
  // Does not start the update thread: a failed patch load is reported before
  // the base-code boot that follows it. See the class comment.
  HandleLaunchEvent(LaunchEvent::kLaunchFailed);
}

void Updater::ReportRunFailure() {
  // The failure cleared the breadcrumb, so no boot is in progress, and this
  // process may go on to run another engine or native code: it must still
  // check for a fixed patch. See the class comment.
  HandleLaunchEvent(LaunchEvent::kRunFailed);
}

void Updater::ReportLaunchPaused() {
  // Forwarded once, and not after an outcome: a launch already reported (a
  // patch that failed to load) has nothing armed.
  HandleLaunchEvent(LaunchEvent::kShellBuilt);
}

void Updater::ReportLaunchResumed() {
  // Forwarded once, and not after an outcome: after a failed patch load the
  // process runs the release, and no success would clear it.
  HandleLaunchEvent(LaunchEvent::kRunBegin);
}

void Updater::HandleLaunchEvent(LaunchEvent event) {
  // A report with nothing to do returns without waiting on another engine's
  // report. Safe on a state read outside the lock: the machine only moves
  // forward, and a pair with nothing to do stays that way in every later
  // state (launch_state_unittests.cc checks this).
  const LaunchMachine seen = launch_machine_.load();
  const LaunchTransition fast = NextLaunchState(seen, event);
  if (fast.actions == kNoAction && fast.next == seen) {
    return;
  }

  uint32_t actions;
  {
    std::lock_guard<std::mutex> lock(launch_mutex_);
    const LaunchTransition transition =
        NextLaunchState(launch_machine_.load(), event);
    launch_machine_.store(transition.next);
    actions = transition.actions;
    if (actions & kForwardStart) {
      DoReportLaunchStart();
    }
    if (actions & kForwardPaused) {
      DoReportLaunchPaused();
    }
    if (actions & kForwardResumed) {
      DoReportLaunchResumed();
    }
    if (actions & kForwardSuccess) {
      DoReportLaunchSuccess();
    }
    if (actions & kForwardFailure) {
      DoReportLaunchFailure();
    }
  }

  // The updater marked the patch bad and deleted its files, so later engines
  // must not be given it. A run failure after an outcome was reported deletes
  // nothing, and leaves the choice alone.
  if (actions & kForwardFailure) {
    ForgetBootPatch();
  }

  // The update thread, outside the lock. Two paths reach here and they do
  // not share an invariant. After a successful boot the success report has
  // gone to the updater, so an install can no longer retire the patch we
  // booted and the patch check names it. After a failed patch load the
  // failure report was the outcome, nothing is recorded as booted, and the
  // process is running base code. See the class comment.
  // We do not support synchronous updates on launch;
  // users can implement custom check-for-updates using
  // package:shorebird_code_push.
  // https://github.com/shorebirdtech/shorebird/issues/950
  if (actions & kUpdaterNotConfigured) {
    // Normal for a build that never configured the updater: Android only
    // calls ConfigureShorebird in release mode, and iOS skips it when the
    // bundle has no shorebird.yaml. Also covers an Init that failed.
    FML_LOG(INFO) << "Shorebird updater not configured, not checking for "
                     "updates.";
  }
  if (actions & kStartUpdateThread) {
    if (ShouldAutoUpdate()) {
      FML_LOG(INFO) << "Starting Shorebird update";
      StartUpdateThread();
    } else {
      FML_LOG(INFO)
          << "Shorebird auto_update disabled, not checking for updates.";
    }
  }
}

#if SHOREBIRD_PLATFORM_SUPPORTED
// RealUpdater implementation - wraps the Rust C API

bool RealUpdater::DoInit(const AppConfig& config) {
  // Convert paths to C strings
  std::vector<const char*> c_paths;
  c_paths.reserve(config.original_libapp_paths.size());
  for (const auto& path : config.original_libapp_paths) {
    c_paths.push_back(path.c_str());
  }

  // Zeroed so a field this code doesn't set is null, never stack garbage.
  AppParameters params = {};
  params.release_version = config.release_version.c_str();
  params.original_libapp_paths = c_paths.data();
  params.original_libapp_paths_size = static_cast<int>(c_paths.size());
  params.app_storage_dir = config.app_storage_dir.c_str();
  params.code_cache_dir = config.code_cache_dir.c_str();
  params.host_bundle_id =
      config.host_bundle_id.empty() ? nullptr : config.host_bundle_id.c_str();

  // Convert our FileCallbacks to the Rust struct
  ::FileCallbacks rust_callbacks;
  rust_callbacks.open = config.file_callbacks.open;
  rust_callbacks.read = config.file_callbacks.read;
  rust_callbacks.seek = config.file_callbacks.seek;
  rust_callbacks.close = config.file_callbacks.close;

  // The updater has no signature verifier of its own, and on iOS, macOS and
  // Android no HTTP client: it uses the engine's, so they must be in place
  // before init.
  shorebird_set_engine_callbacks(&UpdaterEngineCallbacks());
  return shorebird_init(&params, rust_callbacks, config.yaml_config.c_str());
}

void RealUpdater::ValidateNextBootPatch() {
  shorebird_validate_next_boot_patch();
}

std::string RealUpdater::NextBootPatchPath() {
  char* c_path = shorebird_next_boot_patch_path();
  if (c_path == nullptr) {
    return "";
  }
  std::string path(c_path);
  shorebird_free_string(c_path);
  return path;
}

std::string RealUpdater::NextBootPatchAssetsDir() {
  char* c_path = shorebird_next_boot_patch_assets_dir();
  if (c_path == nullptr) {
    return "";
  }
  std::string path(c_path);
  shorebird_free_string(c_path);
  return path;
}

void RealUpdater::DoReportLaunchStart() {
  shorebird_report_launch_start();
}

void RealUpdater::DoReportLaunchSuccess() {
  shorebird_report_launch_success();
}

void RealUpdater::DoReportLaunchFailure() {
  shorebird_report_launch_failure();
}

void RealUpdater::DoReportLaunchPaused() {
  shorebird_report_launch_paused();
}

void RealUpdater::DoReportLaunchResumed() {
  shorebird_report_launch_resumed();
}

bool RealUpdater::ShouldAutoUpdate() {
  return shorebird_should_auto_update();
}

void RealUpdater::StartUpdateThread() {
  shorebird_start_update_thread();
}

void RealUpdater::ProtectedDataAvailable() {
  shorebird_protected_data_available();
}

static_assert(kCrashImageRelease == SHOREBIRD_CRASH_IMAGE_RELEASE);
static_assert(kCrashImageVmcode == SHOREBIRD_CRASH_IMAGE_VMCODE);
static_assert(kCrashImageEngine == SHOREBIRD_CRASH_IMAGE_ENGINE);

uintptr_t RealUpdater::CurrentBootPatchNumber() {
  return shorebird_current_boot_patch_number();
}

bool RealUpdater::IsCrashReportingEnabled() {
  return shorebird_is_crash_reporting_enabled();
}

void RealUpdater::ReportCrash(int32_t exception_class_id,
                              uint8_t signal,
                              uint8_t frame_count,
                              const uint8_t* image_kinds,
                              const uint64_t* pc_offsets) {
  shorebird_report_crash(exception_class_id, signal, frame_count, image_kinds,
                         pc_offsets);
}
#endif  // SHOREBIRD_PLATFORM_SUPPORTED

// MockUpdater implementation - for testing

bool MockUpdater::DoInit(const AppConfig& config) {
  init_count_++;
  last_release_version_ = config.release_version;
  last_yaml_config_ = config.yaml_config;
  last_config_ = config;
  call_log_.push_back("Init");
  return init_result_;
}

void MockUpdater::ValidateNextBootPatch() {
  validate_count_++;
  call_log_.push_back("ValidateNextBootPatch");
}

std::string MockUpdater::NextBootPatchPath() {
  call_log_.push_back("NextBootPatchPath");
  return next_boot_patch_path_;
}

std::string MockUpdater::NextBootPatchAssetsDir() {
  call_log_.push_back("NextBootPatchAssetsDir");
  return next_boot_patch_assets_dir_;
}

void MockUpdater::DoReportLaunchStart() {
  launch_start_count_++;
  call_log_.push_back("ReportLaunchStart");
}

void MockUpdater::DoReportLaunchSuccess() {
  launch_success_count_++;
  call_log_.push_back("ReportLaunchSuccess");
}

void MockUpdater::DoReportLaunchFailure() {
  launch_failure_count_++;
  call_log_.push_back("ReportLaunchFailure");
}

void MockUpdater::DoReportLaunchPaused() {
  launch_paused_count_++;
  call_log_.push_back("ReportLaunchPaused");
}

void MockUpdater::DoReportLaunchResumed() {
  launch_resumed_count_++;
  call_log_.push_back("ReportLaunchResumed");
}

bool MockUpdater::ShouldAutoUpdate() {
  call_log_.push_back("ShouldAutoUpdate");
  return should_auto_update_;
}

void MockUpdater::StartUpdateThread() {
  start_update_thread_count_++;
  call_log_.push_back("StartUpdateThread");
}

uintptr_t MockUpdater::CurrentBootPatchNumber() {
  return current_boot_patch_number_;
}

bool MockUpdater::IsCrashReportingEnabled() {
  return crash_reporting_enabled_;
}

void MockUpdater::ReportCrash(int32_t exception_class_id,
                              uint8_t signal,
                              uint8_t frame_count,
                              const uint8_t* image_kinds,
                              const uint64_t* pc_offsets) {
  CrashReport report;
  report.exception_class_id = exception_class_id;
  report.signal = signal;
  if (frame_count > 0 && image_kinds != nullptr && pc_offsets != nullptr) {
    report.image_kinds.assign(image_kinds, image_kinds + frame_count);
    report.pc_offsets.assign(pc_offsets, pc_offsets + frame_count);
  }
  crash_reports_.push_back(std::move(report));
  call_log_.push_back("ReportCrash");
}

void MockUpdater::Reset() {
  init_count_ = 0;
  validate_count_ = 0;
  launch_start_count_ = 0;
  launch_success_count_ = 0;
  launch_failure_count_ = 0;
  launch_paused_count_ = 0;
  launch_resumed_count_ = 0;
  start_update_thread_count_ = 0;
  init_result_ = true;
  should_auto_update_ = false;
  current_boot_patch_number_ = 0;
  crash_reporting_enabled_ = false;
  next_boot_patch_path_.clear();
  next_boot_patch_assets_dir_.clear();
  last_release_version_.clear();
  last_yaml_config_.clear();
  last_config_ = AppConfig();
  crash_reports_.clear();
  call_log_.clear();
}

}  // namespace shorebird
}  // namespace flutter
