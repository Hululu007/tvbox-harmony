#!/usr/bin/env python3
"""Unicorn 跑 libwex_v8.so 的 decode 函数，hook JNI 间接调用，观察输入/输出。
Step1: 解混淆 .data; Step2: 构造 JNIEnv 函数表; Step3: 跑 decode, hook blr 拿结果。"""
from elftools.elf.elffile import ELFFile
from unicorn import *
import unicorn.arm64_const as A
from unicorn.arm64_const import *
import struct, string

SO = '/tmp/dexwork/payload/ex/config/assets/libwex_v8.so'
BASE = 0x4000000000
STACK_TOP = 0x5000000000
HEAP = 0x6000000000
JNIENV = 0x7000000000
FAKE_FN = 0x7100000000  # 假 JNI 函数地址池

f = open(SO, 'rb'); elf = ELFFile(f)
mu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
for seg in elf.iter_segments():
    if seg['p_type'] != 'PT_LOAD': continue
    v, m = seg['p_vaddr'], seg['p_memsz']
    s, e = BASE + (v & ~0xfff), BASE + ((v + m + 0xfff) & ~0xfff)
    mu.mem_map(s, e - s); mu.mem_write(BASE + v, seg.data())
mu.mem_map(STACK_TOP - 0x200000, 0x200000)
mu.mem_map(HEAP, 0x100000)
mu.mem_map(JNIENV, 0x10000)
mu.mem_map(FAKE_FN, 0x10000)
mu.reg_write(UC_ARM64_REG_SP, STACK_TOP - 0x1000)

# 解混淆
RET = STACK_TOP - 0x400
mu.mem_write(RET, struct.pack('<Q', 0)); mu.reg_write(UC_ARM64_REG_LR, RET)
mu.emu_start(BASE + 0x17628, RET, timeout=10_000_000, count=5_000_000)
print('✓ 解混淆完成')

# 构造 JNIEnv：JNIEnv 是指针，指向函数表；函数表[167]=NewStringUTF@offset1336
FUNCTAB = JNIENV  # env[0] 指向这里
mu.mem_write(JNIENV, struct.pack('<Q', FUNCTAB))
# 所有函数槽填 FAKE_FN 的通用 ret-0 地址
FAKE_RET = FAKE_FN + 0x100
mu.mem_write(FAKE_RET, bytes.fromhex('c0035fd6'))  # ret
for off in range(0, 4096, 8):
    mu.mem_write(FUNCTAB + off, struct.pack('<Q', FAKE_RET))

# hook: 拦截 blr 间接调用；辨认 JNI 函数槽偏移
calls = []
REGS = [getattr(A, f'UC_ARM64_REG_X{i}') for i in range(31)]
def hook_code(uc, addr, size, user):
    off = addr - BASE
    # 特判：GetStringUTFChars 返回输入 C 字符串指针
    if off == 0xe070:
        uc.reg_write(UC_ARM64_REG_X0, HEAP + 0x100)
        uc.reg_write(UC_ARM64_REG_PC, BASE + 0xe074)
        calls.append('GetStringUTFChars->input')
        return
    # 特判：NewStringUTF 读结果字符串
    if off == 0x130e8:
        x1 = uc.reg_read(UC_ARM64_REG_X1)
        try: calls.append(('NewStringUTF', bytes(uc.mem_read(x1,128)).split(b'\0')[0]))
        except: calls.append(('NewStringUTF', hex(x1)))
        return
    if size == 4:
        try: ins = struct.unpack('<I', uc.mem_read(addr, 4))[0]
        except: return
        if (ins & 0xfffffc1f) == 0xd63f0000:  # blr Xn
            rn = (ins >> 5) & 0x1f
            target = uc.reg_read(REGS[rn])
            if target == 0 or target == FAKE_RET:  # FAKE 槽 -> 跳过
                uc.reg_write(UC_ARM64_REG_PC, addr + 4)
                calls.append(f'skip blr@{hex(off)} X{rn}')

def hook_mem_bad(uc, access, addr, size, value, user):
    return False
mu.hook_add(UC_HOOK_CODE, hook_code)
mu.hook_add(UC_HOOK_MEM_INVALID, hook_mem_bad)

# decode(JNIEnv*, this, jstring) - jstring 用假指针(需在 GetStringUTFChars 时映射)
DECODE = BASE + 0x12d9c
mu.reg_write(UC_ARM64_REG_X0, JNIENV)   # env
mu.reg_write(UC_ARM64_REG_X1, 0)        # this
mu.mem_write(HEAP + 0x100, b'B98kPbrHMTUAMovQ5jCQysjZLAAL4VnzzE/cXn8rBK4=\0')
mu.reg_write(UC_ARM64_REG_X2, HEAP + 0x100)  # jstring(当作 C 字符串指针)
mu.reg_write(UC_ARM64_REG_X3, 0)

try:
    mu.emu_start(DECODE, 0, timeout=10_000_000, count=5_000_000)
    print('decode 执行完成')
except UcError as e:
    print('decode ERR:', e, 'PC=', hex(mu.reg_read(UC_ARM64_REG_PC) - BASE))
print('调用记录:', calls[:20])
