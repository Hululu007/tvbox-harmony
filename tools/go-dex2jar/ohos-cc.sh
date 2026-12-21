#!/bin/sh
# HarmonyOS NDK clang wrapper for CGO (aarch64-unknown-linux-ohos)
SDK="${OHOS_SDK_NATIVE:-/vol2/1000/DevEco/toolchains/v26/command-line-tools/sdk/default/openharmony/native}"
exec "$SDK/llvm/bin/clang" --target=aarch64-linux-ohos --sysroot="$SDK/sysroot" "$@"
