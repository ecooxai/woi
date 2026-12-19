cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "control_overlay.cc"
  "clipboard_files.cc"
  "live_replay.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::X11)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::XI)

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# my_application.cc interposes fl_dart_project_new() (the renderer choice for
# windows that plugins create); export it so shared libraries bind to it.
target_link_options(${BINARY_NAME} PRIVATE "LINKER:--export-dynamic-symbol=fl_dart_project_new")

# live_replay.cc uses the C++ classes of flutter_webrtc: same language level and
# defines as the plugin's own build, and its headers as system headers (they do
# not compile cleanly with -Wall -Werror).
set(WEBRTC_PLUGIN_DIR "${FLUTTER_MANAGED_DIR}/ephemeral/.plugin_symlinks/flutter_webrtc")
set_source_files_properties("live_replay.cc" PROPERTIES
  COMPILE_DEFINITIONS "RTC_DESKTOP_DEVICE"
  COMPILE_OPTIONS "-std=gnu++17;-isystem${WEBRTC_PLUGIN_DIR}/linux;-isystem${WEBRTC_PLUGIN_DIR}/linux/flutter/include;-isystem${WEBRTC_PLUGIN_DIR}/common/cpp/include;-isystem${WEBRTC_PLUGIN_DIR}/third_party/libwebrtc/include")
