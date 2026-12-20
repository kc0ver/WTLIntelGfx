# NativeXe — native/xe-cmd（当前不依赖 Mesa）
cmake_minimum_required(VERSION 3.20)
project(nx_xe_cmd CXX)

add_library(nx_cmd STATIC
    src/nx_cmd_buffer.cpp
)
target_include_directories(nx_cmd PUBLIC include)
target_compile_features(nx_cmd PRIVATE cxx_std_20)

# TODO(M0): 加入 genxml 生成的打包代码（从 Mesa 的构建目录取 genX_pack.h 并编译对应 .c）：
#   target_sources(nx_cmd PRIVATE src/nx_state_compute.cpp src/nx_state_3d.cpp)
# 见 docs/native/dependencies.md
