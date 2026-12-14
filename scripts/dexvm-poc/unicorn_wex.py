#!/usr/bin/env python3
"""Unicorn 加载 ARM64 libwex_v8.so：映射 PT_LOAD → 调用 init_array 解混淆 → 探测 .data。
按 TVBox 流程复现 so 的运行时初始化，目标是拿到 siteconfig 的 AES key。"""
from elftools.elf.elffile import ELFFile
from unicorn import *
from unicorn.arm64_const import *
import struct

SO = '/tmp/dexwork/payload/ex/config/assets/libwex_v8.so'
BASE = 0x4000000000
STACK_TOP = 0x5000000000
STACK_SZ = 0x200000

f = open(SO, 'rb')
elf = ELFFile(f)

mu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
for seg in elf.iter_segments():
    if seg['p_type'] != 'PT_LOAD':
        continue
    vaddr = seg['p_vaddr']
    filesz = seg['p_filesz']
    memsz = seg['p_memsz']
    off = seg['p_offset']
    start = BASE + (vaddr & ~0xfff)
    end = BASE + ((vaddr + memsz + 0xfff) & ~0xfff)
    mu.mem_map(start, end - start)
    mu.mem_write(BASE + vaddr, seg.data())
    print(f'map {hex(start)}-{hex(end)} vaddr={hex(vaddr)} filesz={hex(filesz)} memsz={hex(memsz)}')

mu.mem_map(STACK_TOP - STACK_SZ, STACK_SZ)
mu.reg_write(UC_ARM64_REG_SP, STACK_TOP - 0x1000)

# init_array: 3 项都是 ABS64 重定位到 datadiv_decode 函数。
# sym33/sym53 是空 ret；sym52 = 0x17628 是真正解混淆函数。
DEOBF = BASE + 0x17628
RET = STACK_TOP - 0x400
mu.mem_write(RET, struct.pack('<Q', 0))
mu.reg_write(UC_ARM64_REG_LR, RET)

calls = []
def hook_code(uc, addr, size, user):
    calls.append(addr - BASE)

def hook_mem_invalid(uc, access, addr, size, value, user):
    print(f'  MEM INVALID: access={access} addr={hex(addr-BASE)} size={size} val={value} PC={hex(uc.reg_read(UC_ARM64_REG_PC)-BASE)}')
    return False

mu.hook_add(UC_HOOK_CODE, hook_code)
mu.hook_add(UC_HOOK_MEM_INVALID, hook_mem_invalid)

print(f'\n=== 调用解混淆函数 0x17628 ===')
try:
    mu.emu_start(DEOBF, RET, timeout=10_000_000, count=5_000_000)
    print('完成, 指令数:', len(calls))
except UcError as e:
    print('ERR:', e, 'PC=', hex(mu.reg_read(UC_ARM64_REG_PC) - BASE))
    print('最后 5 个调用地址:', [hex(c) for c in calls[-5:]])

print('\n=== 解混淆后 .data 采样 ===')
for addr in [0x1c388, 0x1ba20, 0x1c000, 0x1d000, 0x1e000]:
    try:
        b = mu.mem_read(BASE + addr, 16)
        print(f'  {hex(addr)}: {bytes(b).hex()} / {repr(bytes(b))}')
    except UcError:
        print(f'  {hex(addr)}: unmapped')
