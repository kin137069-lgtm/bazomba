# iOS build of DXVK Sarek 1.14.1 -> MoltenVK -> Metal.
# Mirrors cmake/dxvk-sarek.cmake (Switch/Horizon): same Sarek sources,
# same shader-header generation, same d3d9 bridge -- only the platform
# layer differs (src/ios/dxvk/* instead of src/nx/dxvk/sarek_horizon*,
# VK_USE_PLATFORM_METAL_EXT instead of VK_USE_PLATFORM_VI_NN, MoltenVK
# instead of Mesa NVK as the Vulkan driver).
get_filename_component(IOS_PROJECT_ROOT "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
set(IOS_DXVK_SAREK_SOURCE "${IOS_PROJECT_ROOT}/deps/dxvk-sarek-1.14.1" CACHE PATH "Pinned DXVK Sarek 1.14.1 source")
set(IOS_DXVK_NATIVE_HEADERS "${IOS_PROJECT_ROOT}/deps/dxvk/include/native" CACHE PATH "DXVK portable COM declarations")
find_program(IOS_HOST_PYTHON python3 HINTS /usr/bin NO_CMAKE_FIND_ROOT_PATH REQUIRED)
find_program(IOS_GLSLANG glslangValidator HINTS /opt/homebrew/bin /usr/local/bin NO_CMAKE_FIND_ROOT_PATH REQUIRED)
execute_process(COMMAND "${IOS_HOST_PYTHON}" "${IOS_PROJECT_ROOT}/tools/ios/patch-dxvk-sarek.py" "${IOS_DXVK_SAREK_SOURCE}"
    COMMAND_ERROR_IS_FATAL ANY)
set(IOS_DXVK_GENERATED "${CMAKE_CURRENT_BINARY_DIR}/dxvk-generated-ios")
file(MAKE_DIRECTORY "${IOS_DXVK_GENERATED}")
file(WRITE "${IOS_DXVK_GENERATED}/version.h" "#define DXVK_VERSION \"1.14.1-kisak-ios\"\n")
file(WRITE "${IOS_DXVK_GENERATED}/nx_renderer_build.h"
    "#define NX_RENDERER_LABEL \"DXVK Sarek 1.14.1 iOS/MoltenVK\"\n#define NX_RENDERER_CACHE \"dxvk-sarek-1.14.1-ios\"\n#define NX_RENDERER_CONFIG \"dxvk-sarek-ios.conf\"\n#define NX_MESA_VERSION \"MoltenVK\"\n")
# Apple has no <malloc.h>; a few Sarek sources include it. This shim
# redirects it at the include path (searched before the system paths).
file(MAKE_DIRECTORY "${IOS_DXVK_GENERATED}/ios_shims")
file(WRITE "${IOS_DXVK_GENERATED}/ios_shims/malloc.h"
    "#pragma once\n"
    "/* Apple has no <malloc.h>: Sarek sources include it for memalign. */\n"
    "#include <stdlib.h>\n"
    "#include <malloc/malloc.h>\n"
    "static inline void *memalign(size_t alignment, size_t size) {\n"
    "    void *p = NULL;\n"
    "    return posix_memalign(&p, alignment, size) == 0 ? p : NULL;\n"
    "}\n")
set(IOS_SAREK_SOURCES)
foreach(part util spirv vulkan dxvk dxso d3d9)
    file(READ "${IOS_DXVK_SAREK_SOURCE}/src/${part}/meson.build" manifest)
    string(REGEX MATCHALL "'[^']+\\.(cpp|c)'" source_files "${manifest}")
    foreach(entry IN LISTS source_files)
        string(REPLACE "'" "" entry "${entry}")
        if(NOT entry MATCHES "(dxvk_open(vr|xr)|util_shared_res|util_monitor|util_string)\\.cpp$")
            list(APPEND IOS_SAREK_SOURCES "${IOS_DXVK_SAREK_SOURCE}/src/${part}/${entry}")
        endif()
    endforeach()
endforeach()
list(APPEND IOS_SAREK_SOURCES "${IOS_PROJECT_ROOT}/src/ios/dxvk/ios_horizon.cpp"
    "${IOS_PROJECT_ROOT}/src/nx/dxvk/sarek_string.cpp" "${IOS_PROJECT_ROOT}/src/ios/dxvk/ios_alloc.cpp")
set(IOS_SAREK_SHADERS)
foreach(part dxvk d3d9)
    file(READ "${IOS_DXVK_SAREK_SOURCE}/src/${part}/meson.build" manifest)
    string(REGEX MATCHALL "'[^']+\\.(vert|frag|geom|comp)'" shader_files "${manifest}")
    foreach(entry IN LISTS shader_files)
        string(REPLACE "'" "" entry "${entry}")
        get_filename_component(shader_name "${entry}" NAME_WE)
        set(header "${IOS_DXVK_GENERATED}/${shader_name}.h")
        add_custom_command(OUTPUT "${header}"
            COMMAND "${IOS_GLSLANG}" --quiet -V --vn "${shader_name}" "${IOS_DXVK_SAREK_SOURCE}/src/${part}/${entry}" -o "${header}"
            DEPENDS "${IOS_DXVK_SAREK_SOURCE}/src/${part}/${entry}" VERBATIM)
        list(APPEND IOS_SAREK_SHADERS "${header}")
    endforeach()
endforeach()
add_library(ios_dxvk_native STATIC ${IOS_SAREK_SOURCES} ${IOS_SAREK_SHADERS})
target_compile_features(ios_dxvk_native PUBLIC cxx_std_20)
target_compile_definitions(ios_dxvk_native PUBLIC NX_DXVK_SAREK VK_USE_PLATFORM_METAL_EXT)
target_compile_options(ios_dxvk_native PRIVATE -O2 -fno-strict-aliasing -ffunction-sections -fdata-sections
    -Wno-unused-parameter -Wno-missing-field-initializers)
target_compile_options(ios_dxvk_native PUBLIC "$<$<COMPILE_LANGUAGE:CXX>:SHELL:-include ${IOS_PROJECT_ROOT}/src/ios/dxvk/ios_horizon.h>")
target_include_directories(ios_dxvk_native PUBLIC
    "${IOS_DXVK_NATIVE_HEADERS}" "${IOS_DXVK_NATIVE_HEADERS}/windows" "${IOS_DXVK_NATIVE_HEADERS}/directx"
    "${IOS_DXVK_SAREK_SOURCE}/include" "${IOS_DXVK_SAREK_SOURCE}/include/vulkan/include" "${IOS_DXVK_SAREK_SOURCE}/include/spirv/include"
    "${IOS_DXVK_SAREK_SOURCE}/src" "${IOS_DXVK_GENERATED}" "${IOS_DXVK_GENERATED}/ios_shims")
execute_process(COMMAND "${IOS_HOST_PYTHON}" "${IOS_PROJECT_ROOT}/tools/nx/gen-d3d9-bridge.py"
    "${IOS_PROJECT_ROOT}/src/ios/compat/d3d9.h" "${IOS_DXVK_GENERATED}/d3d9_forwarders.inc" ios COMMAND_ERROR_IS_FATAL ANY)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${IOS_PROJECT_ROOT}/src/ios/compat/d3d9.h" "${IOS_PROJECT_ROOT}/tools/nx/gen-d3d9-bridge.py" "${IOS_PROJECT_ROOT}/tools/ios/patch-dxvk-sarek.py")
add_library(ios_d3d9_bridge STATIC "${IOS_PROJECT_ROOT}/src/nx/dxvk/d3d9_bridge.cpp"
    "${IOS_PROJECT_ROOT}/src/nx/dxvk/horizon_stats.cpp" "${IOS_PROJECT_ROOT}/src/ios/dxvk/ios_threads.cpp")
target_compile_definitions(ios_d3d9_bridge PRIVATE NX_DXVK)
target_compile_options(ios_d3d9_bridge PRIVATE -O2 -fno-strict-aliasing -ffunction-sections -fdata-sections)
target_include_directories(ios_d3d9_bridge PRIVATE
    "${IOS_PROJECT_ROOT}/src/ios/dxvk" "${IOS_DXVK_GENERATED}"
    "${IOS_DXVK_NATIVE_HEADERS}" "${IOS_DXVK_NATIVE_HEADERS}/windows" "${IOS_DXVK_NATIVE_HEADERS}/directx"
    "${IOS_DXVK_SAREK_SOURCE}/include" "${IOS_DXVK_SAREK_SOURCE}/include/vulkan/include" "${IOS_DXVK_SAREK_SOURCE}/include/spirv/include"
    "${IOS_DXVK_SAREK_SOURCE}/src")
target_link_libraries(ios_d3d9_bridge PRIVATE ios_dxvk_native)
