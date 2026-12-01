// ios_threads.cpp -- DXVK thread setup for iOS. No core affinity on iOS
// (the OS schedules); thread names go through Apple's single-argument
// pthread_setname_np. Also provides the NxProf profiler hooks the bridge
// calls: profiling is off on iOS (src/nx/nx_prof.cpp is Switch-only), so
// they report disabled and the GPU-scope code in the bridge stays inert.
#include <pthread.h>
#include <cstdio>
#include <cstring>

extern "C" void NX_DxvkInitThreadAffinity() {}

extern "C" void NX_DxvkSetThreadName(const char* name) {
    if (name) pthread_setname_np(name);
}

// NxProf (src/universal/profile.h): disabled on iOS.
bool NxProf_Enabled() { return false; }
int NxProf_GpuScopeCount() { return 0; }
const char* NxProf_GpuScopeName(int) { return ""; }
