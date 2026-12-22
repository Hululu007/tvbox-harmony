#!/usr/bin/env bash
# 重新编译 JVM 宿主类到 resfile/jvm-host（resfile 目录被 .gitignore 忽略，换机需重跑）
set -euo pipefail
cd "$(dirname "$0")/../.."
JH=${JH:-/usr/lib/jvm/java-17-openjdk-amd64}
OUT=entry/src/main/resources/resfile/jvm-host
LIB="$OUT/lib"
# Windows JDK（Git Bash/MSYS）用 ';' 作 classpath 分隔符，Linux/macOS 用 ':'
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) CP_SEP=';' ;;
  *) CP_SEP=':' ;;
esac
CP="$LIB/lmw-classes.jar$CP_SEP$LIB/*"
mkdir -p "$OUT/amns"
"$JH/bin/javac" -encoding UTF-8 -cp "$CP" -d "$OUT" $(find tools/jvm-host/src -name '*.java')
"$JH/bin/javac" -source 8 -target 8 -encoding UTF-8 -d "$OUT/amns-tmp" tools/jvm-host/src-amns/com/github/catvod/spider/NativeAmns.java
cp "$OUT/amns-tmp/com/github/catvod/spider/NativeAmns.class" "$OUT/amns/NativeAmns.class"
rm -rf "$OUT/amns-tmp"
chmod 644 "$OUT/amns/NativeAmns.class"
echo "jvm-host compiled -> $OUT"
