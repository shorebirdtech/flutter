#include "flutter/shell/platform/linux/fl_shorebird.h"

#include <fstream>
#include <sstream>
#include <string>

#include "flutter/fml/file.h"
#include "flutter/fml/logging.h"
#include "flutter/fml/paths.h"
#include "flutter/shell/common/shorebird/shorebird.h"
#include "third_party/tonic/filesystem/filesystem/file.h"

// Namespaced to avoid Google style warnings.
namespace flutter {

gboolean SetUpShorebird(const char* assets_path, std::string& patch_path) {
  auto shorebird_yaml_path =
      fml::paths::JoinPaths({assets_path, "shorebird.yaml"});
  std::string shorebird_yaml_contents("");
  if (!filesystem::ReadFileToString(shorebird_yaml_path,
                                    &shorebird_yaml_contents)) {
    FML_LOG(ERROR) << "Failed to read shorebird.yaml.";
    return false;
  }

  std::string code_cache_path =
      fml::paths::JoinPaths({g_get_home_dir(), ".shorebird_cache"});
  auto executable_location = fml::paths::GetExecutableDirectoryPath().second;
  auto app_path =
      fml::paths::JoinPaths({executable_location, "lib", "libapp.so"});
  auto version_json_path = fml::paths::JoinPaths({assets_path, "version.json"});
  std::ifstream input(version_json_path);
  if (!input) {
    return false;
  }
  std::string json_contents{std::istreambuf_iterator<char>(input),
                            std::istreambuf_iterator<char>()};

  auto release_version = ParseVersionJson(json_contents);
  if (!release_version) {
    FML_LOG(ERROR) << "Failed to read the app's version from version.json.";
    return false;
  }

  ShorebirdConfigArgs shorebird_args(code_cache_path, code_cache_path,
                                     {app_path}, shorebird_yaml_contents,
                                     *release_version);
  return ConfigureShorebird(shorebird_args, patch_path);
}

}  // namespace flutter
