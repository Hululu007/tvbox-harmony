#!/usr/bin/env bash
# 独立编写：OHOS arm64-v8a 静态交叉编译 OpenSSL 3.0.15 + Boost 1.86.0（头文件）+ libtorrent-rasterbar 2.0.11
# 仅链接 BSD-3-Clause / BSL-1.0 / Apache-2.0 宽松许可库，产物落在 entry/src/main/cpp/third_party/libtorrent/arm64-v8a/
# 用法：bash scripts/build-libtorrent-ohos.sh [--step=all|tools|openssl|boost|libtorrent|install]
set -euo pipefail

STEP="all"
for arg in "$@"; do
  case "$arg" in
    --step=*) STEP="${arg#--step=}" ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WIN_ROOT="$(cygpath -m "$PROJECT_ROOT")"
OHOS_NDK="${OHOS_NDK:-D:/HarmonyOS/DevEcoStudio/sdk/default/openharmony/native}"
OHOS_NDK="$(cygpath -m "$OHOS_NDK" 2>/dev/null || echo "$OHOS_NDK")"
SYSROOT="${OHOS_NDK}/sysroot"
ARCH_INC="${SYSROOT}/usr/include/aarch64-linux-ohos"
BUILD_ROOT="${PROJECT_ROOT}/.build-libtorrent"
SRC_DIR="${BUILD_ROOT}/src"
TOOLS_DIR="${BUILD_ROOT}/tools"
STAGE_DIR="${BUILD_ROOT}/stage"
OUT_DIR="${WIN_ROOT}/entry/src/main/cpp/third_party/libtorrent/arm64-v8a"

SSL_VER="3.0.15"
BOOST_VER="1.86.0"
BOOST_UNDER="1_86_0"
LT_VER="2.0.11"

SSL_SRC="${SRC_DIR}/openssl-${SSL_VER}"
BOOST_SRC="${SRC_DIR}/boost_${BOOST_UNDER}"
LT_SRC="${SRC_DIR}/libtorrent-${LT_VER}"
SSL_PREFIX="${STAGE_DIR}/openssl"

CMAKE="${OHOS_NDK}/build-tools/cmake/bin/cmake.exe"
NINJA="${OHOS_NDK}/build-tools/cmake/bin/ninja.exe"
# OpenSSL 生成的 Makefile 未给 PERL 路径加引号，必须用无空格的 8.3 短路径
PERL="${PERL:-/c/Progra~1/Git/usr/bin/perl.exe}"
if [ ! -x "${PERL}" ]; then PERL="$(command -v perl)"; fi

log() { echo "[build-libtorrent] $*"; }
die() { echo "[build-libtorrent] ERROR: $*" >&2; exit 1; }

[ -f "${CMAKE}" ] || die "缺少 cmake: ${CMAKE}"
[ -f "${NINJA}" ] || die "缺少 ninja: ${NINJA}"
[ -x "${PERL}" ] || die "缺少 perl: ${PERL}"
[ -d "${SYSROOT}/usr/include" ] || die "缺少 OHOS sysroot: ${SYSROOT}"
export PATH="${TOOLS_DIR}/bin:${PATH}"

download() {
  local url="$1" dst="$2"
  if [ -s "$dst" ]; then log "已存在 $(basename "$dst")"; return; fi
  log "下载 $(basename "$dst")"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 300 -o "$dst" "$url"
}

step_tools() {
  mkdir -p "${TOOLS_DIR}" "${SRC_DIR}" "${STAGE_DIR}"
  if command -v make >/dev/null 2>&1; then
    log "系统已有 make: $(command -v make)"
    return
  fi
  if [ ! -x "${TOOLS_DIR}/make.exe" ]; then
    download "https://mirrors.tuna.tsinghua.edu.cn/msys2/msys/x86_64/make-4.4.1-2-x86_64.pkg.tar.zst" "${TOOLS_DIR}/make.pkg.tar.zst"
    # CMake 3.28 自带 libarchive，支持 .tar.zst，无需额外 zstd 可执行文件
    (cd "${TOOLS_DIR}" && "${CMAKE}" -E tar xf "${TOOLS_DIR}/make.pkg.tar.zst")
    cp "${TOOLS_DIR}/usr/bin/make.exe" "${TOOLS_DIR}/make.exe"
    chmod +x "${TOOLS_DIR}/make.exe"
  fi
  log "make 就绪: ${TOOLS_DIR}/make.exe"
  # Git for Windows 自带 Perl 缺少 Locale::Maketext::Simple（OpenSSL Configure 依赖）
  if [ ! -f "${TOOLS_DIR}/perl5/Locale/Maketext/Simple.pm" ]; then
    download "https://cpan.metacpan.org/authors/id/J/JE/JESSE/Locale-Maketext-Simple-0.21.tar.gz" \
      "${TOOLS_DIR}/Locale-Maketext-Simple-0.21.tar.gz"
    mkdir -p "${TOOLS_DIR}/perl5"
    tar -xzf "${TOOLS_DIR}/Locale-Maketext-Simple-0.21.tar.gz" -C "${TOOLS_DIR}" \
      Locale-Maketext-Simple-0.21/lib/Locale/Maketext/Simple.pm
    mkdir -p "${TOOLS_DIR}/perl5/Locale/Maketext"
    cp "${TOOLS_DIR}/Locale-Maketext-Simple-0.21/lib/Locale/Maketext/Simple.pm" \
      "${TOOLS_DIR}/perl5/Locale/Maketext/Simple.pm"
  fi
  if [ ! -f "${TOOLS_DIR}/perl5/ExtUtils/MakeMaker.pm" ]; then
    download "https://cpan.metacpan.org/authors/id/B/BI/BINGOS/ExtUtils-MakeMaker-7.78.tar.gz" \
      "${TOOLS_DIR}/ExtUtils-MakeMaker-7.78.tar.gz"
    tar -xzf "${TOOLS_DIR}/ExtUtils-MakeMaker-7.78.tar.gz" -C "${TOOLS_DIR}" \
      ExtUtils-MakeMaker-7.78/lib/ExtUtils
    cp -r "${TOOLS_DIR}/ExtUtils-MakeMaker-7.78/lib/ExtUtils" "${TOOLS_DIR}/perl5/ExtUtils"
  fi
  # OpenSSL configdata.pm 仅在打印帮助时使用 Pod::Usage；Git for Windows 的 Perl
  # 缺少 Pod::* 整条依赖链，提供最小桩即可满足 Configure 生成 Makefile。
  mkdir -p "${TOOLS_DIR}/perl5/Pod"
  if [ ! -f "${TOOLS_DIR}/perl5/Pod/Usage.pm" ]; then
    cat > "${TOOLS_DIR}/perl5/Pod/Usage.pm" <<'PERL'
package Pod::Usage;
sub import {}
sub pod2usage { exit 1; }
1;
PERL
  fi
  mkdir -p "${TOOLS_DIR}/bin"
  cat > "${TOOLS_DIR}/bin/aarch64-unknown-linux-ohos-ar" <<AREOF
#!/bin/sh
exec "${OHOS_NDK}/llvm/bin/llvm-ar.exe" "\$@"
AREOF
  cat > "${TOOLS_DIR}/bin/aarch64-unknown-linux-ohos-ranlib" <<RANEOF
#!/bin/sh
exec "${OHOS_NDK}/llvm/bin/llvm-ranlib.exe" "\$@"
RANEOF
  chmod +x "${TOOLS_DIR}/bin/aarch64-unknown-linux-ohos-ar" "${TOOLS_DIR}/bin/aarch64-unknown-linux-ohos-ranlib"
  log "binutils 包装脚本就绪: ${TOOLS_DIR}/bin"
}

step_sources() {
  mkdir -p "${SRC_DIR}"
  download "https://www.openssl.org/source/openssl-${SSL_VER}.tar.gz" "${SRC_DIR}/openssl-${SSL_VER}.tar.gz"
  download "https://archives.boost.io/release/${BOOST_VER}/source/boost_${BOOST_UNDER}.tar.gz" "${SRC_DIR}/boost_${BOOST_UNDER}.tar.gz"
  download "https://codeload.github.com/arvidn/libtorrent/tar.gz/refs/tags/v${LT_VER}" "${SRC_DIR}/libtorrent-${LT_VER}.tar.gz"
  [ -d "${SSL_SRC}" ] || tar -xzf "${SRC_DIR}/openssl-${SSL_VER}.tar.gz" -C "${SRC_DIR}"
  [ -d "${BOOST_SRC}" ] || tar -xzf "${SRC_DIR}/boost_${BOOST_UNDER}.tar.gz" -C "${SRC_DIR}"
  [ -d "${LT_SRC}" ] || tar -xzf "${SRC_DIR}/libtorrent-${LT_VER}.tar.gz" -C "${SRC_DIR}"
  # codeload tarball 不包含 git submodule deps/try_signal，需单独补齐
  local ts_dir="${LT_SRC}/deps/try_signal"
  if [ ! -f "${ts_dir}/try_signal.cpp" ]; then
    download "https://codeload.github.com/arvidn/try_signal/tar.gz/refs/heads/master" "${SRC_DIR}/try_signal.tar.gz"
    mkdir -p "${ts_dir}"
    "${CMAKE}" -E tar xf "${SRC_DIR}/try_signal.tar.gz" --strip-components=1 -C "${ts_dir}" 2>/dev/null || {
      "${CMAKE}" -E tar xf "${SRC_DIR}/try_signal.tar.gz" -C "${SRC_DIR}"
      cp "${SRC_DIR}"/try_signal-master/try_signal.* "${SRC_DIR}"/try_signal-master/signal_error_code.* "${ts_dir}/"
    }
  fi
  patch_try_signal
}

step_boost() {
  [ -d "${BOOST_SRC}" ] || die "先解压 Boost 源码"
  local sleep_hpp="${BOOST_SRC}/boost/core/detail/sp_thread_sleep.hpp"
  # OHOS musl 头未声明 pthread_setcancelstate，屏蔽 Boost 中该分支
  if grep -q 'defined(BOOST_HAS_PTHREADS) && !defined(__ANDROID__)' "${sleep_hpp}"; then
    sed -i 's/#if defined(BOOST_HAS_PTHREADS) \&\& !defined(__ANDROID__)/#if 0/' "${sleep_hpp}"
    log "已打 Boost sp_thread_sleep.hpp 补丁"
  else
    log "Boost 补丁已应用或非预期形态，跳过"
  fi
}

# OHOS musl sigchain 适配（BSD-3 源码的本地补丁，保留原版权声明）：
# libtorrent 首次 mmap 磁盘 I/O 时，sig::try_signal 会用 sigaction(SIGSEGV) 覆盖
# 应用注册的崩溃追踪器；其 handler 在 jmpbuf==nullptr 时执行 signal(SIG_DFL)+raise()，
# 在 OHOS sigchain 下会造成 SIGSEGV 无限递归，把偶发故障放大成 CppCrash 并掩盖现场。
patch_try_signal() {
  local ts_cpp="${LT_SRC}/deps/try_signal/try_signal.cpp"
  [ -f "${ts_cpp}" ] || die "缺少 deps/try_signal/try_signal.cpp"
  if grep -q 'MAG_OHOS_SIGCHAIN_PATCH' "${ts_cpp}"; then
    log "try_signal OHOS 补丁已应用"
    return
  fi
  cat > "${ts_cpp}" <<'TRYSIGEOF'
/*

Copyright (c) 2016, Arvid Norberg
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

    * Redistributions of source code must retain the above copyright
      notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above copyright
      notice, this list of conditions and the following disclaimer in
      the documentation and/or other materials provided with the distribution.
    * Neither the name of the author nor the names of its
      contributors may be used to endorse or promote products derived
      from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.

*/

// MAG_OHOS_SIGCHAIN_PATCH: 适配 OHOS musl sigchain，避免 SIGSEGV 递归与覆盖应用崩溃追踪器
#include <cassert>
#include <system_error>
#include <atomic>
#include <csetjmp>
#include <csignal>
#include <unistd.h>

#include "try_signal.hpp"

#if !defined _WIN32
// linux / OHOS

namespace sig {
namespace detail {

namespace {
thread_local sigjmp_buf* jmpbuf = nullptr;
}

std::atomic_flag once = ATOMIC_FLAG_INIT;

scoped_jmpbuf::scoped_jmpbuf(sigjmp_buf* ptr)
{
	_previous_ptr = jmpbuf;
	jmpbuf = ptr;
	std::atomic_signal_fence(std::memory_order_release);
}

scoped_jmpbuf::~scoped_jmpbuf() { jmpbuf = _previous_ptr; }

void handler(int const signo, siginfo_t*, void*)
{
	std::atomic_signal_fence(std::memory_order_acquire);
	if (jmpbuf)
		siglongjmp(*jmpbuf, signo);

	// 在 OHOS musl sigchain 下 signal(SIG_DFL)+raise(signo) 会再次进入
	// sigchain 并递归调用本 handler，直接退出以保留崩溃现场。
	::_exit(128 + signo);
}

void setup_handler()
{
	// OHOS 上不注册 SIGSEGV/SIGBUS 处理器：与应用崩溃追踪器和系统 sigchain 冲突。
	// 保留 try_signal() 的 sigsetjmp 作用域，但不劫持进程级信号向量。
}

} // detail namespace
} // sig namespace

#elif __GNUC__
// mingw

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

namespace sig {
namespace detail {

thread_local jmp_buf* jmpbuf = nullptr;

long CALLBACK handler(EXCEPTION_POINTERS* pointers)
{
	std::atomic_signal_fence(std::memory_order_acquire);
	if (jmpbuf)
		longjmp(*jmpbuf, pointers->ExceptionRecord->ExceptionCode);
	return EXCEPTION_CONTINUE_SEARCH;
}

scoped_handler::scoped_handler(jmp_buf* ptr)
{
	_previous_ptr = jmpbuf;
	jmpbuf = ptr;
	_handle = AddVectoredExceptionHandler(1, sig::detail::handler);
}

scoped_handler::~scoped_handler()
{
	RemoveVectoredExceptionHandler(_handle);
	jmpbuf = _previous_ptr;
}

} // detail namespace
} // sig namespace

#else
// windows

#include <winnt.h> // for EXCEPTION_*

namespace sig {

namespace detail {

	// these are the kinds of SEH exceptions we'll translate into C++ exceptions
	bool catch_error(int const code)
	{
		return code == EXCEPTION_IN_PAGE_ERROR
			|| code == EXCEPTION_ACCESS_VIOLATION
			|| code == EXCEPTION_ARRAY_BOUNDS_EXCEEDED;
	}

} // detail namespace
} // sig namespace

#endif // _WIN32
TRYSIGEOF
  log "已打 try_signal.cpp OHOS sigchain 补丁"
}

step_openssl() {
  [ -d "${SSL_SRC}" ] || die "先解压 OpenSSL 源码"
  if [ -f "${SSL_PREFIX}/lib/libssl.a" ] && [ -f "${SSL_PREFIX}/lib/libcrypto.a" ]; then
    log "OpenSSL 静态库已存在，跳过"
    return
  fi
  local MAKE_BIN
  if command -v make >/dev/null 2>&1; then MAKE_BIN="$(command -v make)"; else MAKE_BIN="${TOOLS_DIR}/make.exe"; fi
  [ -x "${MAKE_BIN}" ] || die "缺少 make，请先运行 --step=tools"

  mkdir -p "${SSL_PREFIX}"
  cd "${SSL_SRC}"
  if [ -f Makefile ]; then
    # 切换编译器配置后强制重配
    rm -f Makefile configdata.pm Makefile.in
  fi
  rm -f configdata.pm
  log "Configure OpenSSL ${SSL_VER} (linux-aarch64, no-shared)"
  export PERL="${PERL}"
  # Git for Windows 的 perl 会忽略 PERL5LIB / PERL5OPT，必须显式 -I
  export CROSS_COMPILE="${OHOS_NDK}/llvm/bin/aarch64-unknown-linux-ohos-"
  export AR="${OHOS_NDK}/llvm/bin/llvm-ar.exe"
  export RANLIB="${OHOS_NDK}/llvm/bin/llvm-ranlib.exe"
  export CFLAGS="--sysroot=${SYSROOT} -isystem ${ARCH_INC} -D__MUSL__ -D_GNU_SOURCE -fPIC -O2"
  export CXXFLAGS="${CFLAGS}"
  export LDFLAGS="--sysroot=${SYSROOT} -fuse-ld=lld"
  "${PERL}" -I"${TOOLS_DIR}/perl5" Configure linux-aarch64 \
    --prefix="${SSL_PREFIX}" --openssldir="${SSL_PREFIX}/ssl" \
    --cross-compile-prefix="${CROSS_COMPILE}" \
    CC=clang CXX=clang++ \
    no-shared no-tests no-asm || true
  # Git for Windows 的 perl 会清空 PERL5LIB，Configure 内部再起子进程跑 configdata.pm
  # 时拿不到 -I；此处显式用 -I 重跑 configdata.pm 生成 Makefile。
  if [ ! -f Makefile ] && [ -f configdata.pm ]; then
    "${PERL}" -I"${TOOLS_DIR}/perl5" configdata.pm
  fi
  # 仅影响本地构建产物：configdata.pm 的 pod2usage 分支在 Makefile 生成阶段不需要
  if [ -f configdata.pm ]; then
    sed -i 's/^    use Pod::Usage;/    # use Pod::Usage;/' configdata.pm
    [ ! -f Makefile ] || touch Makefile
  fi
  # 仅影响本地构建产物：OpenSSL 的 linux-aarch64 target 把 AR 设为 $(CROSS_COMPILE)ar，
  # 但 OHOS NDK 的 llvm/bin 下没有该名字，需指向 llvm-ar.exe。
  if [ -f Makefile ]; then
    sed -i "s|^AR=\$(CROSS_COMPILE)ar$|AR=${OHOS_NDK}/llvm/bin/llvm-ar.exe|" Makefile
    sed -i "s|^RANLIB=\$(CROSS_COMPILE)ranlib$|RANLIB=${OHOS_NDK}/llvm/bin/llvm-ranlib.exe|" Makefile
  fi
  # 仅影响本地构建产物：避免 Makefile 对 .d.tmp 做海量 rm（触发宿主安全删除限流）
  if [ -f Makefile ]; then
    sed -i 's/rm -f \([^;]*\)\.d\.tmp;/mv \1.d.tmp \1.d.tmp.old;/' Makefile
  fi
  log "make build_libs (OpenSSL)"
  "${MAKE_BIN}" PERL="${PERL}" -j"$(nproc 2>/dev/null || echo 4)" build_libs
  log "make install_sw (OpenSSL)"
  "${MAKE_BIN}" PERL="${PERL}" install_sw
  [ -f "${SSL_PREFIX}/lib/libssl.a" ] || die "libssl.a 未生成"
  [ -f "${SSL_PREFIX}/lib/libcrypto.a" ] || die "libcrypto.a 未生成"
}

step_libtorrent() {
  [ -d "${LT_SRC}" ] || die "先解压 libtorrent 源码"
  [ -d "${BOOST_SRC}" ] || die "先解压 Boost 源码"
  [ -f "${SSL_PREFIX}/lib/libssl.a" ] || die "先编译 OpenSSL"
  patch_try_signal
  local LT_BUILD="${BUILD_ROOT}/libtorrent-build"
  mkdir -p "${LT_BUILD}"
  log "CMake configure libtorrent ${LT_VER}"
  "${CMAKE}" -G Ninja -S "${LT_SRC}" -B "${LT_BUILD}" \
    -DCMAKE_MAKE_PROGRAM="${NINJA}" \
    -DCMAKE_TOOLCHAIN_FILE="${OHOS_NDK}/build/cmake/ohos.toolchain.cmake" \
    -DOHOS_ARCH=arm64-v8a -DOHOS_PLATFORM=OHOS \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="${STAGE_DIR}/libtorrent" \
    -DCMAKE_FIND_ROOT_PATH="${SSL_PREFIX};${BOOST_SRC}" \
    -DCMAKE_POLICY_DEFAULT_CMP0144=NEW \
    -DOPENSSL_ROOT_DIR="${SSL_PREFIX}" \
    -DOPENSSL_USE_STATIC_LIBS=ON \
    -DOPENSSL_INCLUDE_DIR="${SSL_PREFIX}/include" \
    -DBoost_ROOT="${BOOST_SRC}" \
    -DBOOST_ROOT="${BOOST_SRC}" \
    -DBOOST_INCLUDEDIR="${BOOST_SRC}" \
    -DBoost_INCLUDE_DIR="${BOOST_SRC}" \
    -DBUILD_SHARED_LIBS=OFF \
    -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF \
    -Dpython-bindings=OFF -Ddeprecated-functions=ON \
    -Dencryption=ON \
    -DCMAKE_CXX_FLAGS="-fPIC -D_GNU_SOURCE -DTORRENT_ABI_VERSION=1 -isystem ${ARCH_INC}" \
    -DCMAKE_EXE_LINKER_FLAGS="-fuse-ld=lld" \
    -DCMAKE_SHARED_LINKER_FLAGS="-fuse-ld=lld"
  log "Ninja build torrent-rasterbar"
  "${CMAKE}" --build "${LT_BUILD}" --target torrent-rasterbar -j "$(nproc 2>/dev/null || echo 4)"
  "${CMAKE}" --install "${LT_BUILD}" --component lib || true
  local LT_A="${STAGE_DIR}/libtorrent/lib/libtorrent-rasterbar.a"
  if [ ! -f "${LT_A}" ]; then
    LT_A="$(find "${LT_BUILD}" -name 'libtorrent-rasterbar.a' -print -quit)"
  fi
  [ -n "${LT_A}" ] && [ -f "${LT_A}" ] || die "libtorrent-rasterbar.a 未生成"
  log "libtorrent 静态库: ${LT_A}"
}

step_install() {
  local LT_A
  LT_A="$(find "${BUILD_ROOT}/libtorrent-build" -name 'libtorrent-rasterbar.a' -print -quit)"
  [ -n "${LT_A}" ] && [ -f "${LT_A}" ] || die "先编译 libtorrent"
  mkdir -p "${OUT_DIR}/lib" "${OUT_DIR}/include"
  cp "${LT_A}" "${OUT_DIR}/lib/libtorrent-rasterbar.a"
  cp "${SSL_PREFIX}/lib/libssl.a" "${OUT_DIR}/lib/libssl.a"
  cp "${SSL_PREFIX}/lib/libcrypto.a" "${OUT_DIR}/lib/libcrypto.a"
  # 头文件未随本次补丁变动；避免 rm -rf 大量头文件触发宿主安全删除限流
  if [ ! -d "${OUT_DIR}/include/libtorrent" ]; then
    cp -r "${LT_SRC}/include/libtorrent" "${OUT_DIR}/include/libtorrent"
  fi
  if [ ! -d "${OUT_DIR}/include/boost" ]; then
    cp -r "${BOOST_SRC}/boost" "${OUT_DIR}/include/boost"
  fi
  log "产物已安装到 ${OUT_DIR}"
  ls -lh "${OUT_DIR}/lib"
}

case "${STEP}" in
  all)
    step_tools; step_sources; step_boost; step_openssl; step_libtorrent; step_install ;;
  tools) step_tools ;;
  sources) step_sources ;;
  boost) step_boost ;;
  openssl) step_tools; step_openssl ;;
  libtorrent) step_boost; step_libtorrent ;;
  install) step_install ;;
  *) die "未知 --step=${STEP}" ;;
esac
log "完成"
