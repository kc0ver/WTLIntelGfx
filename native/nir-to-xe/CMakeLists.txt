# NativeXe — native/nir-to-xe（占位构建；M0 接 Mesa intel/compiler）
cmake_minimum_required(VERSION 3.20)
project(nx_nir_to_xe CXX)

add_library(nx_compile STATIC
    src/nx_compile.cpp
)
target_include_directories(nx_compile PUBLIC include)
target_include_directories(nx_compile PRIVATE ../air-to-nir/include)
target_compile_features(nx_compile PRIVATE cxx_std_20)

# TODO(M0): 链接 Mesa 的静态库（nir + intel/compiler + isl + genxml + util）
#           target_link_libraries(nx_compile PRIVATE nx_mesa_intel)
# 见 docs/native/dependencies.md
