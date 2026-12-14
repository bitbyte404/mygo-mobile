// Compiles the mygojs bridge (native/mygojs.c) straight into the Runner
// executable on iOS, where apps may not ship their own .dylib/.so. Dart finds
// the mg_* symbols with DynamicLibrary.process() (see js_engine.dart); they are
// marked visibility("default") + used, and Runner's STRIP_STYLE is non-global
// so they survive dead-stripping and stripping. QuickJS-ng itself is compiled
// by quickjs_bridge.c.
#pragma clang diagnostic ignored "-Weverything"
#include "../../native/mygojs.c"
