#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""idm_patcher.py —— IDM 授权校验点定位 / 补丁工具（纯运行时分析，无任何硬编码偏移）

为什么这么设计：
1. 不内置任何 RVA。IDM 每个小版本都会重编译，硬编码偏移隔天就失效，而且不同语言包的
   布局还不一样。所以全部改成「字符串 → 引用指令 → 相邻的比较与条件跳转」这条链在运行时推导。
2. 反汇编只保留必要信息（地址 / 长度 / 指令类别 / 引用目标），不缓存 capstone 的 detail 对象。
   一个 3MB 的 .text 展开成 detail 对象要几百 MB 内存，缓存下来纯属自杀。
3. 只做定位与字节生成，不猜语义。分支到底是"成功"还是"失败"，靠「两端各自引用了哪条
   提示字符串」来推断；推不出来就明确标"依据不足"，让人自己看 --verbose 的上下文定。
4. 所有写盘动作先备份、再校验原字节、再原子替换，避免半截文件把用户的 IDM 弄坏。

用法见 README-patcher.md，或直接 --help。
"""

import argparse
import glob
import hashlib
import json
import math
import os
import re
import shutil
import struct
import sys
import time
import unicodedata
from array import array
from bisect import bisect_left

try:
    import pefile
except ImportError:
    print("[错误] 缺少依赖 pefile。请先执行：pip install -r requirements.txt")
    sys.exit(2)

try:
    from capstone import Cs, CS_ARCH_X86, CS_MODE_32, CS_MODE_64
    from capstone.x86 import X86_OP_IMM, X86_OP_MEM, X86_REG_RIP, X86_REG_EIP
except ImportError:
    print("[错误] 缺少依赖 capstone。请先执行：pip install -r requirements.txt")
    sys.exit(2)


# ---------------------------------------------------------------------------
# 常量
# ---------------------------------------------------------------------------

VERSION = "1.0.0"

# 关键词权重：数值越大表示这条字符串越"专属于授权校验"，拿它定位出来的点越可信。
# "trial" 满地都是（试用期提醒、下载提示都可能有），所以给的权重最低。
KEYWORD_WEIGHT = {
    "fake serial": 16,
    "unregistered": 14,
    "has been registered": 12,
    "expired": 10,
    "Registration": 6,
    "trial": 4,
}

# 默认关键词集合。注意大小写：扫描时统一按小写做不区分大小写匹配。
DEFAULT_KEYWORDS = ["fake serial", "has been registered", "Registration", "expired", "unregistered", "trial"]

# 分支语义推断用的词表。"unregistered" 必须排在 "registered" 前面判断，否则会被后者抢先命中。
FAIL_MARKERS = ("fake serial", "unregistered", "not registered", "expired", "invalid", "trial")
OK_MARKERS = ("has been registered", "registered", "activated", "activation", "successfully", "thank you")

# 指令类别编码。用 int 而不是字符串，是为了在几十万条指令上省内存。
KIND_OTHER, KIND_TEST, KIND_CMP, KIND_CALL, KIND_RET, KIND_JCC, KIND_JMP = range(7)

# 助记符 → 指令类别。放在模块级是因为主循环里每条指令都要查，省一次函数调用。
_KIND_MAP = {"test": KIND_TEST, "cmp": KIND_CMP, "call": KIND_CALL,
             "callf": KIND_CALL, "jmp": KIND_JMP}

# 常见安装路径，仅用于 --exe 省略时的兜底猜测。这属于"路径"不是"偏移"，不会随版本失效。
DEFAULT_EXE_CANDIDATES = [
    r"C:\Program Files (x86)\Internet Download Manager\IDMan.exe",
    r"C:\Program Files\Internet Download Manager\IDMan.exe",
    r"D:\Program Files (x86)\Internet Download Manager\IDMan.exe",
]

# 十六进制字面量 / rip 相对寻址的固定形态。capstone 的文本输出格式稳定，可以安全地用正则解析。
_HEX_RE = re.compile(r"0x[0-9a-fA-F]+")
_RIP_RE = re.compile(r"\[\s*(?:rip|eip)\s*([+-])\s*(0x[0-9a-fA-F]+)\s*\]")


# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------

def setup_console():
    """Windows 控制台默认 GBK，输出中文表格会炸。强制切 UTF-8 并容错。"""
    if sys.platform == "win32":
        for stream in (sys.stdout, sys.stderr):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass  # 个别终端不支持 reconfigure，保持原编码即可，不影响功能


def md5_of(data):
    return hashlib.md5(data).hexdigest()


def dwidth(text):
    """按终端显示宽度算长度：CJK 全角字符占 2 列。不这么算表格会歪。"""
    return sum(2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1 for ch in text)


def pad(text, width):
    return text + " " * max(0, width - dwidth(text))


def hexs(raw):
    return " ".join("%02X" % b for b in raw)


def confirm(prompt, assume_yes=False):
    """写盘前的最后一道人工闸门。

    非交互环境（管道、CI、计划任务）拿不到 stdin，这时必须显式给 -y，
    否则 input() 会直接抛 EOFError 把流程带崩 —— 宁可拒绝也不能默认放行。
    """
    if assume_yes:
        print(prompt.rstrip() + " y（-y 已确认）")
        return True
    if not sys.stdin or not sys.stdin.isatty():
        print("[拒绝] 当前是非交互环境，未加 -y，不执行写入。确认位点无误后加 -y 重跑。")
        return False
    try:
        answer = input(prompt)
    except EOFError:
        return False
    return answer.strip().lower() in ("y", "yes")


def print_table(headers, rows, indent="  "):
    """按显示宽度对齐输出表格。rows 里每个元素是字符串列表。"""
    widths = [dwidth(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], dwidth(cell))
    line = indent + "  ".join(pad(h, widths[i]) for i, h in enumerate(headers))
    print(line)
    print(indent + "  ".join("-" * widths[i] for i in range(len(headers))))
    for row in rows:
        print(indent + "  ".join(pad(c, widths[i]) for i, c in enumerate(row)))


def entropy(data):
    """区段熵值。>7.2 基本就是压缩/加密过的，说明有壳，字符串扫描会全空。"""
    if not data:
        return 0.0
    counts = [0] * 256
    for b in data:
        counts[b] += 1
    total = len(data)
    result = 0.0
    for c in counts:
        if c:
            p = c / total
            result -= p * math.log2(p)
    return result


# ---------------------------------------------------------------------------
# PE 解析
# ---------------------------------------------------------------------------

def read_security_dir_raw(data, dir_offset):
    """从任意字节流里读 Security 目录项。

    单独抽出来是因为写入后复核必须读【新文件】的字节，不能读内存里那份旧数据 ——
    否则签过名的 exe 打完补丁会被自己的复核逻辑判成失败。
    """
    try:
        return struct.unpack_from("<II", data, dir_offset)
    except struct.error:
        return 0, 0


class Section(object):
    __slots__ = ("name", "va", "vsize", "raw_ptr", "raw_size", "chars", "data")

    def __init__(self, name, va, vsize, raw_ptr, raw_size, chars, data):
        self.name = name
        self.va = va                  # RVA
        self.vsize = vsize
        self.raw_ptr = raw_ptr        # 文件偏移
        self.raw_size = raw_size
        self.chars = chars
        self.data = data

    @property
    def is_executable(self):
        # IMAGE_SCN_MEM_EXECUTE(0x20000000) 或 IMAGE_SCN_CNT_CODE(0x20)
        return bool(self.chars & 0x20000000) or bool(self.chars & 0x20)


class PEImage(object):
    """包一层 pefile，只暴露本工具需要的几件事，顺便把 RVA/文件偏移/VA 的换算统一掉。"""

    def __init__(self, path):
        self.path = os.path.abspath(path)
        with open(self.path, "rb") as f:
            self.data = f.read()
        if self.data[:2] != b"MZ":
            raise ValueError("不是有效的 PE 文件（缺少 MZ 头）")
        self.pe = pefile.PE(data=self.data, fast_load=True)
        self.magic = self.pe.OPTIONAL_HEADER.Magic
        self.is64 = (self.magic == 0x20B)   # 0x20B = PE32+，0x10B = PE32
        self.image_base = self.pe.OPTIONAL_HEADER.ImageBase
        self.mask = 0xFFFFFFFFFFFFFFFF if self.is64 else 0xFFFFFFFF
        self.entry_rva = self.pe.OPTIONAL_HEADER.AddressOfEntryPoint

        self.sections = []
        for s in self.pe.sections:
            name = s.Name.rstrip(b"\x00").decode("ascii", "replace")
            ptr = s.PointerToRawData
            size = s.SizeOfRawData
            if ptr > len(self.data):
                raw = b""
            else:
                raw = self.data[ptr:min(ptr + size, len(self.data))]
            self.sections.append(
                Section(name, s.VirtualAddress, s.Misc_VirtualSize, ptr, size, s.Characteristics, raw)
            )
        # 供 bisect 用，按起始 RVA 排序
        self._bys_va = sorted(self.sections, key=lambda x: x.va)

        # ---- 补丁后要修的三个 PE 字段，先把它们的文件偏移算出来 ----
        # 偏移全部从 e_lfanew 推，不写死任何绝对位置
        self.nt_offset = struct.unpack_from("<I", self.data, 0x3C)[0]
        self.opt_offset = self.nt_offset + 4 + 20          # PE 签名 4 字节 + COFF 头 20 字节
        self.checksum_offset = self.opt_offset + 64        # PE32 与 PE32+ 的 CheckSum 都在 +64
        dd_base = self.opt_offset + (112 if self.is64 else 96)
        # 数据目录第 4 项 = IMAGE_DIRECTORY_ENTRY_SECURITY
        self.security_dir_offset = dd_base + 4 * 8

    # -- 地址换算 ---------------------------------------------------------
    def rva_to_offset(self, rva):
        for s in self._bys_va:
            span = max(s.vsize, s.raw_size)
            if s.va <= rva < s.va + span:
                delta = rva - s.va
                if delta < s.raw_size:
                    return s.raw_ptr + delta
                return None   # 落在未初始化区，文件里没有对应字节
        # 落在 PE 头区域
        if rva < self.pe.OPTIONAL_HEADER.SizeOfHeaders:
            return rva
        return None

    def offset_to_rva(self, offset):
        for s in self._bys_va:
            if s.raw_ptr <= offset < s.raw_ptr + s.raw_size:
                return s.va + (offset - s.raw_ptr)
        return None

    def rva_to_va(self, rva):
        return (self.image_base + rva) & self.mask

    def va_to_rva(self, va):
        rva = (va - self.image_base) & self.mask
        return rva if rva <= 0xFFFFFFFF else None

    def section_by_va(self, va):
        rva = self.va_to_rva(va)
        if rva is None:
            return None
        for s in self._bys_va:
            if s.va <= rva < s.va + max(s.vsize, s.raw_size):
                return s
        return None

    # -- Authenticode 签名相关 -------------------------------------------
    def read_security_dir(self):
        """读 IMAGE_DIRECTORY_ENTRY_SECURITY。

        注意 PE 规范的特例：这个目录里的 VirtualAddress 是【文件偏移】，不是 RVA ——
        签名块躺在 overlay 里，不属于任何 section，用 RVA 换算表根本算不出来。
        """
        return read_security_dir_raw(self.data, self.security_dir_offset)

    def end_of_sections(self):
        """所有区段在文件里的最末偏移。签名块一定排在这之后。"""
        end = 0
        for s in self.sections:
            if s.raw_ptr and s.raw_size:
                end = max(end, s.raw_ptr + s.raw_size)
        return end

    def has_signature(self):
        va, size = self.read_security_dir()
        return bool(va and size)


# ---------------------------------------------------------------------------
# 字符串扫描
# ---------------------------------------------------------------------------

_LOWER_TABLE = bytes((b + 0x20 if 0x41 <= b <= 0x5A else b) for b in range(256))


def _fold_utf16(data):
    """把 ASCII 大写字母折成小写，用于不区分大小写匹配。

    为什么用 translate 而不是先 decode 成 str 再 find：
    1) .text 段里全是二进制垃圾，utf-16 解码会把代理对合并成单个字符，索引和字节偏移
       就对不上了；直接在字节层折 0x20 位可以保证匹配下标就是真实字节偏移。
    2) 4MB 的段用 Python 循环逐字节折要好几秒，translate 走 C 实现，几十毫秒。
    UTF-16LE 里 ASCII 字符的高字节是 0x00，折它无副作用。
    """
    return data.translate(_LOWER_TABLE)


def scan_keyword_in_section(sec, keyword, folded=None):
    """在一个区段里找 keyword 的 ASCII 与 UTF-16LE 两种出现位置。

    返回 [(区内偏移, 编码, 原始文本片段), ...]。
    """
    hits = []
    data = sec.data
    if not data:
        return hits
    if folded is None:
        folded = _fold_utf16(data)

    # ---- ASCII ----
    kpat = keyword.lower().encode("ascii")
    start = 0
    while True:
        i = folded.find(kpat, start)
        if i < 0:
            break
        hits.append((i, "ascii", data[i:i + len(kpat)].decode("ascii", "replace")))
        start = i + 1

    # ---- UTF-16LE ----
    # IDMan.exe 里绝大多数界面文本是宽字符，必须两种都扫。
    kpat = keyword.lower().encode("utf-16-le")
    start = 0
    while True:
        i = folded.find(kpat, start)
        if i < 0:
            break
        frag = data[i:i + len(keyword) * 2].decode("utf-16-le", "replace")
        hits.append((i, "utf-16le", frag))
        start = i + 1
    return hits


def collect_strings(pe, keywords, verbose=False):
    """遍历所有区段，收集关键词命中。返回 StringHit 字典列表。"""
    results = []
    for sec in pe.sections:
        if not sec.data:
            continue
        # 折一次小写，本区段的所有关键词共用，避免每个词都重算一遍 4MB
        folded = _fold_utf16(sec.data)
        for kw in keywords:
            for off, enc, frag in scan_keyword_in_section(sec, kw, folded):
                rva = sec.va + off
                va = pe.rva_to_va(rva)
                file_off = sec.raw_ptr + off
                results.append({
                    "keyword": kw,
                    "encoding": enc,
                    "rva": rva,
                    "va": va,
                    "file_offset": file_off,
                    "text": frag,
                    "section": sec.name,
                })
    # 同一个位置可能被多个关键词命中（比如 "unregistered" 里含 "registered"），
    # 按 (文件偏移, 编码) 去重，保留最长的那个关键词——它信息量最大。
    best = {}
    for r in results:
        key = (r["file_offset"], r["encoding"])
        old = best.get(key)
        if old is None or len(r["keyword"]) > len(old["keyword"]):
            best[key] = r
    out = sorted(best.values(), key=lambda x: x["file_offset"])
    if verbose:
        print("[信息] 字符串扫描完成：%d 个区段，命中 %d 处（去重后）" % (len(pe.sections), len(out)))
    return out


def find_pointer_slots(pe, va_set, verbose=False):
    """找"指针表"：某些编译器不直接 lea 字符串，而是把字符串地址存在 .rdata 的表里，
    代码只引用表项。这里扫非可执行区段，把等于字符串 VA 的 4/8 字节值找出来，
    再把表项的 VA 当作额外的引用目标。命中率能高不少。

    返回 {slot_va: string_va}
    """
    if not va_set:
        return {}
    slots = {}
    for sec in pe.sections:
        if sec.is_executable or not sec.data:
            continue
        data = sec.data
        if pe.is64:
            n = len(data) // 8 * 8
            if n:
                arr = array("Q")
                arr.frombytes(data[:n])
                for i, val in enumerate(arr):
                    if val in va_set:
                        slots[pe.rva_to_va(sec.va + i * 8)] = val
        else:
            n = len(data) // 4 * 4
            if n:
                arr = array("I")
                arr.frombytes(data[:n])
                for i, val in enumerate(arr):
                    if val in va_set:
                        slots[pe.rva_to_va(sec.va + i * 4)] = val
    if verbose and slots:
        print("[信息] 额外发现 %d 个字符串指针表项（代码可能间接引用这些表项）" % len(slots))
    return slots


def literal_start_va(pe, hit):
    """关键词常常只是整条字面量里的一小段（如 "Your 30-day trial has expired" 命中 "trial"），
    而代码引用的是整条字面量的起始地址。这里从命中位置往左走到字符串开头，
    把那个 VA 也登记成引用目标，否则永远匹配不上 lea 出来的地址。"""
    sec = pe.section_by_va(hit["va"])
    if sec is None or not sec.data:
        return None
    off = hit["rva"] - sec.va
    if off <= 0 or off >= len(sec.data):
        return None
    data = sec.data
    i = off
    if hit["encoding"] == "ascii":
        while i > 0 and (off - i) < 400:
            b = data[i - 1]
            if b == 0 or b < 0x20 or b > 0x7E:
                break
            i -= 1
    else:
        while i >= 2 and (off - i) < 800:
            unit = data[i - 2] | (data[i - 1] << 8)
            if unit == 0 or unit < 0x20:
                break
            i -= 2
    if i == off:
        return None
    return pe.rva_to_va(sec.va + i)


# ---------------------------------------------------------------------------
# 反汇编索引
# ---------------------------------------------------------------------------

class CodeIndex(object):
    """把可执行区段反汇编成紧凑的平行数组，支持按地址二分查找与前后回溯。"""

    def __init__(self, pe):
        self.pe = pe
        mode = CS_MODE_64 if pe.is64 else CS_MODE_32
        self.md = Cs(CS_ARCH_X86, mode)
        self.md.detail = True
        self.md.skipdata = False   # x86 几乎任何字节都能解出指令，不需要 skipdata

        self.segs = []          # [(seg_va, data)]
        self.addrs = array("Q")
        self.sizes = array("I")
        self.kinds = bytearray()
        self.refs = {}          # insn_va -> tuple(引用到的目标 VA)
        self.jump_bytes = {}    # insn_va -> bytes（条件跳转/无条件跳转的机器码）
        self.jump_target = {}   # insn_va -> 跳转目标 VA
        self.jt_map = {}        # 跳转目标 VA -> [条件跳转的 VA]，用于"字符串正好落在跳转目标块里"的判定
        self.truncated = []     # 反汇编提前中断的区段

        for sec in sorted([s for s in pe.sections if s.is_executable and s.data], key=lambda x: x.va):
            self.segs.append((pe.rva_to_va(sec.va), sec.data))

    # -- 构建 -------------------------------------------------------------
    def build(self, target_set, verbose=False):
        """两遍走：disasm_lite 快筛（28 倍于 detail），可疑指令再用 detail 精确解操作数。

        为什么不在第一遍就开 detail：实测 3MB 的 .text，detail 模式 25 秒、lite 模式 0.9 秒。
        而真正引用字符串的指令只有个位数，没必要为全段付 detail 的代价。

        主循环里刻意不做函数调用、不用 array.append：50 万条指令上，一次多余的
        Python 函数调用就是一两秒。
        """
        start_time = time.time()
        lo = self.pe.image_base
        hi = self.pe.image_base + self.pe.pe.OPTIONAL_HEADER.SizeOfImage
        mask = self.pe.mask
        suspects = []

        for seg_idx, (seg_va, code) in enumerate(self.segs):
            la, ls, lk = [], [], bytearray()
            last_end = seg_va
            seg_end = seg_va + len(code)

            # 分段反汇编：capstone 的 disasm_lite 遇到无法解码的字节会直接结束迭代，
            # 单次 for 循环会因此丢掉该字节之后的全部代码（实测某 3MB 的 .text 只解出
            # 前 118KB，覆盖率 3.7%）。改为从断点后一字节重新开始，牺牲少量对齐精度
            # 换取全段覆盖 —— 对"找字符串引用"这个目标，漏扫远比错位严重。
            start_off = 0
            while start_off < len(code):
                try:
                    for addr, size, mnem, op_str in self.md.disasm_lite(code[start_off:], seg_va + start_off):
                        la.append(addr)
                        ls.append(size)
                        last_end = addr + size

                        kind = _KIND_MAP.get(mnem)
                        if kind is None:
                            c0 = mnem[:1]
                            if c0 == "j":
                                kind = KIND_JCC
                            elif mnem.startswith("ret"):
                                kind = KIND_RET
                            else:
                                kind = KIND_OTHER
                        lk.append(kind)

                        # call/ret 的操作数必然是代码地址，不可能是字符串引用；早退能省几万次复核
                        if kind in (KIND_CALL, KIND_RET):
                            continue
                        if kind in (KIND_JCC, KIND_JMP):
                            off = addr - seg_va
                            self.jump_bytes[addr] = bytes(code[off:off + size])
                            if op_str and "0x" in op_str:
                                m = _HEX_RE.search(op_str)
                                if m:
                                    # capstone 的跳转操作数已经是解析好的绝对目标地址
                                    tgt = int(m.group(0), 16) & mask
                                    self.jump_target[addr] = tgt
                                    if kind == KIND_JCC:
                                        self.jt_map.setdefault(tgt, []).append(addr)
                            continue
                        if "0x" in op_str and self._need_detail(addr, size, op_str, target_set, lo, hi):
                            suspects.append((seg_idx, addr - seg_va, addr, size))
                except Exception as exc:
                    print("[警告] 反汇编异常（段 VA=0x%X）：%s" % (seg_va, exc))

                if last_end + 1 >= seg_end:
                    break
                # 强制前进：若断点处第一条指令就无法解码，last_end 不会更新，
                # 直接用它算下一轮起点会原地踏步死循环。必须保证严格递增。
                next_off = last_end - seg_va + 1
                if next_off <= start_off:
                    next_off = start_off + 1
                start_off = next_off

            self.addrs.extend(la)
            self.sizes.extend(ls)
            self.kinds.extend(lk)
            if last_end < seg_end - 16:
                self.truncated.append((seg_va, last_end))

        wanted = set(target_set)
        for seg_idx, off, addr, size in suspects:
            code = self.segs[seg_idx][1]
            for insn in self.md.disasm(code[off:off + 16], addr):
                self._collect_operand_targets(insn, wanted)
                break

        if verbose:
            print("[信息] 反汇编 %d 条指令（精确复核 %d 条），耗时 %.2fs"
                  % (len(self.addrs), len(suspects), time.time() - start_time))
            for seg_va, stop in self.truncated:
                print("[警告] 段 0x%X 在 0x%X 处提前中断（遇到无法解码的字节），该处之后的代码未分析"
                      % (seg_va, stop))

    def _need_detail(self, addr, size, op_str, target_set, lo, hi):
        """粗筛：这条指令有没有可能引用到目标地址。宁可多判，交给第二遍精确复核。"""
        if not op_str or "0x" not in op_str:
            return False
        m = _RIP_RE.search(op_str)
        if m:
            # 标准形态 [rip + 0x1234] / [rip - 0x1234]，直接在文本层就能算准
            disp = int(m.group(2), 16)
            if m.group(1) == "-":
                disp = -disp
            return (addr + size + disp) & self.pe.mask in target_set
        if "rip" in op_str or "eip" in op_str:
            # 带 index 寄存器的复杂寻址（[rip + rax*4 + 0x10]）算不出静态目标，
            # 而且这种形态本来就不是"直接引用某条字符串"，直接跳过。
            return False
        for tok in _HEX_RE.findall(op_str):
            v = int(tok, 16)
            if v in target_set or lo <= v <= hi:
                return True
        return False

    def _collect_operand_targets(self, insn, target_set):
        """精确提取一条指令触及的绝对地址：立即数、rip/eip 相对、绝对内存操作数。"""
        if not insn.operands:
            return
        found = []
        for op in insn.operands:
            if op.type == X86_OP_IMM:
                found.append(op.imm & self.pe.mask)
            elif op.type == X86_OP_MEM:
                m = op.mem
                if m.base in (X86_REG_RIP, X86_REG_EIP):
                    # x64 位置无关代码引用字符串的主要形态：lea rcx, [rip+disp32]
                    found.append((insn.address + insn.size + m.disp) & self.pe.mask)
                elif m.base == 0 and m.index == 0:
                    # 绝对寻址：mov eax, [0x403010] / lea eax, [0x403010]
                    found.append(m.disp & self.pe.mask)
        hit = [v for v in found if v in target_set]
        if hit:
            self.refs[insn.address] = tuple(sorted(set(hit)))

    # -- 查询 -------------------------------------------------------------
    def index_of(self, addr):
        i = bisect_left(self.addrs, addr)
        if i < len(self.addrs) and self.addrs[i] == addr:
            return i
        return -1

    def insn_at(self, idx):
        """按索引取回单条指令对象（用于打印上下文），不缓存，用完即弃。"""
        if idx < 0 or idx >= len(self.addrs):
            return None
        addr = self.addrs[idx]
        for seg_va, code in self.segs:
            if seg_va <= addr < seg_va + len(code):
                off = addr - seg_va
                for insn in self.md.disasm(code[off:off + 16], addr):
                    return insn
        return None

    def seg_of(self, addr):
        for seg_va, code in self.segs:
            if seg_va <= addr < seg_va + len(code):
                return seg_va, code
        return None, None

    def contiguous(self, i):
        """第 i 条和第 i+1 条是否首尾相接。不连续说明跨段或中间有不可解码字节，
        继续往前回溯会把别的函数的指令当成同一条控制流，必须断开。"""
        if i < 0 or i + 1 >= len(self.addrs):
            return False
        return self.addrs[i] + self.sizes[i] == self.addrs[i + 1]

    def find_cmp_backward(self, ref_idx, max_back):
        """从引用点往前找最近的 test/cmp。返回 (索引, 步数, 是否撞到 ret)。"""
        i = ref_idx - 1
        steps = 0
        while i >= 0 and steps < max_back:
            if not self.contiguous(i):
                return None, steps, False
            kind = self.kinds[i]
            if kind in (KIND_TEST, KIND_CMP):
                return i, steps, False
            if kind == KIND_RET:
                # 撞到函数返回说明比较在另一个函数里，这个引用点不是判定点
                return None, steps, True
            i -= 1
            steps += 1
        return None, steps, False

    def find_cmp_forward(self, ref_idx, window=40):
        """引用点之后找 test/cmp。用于"字符串在比较之前"的写法（先 push 提示语再取反判断）。"""
        j = ref_idx
        steps = 0
        while j < len(self.addrs) and steps < window:
            if j > 0 and not self.contiguous(j - 1):
                return None
            if self.kinds[j] in (KIND_TEST, KIND_CMP):
                return j
            # 撞到 ret 或无条件 jmp 就说明已经走出当前基本块，再往后找到的比较属于别的逻辑
            if self.kinds[j] in (KIND_RET, KIND_JMP):
                return None
            j += 1
            steps += 1
        return None

    def find_branch_entry(self, va, max_span=128):
        """判断 va 是否落在某条条件跳转的"目标块"开头附近。

        这是最可靠的一种形态：错误提示字符串往往就写在跳转目标的第一条指令上，例如
            test eax, eax
            je   loc_fail          ; ← 真想改的就是这条
            ...
        loc_fail:
            lea  rcx, [fake serial]
        此时从字符串往回回溯会先撞到上一个基本块的 ret，回溯法直接失效，
        必须反过来问："这条指令是谁跳过来的？"
        """
        idx = self.index_of(va)
        if idx < 0:
            return None
        j = idx
        while j >= 0 and (va - self.addrs[j]) <= max_span:
            jumpers = self.jt_map.get(self.addrs[j])
            if jumpers:
                # 从跳转目标一路走到 va 必须连续，中间不能有 ret/jmp，
                # 否则只能说明二者同段不同块，没有因果关系
                ok = True
                for k in range(j, idx):
                    if not self.contiguous(k) or self.kinds[k] in (KIND_RET, KIND_JMP):
                        ok = False
                        break
                if ok:
                    return jumpers[0]
            if j > 0 and not self.contiguous(j - 1):
                break
            j -= 1
        return None

    def find_jcc_after(self, cmp_idx, window=8):
        """比较之后的第一条条件跳转。返回 (索引, 中间夹了几个 call)。"""
        j = cmp_idx + 1
        calls = 0
        while j < len(self.addrs) and j <= cmp_idx + window:
            if not self.contiguous(j - 1):
                return -1, calls
            kind = self.kinds[j]
            if kind == KIND_JCC:
                return j, calls
            if kind in (KIND_RET, KIND_JMP):
                return -1, calls
            if kind == KIND_CALL:
                # cmp 和 jcc 之间夹 call，标志位会被调用破坏，这条链不可信
                calls += 1
            j += 1
        return -1, calls

    def block_keyword(self, start_va, va_keyword, limit=60):
        """从分支起点往后扫，找第一个被引用的提示字符串。
        用来判断这条分支是"成功"还是"报错"。

        扫到 ret / 无条件 jmp 必须停下：否则会顺着线性地址扫进相邻的另一个分支，
        把"成功分支"误判成"也引用了失败提示"。
        """
        idx = self.index_of(start_va)
        if idx < 0:
            return None, None
        j = idx
        steps = 0
        while j < len(self.addrs) and steps < limit:
            if j > 0 and not self.contiguous(j - 1):
                break
            if self.kinds[j] in (KIND_RET, KIND_JMP):
                break
            tg = self.refs.get(self.addrs[j])
            if tg:
                for t in tg:
                    hit = va_keyword.get(t)
                    if hit:
                        return hit["keyword"], self.addrs[j]
            j += 1
            steps += 1
        return None, None


# ---------------------------------------------------------------------------
# 分支语义推断
# ---------------------------------------------------------------------------

def classify_keyword(kw):
    """-1=失败提示，+1=成功提示，0=中性/未知。"""
    if not kw:
        return 0
    low = kw.lower()
    for m in FAIL_MARKERS:
        if m in low:
            return -1
    for m in OK_MARKERS:
        if m in low:
            return 1
    return 0


def make_jmp_variant(code):
    """把条件跳转就地改成无条件跳转，位移字节原样保留 —— 目标地址不变，只去掉条件。

    返回 (新字节, 说明) 或 (None, 原因)。
    """
    n = len(code)
    if n == 2 and 0x70 <= code[0] <= 0x7F:
        return bytes([0xEB]) + code[1:], "short Jcc(7x) → JMP short(EB)，保留原 rel8"
    if n == 2 and code[0] == 0xE3:
        return bytes([0xEB]) + code[1:], "jecxz/jrcxz(E3) → JMP short(EB)，保留原 rel8"
    if n == 6 and code[0] == 0x0F and 0x80 <= code[1] <= 0x8F:
        return bytes([0xE9]) + code[2:], "near Jcc(0F 8x) → JMP near(E9)，保留原 rel32"
    if n == 4 and code[0] == 0x0F and 0x80 <= code[1] <= 0x8F:
        return bytes([0xE9]) + code[2:], "near Jcc(0F 8x) → JMP near(E9)，保留原 rel16"
    return None, "该跳转编码形态特殊（长度 %d，首字节 %02X），只能做 NOP 处理" % (n, code[0])


# ---------------------------------------------------------------------------
# 候选点构建
# ---------------------------------------------------------------------------

def build_candidates(pe, code_idx, strings, max_back, verbose=False, slot_scan=True):
    """核心流程：字符串 VA → 引用指令 → 邻近比较 → 条件跳转 → 补丁点。"""
    # 目标 VA → 字符串信息。直接引用、字面量起点别名、指针表间接引用三种都登记进来。
    va_keyword = {}
    for s in strings:
        va_keyword[s["va"]] = dict(s, indirect=False)
    alias_count = 0
    for s in strings:
        sv = literal_start_va(pe, s)
        if sv is not None and sv not in va_keyword:
            va_keyword[sv] = dict(s, indirect=False, literal_alias=True)
            alias_count += 1
    if verbose and alias_count:
        print("[信息] 追加 %d 个「整条字面量起点」引用目标（关键词只是其中一段的情况）" % alias_count)

    slots = find_pointer_slots(pe, set(va_keyword.keys()), verbose) if slot_scan else {}
    for slot_va, str_va in slots.items():
        base = va_keyword.get(str_va)
        if base and slot_va not in va_keyword:
            va_keyword[slot_va] = dict(base, indirect=True, slot_va=slot_va)

    target_set = set(va_keyword.keys())
    print("[信息] 待侦测引用目标 %d 个（字符串 %d + 别名 %d + 指针表项 %d）"
          % (len(target_set), len(strings), alias_count, len(slots)))

    code_idx.build(target_set, verbose=verbose)
    if not code_idx.addrs:
        return va_keyword, []

    # 反转：目标 VA → 引用它的指令地址列表
    ref_back = {}
    for insn_va, targets in code_idx.refs.items():
        for t in targets:
            ref_back.setdefault(t, []).append(insn_va)

    print("[信息] 命中引用 %d 处" % len(code_idx.refs))

    raw_cands = []
    for target_va, insn_list in sorted(ref_back.items()):
        info = va_keyword[target_va]
        for ref_va in insn_list:
            ref_idx = code_idx.index_of(ref_va)
            if ref_idx < 0:
                continue
            cand = analyze_reference(pe, code_idx, va_keyword, ref_idx, info, max_back)
            if cand:
                cand["ref_count"] = len(insn_list)
                raw_cands.append(cand)

    # 同一处条件跳转被多条字符串/多处引用命中时合并，关键词取权重最高的那条。
    merged = {}
    for c in raw_cands:
        key = c["jcc_addr"]
        old = merged.get(key)
        if old is None:
            merged[key] = c
            continue
        old["keywords"] = sorted(set(old["keywords"]) | set(c["keywords"]), key=lambda k: -KEYWORD_WEIGHT.get(k, 0))
        old["refs"] = sorted(set(old["refs"]) | set(c["refs"]))
        old["score"] = max(old["score"], c["score"])
        if old["recommend"] is None and c["recommend"]:
            old["recommend"] = c["recommend"]
            old["reason"] = c["reason"]
    cands = sorted(merged.values(), key=lambda x: (-x["score"], x["rva"]))
    return va_keyword, cands


def analyze_reference(pe, code_idx, va_keyword, ref_idx, info, max_back):
    """对单个引用点做三种定位，按可靠性从高到低选一种：
       1) 分支入口法：字符串落在某条条件跳转的目标块开头 → 那条跳转就是判定点
       2) 回溯法：引用点之前最近的 test/cmp + 其后的条件跳转
       3) 前探法：引用点之后最近的 test/cmp（字符串先于判断出现在代码里的写法）
    """
    ref_va = code_idx.addrs[ref_idx]
    cmp_idx = None
    jcc_idx = -1
    steps = 0
    direction = ""
    hit_ret = False

    # --- 1) 分支入口法 ---
    entry_jcc = code_idx.find_branch_entry(ref_va)
    if entry_jcc is not None:
        j0 = code_idx.index_of(entry_jcc)
        if j0 >= 0:
            c_idx, st, hr = code_idx.find_cmp_backward(j0, max_back)
            if c_idx is not None:
                cmp_idx, jcc_idx, steps, direction, hit_ret = c_idx, j0, st, "entry", hr

    # --- 2) 回溯法 ---
    if cmp_idx is None:
        c_idx, st, hr = code_idx.find_cmp_backward(ref_idx, max_back)
        if c_idx is not None:
            j_idx, calls0 = code_idx.find_jcc_after(c_idx)
            if j_idx >= 0:
                cmp_idx, jcc_idx, steps, direction, hit_ret = c_idx, j_idx, st, "back", hr

    # --- 3) 前探法 ---
    if cmp_idx is None:
        c_idx = code_idx.find_cmp_forward(ref_idx)
        if c_idx is not None:
            j_idx, calls0 = code_idx.find_jcc_after(c_idx)
            if j_idx >= 0:
                cmp_idx, jcc_idx, steps, direction = c_idx, j_idx, 0, "fwd"

    if cmp_idx is None or jcc_idx < 0:
        return None

    jcc_va = code_idx.addrs[jcc_idx]
    jcc_bytes = code_idx.jump_bytes.get(jcc_va)
    if not jcc_bytes:
        return None
    jcc_target = code_idx.jump_target.get(jcc_va)
    fallthrough = jcc_va + code_idx.sizes[jcc_idx]
    rva = pe.va_to_rva(jcc_va)
    if rva is None:
        return None
    file_off = pe.rva_to_offset(rva)
    if file_off is None:
        return None

    jmp_variant, jmp_note = make_jmp_variant(jcc_bytes)
    variants = {}
    if jmp_variant:
        variants["a"] = {"bytes": jmp_variant, "desc": "改无条件 JMP（永远走跳转分支）", "note": jmp_note}
    variants["b"] = {"bytes": b"\x90" * len(jcc_bytes),
                     "desc": "NOP 填充（废掉这条跳转，永远顺序执行）",
                     "note": "整条指令替换为 %d 个 0x90" % len(jcc_bytes)}

    # 分支语义：看两条分支各自最先引用哪条提示字符串
    taken_kw = None
    fall_kw = None
    if jcc_target is not None:
        taken_kw, _ = code_idx.block_keyword(jcc_target, va_keyword)
    fall_kw, _ = code_idx.block_keyword(fallthrough, va_keyword)

    taken_sign = classify_keyword(taken_kw)
    fall_sign = classify_keyword(fall_kw)
    recommend = None
    reason = ""
    if fall_sign < 0 and taken_sign >= 0 and "a" in variants:
        recommend = "a"
        reason = "顺序分支→失败提示「%s」，跳转分支→%s → 强制走跳转" % (fall_kw, taken_kw or "无提示语")
    elif taken_sign < 0 and fall_sign >= 0 and "b" in variants:
        recommend = "b"
        reason = "跳转分支→失败提示「%s」，顺序分支→%s → 废掉跳转走顺序分支" % (taken_kw, fall_kw or "无提示语")
    elif taken_sign < 0 and fall_sign < 0:
        reason = "两条分支都引用了失败提示，语义不明确，需人工看上下文"
    else:
        reason = "分支两端都没扫到提示字符串，依据不足，需人工看上下文"

    # 置信度打分
    score = 30
    score += KEYWORD_WEIGHT.get(info["keyword"], 4)
    if direction == "entry":
        score += 18
    elif direction == "back":
        score += 10
    else:
        score -= 6
    if steps <= 6:
        score += 12
    elif steps <= 20:
        score += 8
    elif steps <= 45:
        score += 3
    if direction != "entry" and code_idx.kinds[cmp_idx] == KIND_CMP and steps > 60:
        score -= 5
    if hit_ret:
        score -= 10
    if jcc_idx - cmp_idx <= 3:
        score += 5
    if info.get("indirect"):
        score -= 5
    if recommend:
        score += 12
    score = max(0, min(99, score))

    cmp_insn = code_idx.insn_at(cmp_idx)
    ref_insn = code_idx.insn_at(ref_idx)
    jcc_insn = code_idx.insn_at(jcc_idx)

    return {
        "jcc_addr": jcc_va,
        "rva": rva,
        "file_offset": file_off,
        "orig_bytes": jcc_bytes,
        "jcc_mnemonic": jcc_insn.mnemonic if jcc_insn else "?",
        "jcc_opstr": jcc_insn.op_str if jcc_insn else "",
        "jcc_target": jcc_target,
        "fallthrough": fallthrough,
        "cmp_addr": code_idx.addrs[cmp_idx],
        "cmp_text": ("%s %s" % (cmp_insn.mnemonic, cmp_insn.op_str)) if cmp_insn else "?",
        "ref_text": ("%s %s" % (ref_insn.mnemonic, ref_insn.op_str)) if ref_insn else "?",
        "keywords": [info["keyword"]],
        "refs": [ref_va],
        "string_text": info["text"],
        "string_encoding": info["encoding"],
        "indirect": info.get("indirect", False),
        "steps": steps,
        "direction": direction,
        "crossed_ret": hit_ret,
        "taken_kw": taken_kw,
        "fall_kw": fall_kw,
        "variants": variants,
        "recommend": recommend,
        "reason": reason,
        "score": score,
        "cmp_idx": cmp_idx,
        "jcc_idx": jcc_idx,
        "ref_idx": ref_idx,
    }


def confidence_label(score):
    if score >= 80:
        return "高"
    if score >= 60:
        return "中"
    if score >= 40:
        return "低"
    return "很低"


# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------

def print_candidates(cands, code_idx=None, verbose=False):
    if not cands:
        print("\n[结果] 没有找到任何候选补丁点。")
        print("       常见原因：")
        print("       1) 目标 exe 被加壳/压缩，字符串在磁盘上是加密的（用 --verbose 看区段熵值）")
        print("       2) 这个版本的提示语不在 exe 里，而在语言资源 DLL 或 .dat 文件里")
        print("       3) 关键词不在默认集合里，可以改脚本顶部的 KEYWORD_WEIGHT / DEFAULT_KEYWORDS 再跑")
        return

    print("\n[结果] 共 %d 个候选补丁点（按置信度排序）：\n" % len(cands))
    rows = []
    for i, c in enumerate(cands, 1):
        rec = c["recommend"] or "-"
        variant = c["variants"].get(rec, c["variants"]["b"])
        rows.append([
            str(i),
            confidence_label(c["score"]) + "(%d)" % c["score"],
            "0x%X" % c["rva"],
            "0x%X" % c["file_offset"],
            hexs(c["orig_bytes"]),
            hexs(variant["bytes"]),
            rec,
            c["jcc_mnemonic"],
            "、".join(c["keywords"]),
        ])
    print_table(
        ["序号", "置信度", "RVA", "文件偏移", "原字节", "建议字节", "变体", "跳转", "关联字符串"],
        rows,
    )

    if verbose:
        print("\n" + "=" * 78)
        for i, c in enumerate(cands, 1):
            print_detail(c, i)
            if code_idx is not None:
                print("  上下文（>*=比较  >#=条件跳转  >@=字符串引用）：")
                dump_context(code_idx, c)
            print("")


def print_detail(c, idx):
    print("\n【候选 %d】置信度 %s(%d)  RVA=0x%X  文件偏移=0x%X"
          % (idx, confidence_label(c["score"]), c["score"], c["rva"], c["file_offset"]))
    print("  关联字符串 : %r（%s%s）" % (c["string_text"], c["string_encoding"],
                                    "，经指针表间接引用" if c["indirect"] else ""))
    print("  引用指令   : 0x%X  %s" % (c["refs"][0], c["ref_text"]))
    direct = {"entry": "分支入口（字符串就在跳转目标块里）",
              "back": "向前回溯", "fwd": "向后前探"}[c["direction"]]
    print("  邻近比较   : 0x%X  %s（距离 %d 条，定位方式：%s）"
          % (c["cmp_addr"], c["cmp_text"], c["steps"], direct))
    print("  条件跳转   : 0x%X  %s %s   → 跳转目标 0x%X / 顺序执行 0x%X"
          % (c["jcc_addr"], c["jcc_mnemonic"], c["jcc_opstr"],
             c["jcc_target"] or 0, c["fallthrough"]))
    if c["crossed_ret"]:
        print("  [注意] 回溯途中撞到 ret（跨函数），判定点可能在别的函数里，建议人工核对")
    print("  分支语义   : 跳转分支→%s；顺序分支→%s"
          % (c["taken_kw"] or "（未命中提示语）", c["fall_kw"] or "（未命中提示语）"))
    for key in ("a", "b"):
        v = c["variants"].get(key)
        if not v:
            continue
        mark = " ★推荐" if c["recommend"] == key else ""
        print("  变体 %s     : %-28s %s  %s%s" % (key.upper(), hexs(v["bytes"]), v["desc"], v["note"], mark))
    print("  判断依据   : %s" % c["reason"])


def dump_context(code_idx, c):
    """打印 cmp..jcc 这一段的汇编上下文（含前后各几条）。"""
    start = max(0, c["cmp_idx"] - 6)
    end = min(len(code_idx.addrs), c["jcc_idx"] + 6)
    for k in range(start, end):
        insn = code_idx.insn_at(k)
        if not insn:
            continue
        mark = "  "
        if k == c["cmp_idx"]:
            mark = ">*"
        elif k == c["jcc_idx"]:
            mark = ">#"
        elif code_idx.addrs[k] == c["refs"][0]:
            mark = ">@"
        print("    %s 0x%08X  %-24s %s %s"
              % (mark, insn.address, hexs(insn.bytes)[:24], insn.mnemonic, insn.op_str))


# ---------------------------------------------------------------------------
# 打补丁
# ---------------------------------------------------------------------------

def backup_path(exe_path):
    ts = time.strftime("%Y%m%d_%H%M%S")
    return "%s.%s.bak" % (exe_path, ts)


def apply_patch(pe, cands, picks, force_variant, verbose=False, assume_yes=False, no_pe_fix=False):
    """把选中的候选点写回文件。

    顺序：唯一性校验 → 原字节校验 → 备份 → 写入 + PE 三件事 → 原子替换 → 复核。
    任何一步不过就停，宁可什么都不改，也不能留下一个打不开的 exe。
    """
    selected = []
    for n in picks:
        if n < 1 or n > len(cands):
            print("[错误] 序号 %d 超出范围（可用 1..%d）" % (n, len(cands)))
            return False
        c = cands[n - 1]
        if force_variant == "auto":
            var = c["recommend"]
            if var is None:
                var = "b"
                print("[警告] 候选 %d 没有明确推荐（%s），按变体 B（NOP）处理" % (n, c["reason"]))
        else:
            var = force_variant
            if var not in c["variants"]:
                print("[错误] 候选 %d 不支持变体 %s（该跳转只能做 %s）"
                      % (n, var.upper(), "/".join(k.upper() for k in c["variants"])))
                return False
        selected.append((n, c, var, c["variants"][var]["bytes"]))

    # ---- 唯一命中校验：防止改到"长得一样的另一处" ----
    # 条件跳转只有 2 字节，2 字节序列动辄上千处，所以取位点起 8 字节做探针。
    # 8 字节仍不唯一就拒绝 —— 这是防止改错地方的唯一保险，不能降级成警告。
    for n, c, var, new_bytes in selected:
        off = c["file_offset"]
        probe = pe.data[off:off + 8]
        if len(probe) < 8:
            start = max(0, len(pe.data) - 8)
            probe = pe.data[start:len(pe.data)]
        count = pe.data.count(probe)
        if count != 1:
            print("[拒绝] 位点 RVA 0x%X 的 8 字节序列 %s 在全文件出现 %d 次，"
                  "无法保证改的是正确位置。已中止，未写入任何字节。"
                  % (c["rva"], hexs(probe), count))
            return False
        if verbose:
            print("[校验] 候选 %d 的 8 字节指纹唯一：%s" % (n, hexs(probe)))

    # ---- 重叠检查：两条补丁落到同一片字节上会互相破坏 ----
    occupied = []
    for n, c, var, new_bytes in selected:
        lo, hi = c["file_offset"], c["file_offset"] + len(new_bytes)
        for (olo, ohi, on) in occupied:
            if lo < ohi and olo < hi:
                print("[错误] 候选 %d 与候选 %d 的补丁区间重叠，请只选一个" % (n, on))
                return False
        occupied.append((lo, hi, n))

    data = bytearray(pe.data)
    for n, c, var, new_bytes in selected:
        off = c["file_offset"]
        orig = bytes(data[off:off + len(new_bytes)])
        if orig != c["orig_bytes"]:
            print("[错误] 候选 %d 的原字节校验失败：文件偏移 0x%X 实际是 %s，期望 %s。"
                  "文件可能已被改过，已中止（未写入任何字节）"
                  % (n, off, hexs(orig), hexs(c["orig_bytes"])))
            return False

    # ---- 写前确认：改动是不可逆的（虽然有备份），必须让人看清楚改哪里 ----
    print("\n[待写入位点]")
    for n, c, var, new_bytes in selected:
        print("  序号 %d  RVA=0x%X  文件偏移=0x%X" % (n, c["rva"], c["file_offset"]))
        print("      原字节 : %s" % hexs(c["orig_bytes"]))
        print("      新字节 : %s   （变体 %s）" % (hexs(new_bytes), var.upper()))
        print("      关联串 : %s" % ("、".join(c.get("keywords") or []) or "（无）"))
        print("      跳转   : %s" % c.get("jcc_mnemonic", "?"))
    print("  共 %d 处，写入前会自动备份原文件。" % len(selected))
    if not confirm("确认写入？[y/N] ", assume_yes):
        print("[中止] 未写入任何字节")
        return False

    # 备份必须在写之前完成，且要能读回校验 —— 备份失败绝不动原文件
    bak = backup_path(pe.path)
    try:
        shutil.copy2(pe.path, bak)
        with open(bak, "rb") as f:
            if md5_of(f.read()) != md5_of(pe.data):
                print("[错误] 备份文件校验不一致，已中止")
                return False
    except Exception as exc:
        print("[错误] 备份失败，已中止：%s" % exc)
        return False
    print("\n[信息] 已备份原文件 → %s" % bak)

    for n, c, var, new_bytes in selected:
        data[c["file_offset"]:c["file_offset"] + len(new_bytes)] = new_bytes
        print("[写入] 候选 %d  偏移 0x%X  %s → %s  变体 %s"
              % (n, c["file_offset"], hexs(c["orig_bytes"]), hexs(new_bytes), var.upper()))

    # ---- PE 三件事：签名、Security 目录、Checksum ----
    if no_pe_fix:
        print("\n[跳过] --no-pe-fix：不做签名剥离与 Checksum 重算（仅供调试，正式使用会报签名/损坏）")
    else:
        print("\n[PE 修复]")
        for line in fix_pe_after_patch(pe, data):
            print("  " + line)

    tmp = pe.path + ".tmp"
    try:
        with open(tmp, "wb") as f:
            f.write(bytes(data))
        os.replace(tmp, pe.path)
    except Exception as exc:
        print("[错误] 写入失败：%s" % exc)
        print("       Windows 上最常见的原因是 IDM 还在运行、文件被占用。"
              "请先从托盘退出 IDM（或结束 IDMan.exe 进程）再试。")
        if os.path.exists(tmp):
            try:
                os.remove(tmp)
            except OSError:
                pass  # 临时文件删不掉不影响结论，原文件已经处理完
        return False

    # 结构自检：改完的文件还能不能被 pefile 解析。写坏了就自动回滚，
    # 别让用户拿着一个打不开的 exe 到处找原因。
    try:
        pefile.PE(pe.path, fast_load=True)
    except Exception as exc:
        print("[错误] 写入后 PE 结构校验失败（%s），正在自动回滚……" % exc)
        shutil.copy2(bak, pe.path)
        print("[信息] 已从 %s 回滚" % bak)
        return False

    # 复核：重新读盘按偏移比对，确认真的写进去了（防止缓存/权限之类的假成功）
    with open(pe.path, "rb") as f:
        check = f.read()
    ok = True
    for n, c, var, new_bytes in selected:
        off = c["file_offset"]
        if check[off:off + len(new_bytes)] != new_bytes:
            print("[错误] 候选 %d 写入后复核不一致" % n)
            ok = False
    if not no_pe_fix and ok:
        want = struct.unpack_from("<I", check, pe.checksum_offset)[0]
        got = calc_pe_checksum(check, pe.checksum_offset)
        if want != got:
            print("[错误] Checksum 复核失败：文件里是 0x%08X，重算是 0x%08X" % (want, got))
            ok = False
        if read_security_dir_raw(check, pe.security_dir_offset) != (0, 0):
            print("[错误] Security 目录复核失败：重读后仍不为 0")
            ok = False
    print("[信息] 写入后文件 MD5 = %s（%d 字节）" % (md5_of(check), len(check)))
    if ok:
        print("[完成] 补丁已生效。启动程序验证：IDM 看 帮助 → 关于 的注册状态。")
        print("       不满意就还原：python idm_patcher.py --exe \"%s\" --restore" % pe.path)
    return ok


def do_restore(exe_path, spec):
    exe_path = os.path.abspath(exe_path)
    if spec in (None, "latest"):
        baks = sorted(glob.glob(exe_path + ".*.bak"))
        if not baks:
            print("[错误] 没有找到备份文件：%s.*.bak" % exe_path)
            return False
        src = baks[-1]
    else:
        src = spec
        if not os.path.isfile(src):
            print("[错误] 备份文件不存在：%s" % src)
            return False
    shutil.copy2(src, exe_path)
    print("[完成] 已从 %s 还原到 %s" % (src, exe_path))
    return True


# ---------------------------------------------------------------------------
# AOB 特征码扫描
# ---------------------------------------------------------------------------

def parse_aob(pattern):
    """解析特征码，返回 (data, mask)。

    mask[i] = 0xFF 表示该字节必须完全相等；0x00 表示完全通配；
    0xF0 / 0x0F 表示只比高半字节或低半字节（"4?" 只比高 4 位）。
    按位掩码而不是布尔，是因为硬编码的位运算比 if 分支快，几十万次匹配时差别很明显。
    """
    toks = pattern.split()
    if not toks:
        raise ValueError("特征码为空")
    data = bytearray()
    mask = bytearray()
    for tok in toks:
        tok = tok.strip()
        if tok in ("??", "?", "**"):
            data.append(0)
            mask.append(0x00)
            continue
        if len(tok) == 1:
            tok = "0" + tok
        if len(tok) != 2:
            raise ValueError("无法识别的特征码片段：%r" % tok)
        val = 0
        msk = 0
        for k, ch in enumerate(tok):
            shift = 4 if k == 0 else 0
            if ch in "?":
                continue
            try:
                nib = int(ch, 16)
            except ValueError:
                raise ValueError("非法的十六进制字符 %r（片段 %r）" % (ch, tok))
            val |= nib << shift
            msk |= 0xF << shift
        data.append(val)
        mask.append(msk)
    return bytes(data), bytes(mask)


def find_section(pe, name):
    for s in pe.sections:
        if s.name.lower() == name.lower():
            return s
    return None


def aob_scan(pe, pattern, max_hits=50):
    """在代码段里滑动匹配特征码，返回 [(rva, file_offset, context_bytes), ...]"""
    data, mask = parse_aob(pattern)
    targets = [find_section(pe, ".text")] if find_section(pe, ".text") else []
    if not targets:
        targets = [s for s in pe.sections if s.is_executable and s.data]
    hits = []
    m = len(data)
    for sec in targets:
        buf = sec.data
        n = len(buf)
        if n < m:
            continue
        # 用 bytes.find 先定位首字节，再逐字节验掩码；首字节若是通配就只能老实滑动
        first = data[0]
        first_mask = mask[0]
        pos = 0
        while pos <= n - m:
            if first_mask == 0xFF:
                pos = buf.find(bytes([first]), pos, n)
                if pos < 0:
                    break
            ok = True
            for j in range(1, m):
                if mask[j] and (buf[pos + j] & mask[j]) != (data[j] & mask[j]):
                    ok = False
                    break
            if ok:
                ctx = buf[max(0, pos - 16):pos + m + 16]
                hits.append((sec.va + pos, sec.raw_ptr + pos, ctx))
                if len(hits) >= max_hits:
                    return hits
            pos += 1
    return hits


def cmd_aob(pe, args):
    print("[信息] 目标文件 : %s" % pe.path)
    print("[信息] 架构     : %s（imagebase=0x%X）"
          % ("x64 (PE32+)" if pe.is64 else "x86 (PE32)", pe.image_base))
    print("[信息] 特征码   : %s" % args.aob)
    try:
        data, mask = parse_aob(args.aob)
    except ValueError as exc:
        print("[错误] %s" % exc)
        return 2
    wild = sum(1 for b in mask if b == 0)
    print("[信息] 解析结果 : %d 字节，其中 %d 个全通配、%d 个半通配，有效精度 %d 位"
          % (len(data), wild, sum(1 for b in mask if b not in (0, 0xFF)), 8 * (len(data) - wild)))

    hits = aob_scan(pe, args.aob, max_hits=200)
    print("\n[结果] 命中 %d 处%s\n" % (len(hits), "（已截断到 200）" if len(hits) >= 200 else ""))
    if hits:
        rows = []
        for i, (rva, foff, ctx) in enumerate(hits[:20], 1):
            rows.append([str(i), "0x%X" % rva, "0x%X" % foff, ctx.hex(" ")])
        print_table(["序号", "RVA", "文件偏移", "命中处上下文（含前后各 16 字节）"], rows)
        if args.verbose:
            print("\n[反汇编] 每个命中点起 5 条指令：")
            code_idx = CodeIndex(pe)
            for i, (rva, foff, ctx) in enumerate(hits[:10], 1):
                va = pe.rva_to_va(rva)
                print("  命中 %d  RVA=0x%X" % (i, rva))
                seg_va, code = code_idx.seg_of(va)
                if code is None:
                    continue
                off = va - seg_va
                cnt = 0
                for insn in code_idx.md.disasm(code[off:off + 32], va):
                    print("      0x%08X  %-20s %s %s"
                          % (insn.address, hexs(insn.bytes)[:20], insn.mnemonic, insn.op_str))
                    cnt += 1
                    if cnt >= 5:
                        break

    if len(hits) == 0:
        print("\n[错误] 特征码在本文件中没有命中。")
        print("       0 命中 = 特征码对不上这个 build（版本不同、或含通配的部分太长）。")
        print("       换个稳定区重新取特征，或先用 --list-strings 找到目标位置再手工取码。")
        return 4
    if len(hits) > 1:
        print("\n[错误] 特征码不唯一，命中 %d 处。" % len(hits))
        print("       这种特征码不能用来定位补丁点：改错地方的代价比不改大得多。")
        print("       补几个字节让特征更独特，直到只命中 1 处。")
        return 4
    print("\n[结论] 唯一命中，可作为定位锚点：RVA=0x%X  文件偏移=0x%X"
          % (hits[0][0], hits[0][1]))
    return 0


# ---------------------------------------------------------------------------
# 补丁后的 PE 三件事：清 Security 目录、截断签名块、重算 Checksum
# ---------------------------------------------------------------------------

def calc_pe_checksum(data, checksum_offset):
    """微软标准的 PE Checksum 算法：16 位累加 → 折叠进位两次 → 加文件长度。

    用 array('H') 一次性把字节流当字读出来再 sum，是 C 层循环；
    8MB 的文件逐字节 Python 循环要两秒多，这样只要几十毫秒。
    """
    n = len(data)
    even = n - (n & 1)
    words = array("H")
    words.frombytes(bytes(data[:even]))
    total = sum(words)
    # CheckSum 字段自身参与计算会让结果自指，必须先扣掉
    idx = checksum_offset // 2
    if idx < len(words):
        total -= words[idx]
    if idx + 1 < len(words):
        total -= words[idx + 1]
    if n & 1:
        total += data[-1]
    total = (total & 0xFFFF) + (total >> 16)
    total = (total & 0xFFFF) + (total >> 16)
    return (total + n) & 0xFFFFFFFF


def fix_pe_after_patch(pe, data):
    """改过代码段之后必须做的三件事。返回 (日志行列表, 是否成功)。

    不做会怎样：
    · 签名还在 → 签名校验失败，部分环境直接拒绝加载；
    · Checksum 不重算 → 某些加载器（含部分驱动级校验）判"文件已损坏"；
    · Security 目录指向已被截掉的位置 → 同上。
    """
    log = []
    sec_va, sec_size = pe.read_security_dir()
    end = pe.end_of_sections()
    log.append("① Security 目录：文件偏移=0x%X 大小=%d 字节" % (sec_va, sec_size))

    if sec_va and sec_size:
        if sec_va >= end and sec_va + sec_size <= len(data):
            old_len = len(data)
            del data[sec_va:sec_va + sec_size]
            log.append("   已截断签名块：文件 %d → %d 字节（- %d）"
                       % (old_len, len(data), old_len - len(data)))
        else:
            log.append("   [警告] 签名块不在文件尾部（块起始 0x%X，区段末 0x%X，文件长 %d），"
                       "只清目录不截断" % (sec_va, end, len(data)))
    else:
        log.append("   无签名块，跳过截断")

    struct.pack_into("<II", data, pe.security_dir_offset, 0, 0)
    log.append("② 已把 IMAGE_DIRECTORY_ENTRY_SECURITY 的 VirtualAddress / Size 清零")

    old_sum = struct.unpack_from("<I", data, pe.checksum_offset)[0]
    new_sum = calc_pe_checksum(data, pe.checksum_offset)
    struct.pack_into("<I", data, pe.checksum_offset, new_sum)
    log.append("③ Checksum 重算：0x%08X → 0x%08X" % (old_sum, new_sum))
    return log


# ---------------------------------------------------------------------------
# 扫描结果缓存（解决 --apply 序号漂移）
# ---------------------------------------------------------------------------

SCAN_CACHE_NAME = "idm_patcher_scan.json"
CACHE_VERSION = 1


def cache_path(exe_path):
    return os.path.join(os.path.dirname(os.path.abspath(exe_path)), SCAN_CACHE_NAME)


def candidates_to_cache(pe, cands, keywords):
    items = []
    for i, c in enumerate(cands, 1):
        items.append({
            "idx": i,
            "rva": c["rva"],
            "file_offset": c["file_offset"],
            "jcc_addr": c["jcc_addr"],
            "orig_hex": hexs(c["orig_bytes"]),
            "variants": {k: hexs(v["bytes"]) for k, v in c["variants"].items()},
            "recommend": c["recommend"],
            "score": c["score"],
            "keywords": c["keywords"],
            "string": c["string_text"],
            "jump": c["jcc_mnemonic"],
            "reason": c["reason"],
        })
    return {
        "cache_version": CACHE_VERSION,
        "exe": pe.path,
        "exe_md5": md5_of(pe.data),
        "exe_size": len(pe.data),
        "generated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        "keywords": list(keywords),
        "applied": False,
        "applied_idx": [],
        "candidates": items,
    }


def save_cache(exe_path, payload):
    path = cache_path(exe_path)
    try:
        with open(path, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
        return path
    except OSError as exc:
        print("[警告] 写扫描缓存失败：%s" % exc)
        return None


def load_cache(exe_path):
    path = cache_path(exe_path)
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            payload = json.load(f)
    except (OSError, ValueError) as exc:
        print("[警告] 扫描缓存损坏（%s），忽略" % exc)
        return None
    if payload.get("cache_version") != CACHE_VERSION:
        print("[警告] 扫描缓存版本不符，忽略")
        return None
    return payload


def cache_to_candidates(payload):
    """把 JSON 还原成 apply_patch 认识的候选结构。"""
    out = []
    for item in payload.get("candidates", []):
        variants = {}
        for k, h in item.get("variants", {}).items():
            variants[k] = {"bytes": bytes.fromhex(h.replace(" ", "")),
                           "desc": "变体 %s" % k.upper(), "note": "来自扫描缓存"}
        out.append({
            "rva": item["rva"],
            "file_offset": item["file_offset"],
            "jcc_addr": item.get("jcc_addr", 0),
            "orig_bytes": bytes.fromhex(item["orig_hex"].replace(" ", "")),
            "variants": variants,
            "recommend": item.get("recommend"),
            "score": item.get("score", 0),
            "keywords": item.get("keywords", []),
            "string_text": item.get("string", ""),
            "jcc_mnemonic": item.get("jump", "?"),
            "reason": item.get("reason", ""),
            "from_cache": True,
        })
    return out


# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

def resolve_exe(path):
    if path:
        if not os.path.isfile(path):
            print("[错误] 文件不存在：%s" % path)
            return None
        return path
    for cand in DEFAULT_EXE_CANDIDATES:
        if os.path.isfile(cand):
            print("[信息] 未指定 --exe，自动选用：%s" % cand)
            return cand
    print("[错误] 未指定 --exe，且在默认安装路径下没有找到 IDMan.exe。")
    print("       请用 --exe \"你的IDMan.exe完整路径\" 指定。")
    return None


def cmd_list_strings(pe, args):
    keywords = args.keywords or DEFAULT_KEYWORDS
    strings = collect_strings(pe, keywords, verbose=args.verbose)
    print("\n[结果] 共命中 %d 处关键词：\n" % len(strings))
    rows = []
    for i, s in enumerate(strings, 1):
        rows.append([
            str(i), s["encoding"], "0x%X" % s["rva"], "0x%X" % s["va"],
            "0x%X" % s["file_offset"], s["section"], repr(s["text"])[:48],
        ])
    print_table(["序号", "编码", "RVA", "VA", "文件偏移", "区段", "文本"], rows)
    print("\n提示：拿这些 VA 去 IDA / x64dbg 里交叉引用（Xrefs），可以直接看到判定代码。")
    return 0


def cmd_scan(pe, args):
    keywords = args.keywords or DEFAULT_KEYWORDS
    print("[信息] 目标文件 : %s" % pe.path)
    print("[信息] 架构     : %s（imagebase=0x%X，入口 RVA=0x%X）"
          % ("x64 (PE32+)" if pe.is64 else "x86 (PE32)", pe.image_base, pe.entry_rva))
    print("[信息] 文件 MD5 : %s" % md5_of(pe.data))
    print("[信息] 大小     : %d 字节" % len(pe.data))
    if args.verbose:
        for s in pe.sections:
            print("       区段 %-8s RVA=0x%-8X 原始大小=0x%-8X 熵=%.3f%s"
                  % (s.name, s.va, s.raw_size, entropy(s.data),
                     "  ← 疑似压缩/加密" if entropy(s.data) > 7.2 and s.raw_size > 4096 else ""))
        sec_va, sec_size = pe.read_security_dir()
        print("[信息] 签名块   : %s" % ("文件偏移 0x%X，%d 字节" % (sec_va, sec_size)
                                       if sec_va and sec_size else "无（未签名）"))

    strings, code_idx, cands = scan_candidates(pe, args)
    if not strings:
        print("[警告] 一条关键词都没扫到。若 --verbose 里区段熵值普遍 >7.2，说明文件被加壳，"
              "需要先脱壳；否则尝试 --keywords 换词。")
        return 1
    if code_idx is None:
        print("[错误] 没有找到可执行区段，无法反汇编")
        return 1

    print_candidates(cands, code_idx, verbose=args.verbose)

    if cands:
        payload = candidates_to_cache(pe, cands, keywords)
        path = save_cache(pe.path, payload)
        if path:
            print("\n[信息] 扫描结果已缓存 → %s" % path)
            print("       后续 --apply / --verify 都读这份缓存，不会因为重扫导致序号漂移。")

        print("\n下一步：")
        print("  1) 先加 --verbose 看每个点的分支语义与上下文，确认哪条分支是'注册成功'路径")
        print("  2) 打补丁：python idm_patcher.py --exe \"%s\" --apply 1" % pe.path)
        print("  3) 打完自检：python idm_patcher.py --exe \"%s\" --verify" % pe.path)
        print("  4) 打错了还原：python idm_patcher.py --exe \"%s\" --restore" % pe.path)
    return 0


def scan_candidates(pe, args):
    """扫描主流程，返回 (strings, code_idx, cands)。--scan 与 --apply 回退路径共用，
    保证两条路的候选顺序完全一致。"""
    keywords = args.keywords or DEFAULT_KEYWORDS
    strings = collect_strings(pe, keywords, verbose=args.verbose)
    if not strings:
        return [], None, []
    print("[信息] 关键词命中 %d 处" % len(strings))
    code_idx = CodeIndex(pe)
    if not code_idx.segs:
        return strings, None, []
    _, cands = build_candidates(pe, code_idx, strings, args.max_back, args.verbose,
                                slot_scan=not args.no_slot_scan)
    if args.min_score > 0:
        cands = [c for c in cands if c["score"] >= args.min_score]
    # 稳定排序：置信度降序，次键 RVA 升序。
    # 并列时永远按 RVA 定序，不依赖 dict / set 的遍历顺序 —— 序号漂移会让人改错地方。
    cands.sort(key=lambda c: (-c["score"], c["rva"]))
    return strings, code_idx, cands


def cmd_apply(pe, args):
    picks = parse_int_list(args.apply)
    if not picks:
        print("[错误] --apply 参数无法解析：%s（示例：--apply 1 或 --apply 1,3）" % args.apply)
        return 2

    cache = load_cache(pe.path)
    source = "cache"
    if cache is not None:
        cur_md5 = md5_of(pe.data)
        if cache.get("exe_md5") != cur_md5:
            print("[拒绝] 扫描缓存与当前文件不一致：")
            print("       缓存记录的 MD5 = %s" % cache.get("exe_md5"))
            print("       当前文件   MD5 = %s" % cur_md5)
            print("       文件在扫描之后被改过，缓存里的偏移已经不可信。")
            print("       请重新扫描：python idm_patcher.py --exe \"%s\" --scan-only" % pe.path)
            return 3
        cands = cache_to_candidates(cache)
        print("[信息] 使用扫描缓存 %s" % cache_path(pe.path))
        print("[信息]   生成时间 %s，关键词 %s，候选 %d 个"
              % (cache.get("generated_at"), "/".join(cache.get("keywords") or []), len(cands)))
        if cache.get("applied"):
            print("[警告] 这份缓存记录过一次成功写入（序号 %s），现在再打可能重复"
                  % cache.get("applied_idx"))
    else:
        source = "rescan"
        print("[信息] 没有扫描缓存，现场重扫（参数与 --scan-only 完全一致）")
        strings, code_idx, cands = scan_candidates(pe, args)
        if not cands:
            print("[错误] 没有候选点可打，--apply 未执行。")
            print("       若是关键词不匹配，请确保 --apply 与扫描时带同一组 --keywords。")
            return 1
        print_candidates(cands, code_idx, verbose=False)
        # 顺手落盘一份缓存：否则这条路径打完补丁后 --verify 没有数据源可比对
        cache = candidates_to_cache(pe, cands, args.keywords or DEFAULT_KEYWORDS)
        save_cache(pe.path, cache)
        print("[提示] 建议先 --scan-only 生成缓存再 --apply，可避免重扫带来的序号漂移。")

    if not cands:
        print("[错误] 缓存里没有候选点")
        return 1

    ok = apply_patch(pe, cands, picks, args.variant, args.verbose,
                     assume_yes=getattr(args, "yes", False),
                     no_pe_fix=getattr(args, "no_pe_fix", False))
    if not ok:
        return 3

    # 打完把缓存标记成已应用，顺手记下实际写入的字节，--verify 直接拿它比对
    if cache is not None:
        cache["applied"] = True
        detail = []
        for n in picks:
            c = cands[n - 1]
            var = args.variant if args.variant != "auto" else (c["recommend"] or "b")
            if var in c["variants"]:
                detail.append({"idx": n, "variant": var,
                               "orig_hex": hexs(c["orig_bytes"]),
                               "patched_hex": hexs(c["variants"][var]["bytes"])})
        cache["applied_idx"] = picks
        cache["applied_detail"] = detail
        save_cache(pe.path, cache)
    return 0


def cmd_verify(pe, args):
    cache = load_cache(pe.path)
    if cache is None:
        print("[错误] 没有扫描缓存 %s，无法校验。" % cache_path(pe.path))
        print("       先跑一次 --scan-only 生成缓存，再打补丁，然后才能 --verify。")
        return 2

    data = pe.data
    print("[信息] 目标文件 : %s" % pe.path)
    print("[信息] 当前 MD5 : %s（缓存记录 %s）" % (md5_of(data), cache.get("exe_md5")))
    print("[信息] 缓存时间 : %s，候选 %d 个，已应用=%s"
          % (cache.get("generated_at"), len(cache.get("candidates", [])),
             "是" if cache.get("applied") else "否"))

    rows = []
    conflicts = 0
    applied = 0
    for item in cache.get("candidates", []):
        off = item["file_offset"]
        orig = bytes.fromhex(item["orig_hex"].replace(" ", ""))
        cur = bytes(data[off:off + len(orig)])
        state = ""
        if cur == orig:
            state = "未应用"
        else:
            hit_var = None
            for k, h in item.get("variants", {}).items():
                if cur == bytes.fromhex(h.replace(" ", "")):
                    hit_var = k
                    break
            if hit_var:
                state = "已应用(变体 %s)" % hit_var.upper()
                applied += 1
            else:
                state = "冲突"
                conflicts += 1
        rows.append([str(item["idx"]), "0x%X" % item["rva"], "0x%X" % off,
                     hexs(cur), state])
    print("")
    print_table(["序号", "RVA", "文件偏移", "当前字节", "状态"], rows)

    # 完整性三查：Checksum、Security 目录、文件结构
    print("")
    stored = struct.unpack_from("<I", data, pe.checksum_offset)[0]
    calc = calc_pe_checksum(data, pe.checksum_offset)
    print("  Checksum      : 文件内 0x%08X / 重算 0x%08X  %s"
          % (stored, calc, "一致" if stored == calc else "不一致（文件被改过但没重算）"))
    sec_va, sec_size = pe.read_security_dir()
    print("  Security 目录 : VirtualAddress=0x%X Size=%d  %s"
          % (sec_va, sec_size,
             "已清空" if (sec_va == 0 and sec_size == 0) else "仍指向签名块（签名未剥离）"))
    try:
        pefile.PE(data=data, fast_load=True)
        print("  PE 结构       : 可正常解析")
    except Exception as exc:
        print("  PE 结构       : 解析失败（%s）" % exc)
        conflicts += 1

    print("")
    if conflicts:
        print("[结论] 有 %d 处冲突：这些位置既不是原字节也不是补丁字节，文件被别的程序改过。" % conflicts)
        print("       建议 --restore 回到干净版本，重新扫描后再打。")
        return 5
    if applied == 0:
        print("[结论] 全部位点处于未应用状态（干净文件）。")
        return 0
    if applied == len(cache.get("candidates", [])):
        print("[结论] 全部 %d 处位点已应用，Checksum 与 Security 目录状态正常。" % applied)
        return 0
    print("[结论] 部分应用：%d 处已打，%d 处未打。"
          % (applied, len(cache.get("candidates", [])) - applied))
    return 0


def parse_int_list(text):
    out = []
    for part in str(text).replace("，", ",").split(","):
        part = part.strip()
        if not part:
            continue
        try:
            out.append(int(part))
        except ValueError:
            return []
    return out


def main(argv=None):
    setup_console()
    parser = argparse.ArgumentParser(
        description="IDM 授权校验点定位与补丁工具（运行时分析，不含任何硬编码偏移）",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="示例：\n"
               "  python idm_patcher.py --exe IDMan.exe\n"
               "  python idm_patcher.py --exe IDMan.exe --list-strings --verbose\n"
               "  python idm_patcher.py --exe IDMan.exe --aob \"48 8B 05 ?? ?? ?? ?? 48 85 C0 74\"\n"
               "  python idm_patcher.py --exe IDMan.exe --apply 1 -y\n"
               "  python idm_patcher.py --exe IDMan.exe --verify\n"
               "  python idm_patcher.py --exe IDMan.exe --restore\n",
    )
    parser.add_argument("--exe", help="IDMan.exe 的完整路径；省略时尝试默认安装路径")
    parser.add_argument("--scan-only", action="store_true",
                        help="只扫描不写入（默认行为），扫描结果写入 idm_patcher_scan.json")
    parser.add_argument("--list-strings", action="store_true", help="只列出关键词命中位置")
    parser.add_argument("--verbose", "-v", action="store_true", help="输出详细过程、汇编上下文、区段熵值")
    parser.add_argument("--apply", help="按候选序号写入补丁，支持 1 或 1,3 形式")
    parser.add_argument("--aob", help="按 AOB 特征码扫描代码段，如 \"48 8B 05 ?? ?? ?? ?? 48 85 C0 74\"")
    parser.add_argument("--verify", action="store_true", help="按扫描缓存校验当前文件是否处于预期状态")
    parser.add_argument("--yes", "-y", action="store_true", help="跳过写入前的交互确认")
    parser.add_argument("--no-pe-fix", action="store_true",
                        help="跳过签名剥离与 Checksum 重算（仅调试用，正式使用会报签名/损坏）")
    parser.add_argument("--variant", choices=["auto", "a", "b"], default="auto",
                        help="a=改无条件 JMP，b=NOP 填充，auto=按分支语义自动选（默认）")
    parser.add_argument("--restore", nargs="?", const="latest", help="从备份还原，可指定 .bak 路径")
    parser.add_argument("--max-back", type=int, default=200, help="从引用点向前回溯的最大指令数（默认 200）")
    parser.add_argument("--min-score", type=int, default=0, help="只显示置信度不低于该值的候选")
    parser.add_argument("--no-slot-scan", action="store_true", help="跳过指针表扫描（更慢的机器上可关掉）")
    parser.add_argument("--keywords", nargs="+", help="自定义关键词，覆盖默认集合")
    parser.add_argument("--version", action="version", version="idm_patcher %s" % VERSION)
    args = parser.parse_args(argv)

    if args.restore is not None:
        exe = args.exe or resolve_exe(None)
        if not exe:
            return 2
        return 0 if do_restore(exe, args.restore) else 3

    exe = resolve_exe(args.exe)
    if not exe:
        return 2

    try:
        pe = PEImage(exe)
    except Exception as exc:
        print("[错误] 解析 PE 失败：%s" % exc)
        return 2

    if args.verify:
        return cmd_verify(pe, args)
    if args.aob:
        return cmd_aob(pe, args)
    if args.apply:
        if args.scan_only:
            print("[提示] 同时给了 --scan-only 和 --apply，按只扫描处理，不写入任何字节")
        else:
            return cmd_apply(pe, args)
    if args.list_strings:
        return cmd_list_strings(pe, args)
    return cmd_scan(pe, args)


if __name__ == "__main__":
    sys.exit(main())
