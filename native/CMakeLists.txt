# native/CMakeLists.txt -- the native `Dui` binding library of SwimUI.
#
# Builds `libswimdui` -- the flat C ABI of include/swimdui.h over dui -- and
# stages dui's theme resources next to it.  The library is a shared object: the
# compiler links every Swim program that imports the `Dui` module against it.
#
#   cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release
#   cmake --build build/native
#
# dui itself is consumed as an installed CMake package (dui::dui), exactly as
# pydui, DuiSharp and ruby_dui do:
#
#   cmake --install <dui>/build --prefix .dui-prefix
#
# so `-DDUI_PREFIX=/where/dui/is/installed` selects the dui to link (default:
# .dui-prefix next to this repository; the build also accepts the DUI_PREFIX
# environment variable, and CMAKE_PREFIX_PATH works too).
#
# Platforms: Windows (MSVC or clang-cl, Win32 backend), macOS (Cocoa), Linux
# and FreeBSD (X11, or Wayland with -DSWIMDUI_WAYLAND=ON).  The binding's own
# code is platform-neutral C++20: windows, input, threads, DPI scaling and the
# module path all come from dui, which has one implementation per platform
# (dui_config.h picks it).  What is left for this file is
#
#   * the link closure dui's package does not carry itself -- threads, libm,
#     libdl, libexecinfo, MSVC's runtime flavour;
#   * the output-directory and library-name rules the compiler's linker
#     expects: `-L<dir> -lswimdui` (examples/ui/Dui.link), which the MSVC
#     driver spells `/LIBPATH:<dir> swimdui.lib`, so the import library and the
#     DLL must sit directly in the build directory -- not in a Visual Studio
#     per-config subdirectory -- and the DLL must be named `swimdui.dll`
#     (CMake's default on Windows: no `lib` prefix, no version suffix).
cmake_minimum_required(VERSION 3.25)

project(swimdui CXX)

if(CMAKE_CURRENT_SOURCE_DIR STREQUAL CMAKE_CURRENT_BINARY_DIR)
  message(FATAL_ERROR "Prevented in-tree build. Run: cmake -S native -B build/native")
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()

# ---------------------------------------------------------------------------
# Where dui is
# ---------------------------------------------------------------------------
if(NOT DEFINED DUI_PREFIX AND DEFINED ENV{DUI_PREFIX})
  set(DUI_PREFIX "$ENV{DUI_PREFIX}")
endif()
if(NOT DEFINED DUI_PREFIX)
  set(DUI_PREFIX "${CMAKE_CURRENT_SOURCE_DIR}/../.dui-prefix")
endif()
# A Windows path may arrive as `D:\dui-install`: normalize the separators before
# the path is used in the package search, in the stage/install rules and in the
# string literal generated below (a backslash would be an escape sequence
# there).
file(TO_CMAKE_PATH "${DUI_PREFIX}" DUI_PREFIX)
get_filename_component(DUI_PREFIX "${DUI_PREFIX}" ABSOLUTE)

if(NOT EXISTS "${DUI_PREFIX}/lib/cmake/dui/duiConfig.cmake")
  message(FATAL_ERROR
    "dui is not installed at DUI_PREFIX=${DUI_PREFIX}\n"
    "Build dui, then install it into that prefix:\n"
    "  cmake --install <dui>/build --prefix ${DUI_PREFIX}\n"
    "or pass -DDUI_PREFIX=/path/to/the/installed/dui")
endif()

# On Unix outside Apple, dui links against pkg-config dependencies whose
# imported targets its installed duiConfig.cmake refers to but does not
# recreate.  Create them here first, or find_package(dui) fails with "the link
# interface of dui::dui contains PkgConfig::WAYLAND_CLIENT but the target was not
# found".  Modules pkg-config does not know are skipped, so a dui built for
# another backend still resolves the rest.
if(UNIX AND NOT APPLE)
  find_package(PkgConfig QUIET)
  if(PkgConfig_FOUND)
    foreach(_swimdui_pc EGL GLESV2 WAYLAND_CLIENT WAYLAND_CURSOR WAYLAND_EGL XKBCOMMON X11 XEXT)
      string(TOLOWER "${_swimdui_pc}" _swimdui_pc_module)
      string(REPLACE "_" "-" _swimdui_pc_module "${_swimdui_pc_module}")
      if(NOT TARGET PkgConfig::${_swimdui_pc})
        pkg_check_modules(${_swimdui_pc} QUIET IMPORTED_TARGET "${_swimdui_pc_module}")
      endif()
    endforeach()
  endif()
endif()

list(APPEND CMAKE_PREFIX_PATH "${DUI_PREFIX}")
find_package(dui CONFIG REQUIRED)

if(NOT DUI_RESOURCES_DIR OR NOT IS_DIRECTORY "${DUI_RESOURCES_DIR}")
  message(FATAL_ERROR
    "dui is installed at ${DUI_PREFIX} but its theme resources are not:\n"
    "  DUI_RESOURCES_DIR=${DUI_RESOURCES_DIR}\n"
    "Reinstall dui (cmake --install <dui>/build --prefix ${DUI_PREFIX}).")
endif()

# ---------------------------------------------------------------------------
# The toolchain: language level, warnings, MSVC runtime
# ---------------------------------------------------------------------------
if(MSVC)
  # dui's static library and Skia are compiled with a CRT flavour of their own;
  # a mismatch is a hard link error (LNK2038) rather than a silent problem, so
  # this switch only has to be flipped.  dui's CMake build uses the dynamic CRT
  # (/MD) by default, its msvc/PropertySheets scripts the static one (/MT).
  option(SWIMDUI_MSVC_STATIC_RUNTIME
    "Link the MSVC C runtime statically (/MT), matching a dui built with dui's msvc property sheets" OFF)
  if(SWIMDUI_MSVC_STATIC_RUNTIME)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
  else()
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")
  endif()
endif()

# ---------------------------------------------------------------------------
# The binding library
# ---------------------------------------------------------------------------
add_library(swimdui SHARED
  src/shim.cpp
  src/shape.cpp
  src/png.cpp
)

target_compile_features(swimdui PRIVATE cxx_std_20)

target_include_directories(swimdui
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include"
  PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${CMAKE_CURRENT_BINARY_DIR}"     # the generated swimdui_build_config.h
)

# The fallback resource directory compiled into the library: a program started
# outside the build tree (./bin/Swim run ...) still finds dui's themes.  It is
# generated into a header rather than passed as -D so that a path with
# backslashes or spaces survives as a valid C string literal.
set(SWIMDUI_RESOURCE_DIR "${DUI_PREFIX}/share/dui/resources")
set(SWIMDUI_RESOURCE_DIR_LITERAL "${SWIMDUI_RESOURCE_DIR}")
string(REPLACE "\\" "\\\\" SWIMDUI_RESOURCE_DIR_LITERAL "${SWIMDUI_RESOURCE_DIR_LITERAL}")
string(REPLACE "\"" "\\\"" SWIMDUI_RESOURCE_DIR_LITERAL "${SWIMDUI_RESOURCE_DIR_LITERAL}")
configure_file(
  "${CMAKE_CURRENT_SOURCE_DIR}/src/build_config.h.in"
  "${CMAKE_CURRENT_BINARY_DIR}/swimdui_build_config.h"
  @ONLY)

target_compile_definitions(swimdui PRIVATE SWIMDUI_BUILD=1)

target_link_libraries(swimdui PRIVATE dui::dui)

# dui is a static library, so everything it uses has to be linked into the
# binding's shared object.  Its installed package brings Skia, Freetype,
# Fontconfig, zlib and the platform frameworks/windows libraries; the pieces a
# bare toolchain still needs are added here.
if(NOT WIN32)
  # -pthread on Linux/FreeBSD (a compile flag as well as a link flag), the
  # system libc on macOS.
  set(THREADS_PREFER_PTHREAD_FLAG ON)
  find_package(Threads REQUIRED)
  target_link_libraries(swimdui PRIVATE Threads::Threads)
  if(NOT APPLE)
    target_link_libraries(swimdui PRIVATE m)
  endif()
  # Empty on macOS/FreeBSD (dlopen lives in libc), `dl` on Linux with a glibc
  # older than 2.34.
  if(CMAKE_DL_LIBS)
    target_link_libraries(swimdui PRIVATE ${CMAKE_DL_LIBS})
  endif()
endif()

# FreeBSD needs nothing beyond that: dui's FreeBSD code uses neither
# backtrace()/execinfo nor dlopen (dlopen lives in libc there), and dui's own
# archive already carries pthread and dl on its link interface.

if(WIN32)
  # dui's own Windows build attaches these to libdui, and the install export
  # lists most of them (user32, gdi32, shell32, ole32, oleaut32, imm32,
  # comctl32, dwmapi, version, winmm, ws2_32 -- see dui's
  # cmake/dui_install.cmake) but not the OpenGL/shlwapi pair dui's own
  # application target adds.  The binding's DLL carries static dui and Skia, so
  # it needs the whole set; naming SDK import libraries twice is harmless.
  target_link_libraries(swimdui PRIVATE
    ws2_32 comctl32 imm32 dwmapi gdi32 user32 shell32 ole32 oleaut32
    version winmm shlwapi opengl32 shcore)
  target_compile_definitions(swimdui PRIVATE
    WIN32_LEAN_AND_MEAN
    NOMINMAX
    UNICODE
    _UNICODE
    _CRT_SECURE_NO_WARNINGS
  )
  if(MSVC)
    # /std:c++20 comes from CMAKE_CXX_STANDARD above.  /permissive- is the
    # conformance switch (turn it off if a third-party dui/Skia header in a
    # given version needs the relaxed mode), /utf-8 keeps the sources
    # independent of the machine's ANSI code page, /Zc:__cplusplus makes
    # __cplusplus report C++20, /MP parallelizes the compile.
    option(SWIMDUI_MSVC_PERMISSIVE
      "Compile with MSVC's /permissive- conformance switch" ON)
    target_compile_options(swimdui PRIVATE /W3 /utf-8 /Zc:__cplusplus /MP)
    if(SWIMDUI_MSVC_PERMISSIVE)
      target_compile_options(swimdui PRIVATE /permissive-)
    endif()
  endif()
else()
  target_compile_options(swimdui PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()

# dui's installed headers select the X11 backend unless DUI_WAYLAND is defined.
# A dui built for Wayland needs the same definition in its consumers.
option(SWIMDUI_WAYLAND "Build the binding against a dui that was built for Wayland" OFF)
if(SWIMDUI_WAYLAND)
  target_compile_definitions(swimdui PUBLIC DUI_WAYLAND=1)
endif()

# dui's package is usually a static library, but it can be installed as a DLL
# (dui's `DUI_DLL` build); its headers then need the same switch in consumers.
get_target_property(SWIMDUI_DUI_TYPE dui::dui TYPE)
if(WIN32 AND SWIMDUI_DUI_TYPE STREQUAL "SHARED_LIBRARY")
  target_compile_definitions(swimdui PRIVATE DUI_DLL=1)
endif()

# ---------------------------------------------------------------------------
# Output layout and name: what the compiler's linker and the program's loader
# look for.
# ---------------------------------------------------------------------------
set_target_properties(swimdui PROPERTIES OUTPUT_NAME swimdui)

# Flatten the output to <build>/ (the directory the compiler gets as
# SWIMDUI_LIB_DIR): with a multi-config generator (Visual Studio, Xcode, Ninja
# Multi-Config) CMake would otherwise put the DLL in <build>/Release/ and the
# linker would not find the import library.
set(SWIMDUI_OUTPUT_DIR "${CMAKE_CURRENT_BINARY_DIR}")
set_target_properties(swimdui PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${SWIMDUI_OUTPUT_DIR}"
  LIBRARY_OUTPUT_DIRECTORY "${SWIMDUI_OUTPUT_DIR}"
  ARCHIVE_OUTPUT_DIRECTORY "${SWIMDUI_OUTPUT_DIR}")
foreach(_swimdui_config DEBUG RELEASE RELWITHDEBINFO MINSIZEREL)
  set_target_properties(swimdui PROPERTIES
    "RUNTIME_OUTPUT_DIRECTORY_${_swimdui_config}" "${SWIMDUI_OUTPUT_DIR}"
    "LIBRARY_OUTPUT_DIRECTORY_${_swimdui_config}" "${SWIMDUI_OUTPUT_DIR}"
    "ARCHIVE_OUTPUT_DIRECTORY_${_swimdui_config}" "${SWIMDUI_OUTPUT_DIR}")
endforeach()
unset(_swimdui_config)

if(NOT WIN32)
  # The versioned filename libswimdui.so.1 / libswimdui.1.dylib plus the
  # unversioned symlink the linker and the programs use.  Windows DLLs carry no
  # version in the name (the import library is the contract), so the compiler
  # must keep seeing swimdui.dll / swimdui.lib.
  set_target_properties(swimdui PROPERTIES VERSION 1.0.0 SOVERSION 1)

  # A plain lib/libswimdui.<ext> next to lib/, not a framework or a bundle.
  set_target_properties(swimdui PROPERTIES MACOSX_RPATH ON)

  # dui is linked statically, so the only runtime dependencies are system
  # libraries -- but a dui installed as a shared library would live in
  # <DUI_PREFIX>/lib, so keep that on the build-tree rpath and make the
  # installed binding look next to itself.
  if(APPLE)
    set_target_properties(swimdui PROPERTIES
      BUILD_RPATH "${DUI_PREFIX}/lib"
      INSTALL_RPATH "@loader_path/../lib;@loader_path")
  else()
    set_target_properties(swimdui PROPERTIES
      BUILD_RPATH "${DUI_PREFIX}/lib"
      INSTALL_RPATH "\$ORIGIN/../lib;\$ORIGIN")
  endif()
endif()

# The Windows loader has no rpath: a program (`Swim run` builds into the
# compiler's cache directory) finds swimdui.dll next to its own executable or
# on PATH.  The DLL therefore lands in <build>/ next to the import library, and
# the tooling has to put that directory on PATH; `install` copies both to
# <prefix>/bin and <prefix>/lib.

# The installed layout: lib/ on Unix, bin/ for the DLL and lib/ for the import
# library on Windows.
install(TARGETS swimdui
  LIBRARY DESTINATION lib
  RUNTIME DESTINATION bin
  ARCHIVE DESTINATION lib)
install(DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/include/" DESTINATION include)

# ---------------------------------------------------------------------------
# Resources: dui's themes are what the window's native controls draw with, so
# they ship with the binding (CMake sets DUI_RESOURCES_DIR in duiConfig.cmake).
# ---------------------------------------------------------------------------
set(SWIMDUI_STAGED_RESOURCES
    "${CMAKE_CURRENT_BINARY_DIR}/resources")
add_custom_target(swimdui_resources ALL
  COMMAND ${CMAKE_COMMAND} -E copy_directory
          "${DUI_RESOURCES_DIR}" "${SWIMDUI_STAGED_RESOURCES}"
  COMMENT "Staging dui's theme resources into ${SWIMDUI_STAGED_RESOURCES}")
add_dependencies(swimdui swimdui_resources)

install(DIRECTORY "${SWIMDUI_STAGED_RESOURCES}/" DESTINATION share/swimui/resources)

message(STATUS "swimdui: platform ${CMAKE_SYSTEM_NAME} (${CMAKE_CXX_COMPILER_ID} ${CMAKE_CXX_COMPILER_VERSION})")
message(STATUS "swimdui: dui from ${DUI_PREFIX}")
message(STATUS "swimdui: resources from ${DUI_RESOURCES_DIR}")
message(STATUS "swimdui: library -> ${SWIMDUI_OUTPUT_DIR}/${CMAKE_SHARED_LIBRARY_PREFIX}swimdui${CMAKE_SHARED_LIBRARY_SUFFIX}")
if(WIN32)
  message(STATUS "swimdui: import library -> ${SWIMDUI_OUTPUT_DIR}/${CMAKE_IMPORT_LIBRARY_PREFIX}swimdui${CMAKE_IMPORT_LIBRARY_SUFFIX} "
                 "(the compiler links it with -L${SWIMDUI_OUTPUT_DIR} -lswimdui)")
  message(STATUS "swimdui: at run time swimdui.dll must be next to the program or on PATH")
endif()
