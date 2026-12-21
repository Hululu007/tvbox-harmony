#!/usr/bin/env bash
# 重新编译 entry/libs/arm64-v8a/libgo_dex2jar.so（纯 Go dex2jar 原生转换库）
# 依赖：ohos_golang_go（go1.26.7，GOOS=openharmony 支持）、javajive 源码、HarmonyOS SDK NDK。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GO="${GO:-/vol2/1000/DevEco/tools/ohos-go-official/bin/go}"
JAVAJIVE="${JAVAJIVE_DIR:-/vol2/1000/DevEco/tools/javajive}"
CC_WRAPPER="${OHOS_CC:-$ROOT/tools/go-dex2jar/ohos-cc.sh}"
OUT="${1:-$ROOT/entry/libs/arm64-v8a/libgo_dex2jar.so}"

if [ ! -x "$GO" ]; then
  echo "go toolchain not found: $GO" >&2
  exit 1
fi
if [ ! -d "$JAVAJIVE" ]; then
  echo "javajive source not found: $JAVAJIVE" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp "$ROOT/tools/go-dex2jar/main.go" "$ROOT/tools/go-dex2jar/go.mod" "$ROOT/tools/go-dex2jar/go.sum" "$TMP/"

(
  cd "$TMP"
  "$GO" mod edit -replace "github.com/yaklang/javajive=$JAVAJIVE"
  CGO_ENABLED=1 GOOS=openharmony GOARCH=arm64 GOARM64=v8.0 CC="$CC_WRAPPER" \
    "$GO" build -buildmode=c-shared -o "$OUT" .
)
chmod 644 "$OUT"
echo "built $OUT"
