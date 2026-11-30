cmake_minimum_required(VERSION 3.22)
project(lsnative C CXX)

# Native helpers for the Android engine:
#  - whisper.cpp: offline speech recognition for auto captions (same as the desktop app)
#  - RNNoise: speech noise reduction (shared with the iOS engine, vendored in packages/ls_engine)

include(FetchContent)

set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(GGML_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)

FetchContent_Declare(
  whisper
  URL https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v1.9.6.tar.gz
)
FetchContent_MakeAvailable(whisper)

set(RNNOISE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../packages/ls_engine/ios/ls_engine/Sources/rnnoise)
add_library(rnnoise STATIC
  ${RNNOISE_DIR}/celt_lpc.c
  ${RNNOISE_DIR}/denoise.c
  ${RNNOISE_DIR}/kiss_fft.c
  ${RNNOISE_DIR}/pitch.c
  ${RNNOISE_DIR}/rnn.c
  ${RNNOISE_DIR}/rnn_data.c
  ${RNNOISE_DIR}/rnn_reader.c
)
target_include_directories(rnnoise PUBLIC ${RNNOISE_DIR}/include PRIVATE ${RNNOISE_DIR})
target_compile_options(rnnoise PRIVATE -O2 -Wno-everything)

add_library(lsnative SHARED native.cpp)
target_link_libraries(lsnative PRIVATE whisper rnnoise log)
