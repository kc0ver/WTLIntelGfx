# NativeXe — native/air-to-nir（占位构建；M0 之后接 Mesa NIR 头文件）
cmake_minimum_required(VERSION 3.20)
project(nx_air_to_nir CXX)

add_library(nx_air STATIC
    src/air_reader.cpp
    src/air_to_nir.cpp
)
target_include_directories(nx_air PUBLIC include)
target_compile_features(nx_air PRIVATE cxx_std_20)

# TODO(M0): find_path(NIR_INCLUDE_DIR nir/nir.h HINTS ~/src/mesa/src/compiler/nir)
#           target_include_directories(nx_air PRIVATE ${NIR_INCLUDE_DIR})
# 见 docs/native/dependencies.md
