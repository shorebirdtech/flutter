#ifndef FLUTTER_SHELL_COMMON_SHOREBIRD_SHOREBIRD_H_
#define FLUTTER_SHELL_COMMON_SHOREBIRD_SHOREBIRD_H_

#include <functional>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "flutter/common/settings.h"
#include "flutter/fml/memory/ref_ptr.h"
#include "shell/platform/embedder/embedder.h"

namespace flutter {

class DartSnapshot;

/// Version and build number of the release.
/// Used by ShorebirdConfigArgs.
struct ReleaseVersion {
  std::string version;
  std::string build_number;
};

/// Arguments for ConfigureShorebird.
struct ShorebirdConfigArgs {
  /// Where the updater caches downloaded patches.
  std::string code_cache_path;
  /// Where the updater keeps state that outlives a release, such as its
  /// client id.
  std::string app_storage_path;
  /// The release's own AOT library, as the platform finds it. Android and iOS
  /// pass every candidate path in Settings::application_library_paths.
  std::vector<std::string> release_app_library_paths;
  std::string shorebird_yaml;
  /// The host app's version, as the platform reads it. An add-to-app module
  /// whose shorebird.yaml carries its own release_version reports that one
  /// instead, and the updater sends this as the host's version.
  ReleaseVersion release_version;
  /// The host app's bundle identifier (Android package name, iOS bundle ID),
  /// or empty where the platform doesn't pass one.
  std::string host_bundle_id;

  ShorebirdConfigArgs(std::string code_cache_path,
                      std::string app_storage_path,
                      std::vector<std::string> release_app_library_paths,
                      std::string shorebird_yaml,
                      ReleaseVersion release_version,
                      std::string host_bundle_id = "")
      : code_cache_path(std::move(code_cache_path)),
        app_storage_path(std::move(app_storage_path)),
        release_app_library_paths(std::move(release_app_library_paths)),
        shorebird_yaml(std::move(shorebird_yaml)),
        release_version(std::move(release_version)),
        host_bundle_id(std::move(host_bundle_id)) {}
};

/// Initializes the updater and picks the patch to boot. Every platform calls
/// this. Sets |patch_path| to that patch, or clears it when there is none.
/// Returns whether the updater initialized in this call.
///
/// Desktop embedders load |patch_path| with LoadPatchOrBase. Android and iOS
/// hand it to the Shell with ApplyPatchToSettings.
bool ConfigureShorebird(const ShorebirdConfigArgs& args,
                        std::string& patch_path);

/// Loads the AOT code for this boot with |load|, which returns whether it
/// loaded the library at the path it is given. Tries |patch_path| first,
/// unless it is empty. If the patch does not load, reports the launch as
/// failed, so the updater marks the patch bad and sends a failure event, and
/// loads |base_path|, the release's own code, instead. Returns whether the
/// last load succeeded. Used by the desktop embedders, which load the AOT
/// library themselves before any Shell exists.
bool LoadPatchOrBase(const std::string& patch_path,
                     const std::string& base_path,
                     const std::function<bool(const std::string&)>& load);

/// Points |settings| at |patch_path|, unless it is empty, so the Shell boots
/// the patch. Used by Android and iOS, whose Shell resolves the AOT code from
/// Settings::application_library_paths.
///
/// On Android, where the patch replaces the release's library, the patch is
/// first checked with |can_load| (by default PatchHasSnapshots). If it can't
/// be loaded, |settings| keep the release's code and the launch is reported
/// failed, as LoadPatchOrBase does on desktop. |can_load| is unused on iOS.
void ApplyPatchToSettings(const std::string& patch_path, Settings& settings);
void ApplyPatchToSettings(
    const std::string& patch_path,
    Settings& settings,
    const std::function<bool(const std::string&)>& can_load);

/// Whether |patch_path| opens as a library exporting all four Dart AOT
/// snapshot symbols.
bool PatchHasSnapshots(const std::string& patch_path);

/// Used for reading app_id from shorebird.yaml.
/// Exposed for testing.
std::string GetValueFromYaml(const std::string& yaml, const std::string& key);

/// Reads the release's version from the contents of the version.json that
/// flutter_tools bundles with the app's assets. |build_number| is empty when
/// the app's pubspec version has none (`version: 1.0.0`), as flutter_tools then
/// leaves the key out. Returns nullopt when there is no version to read.
std::optional<ReleaseVersion> ParseVersionJson(const std::string& json);

}  // namespace flutter

#endif  // FLUTTER_SHELL_COMMON_SHOREBIRD_SHOREBIRD_H_
