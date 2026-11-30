#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""反汇编 IDMan.exe 指定 VA 区间，标注条件跳转与立即数，用于人工判定。"""

import sys
import pefile
from capstone import Cs, CS_ARCH_X86, CS_MODE_32

PATH = r"D:\IDM\Internet Download Manager\IDMan.exe"
with open(PATH, "rb") as f:
    data = f.read()

pe = pefile.PE(data=data, fast_load=True)
imagebase = pe.OPTIONAL_HEADER.ImageBase

start_va = int(sys.argv[1], 0) if len(sys.argv) > 1 else 0x44D000
end_va = int(sys.argv[2], 0) if len(sys.argv) > 2 else start_va + 0x400

start_off = pe.get_offset_from_rva(start_va - imagebase)
end_off = pe.get_offset_from_rva(end_va - imagebase)

md = Cs(CS_ARCH_X86, CS_MODE_32)
md.detail = True

JCC = {
    "jo", "jno", "jb", "jae", "je", "jne", "jbe", "ja",
    "js", "jns", "jp", "jnp", "jl", "jge", "jle", "jg",
    "jecxz", "jcxz",
}

print("=" * 90)
print("反汇编  VA 0x%X - 0x%X  (文件偏移 0x%X - 0x%X)" % (start_va, end_va, start_off, end_off))
print("=" * 90)

count = 0
for ins in md.disasm(data[start_off:end_off], start_va):
    mark = " "
    if ins.mnemonic in JCC:
        mark = ">"
    elif ins.mnemonic in ("call",):
        mark = " "
    elif ins.mnemonic.startswith("ret"):
        mark = "="
    line = "%s 0x%08X  %-20s %s %s" % (
        mark, ins.address, ins.bytes.hex(" "), ins.mnemonic, ins.op_str)
    print(line)
    count += 1

print()
print("共 %d 条指令" % count)
