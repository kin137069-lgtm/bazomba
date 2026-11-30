#ifndef NX_COMPAT_CORECRT_MALLOC_H
#define NX_COMPAT_CORECRT_MALLOC_H
#include <stdlib.h>
#if defined(__APPLE__)
#include <malloc/malloc.h>
#else
#include <malloc.h>
#endif
#endif
