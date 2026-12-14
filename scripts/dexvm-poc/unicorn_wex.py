#!/usr/bin/env python3
"""用 Unicorn 模拟执行 ARM64 libwex_v8.so 的 JNI 函数，按 TVBox 流程拿 siteconfig 解密能力。
先跑通 helloJNI，再跑 decode/init。"""
import sys, struct
from unicorn import *
from unicorn.arm64_const import *

SO = '/tmp/dexwork/payload/ex/config/assets/libwex_v8.so'
BASE = 0x4000000000
STACK = 0x5000000000
STACK_SZ = 0x200000

data = open(SO, 'rb').read()
mu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
mu.mem_map(BASE, 0x200000)          # so 映射
mu.mem_write(BASE, data)
mu.mem_map(STACK - STACK_SZ, STACK_SZ)  # 栈
mu.reg_write(UC_ARM64_REG_SP, STACK - 0x1000)

# ELF 动态重定位需要 libc 符号。先看重定位表有哪些 UND 符号需要 hook。
# 简单策略：hook 未解析的 PLT 地址，遇到就打印并跳过（返回 0）
CALLS = []
def hook_call(uc, addr, size, user):
    CALLS.append(addr)

mu.hook_add(UC_HOOK_CODE, hook_call, begin=BASE, end=BASE + 0x200000)

# 先只跑到 helloJNI (0x11738)，看能否执行
target = BASE + 0x11738   # Java_..._helloJNI
ret_addr = STACK - 0x200
mu.reg_write(UC_ARM64_REG_LR, ret_addr)
mu.mem_write(ret_addr, struct.pack('<Q', 0))  # 返回后停

# JNI 签名: (JNIEnv*, jobject) - 前两个参数 x0=env, x1=this
mu.reg_write(UC_ARM64_REG_X0, 0)   # JNIEnv* = 0（helloJNI 不用）
mu.reg_write(UC_ARM64_REG_X1, 0)

try:
    mu.emu_start(target, ret_addr, timeout=5_000_000, count=100000)
    print('helloJNI 执行完成, x0 =', hex(mu.reg_read(UC_ARM64_REG_X0)))
except UcError as e:
    print('helloJNI ERR:', e)
    print('PC =', hex(mu.reg_read(UC_ARM64_REG_PC)))
print('调用地址数:', len(CALLS))
print('前 10 个调用:', [hex(c - BASE) for c in CALLS[:10]])
