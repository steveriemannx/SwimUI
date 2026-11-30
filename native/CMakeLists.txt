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

# ---------------------------------------------------------------------------
# The binding library
# ---------------------------------------------------------------------------
add_library(swimdui SHARED
  src/shim.cpp
  src/shape.cpp
  src/png.cpp
)

target_include_directories(swimdui
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include"
  PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src"
)

# The fallback resource directory compiled into the library: a program started
# outside the build tree (./bin/Swim run ...) still finds dui's themes.
set(SWIMDUI_RESOURCE_DIR "${DUI_PREFIX}/share/dui/resources")
target_compile_definitions(swimdui PRIVATE
  SWIMDUI_BUILD=1
  SWIMDUI_DEFAULT_RESOURCE_DIR="${SWIMDUI_RESOURCE_DIR}"
)

target_link_libraries(swimdui PRIVATE dui::dui)

if(WIN32)
  target_compile_definitions(swimdui PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN)
else()
  target_compile_options(swimdui PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()

# dui's installed headers select the X11 backend unless DUI_WAYLAND is defined.
# A dui built for Wayland needs the same definition in its consumers.
option(SWIMDUI_WAYLAND "Build the binding against a dui that was built for Wayland" OFF)
if(SWIMDUI_WAYLAND)
  target_compile_definitions(swimdui PUBLIC DUI_WAYLAND=1)
endif()

set_target_properties(swimdui PROPERTIES
  OUTPUT_NAME swimdui
  VERSION 1.0.0
  SOVERSION 1
  # A plain lib/libswimdui.<ext> next to lib/, not a framework or a bundle.
  MACOSX_RPATH ON
)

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

install(TARGETS swimdui
  LIBRARY DESTINATION lib
  RUNTIME DESTINATION bin
  ARCHIVE DESTINATION lib)
install(DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/include/" DESTINATION include)
install(DIRECTORY "${SWIMDUI_STAGED_RESOURCES}/" DESTINATION share/swimui/resources)

message(STATUS "swimdui: dui from ${DUI_PREFIX}")
message(STATUS "swimdui: resources from ${DUI_RESOURCES_DIR}")
message(STATUS "swimdui: library -> ${CMAKE_CURRENT_BINARY_DIR}/${CMAKE_SHARED_LIBRARY_PREFIX}swimdui${CMAKE_SHARED_LIBRARY_SUFFIX}")
