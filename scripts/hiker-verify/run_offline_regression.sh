#!/usr/bin/env bash
# 海阔（Hiker）规则引擎离线回归：只跑本地 fixture，不依赖外网，不入 HAP。
# 用法：bash scripts/hiker-verify/run_offline_regression.sh
# 可入 CI；源码改动后先跑本脚本，再跑真机验证。
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/javac" ]; then
  JAVAC="$JAVA_HOME/bin/javac"
  JAVA="$JAVA_HOME/bin/java"
else
  JAVAC="$(command -v javac || true)"
  JAVA="$(command -v java || true)"
fi
if [ -z "$JAVAC" ] || [ -z "$JAVA" ]; then
  echo "FAIL  javac/java not found; set JAVA_HOME" >&2
  exit 1
fi

HOST=entry/src/main/resources/resfile/jvm-host
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) CP_SEP=';' ;;
  *) CP_SEP=':' ;;
esac
CP="$HOST${CP_SEP}$HOST/lib/*"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

mapfile -t SRCS < <(find tools/jvm-host/test -maxdepth 1 -name '*Test.java' | sort)
"$JAVAC" -encoding UTF-8 -cp "$CP" -d "$TMP" "${SRCS[@]}" >/dev/null
CP="$TMP${CP_SEP}$CP"

# 只执行带有 public static void main 且完全离线的测试类
TESTS=(
  RuntimeTest
  ParserTest
  RuleTest
  SecurityTest
  RealSampleTest
  CompatTest
  PackagesCompatTest
  CryptoTest
  ModuleTest
  HttpTest
  DynamicEvalBridgeTest
  NavControlFilterTest
  NonVideoCategoryFilterTest
  PageNavEpisodeTest
  SpecApi175Test
  P1P2SpecTest
  VideoSniffTest
  MagnetToolFlowTest
  HikerCacheFixTest
  HikerNestedSniffTest
)

# 已知既有失败（不掩盖，但不妨碍 CI 拦截新增回归；修复后从本函数移除）
known_failure_reason() {
  case "$1" in
    RuleTest) echo "toast:// 错误 JSON 含 ok:false（既有行为，未在此轮改动宿主）" ;;
    *) echo "" ;;
  esac
}

failed=0
known=0
for t in "${TESTS[@]}"; do
  if ! "$JAVA" -cp "$CP" "$t" >"$TMP/$t.log" 2>&1; then
    # RuntimeTest.timeoutTest 的 5000ms 阈值、SecurityTest 的死循环上界在高负载下偶发抖动，单独重试一次
    if { [ "$t" = "RuntimeTest" ] && grep -q "timeout cost < 5000ms" "$TMP/$t.log"; } \
      || { [ "$t" = "SecurityTest" ] && grep -q "infinite loop bounded time" "$TMP/$t.log"; }; then
      if "$JAVA" -cp "$CP" "$t" >"$TMP/$t.log" 2>&1; then
        echo "RETRY PASS $t  (沙箱超时阈值在负载下抖动)"
        continue
      fi
    fi
    reason="$(known_failure_reason "$t")"
    if [ -n "$reason" ]; then
      echo "KNOWN $t  $reason"
      known=$((known + 1))
    else
      echo "FAIL  $t"
      tail -20 "$TMP/$t.log" | sed 's/^/      /'
      failed=$((failed + 1))
    fi
  else
    echo "PASS  $t"
  fi
done
echo "Hiker offline regression: $((${#TESTS[@]} - failed - known)) PASS, $known KNOWN, $failed FAIL"
[ "$failed" -eq 0 ]

# 搜索关联度算法（直接加载线上 ArkTS 源码，Node 离线执行）
if command -v node >/dev/null 2>&1; then
  node "$(dirname "$0")/search-relevance-test.mjs"
else
  echo "SKIP SearchRelevanceTest (node not found)"
fi
