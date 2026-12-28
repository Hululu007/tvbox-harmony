cmake_minimum_required(VERSION 3.16)
project(qjs_napi LANGUAGES C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
# QuickJS/mbedtls 为 CPU 密集解释器/密码库，显式加优化，不依赖构建类型注入
add_compile_options(-O2)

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
# 不纯靠 dlopen：musl 不给绝对路径 dlopen 的库分配 shortname，
# 导致 libjava.so 的 DT_NEEDED:libjvm.so 按 SONAME 找不到（jadx 踩坑）。
# 让 libjvm_napi.so 直接链接 libjvm.so（记录 SONAME）+ INSTALL_RPATH。
# JNI_CreateJavaVM 仍用 dlsym 从已加载的句柄取。
# 【jadx 方式】libjvm.so 在 jre/lib/server/（java.home 由 HotSpot 从 .so 路径推导）。
# 必须用 -L/-l（basename），不能写 .so 绝对路径——否则 hvigor 会复制到 libs 根，
# HAP 平白增大 15MB 且 musl 可能加载错误副本、java.home 推导到错误目录。
set(JVM_LIB_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a/jre/lib/server)
target_link_directories(jvm_napi PRIVATE ${JVM_LIB_DIR} ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a)
target_link_libraries(jvm_napi PUBLIC libace_napi.z.so ${CMAKE_DL_LIBS} -ljvm -l:libgo_dex2jar.so)
set_target_properties(jvm_napi PROPERTIES
    PREFIX "lib" SUFFIX ".so"
    SKIP_BUILD_RPATH TRUE BUILD_WITH_INSTALL_RPATH TRUE
    INSTALL_RPATH "$ORIGIN:$ORIGIN/jre/lib/server:$ORIGIN/jre/lib")

# dexvm (Apache-2.0)：Rust 编出的 C ABI 库 → NAPI 暴露给 ArkTS
set(DEXVM_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/dexvm)
# hvigor 的 collectAllLibs 只收集 entry/libs/<abi> 下的 .so；
# link_directories 仅用于链接，不会把被链接的预编译库复制进 HAP。
# 这里在 CMake 配置期同步 bridge 到 entry/libs/arm64-v8a/，保证 libdexvm_napi.so
# 的 DT_NEEDED:libdexvm_bridge.so 在真机可加载（与 libgo_dex2jar.so 同策略）。
file(COPY ${DEXVM_DIR}/lib/arm64-v8a/libdexvm_bridge.so
     DESTINATION ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a)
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


# ===== CatVod Node 引导件（libcatvod_node_napi.so）=====
# 编进 entry 模块，与 libjvm_napi.so 同 namespace；用裸名 dlopen("libnode.so")
# 命中应用 libs/arm64-v8a 下的运行时，规避 HAR bridge 的命名空间闪退。
add_library(catvod_node_napi SHARED catvod_node_napi.c)
target_link_libraries(catvod_node_napi PUBLIC libace_napi.z.so libhilog_ndk.z.so ${CMAKE_DL_LIBS})
target_compile_definitions(catvod_node_napi PRIVATE _GNU_SOURCE)
set_target_properties(catvod_node_napi PROPERTIES PREFIX "lib" SUFFIX ".so")

# ===== 内嵌 CPython 桥（libpython_napi.so）=====
# dlopen("libpython3.12.so") + dlsym 稳定 ABI 符号，不依赖 Python.h。
# libpython3.12.so 与 C 扩展放在 entry/libs/arm64-v8a/，标准库 zip 放 rawfile 释放到沙箱。
add_library(python_napi SHARED python_napi.cpp)
target_link_libraries(python_napi PUBLIC libace_napi.z.so libhilog_ndk.z.so ${CMAKE_DL_LIBS})
target_compile_options(python_napi PRIVATE -fexceptions -frtti)
set_target_properties(python_napi PROPERTIES PREFIX "lib" SUFFIX ".so")

# ===== 系统内存读数（libmem_napi.so）=====
# 启动早期 MemoryGuard 的 sysinfo(2) 兜底（/proc/meminfo 在沙箱内可能不可读）。
# 只读，不涉及 JVM / 运行模式逻辑。
add_library(mem_napi SHARED mem_napi.cpp)
target_link_libraries(mem_napi PUBLIC libace_napi.z.so)
target_compile_options(mem_napi PRIVATE -fexceptions -frtti -fvisibility=hidden)
set_target_properties(mem_napi PROPERTIES PREFIX "lib" SUFFIX ".so")

# ===== 磁力引擎（libtorrent 2.0.11 静态链接，BSD-3-Clause）=====
# 优先使用已放入 libs/arm64-v8a 的预编译 libtorrent_napi.so（官方 Release HAP 提取；
# 本仓库不入库未跟踪的 libtorrent-rasterbar.a）。缺失时才按源码 + 静态库构建。
set(LT_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/libtorrent/arm64-v8a)
set(TORRENT_PREBUILT ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a/libtorrent_napi.so)
if (EXISTS ${TORRENT_PREBUILT})
    message(STATUS "使用预编译 libtorrent_napi.so: ${TORRENT_PREBUILT}")
else()
    if (NOT EXISTS ${LT_DIR}/lib/libtorrent-rasterbar.a)
        message(FATAL_ERROR "缺少 libtorrent-rasterbar.a，请先运行 scripts/build-libtorrent-ohos.sh，或放入预编译 libtorrent_napi.so")
    endif()
    add_library(torrent_napi SHARED torrent_napi.cpp)
    target_include_directories(torrent_napi PRIVATE ${LT_DIR}/include)
    # 必须与 libtorrent-rasterbar.a 编译期一致（构建脚本使用默认 ABI1：deprecated-functions=ON 且无 TORRENT_NO_DEPRECATE）
    # 否则 add_torrent_params 结构体尺寸不同，parse_magnet_uri 会写越界并触发栈保护崩溃
    target_compile_definitions(torrent_napi PRIVATE _GNU_SOURCE TORRENT_ABI_VERSION=1)
    target_link_libraries(torrent_napi PUBLIC
        ${LT_DIR}/lib/libtorrent-rasterbar.a
        ${LT_DIR}/lib/libssl.a
        ${LT_DIR}/lib/libcrypto.a
        libace_napi.z.so libhilog_ndk.z.so
        -lm)
    target_compile_options(torrent_napi PRIVATE -fexceptions -frtti -fvisibility=hidden)
    target_link_options(torrent_napi PRIVATE -Wl,--exclude-libs,ALL)
    set_target_properties(torrent_napi PROPERTIES PREFIX "lib" SUFFIX ".so")
endif()

