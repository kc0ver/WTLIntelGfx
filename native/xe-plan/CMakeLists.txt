# NativeXe — native/xe-plan（占位构建）
cmake_minimum_required(VERSION 3.20)
project(nx_xe_plan CXX)

add_library(nx_plan STATIC
    src/nx_plan.cpp
)
target_include_directories(nx_plan PUBLIC include)
target_compile_features(nx_plan PRIVATE cxx_std_20)
# TODO(M1): 依赖 nx_compile（着色器元数据）与 nx_cmd 的结构体；到时 target_link_libraries。
