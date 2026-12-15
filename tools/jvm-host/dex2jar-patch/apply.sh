#!/bin/bash
# 给 dex2jar 2.4 的 dex-ir / dex-translator 两个 jar 打补丁：
#   R8 产物里 `new-instance X` + `invoke-direct {v}, Super.<init>` 时，
#   dex2jar 用 Super 当作 new 的类型（X 是抽象类/匿名子类 → InstantiationError/TypeToken 报错）。
# 补丁后：NEW 用 new-instance 的真实类型，invokespecial 仍用原构造器 owner。
# 用法: bash apply.sh [lib目录，默认 ../../../entry/src/main/resources/resfile/jvm-host/lib]
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="${1:-$HERE/../../../entry/src/main/resources/resfile/jvm-host/lib}"
JH="${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk-amd64}"

TMP="$(mktemp -d)"
"$JH/bin/javac" -encoding UTF-8 -cp "$LIB/*" -d "$TMP/out1" \
  "$HERE/src/InvokeExpr.java" "$HERE/src/NewTransformer.java"
"$JH/bin/javac" -encoding UTF-8 -cp "$TMP/out1:$LIB/*" -d "$TMP/out2" \
  "$HERE/src/IR2JConverter.java"
"$JH/bin/jar" uf "$LIB/dex-ir-v2.4.jar" -C "$TMP/out1" .
"$JH/bin/jar" uf "$LIB/dex-translator-v2.4.jar" -C "$TMP/out2" .
echo "dex2jar patched: $LIB/dex-ir-v2.4.jar"
