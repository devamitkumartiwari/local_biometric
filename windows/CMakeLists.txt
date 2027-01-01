cmake_minimum_required(VERSION 3.14)

set(PROJECT_NAME "local_biometric")
project(${PROJECT_NAME} LANGUAGES CXX)

cmake_policy(VERSION 3.14...3.25)

set(PLUGIN_NAME "local_biometric_plugin")

list(APPEND PLUGIN_SOURCES
  "LocalBiometricPlugin.cpp"
  "LocalNCryptDecryptor.cpp"
  "local_biometric_api.g.cpp"
)

add_library(${PLUGIN_NAME} SHARED
  ${PLUGIN_SOURCES}
)

apply_standard_settings(${PLUGIN_NAME})

set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)

target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
# windowsapp: C++/WinRT (KeyCredentialManager, UserConsentVerifier). ncrypt/bcrypt are linked
# with #pragma comment in LocalNCryptDecryptor.cpp.
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter flutter_wrapper_plugin windowsapp)

set(local_biometric_bundled_libraries
  ""
  PARENT_SCOPE
)
