#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
定位 IDMan.exe 中注册表值名的引用点。

绕开 idm_patcher.py 的反汇编中断问题：不用反汇编器，直接在文件字节里搜
「字符串地址 + push imm32 / mov reg,imm32」的机器码模式。

x86 32 位下引用字符串的方式很有限：
  push 0x7xxxxx        ->  68 <addr32>
  mov eax, 0x7xxxxx    ->  B8-BF <addr32>
  mov [esp+xx], 0x...  ->  C7 44 24 xx <addr32>
  lea reg, [addr]      ->  8D 05/0D/15/1D/25/2D/35/3D <addr32>

把这几种全搜一遍，命中即为候选引用点。
"""

import struct
import sys

PATH = r"D:\IDM\Internet Download Manager\IDMan.exe"

with open(PATH, "rb") as f:
    data = f.read()

import pefile
pe = pefile.PE(data=data, fast_load=True)
imagebase = pe.OPTIONAL_HEADER.ImageBase

def off2rva(off):
    return pe.get_rva_from_offset(off)

def off2va(off):
    return imagebase + off2rva(off)

# 关注的值名与提示语。ASCII 与 UTF-16LE 都搜
KEYS = [
    "radxcnt", "tvf", "tvfrdt", "LstCheck", "LastCheckQU", "scansk",
    "Serial", "SerialAdv", "idmvers", "InstallDate", "ptrk_scdt",
    "md5pks", "MData", "BList", "ScaningTimes", "TrialStart",
    "fake serial", "has been registered", "expired", "Trial",
    "Registration", "registration", "30 days", "unregistered",
    "invalid serial", "serial number",
]

def find_push_refs(va):
    """搜所有把 va 当作立即数/地址的操作数"""
    out = []
    addr = struct.pack("<I", va)
    patterns = [
        (b"\x68" + addr, "push imm32", 1),          # push 0xVA
    ]
    # mov eax..edi, imm32
    for op in range(0xB8, 0xC0):
        patterns.append((bytes([op]) + addr, "mov r32, imm32", 1))
    # lea reg, [disp32]：8D /r，ModRM 的 reg 字段变化
    for modrm in (0x05, 0x0D, 0x15, 0x1D, 0x25, 0x2D, 0x35, 0x3D):
        patterns.append((b"\x8D" + bytes([modrm]) + addr, "lea r32, [disp32]", 2))
    # mov dword [esp+xx], imm32：C7 44 24 xx
    for disp in range(0, 0x80, 4):
        patterns.append((b"\xC7\x44\x24" + bytes([disp]) + addr, "mov [esp+d], imm32", 4))
    # mov dword [ebp+xx], imm32
    for disp in range(0, 0x100, 4):
        patterns.append((b"\xC7\x45" + bytes([disp]) + addr, "mov [ebp+d], imm32", 3))

    for pat, kind, oplen in patterns:
        start = 0
        while True:
            p = data.find(pat, start)
            if p < 0:
                break
            out.append((p, kind))
            start = p + 1
    return out

total_refs = 0
results = {}

for key in KEYS:
    found_any = False
    for enc, label in ((key.encode("ascii"), "ascii"),
                       (key.encode("utf-16le"), "utf16")):
        start = 0
        while True:
            i = data.find(enc, start)
            if i < 0:
                break
            # 只认 .rdata / .rsrc 里的（字符串常量区）
            try:
                rva = off2rva(i)
            except Exception:
                start = i + 1
                continue
            if not (0x306000 <= rva < 0x63A000):
                start = i + 1
                continue
            va = imagebase + rva
            refs = find_push_refs(va)
            if refs:
                found_any = True
                total_refs += len(refs)
                results.setdefault((key, label, i, va), refs)
            start = i + 1
    if not found_any:
        pass

if not results:
    print("没有找到任何直接引用。字符串可能通过拼接构造或存放在外部语言包。")
    sys.exit(0)

print("=" * 78)
print("字符串 -> 代码引用点")
print("=" * 78)
for (key, label, off, va), refs in sorted(results.items(), key=lambda x: x[0][3]):
    print()
    print("[%s] %s  VA=0x%X  文件偏移=0x%X  引用 %d 处"
          % (label, key, va, off, len(refs)))
    for p, kind in refs[:12]:
        print("    0x%08X (off 0x%06X)  %s" % (off2va(p), p, kind))
    if len(refs) > 12:
        print("    ... 另有 %d 处" % (len(refs) - 12))

print()
print("合计 %d 处引用，涉及 %d 个字符串" % (total_refs, len(results)))
