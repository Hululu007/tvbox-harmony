cmake_minimum_required(VERSION 3.16)
project(qjs_napi LANGUAGES C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)

# QuickJS core (MIT, quickjs-ng)
add_library(qjs STATIC
    quickjs/dtoa.c
    quickjs/libregexp.c
    quickjs/libunicode.c
    quickjs/quickjs.c
)
target_include_directories(qjs PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/quickjs)
target_compile_definitions(qjs PRIVATE _GNU_SOURCE CONFIG_VERSION="quickjs-ng")

add_library(qjs_napi SHARED qjs_napi.cpp)
# mbedtls（Apache-2.0，来自本地 DevEco third_party，预编译 ARM64 静态库）
set(MBEDTLS_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/mbedtls)
target_include_directories(qjs_napi PRIVATE ${MBEDTLS_DIR}/include)
target_link_libraries(qjs_napi PUBLIC qjs libace_napi.z.so
    ${MBEDTLS_DIR}/lib/libmbedtls.a
    ${MBEDTLS_DIR}/lib/libmbedx509.a
    ${MBEDTLS_DIR}/lib/libmbedcrypto.a)
target_compile_options(qjs_napi PRIVATE -fexceptions -frtti -fvisibility=hidden)
set_target_properties(qjs_napi PROPERTIES PREFIX "lib" SUFFIX ".so")

# ===== JVM 内嵌桥（libjvm_napi.so）=====
# ohos JDK17 头文件 + libjvm.so（aarch64/musl）
set(JVM_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/ohos-jdk)
add_library(jvm_napi SHARED jvm_napi.cpp)
target_include_directories(jvm_napi PRIVATE
    ${JVM_DIR}/include ${JVM_DIR}/include/linux)
# 不链接 libjvm.so（走 dlopen 动态加载），只链 NAPI
target_link_libraries(jvm_napi PUBLIC libace_napi.z.so ${CMAKE_DL_LIBS})
# libjvm.so 运行时从 $ORIGIN/jre/lib/server 加载
set_target_properties(jvm_napi PROPERTIES
    PREFIX "lib" SUFFIX ".so"
    SKIP_BUILD_RPATH TRUE BUILD_WITH_INSTALL_RPATH TRUE INSTALL_RPATH "$ORIGIN/jre/lib/server:$ORIGIN/jre/lib")

# dexvm (Apache-2.0)：Rust 编出的 C ABI 库 → NAPI 暴露给 ArkTS
set(DEXVM_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/dexvm)
# 不能用 add_library(... SHARED IMPORTED)：链接器会把 IMPORTED_LOCATION 的
# 绝对路径写进 DT_NEEDED，真机上加载失败。用 -L + -l: 只记录 basename。
add_library(dexvm_napi SHARED dexvm_napi.cpp)
target_link_directories(dexvm_napi PRIVATE ${DEXVM_DIR}/lib/arm64-v8a)
target_link_libraries(dexvm_napi PUBLIC libace_napi.z.so -l:libdexvm_bridge.so)
target_compile_options(dexvm_napi PRIVATE -fexceptions -frtti -fvisibility=hidden)
# IMPORTED 库会把开发机绝对路径写进 DT_RUNPATH，真机上找不到 → so 加载失败。
# 清掉 RPATH，让系统从 HAP 的 libs/arm64-v8a/ 里加载 libdexvm_bridge.so。
set_target_properties(dexvm_napi PROPERTIES
    PREFIX "lib"
    SUFFIX ".so"
    SKIP_BUILD_RPATH TRUE
    BUILD_WITH_INSTALL_RPATH TRUE
    INSTALL_RPATH "")
