#!/usr/bin/env python3
"""海阔（Hiker）规则引擎离线不变量校验（纯静态检查，不入 HAP，不影响运行时行为）。

可直接入 CI：python3 scripts/hiker-verify/check_invariants.py
检查项来源于 docs/hiker/validation-record.md 与 hiker-miniapp-spec 的兼容等级思路：
把「改宿主后常见回归」变成可自动断言的不变量，减少人工逐条真机复验。
"""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "tools/jvm-host/src/hiker"
TESTS = ROOT / "tools/jvm-host/test"
COVERAGE = ROOT / "docs/hiker/api-coverage.md"

failures = []
passes = 0


def check(name, condition, detail=""):
    global passes
    if condition:
        passes += 1
        print(f"PASS  {name}")
    else:
        failures.append(f"{name}: {detail}")
        print(f"FAIL  {name}  {detail}")


def read(rel):
    p = ROOT / rel
    return p.read_text(encoding="utf-8") if p.exists() else ""


runtime = read("tools/jvm-host/src/hiker/HikerRuntime.java")
sandbox = read("tools/jvm-host/src/hiker/HikerSandbox.java")
api = read("tools/jvm-host/src/hiker/HikerApi.java")
coverage = COVERAGE.read_text(encoding="utf-8") if COVERAGE.exists() else ""

# 1. 存量规则别名不变量：pdfh 与 parseDomForHtml 必须同时存在
check("pdfh/parseDomForHtml 双别名",
      "function pdfh(h, r)" in runtime and "var parseDomForHtml = pdfh;" in runtime
      and "parseDomForHtml: function" in runtime,
      "HikerRuntime.java 缺少 pdfh 或 parseDomForHtml 别名，存量规则会 ReferenceError")

# 2. defaultParser 必须覆盖 pd/pdfh/pdfa/pdfla
check("defaultParser 四件套",
      "var defaultParser = {pd: pd, pdfh: pdfh, pdfa: pdfa, pdfla: pdfla};" in runtime,
      "HikerRuntime.java defaultParser 不完整")

# 3. 沙箱白名单与指令预算不变量
check("沙箱类白名单", "ALLOWED_PREFIXES" in sandbox and "isClassAllowed" in sandbox,
      "HikerSandbox.java 类白名单缺失")
check("指令预算", "MAX_INSTRUCTIONS" in sandbox and "600_000_000L" in sandbox,
      "HikerSandbox.java 指令预算缺失或被改动")

# 4. DOM 句柄不变量：JS 侧只持整数句柄，不泄漏 Java DOM 对象
check("DOM 整数句柄", "元素句柄表" in api and "case \"pdfh\":" in api,
      "HikerApi.java DOM 句柄实现缺失")

# 5. API 覆盖矩阵不变量（100 项有状态记录，UI-only 允许标注未实现）
numbered = re.findall(r"^\|\s*(\d+)\s*\|", coverage, re.M)
check("100 项 API 覆盖矩阵", len(numbered) == 100 and len(set(numbered)) == 100,
      f"docs/hiker/api-coverage.md 编号行数={len(numbered)}，应为 100 且不重复")
check("覆盖矩阵状态汇总", "未实现" in coverage and "已实现" in coverage,
      "docs/hiker/api-coverage.md 缺少状态汇总")

# 6. 离线回归样本齐全（不含外网依赖）
required_tests = [
    "RuntimeTest.java", "ParserTest.java", "RuleTest.java", "SecurityTest.java",
    "RealSampleTest.java", "CompatTest.java", "PackagesCompatTest.java",
    "CryptoTest.java", "ModuleTest.java", "HttpTest.java",
    "DynamicEvalBridgeTest.java", "NavControlFilterTest.java",
    "SpecApi175Test.java", "P1P2SpecTest.java", "HikerCacheFixTest.java",
    "HikerNestedSniffTest.java",
]
missing = [n for n in required_tests if not (TESTS / n).exists()]
check("离线回归测试类齐全", len(missing) == 0, f"缺少 {missing}")

# 7. Regression 入口存在
run_script = ROOT / "scripts/hiker-verify/run_offline_regression.sh"
check("离线回归入口", run_script.exists(), "缺少 run_offline_regression.sh")

print(f"\nHiker invariants: {passes} PASS, {len(failures)} FAIL")
if failures:
    for f in failures:
        print("  - " + f)
    sys.exit(1)
