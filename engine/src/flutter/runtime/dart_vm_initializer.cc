// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/runtime/dart_vm_initializer.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <string>

#include "flutter/fml/logging.h"
#include "flutter/fml/trace_event.h"
#include "flutter/lib/ui/ui_dart_state.h"
#include "flutter/lib/ui/window/platform_configuration.h"
#include "flutter/shell/common/shorebird/updater.h"
#include "third_party/tonic/converter/dart_converter.h"
#include "third_party/tonic/logging/dart_error.h"

#include "dart_timestamp_provider.h"

namespace {
// Tracks whether Dart has been initialized and if it is safe to call Dart
// APIs.
static std::atomic<bool> gDartInitialized;

void LogUnhandledException(Dart_Handle exception_handle,
                           Dart_Handle stack_trace_handle) {
  const std::string error =
      tonic::StdStringFromDart(Dart_ToString(exception_handle));
  const std::string stack_trace =
      tonic::StdStringFromDart(Dart_ToString(stack_trace_handle));

  auto state = flutter::UIDartState::Current();
  if (state && state->unhandled_exception_callback()) {
    auto callback = state->unhandled_exception_callback();
    if (callback(error, stack_trace)) {
      return;
    }
  }

  // Either the exception handler was not set or it could not handle the
  // error, just log the exception.
  FML_LOG(ERROR) << "Unhandled Exception: " << error << std::endl
                 << stack_trace;
}

void ReportShorebirdDartCrash(Dart_Handle exception_handle,
                              Dart_Handle stack_trace_handle) {
  auto& updater = flutter::shorebird::Updater::Instance();
  if (!updater.IsCrashReportingEnabled()) {
    return;
  }
  const int32_t exception_class_id = Dart_GetExceptionClassId(exception_handle);
  // Frames in no image (VM stubs, deferred units) are dropped below, so read
  // more raw frames than we report and cap after dropping them; otherwise
  // such frames near the top would take slots deeper Dart frames could fill.
  // 4x is a bound, not a guarantee: a stack with more such frames than that
  // near the top still reports fewer than kMaxCrashFrames.
  constexpr size_t kMaxRawCrashFrames = 4 * flutter::shorebird::kMaxCrashFrames;
  std::array<uint64_t, kMaxRawCrashFrames> raw_offsets;
  std::array<uint8_t, kMaxRawCrashFrames> raw_images;
  const intptr_t raw_count = Dart_GetStackTracePcOffsets(
      stack_trace_handle, raw_offsets.data(), raw_images.data(),
      static_cast<intptr_t>(kMaxRawCrashFrames));
  // The VM says which image each frame's code is in, but can't tell an
  // Android patch (a full snapshot with no base) from a release, so it
  // reports the isolate's own snapshot. That is the patch when one is
  // booted, else the release. Base is the release a linked patch runs
  // against. Frames in no image (stubs, JIT) have no offset to symbolicate.
  const bool patch_booted = updater.CurrentBootPatchNumber() > 0;
  std::array<uint64_t, flutter::shorebird::kMaxCrashFrames> pc_offsets;
  std::array<uint8_t, flutter::shorebird::kMaxCrashFrames> image_kinds;
  uint8_t frame_count = 0;
  const intptr_t count =
      std::min<intptr_t>(raw_count, static_cast<intptr_t>(kMaxRawCrashFrames));
  for (intptr_t i = 0;
       i < count && frame_count < flutter::shorebird::kMaxCrashFrames; ++i) {
    uint8_t kind;
    switch (raw_images[i]) {
      case Dart_StackFrameImage_Base:
        kind = flutter::shorebird::kCrashImageRelease;
        break;
      case Dart_StackFrameImage_Isolate:
        kind = patch_booted ? flutter::shorebird::kCrashImageVmcode
                            : flutter::shorebird::kCrashImageRelease;
        break;
      default:
        continue;
    }
    pc_offsets[frame_count] = raw_offsets[i];
    image_kinds[frame_count] = kind;
    ++frame_count;
  }
  updater.ReportCrash(exception_class_id, /*signal=*/0, frame_count,
                      frame_count > 0 ? image_kinds.data() : nullptr,
                      frame_count > 0 ? pc_offsets.data() : nullptr);
}

void ReportUnhandledException(Dart_Handle exception_handle,
                              Dart_Handle stack_trace_handle) {
  ReportShorebirdDartCrash(exception_handle, stack_trace_handle);
  // Hooks.dart will call the error handler on PlatformDispatcher if it is
  // not null. If it is null, returns false, fall into the !handled branch
  // below and log.
  // If it is not null, defer to the return value of that closure
  // to determine whether to report via logging.
  bool handled = false;
  auto state = flutter::UIDartState::Current();
  if (!state || !state->platform_configuration()) {
    LogUnhandledException(exception_handle, stack_trace_handle);
    return;
  }
  auto on_error = state->platform_configuration()->on_error();
  if (on_error) {
    FML_DCHECK(!Dart_IsNull(on_error));
    Dart_Handle args[2];
    args[0] = exception_handle;
    args[1] = stack_trace_handle;
    Dart_Handle on_error_result = Dart_InvokeClosure(on_error, 2, args);

    // An exception was thrown by the exception handler.
    if (Dart_IsError(on_error_result)) {
      LogUnhandledException(Dart_ErrorGetException(on_error_result),
                            Dart_ErrorGetStackTrace(on_error_result));

      handled = false;
    } else {
      handled = tonic::DartConverter<bool>::FromDart(on_error_result);
    }
    if (!handled) {
      LogUnhandledException(exception_handle, stack_trace_handle);
    }
  }
}
}  // namespace

void DartVMInitializer::Initialize(Dart_InitializeParams* params,
                                   bool enable_timeline_event_handler,
                                   bool trace_systrace) {
  FML_DCHECK(!gDartInitialized);

  char* error = Dart_Initialize(params);
  if (error) {
    FML_LOG(FATAL) << "Error while initializing the Dart VM: " << error;
    ::free(error);
  } else {
    gDartInitialized = true;
  }

  if (enable_timeline_event_handler) {
    if (!trace_systrace) {
      // Systrace on all platforms except Fuchsia ignores the timestamp provided
      // here. On Android in particular, calls to get the system clock show up
      // in profiles.
      // Fuchsia does not use the TraceSetTimelineMicrosSource.
      fml::tracing::TraceSetTimelineMicrosSource(Dart_TimelineGetMicros);
    } else {
      fml::tracing::TraceSetTimelineMicrosSource(
          []() -> int64_t { return -1; });
    }
    fml::tracing::TraceSetTimelineEventHandler(LogDartTimelineEvent);
  }

  fml::TimePoint::SetClockSource(flutter::DartTimelineTicksSinceEpoch);
  tonic::SetUnhandledExceptionReporter(&ReportUnhandledException);
}

void DartVMInitializer::Cleanup() {
  FML_DCHECK(gDartInitialized);

  // Dart_RecordTimelineEvent is unsafe during a concurrent call to Dart_Cleanup
  // because Dart_Cleanup will destroy the timeline recorder.  Clear the
  // initialized flag so that future calls to LogDartTimelineEvent will not
  // call Dart_RecordTimelineEvent.
  //
  // Note that this is inherently racy.  If a thread sees that gDartInitialized
  // is set and proceeds to call Dart_RecordTimelineEvent shortly before another
  // thread calls Dart_Cleanup, then the Dart_RecordTimelineEvent call may crash
  // if Dart_Cleanup deletes the timeline before Dart_RecordTimelineEvent
  // completes. In practice this is unlikely because Dart_Cleanup does
  // significant other work before deleting the timeline.
  //
  // The engine can not safely guard Dart_Cleanup and LogDartTimelineEvent with
  // a lock due to the risk of deadlocks.  Dart_Cleanup waits for various
  // Dart-owned threads to shut down.  If one of those threads invokes an engine
  // callback that calls LogDartTimelineEvent while the Dart_Cleanup thread owns
  // the lock, then Dart_Cleanup would deadlock.
  gDartInitialized = false;

  char* error = Dart_Cleanup();
  if (error) {
    FML_LOG(FATAL) << "Error while cleaning up the Dart VM: " << error;
    ::free(error);
  }
}

void DartVMInitializer::LogDartTimelineEvent(const char* label,
                                             int64_t timestamp0,
                                             int64_t timestamp1_or_async_id,
                                             intptr_t flow_id_count,
                                             const int64_t* flow_ids,
                                             Dart_Timeline_Event_Type type,
                                             intptr_t argument_count,
                                             const char** argument_names,
                                             const char** argument_values) {
  if (gDartInitialized) {
    Dart_RecordTimelineEvent(label, timestamp0, timestamp1_or_async_id,
                             flow_id_count, flow_ids, type, argument_count,
                             argument_names, argument_values);
  }
}
