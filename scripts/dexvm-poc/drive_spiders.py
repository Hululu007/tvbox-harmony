#!/usr/bin/env python3
"""逐源驱动 spidertest，每源独立超时；挂起源标记 HANG 继续，绝不卡死整轮。"""
import os
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed

POC = os.path.dirname(os.path.abspath(__file__))
DEX = "/tmp/dexwork/payload/ex/config/classes.dex"
SPIDERTEST = os.path.join(POC, "target/release/spidertest")
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(POC, "newwex-valid.txt")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(POC, "newwex-driven.tsv")
TIMEOUT = int(os.environ.get("SPIDER_TIMEOUT", "25"))
WORKERS = int(os.environ.get("SPIDER_WORKERS", "4"))

classes = [l.strip() for l in open(SRC, encoding="utf-8") if l.strip().startswith("Lcom/")]
env = dict(os.environ, DEXVM_DEX=DEX)


def run_one(cls):
    t0 = time.time()
    try:
        p = subprocess.run(
            [SPIDERTEST, cls], cwd=POC, env=env,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=TIMEOUT,
        )
        out = p.stdout.decode("utf-8", "replace")
        hc = next((l for l in out.splitlines() if l.startswith("homeContent")), None)
        if hc is None:
            return cls, "NO_OUTPUT", "", time.time() - t0
        if " -> " in hc:
            size = hc.split(" -> ", 1)[1].strip()
            return cls, ("EMPTY" if size.startswith("2 bytes") else "OK"), size, time.time() - t0
        if " ERR " in hc:
            detail = hc.split(" ERR ", 1)[1].strip()
            if "no method homeContent" in detail:
                return cls, "NO_METHOD", "no homeContent", time.time() - t0
            return cls, "HOME_ERR", detail[:180], time.time() - t0
        return cls, "OTHER", hc[:180], time.time() - t0
    except subprocess.TimeoutExpired:
        return cls, "HANG", f">{TIMEOUT}s", time.time() - t0
    except Exception as e:
        return cls, "DRIVER_ERR", str(e)[:80], time.time() - t0


results = [None] * len(classes)
with ThreadPoolExecutor(max_workers=WORKERS) as ex:
    fut = {ex.submit(run_one, cls): i for i, cls in enumerate(classes)}
    done = 0
    for f in as_completed(fut):
        i = fut[f]
        results[i] = f.result()
        done += 1
        if done % 10 == 0:
            print(f"[{done}/{len(classes)}]", file=sys.stderr, flush=True)

with open(OUT, "w", encoding="utf-8") as fp:
    for r in results:
        if r is None:
            continue
        cls, status, detail, dur = r
        msg = detail.replace("\t", " ").replace("\n", " ")[:200]
        fp.write(f"{cls}\t{status}\t{msg}\t{dur:.1f}s\n")

print("状态分布:", dict(Counter(r[1] for r in results if r)), file=sys.stderr)
print("结果:", OUT, file=sys.stderr)
