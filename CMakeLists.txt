cmake_minimum_required(VERSION 3.24)
project(mfi LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_OSX_ARCHITECTURES arm64)
set(CMAKE_OSX_DEPLOYMENT_TARGET 15.4)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

# VapourSynth headers: Homebrew ships them inside the Python package.
if(NOT VS_INCLUDE_DIR)
  execute_process(COMMAND brew --prefix vapoursynth OUTPUT_VARIABLE VS_PREFIX OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
  file(GLOB VS_HDR_CANDIDATES "${VS_PREFIX}/libexec/lib/python*/site-packages/vapoursynth/include/VapourSynth4.h"
                              "${VS_PREFIX}/include/vapoursynth/VapourSynth4.h")
  list(GET VS_HDR_CANDIDATES 0 VS_HDR)
  get_filename_component(VS_INCLUDE_DIR "${VS_HDR}" DIRECTORY)
endif()
if(NOT EXISTS "${VS_INCLUDE_DIR}/VapourSynth4.h")
  message(FATAL_ERROR "VapourSynth4.h not found; pass -DVS_INCLUDE_DIR=...")
endif()
message(STATUS "VapourSynth headers: ${VS_INCLUDE_DIR}")

# Embed the Metal source as a string; Metal.framework compiles it at runtime.
# If the offline Metal toolchain is installed
# (xcodebuild -downloadComponent MetalToolchain), shaders are also checked at
# build time so errors fail the build instead of the first playback.
set(SHADER_SRC "${CMAKE_SOURCE_DIR}/src/shaders.metal")
set(SHADER_HDR "${CMAKE_BINARY_DIR}/gen/shaders_src.h")
execute_process(COMMAND xcrun -sdk macosx metal --version RESULT_VARIABLE METAL_RC OUTPUT_QUIET ERROR_QUIET)
set(SHADER_CHECK "")
if(METAL_RC EQUAL 0)
  set(SHADER_CHECK COMMAND xcrun -sdk macosx metal -c "${SHADER_SRC}" -o "${CMAKE_BINARY_DIR}/gen/shaders.air")
else()
  message(STATUS "Offline Metal compiler not installed: shaders are checked at runtime only")
endif()
add_custom_command(
  OUTPUT "${SHADER_HDR}"
  ${SHADER_CHECK}
  COMMAND ${CMAKE_COMMAND} -DIN=${SHADER_SRC} -DOUT=${SHADER_HDR} -P "${CMAKE_SOURCE_DIR}/cmake/embed.cmake"
  DEPENDS "${SHADER_SRC}" "${CMAKE_SOURCE_DIR}/cmake/embed.cmake"
  COMMENT "Embedding Metal shaders")

add_library(mfi MODULE
  src/plugin.mm
  src/vt_engine.mm
  src/flow_engine.mm
  src/metal_color.mm
  "${SHADER_HDR}")
set_target_properties(mfi PROPERTIES PREFIX "lib" SUFFIX ".dylib")
target_include_directories(mfi PRIVATE "${VS_INCLUDE_DIR}" "${CMAKE_BINARY_DIR}/gen" src)
target_compile_options(mfi PRIVATE -fobjc-arc -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(mfi PRIVATE
  "-framework Foundation" "-framework Metal" "-framework CoreVideo"
  "-framework CoreMedia" "-framework VideoToolbox")

# Stage timing benchmark (not installed): cmake --build build --target mfi_bench
add_executable(mfi_bench EXCLUDE_FROM_ALL
  tools/bench.mm
  src/vt_engine.mm
  src/flow_engine.mm
  src/metal_color.mm
  "${SHADER_HDR}")
target_include_directories(mfi_bench PRIVATE "${CMAKE_BINARY_DIR}/gen" src)
target_compile_options(mfi_bench PRIVATE -fobjc-arc -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(mfi_bench PRIVATE
  "-framework Foundation" "-framework Metal" "-framework CoreVideo"
  "-framework CoreMedia" "-framework VideoToolbox")
