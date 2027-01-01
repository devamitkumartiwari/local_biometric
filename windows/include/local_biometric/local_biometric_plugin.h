#ifndef FLUTTER_PLUGIN_LOCAL_BIOMETRIC_PLUGIN_H_
#define FLUTTER_PLUGIN_LOCAL_BIOMETRIC_PLUGIN_H_

#include <flutter_plugin_registrar.h>

#ifdef FLUTTER_PLUGIN_IMPL
#define FLUTTER_PLUGIN_EXPORT __declspec(dllexport)
#else
#define FLUTTER_PLUGIN_EXPORT __declspec(dllimport)
#endif

#if defined(__cplusplus)
extern "C" {
#endif

// Called by the app's generated_plugin_registrant.cc (the name comes from `pluginClass` in
// pubspec.yaml).
FLUTTER_PLUGIN_EXPORT void LocalBiometricPluginRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar);

#if defined(__cplusplus)
}  // extern "C"
#endif

#endif  // FLUTTER_PLUGIN_LOCAL_BIOMETRIC_PLUGIN_H_
