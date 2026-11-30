#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
idm_pe.py —— PE 补丁器：AOB 定位 / 字节补丁 / PE 结构修复 / 事后验证

与 idm_patcher.py 的分工：
  idm_patcher.py  负责"找"——字符串交叉引用回溯，产出候选位点（语义分析强）
  idm_pe.py       负责"改"——AOB 特征码定位、写字节、修 PE 结构、验证（结构操作强）

为什么需要这个工具单独存在：
  IDM 6.43 build 10 → 11 实测代码位移 −896 ~ +64 字节，且是不规则跳变。
  任何硬编码 RVA 的方案在 6.43 上必死。所以定位必须靠 AOB 特征码现场扫描。
  打过字节补丁的 PE 如果不做结构修复，部分环境会报"文件已损坏/签名无效"。

三条硬规则（写在代码里，也写在输出里）：
  1. 唯一命中才允许写。多处命中即拒绝——宁可不动，不可改错。
  2. 写入前校验原字节指纹，不符即拒绝——文件被别的程序改过就不再信任缓存。
  3. 补丁后必须做 PE 三件事：清 Security 目录、截断签名块、重算 Checksum。

用法速查：
  python idm_pe.py --exe IDMan.exe --aob "48 8B 05 ?? ?? ?? ?? 48 85 C0 74"
  python idm_pe.py --exe IDMan.exe --aob "..." --list-jcc 0      # 看命中点附近的跳转
  python idm_pe.py --exe IDMan.exe --patch 0x12345 --bytes "EB 0B"
  python idm_pe.py --exe IDMan.exe --fixed                         # 只修 PE 结构
  python idm_pe.py --exe IDMan.exe --verify                        # 按 JSON 核对状态
  python idm_pe.py --exe IDMan.exe --restore                       # 还原备份
"""

import argparse
import hashlib
import json
import os
import shutil
import struct
import sys
from datetime import datetime

try:
    import pefile
except ImportError:
    sys.stderr.write("缺少依赖 pefile，请先执行：pip install pefile capstone\n")
    sys.exit(2)

try:
    from capstone import Cs, CS_ARCH_X86, CS_MODE_32, CS_MODE_64
    from capstone.x86_const import X86_INS_JMP
except ImportError:
    Cs = None

TOOL_VERSION = "1.0"
MANIFEST_NAME = "idm_pe_manifest.json"

# 条件跳转操作码表：(opcode 字节序列, 是否有 rel 立即数, 立即数宽度)
# 只处理最常见的短跳转与近跳转，用于 --list-jcc 辅助决策
JCC_SHORT = {
    0x70: "jo", 0x71: "jno", 0x72: "jb", 0x73: "jae", 0x74: "je", 0x75: "jne",
    0x76: "jbe", 0x77: "ja", 0x78: "js", 0x79: "jns", 0x7A: "jp", 0x7B: "jnp",
    0x7C: "jl", 0x7D: "jge", 0x7E: "jle", 0x7F: "jg",
}
JCC_NEAR = {
    0x80: "jo", 0x81: "jno", 0x82: "jb", 0x83: "jae", 0x84: "je", 0x85: "jne",
    0x86: "jbe", 0x87: "ja", 0x88: "js", 0x89: "jns", 0x8A: "jp", 0x8B: "jnp",
    0x8C: "jl", 0x8D: "jge", 0x8E: "jle", 0x8F: "jg",
}


# ---------------------------------------------------------------- 输出工具

def out(msg=""):
    print(msg)


def ok(msg):
    print("  [OK]   " + msg)


def warn(msg):
    print("  [!]    " + msg)


def err(msg):
    print("  [X]    " + msg)


def step(msg):
    print("\n[>] " + msg)


def md5_of(data):
    return hashlib.md5(data).hexdigest()


# ---------------------------------------------------------------- PE 基础

class PE(object):
    """薄封装：统一 RVA / 文件偏移的换算，避免到处调用 pefile 的零散接口"""

    def __init__(self, path):
        self.path = path
        with open(path, "rb") as f:
            self.raw = f.read()
        self.pe = pefile.PE(data=self.raw, fast_load=False)
        self.imagebase = self.pe.OPTIONAL_HEADER.ImageBase
        self.is64 = (self.pe.OPTIONAL_HEADER.Magic == 0x20B)
        # CheckSum 字段在 OptionalHeader 内固定偏移 64（PE32 与 PE32+ 相同）
        self.checksum_off = self.pe.OPTIONAL_HEADER.get_file_offset() + 64

    def rva_to_off(self, rva):
        return self.pe.get_offset_from_rva(rva)

    def off_to_rva(self, off):
        return self.pe.get_rva_from_offset(off)

    def sections(self):
        for s in self.pe.sections:
            name = s.Name.rstrip(b"\x00").decode("ascii", "replace")
            yield name, s

    def text(self):
        """返回 (.text 段的 (va, raw_off, data))；找不到就退化为第一个可执行段"""
        for name, s in self.sections():
            if name == ".text":
                return (self.imagebase + s.VirtualAddress,
                        s.PointerToRawData,
                        self.raw[s.PointerToRawData: s.PointerToRawData + s.SizeOfRawData])
        for name, s in self.sections():
            if s.Characteristics & 0x20000000:
                return (self.imagebase + s.VirtualAddress,
                        s.PointerToRawData,
                        self.raw[s.PointerToRawData: s.PointerToRawData + s.SizeOfRawData])
        raise RuntimeError("找不到可执行代码段")

    def security_dir(self):
        """
        取 Authenticode 签名目录（数据目录索引 4）。
        关键坑：该目录的 VirtualAddress 是【文件偏移】不是 RVA ——
        签名块在 overlay 里，不属于任何 section，这是 PE 规范的特例。
        """
        try:
            d = self.pe.OPTIONAL_HEADER.DATA_DIRECTORY[4]
            return (d.VirtualAddress, d.Size, d.get_file_offset())
        except (IndexError, AttributeError):
            return (0, 0, 0)

    def disasm_size(self):
        return 64 if self.is64 else 32


def calc_pe_checksum(data, checksum_off):
    """
    标准 PE Checksum 算法：
      1. 把文件当作 16 位字序列求和（跳过 CheckSum 字段自身 4 字节）
      2. 进位折叠两次
      3. 加上文件长度
    注意：奇数长度文件最后一个字节按低 8 位参与
    """
    total = 0
    n = len(data)
    padded = data if n % 2 == 0 else data + b"\x00"
    for i in range(0, len(padded), 2):
        if i == checksum_off or i == checksum_off + 2:
            continue
        total += padded[i] | (padded[i + 1] << 8)
        total = (total & 0xFFFFFFFF) + (total >> 32)
    total = (total & 0xFFFF) + (total >> 16)
    total = (total & 0xFFFF) + (total >> 16)
    return (total + n) & 0xFFFFFFFF


# ---------------------------------------------------------------- AOB

def parse_aob(pattern):
    """
    解析 AOB 特征码，返回 (values, masks) 两个等长 bytes。
    masks 取 0xFF（需精确）/ 0xF0 / 0x0F（半字节通配）/ 0x00（整字节通配）。
    用半字节掩码而不是"遇到 ? 就当整字节通配"，是为了避免把 4? 放宽成 ?? 后
    到处误命中、最后被唯一性校验全拒。
    """
    toks = pattern.replace(",", " ").replace("0x", "").split()
    values, masks = bytearray(), bytearray()
    for t in toks:
        t = t.strip()
        if not t:
            continue
        if t in ("??", "?", "**", "*"):
            values.append(0x00); masks.append(0x00)
            continue
        if len(t) > 2:
            raise ValueError("特征码字节过长：%s（应为两位十六进制）" % t)
        hi, lo = t[0], t[-1]
        v = 0; m = 0
        if hi == "?":
            m |= 0x00
        else:
            v |= int(hi, 16) << 4
            m |= 0xF0
        if lo == "?":
            m |= 0x00
        else:
            v |= int(lo, 16)
            m |= 0x0F
        values.append(v); masks.append(m)
    if not values:
        raise ValueError("特征码为空")
    return bytes(values), bytes(masks)


def aob_scan(buf, values, masks, limit=64):
    """在 buf 中滑动匹配，返回命中下标列表。早退：命中数达 limit 即停。"""
    hits = []
    n, m = len(buf), len(values)
    if m == 0 or m > n:
        return hits
    # 用首个精确字节做粗筛，避免逐字节全量比较
    anchor = -1
    for j in range(m):
        if masks[j] == 0xFF:
            anchor = j
            break
    if anchor >= 0:
        av = values[anchor]
        start = 0
        while True:
            p = buf.find(bytes([av]), start)
            if p < 0:
                break
            i = p - anchor
            if 0 <= i <= n - m and _match_at(buf, i, values, masks):
                hits.append(i)
                if len(hits) >= limit:
                    return hits
            start = p + 1
        return hits
    # 全通配特征码（极端情况）退化为暴力扫描
    for i in range(n - m + 1):
        if _match_at(buf, i, values, masks):
            hits.append(i)
            if len(hits) >= limit:
                break
    return hits


def _match_at(buf, i, values, masks):
    for j in range(len(values)):
        if (buf[i + j] & masks[j]) != (values[j] & masks[j]):
            return False
    return True


# ---------------------------------------------------------------- 反汇编辅助

def make_disassembler(is64, base_va):
    if Cs is None:
        return None
    md = Cs(CS_ARCH_X86, CS_MODE_64 if is64 else CS_MODE_32)
    md.detail = True
    return md


def disasm_window(pe, va, code, ahead=96, behind=16):
    """反汇编 va 附近一段，用于人工判断上下文"""
    md = make_disassembler(pe.is64, va)
    if md is None:
        return []
    rows = []
    start = max(0, 0)
    for ins in md.disasm(code[ahead and 0:], va):
        rows.append((ins.address, ins.mnemonic, ins.op_str, ins.size, ins.bytes))
        if ins.address - va > ahead:
            break
    return rows


def list_jcc_near(pe, rva, radius=64):
    """
    在 rva 附近扫出所有条件跳转，给出「改成无条件跳转 / NOP 填充」两种候选字节。
    用于 AOB 命中后快速判断该动哪条分支。
    """
    va, raw_off, code = pe.text()
    target_off = pe.rva_to_off(rva) - raw_off
    lo = max(0, target_off - radius)
    hi = min(len(code), target_off + radius)
    found = []
    for i in range(lo, hi):
        b = code[i]
        # 短跳转 jcc rel8
        if b in JCC_SHORT and i + 1 < len(code):
            found.append({
                "rva": pe.off_to_rva(raw_off + i),
                "off": raw_off + i,
                "kind": "short",
                "mnemonic": JCC_SHORT[b],
                "length": 2,
                "orig": code[i:i + 2],
                "to_jmp": b"".join([bytes([0xEB]), code[i + 1:i + 2]]),
                "to_nop": b"\x90\x90",
            })
        # 近跳转 0F 8x rel32
        elif b == 0x0F and i + 1 < len(code) and code[i + 1] in JCC_NEAR and i + 6 <= len(code):
            found.append({
                "rva": pe.off_to_rva(raw_off + i),
                "off": raw_off + i,
                "kind": "near",
                "mnemonic": JCC_NEAR[code[i + 1]],
                "length": 6,
                "orig": code[i:i + 6],
                "to_jmp": b"".join([b"\xE9", code[i + 2:i + 6]]),
                "to_nop": b"\x90" * 6,
            })
    return found


# ---------------------------------------------------------------- PE 结构修复

def fix_pe_structure(raw, pe):
    """
    补丁后的 PE 三件事。顺序不能变：
      a) 截断签名块（Authenticode 在 overlay，改过字节后签名必然失效）
      b) 清 Security 目录的两个字段（否则加载器仍按旧偏移去找签名，报文件损坏）
      c) 重算 Checksum（内核与部分安装器会校验）
    返回 (new_bytes, report_list)
    """
    report = []
    data = bytearray(raw)

    sec_off, sec_size, sec_dir_off = pe.security_dir()

    # a) 截断签名块
    if sec_size > 0 and sec_off > 0 and sec_off + sec_size <= len(data):
        truncated = len(data) - (sec_off + sec_size)
        del data[sec_off: sec_off + sec_size]
        report.append("签名块已截断：文件偏移 0x%X 起 %d 字节（尾部另余 %d 字节 overlay）"
                      % (sec_off, sec_size, truncated))
    elif sec_size == 0:
        report.append("无 Authenticode 签名块，跳过截断")
    else:
        report.append("签名目录异常（off=0x%X size=%d），跳过截断" % (sec_off, sec_size))

    # b) 清 Security 目录
    if sec_dir_off:
        struct.pack_into("<II", data, sec_dir_off, 0, 0)
        report.append("Security 目录已清零（数据目录索引 4，偏移 0x%X）" % sec_dir_off)

    # c) 重算 Checksum（注意要在截断之后算，文件长度变了）
    chk_off = pe.checksum_off
    if chk_off + 4 <= len(data):
        old = struct.unpack_from("<I", data, chk_off)[0]
        new = calc_pe_checksum(bytes(data), chk_off)
        struct.pack_into("<I", data, chk_off, new)
        report.append("Checksum 重算：0x%08X -> 0x%08X" % (old, new))
    else:
        report.append("Checksum 字段越界（文件被截得过短），跳过")

    return bytes(data), report


# ---------------------------------------------------------------- 清单（JSON）

def manifest_path(exe_path):
    return os.path.join(os.path.dirname(os.path.abspath(exe_path)), MANIFEST_NAME)


def load_manifest(exe_path):
    p = manifest_path(exe_path)
    if not os.path.isfile(p):
        return None
    try:
        with open(p, "r", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def save_manifest(exe_path, data):
    p = manifest_path(exe_path)
    with open(p, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    return p


def backup_file(exe_path):
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    bak = "%s.%s.bak" % (exe_path, stamp)
    shutil.copy2(exe_path, bak)
    return bak


# ---------------------------------------------------------------- 命令实现

def cmd_aob(pe, pattern, args):
    step("AOB 特征码扫描")
    values, masks = parse_aob(pattern)
    va, raw_off, code = pe.text()
    out("  文件      : %s" % pe.path)
    out("  架构      : %s" % ("x64 (PE32+)" if pe.is64 else "x86 (PE32)"))
    out("  imagebase : 0x%X" % pe.imagebase)
    out("  .text     : VA 0x%X / 文件偏移 0x%X / %d 字节" % (va, raw_off, len(code)))
    out("  特征码    : %s (%d 字节, 其中 %d 个精确)"
        % (pattern, len(values), sum(1 for m in masks if m == 0xFF)))

    hits = aob_scan(code, values, masks)
    if not hits:
        err("0 命中。排查顺序：")
        out("      1) 该 build 的特征码不同 —— 换更长/更短的特征码再试")
        out("      2) 文件加壳 —— 看 idm_patcher.py --verbose 的区段熵值，>7.2 说明有壳")
        out("      3) 代码不在 .text（极少数程序放 .data 或自建段）")
        return 1

    out("")
    out("  命中 %d 处：" % len(hits))
    out("    序号  RVA        文件偏移   上下文（前后各 16 字节）")
    out("    ----  ---------- ----------  ------------------------------------------")
    for idx, i in enumerate(hits, 1):
        rva = pe.off_to_rva(raw_off + i)
        ctx = code[max(0, i - 16): i + len(values) + 16]
        mark_lo = min(16, i)
        head = ctx[:mark_lo].hex(" ")
        mid = ctx[mark_lo:mark_lo + len(values)].hex(" ")
        tail = ctx[mark_lo + len(values):].hex(" ")
        out("    %-4d  0x%-8X 0x%-8X %s [%s] %s" % (idx, rva, raw_off + i, head, mid, tail))

    out("")
    if len(hits) == 1:
        ok("唯一命中，可用于打补丁")
    else:
        warn("多处命中。特征码不够独特，补字节区分，或改用 --patch 显式指定 RVA")

    # 落盘清单，供 --patch / --verify 使用
    mf = {
        "tool": "idm_pe.py",
        "version": TOOL_VERSION,
        "exe": os.path.abspath(pe.path),
        "exe_md5": md5_of(pe.raw),
        "generated_at": datetime.now().isoformat(timespec="seconds"),
        "aob": pattern,
        "hits": [{"idx": n + 1,
                  "rva": pe.off_to_rva(raw_off + i),
                  "file_offset": raw_off + i,
                  "context": code[max(0, i - 16): i + len(values) + 16].hex(" ")}
                 for n, i in enumerate(hits)],
        "patches": [],
    }
    p = save_manifest(pe.path, mf)
    ok("清单已写入 %s" % p)

    if args.list_jcc:
        step("命中点附近的跳转（半径 %d 字节）" % args.jcc_radius)
        for idx in args.list_jcc:
            if idx < 1 or idx > len(hits):
                err("序号 %d 超出范围" % idx)
                continue
            i = hits[idx - 1]
            rva = pe.off_to_rva(raw_off + i)
            out("  命中 %d (RVA 0x%X) 附近：" % (idx, rva))
            js = list_jcc_near(pe, rva, args.jcc_radius)
            if not js:
                warn("半径内没有条件跳转，扩大 --jcc-radius 再试")
                continue
            out("    RVA       类型   指令   原字节          改JMP           改NOP")
            out("    --------  -----  -----  --------------  --------------  ------------")
            for j in js:
                out("    0x%-7X %-5s  %-5s  %-14s  %-14s  %s"
                    % (j["rva"], j["kind"], j["mnemonic"],
                       j["orig"].hex(" "), j["to_jmp"].hex(" "), j["to_nop"].hex(" ")))
    return 0


def cmd_patch(pe, args):
    step("写入字节补丁")
    mf = load_manifest(pe.path)
    cur_md5 = md5_of(pe.raw)

    # 缓存一致性：文件变了就不再信任旧清单
    if mf and mf.get("exe_md5") and mf["exe_md5"] != cur_md5:
        err("清单记录的文件 MD5 与当前不一致")
        out("      清单: %s" % mf["exe_md5"])
        out("      当前: %s" % cur_md5)
        out("      说明文件被改过（打过补丁 / IDM 自动更新覆盖），请重新 --aob 扫描")
        if not args.force:
            return 1

    rva = args.patch
    try:
        off = pe.rva_to_off(rva)
    except Exception:
        err("RVA 0x%X 无法换算为文件偏移（可能不在任何 section 内）" % rva)
        return 1

    # 解析新字节
    hexs = args.bytes.replace(",", " ").split()
    try:
        new_bytes = bytes(int(t, 16) for t in hexs)
    except ValueError:
        err("--bytes 格式错误：%s" % args.bytes)
        return 1
    if not new_bytes:
        err("--bytes 为空")
        return 1

    orig_bytes = pe.raw[off: off + len(new_bytes)]
    if len(orig_bytes) != len(new_bytes):
        err("目标位置超出文件末尾")
        return 1

    # 规则 2：原字节指纹校验
    if mf:
        rec = None
        for p in mf.get("patches", []):
            if p.get("rva") == rva:
                rec = p
                break
        if rec and rec.get("orig_bytes") and rec["orig_bytes"] != orig_bytes.hex(" "):
            err("偏移处字节与清单记录不符")
            out("      清单记录: %s" % rec["orig_bytes"])
            out("      当前实际: %s" % orig_bytes.hex(" "))
            if not args.force:
                return 1

    # 规则 1：唯一性校验——同样的原字节序列在整个文件里必须唯一
    count = pe.raw.count(orig_bytes)
    if count > 1:
        err("原字节序列 `%s` 在全文件出现 %d 次，无法保证改的是正确位置"
            % (orig_bytes.hex(" "), count))
        out("      请改用更长的 --bytes（至少覆盖到相邻的固定字节），或先用 --aob 收紧特征码")
        if not args.force:
            return 1
    else:
        ok("唯一性校验通过（原字节序列全文件仅 1 处）")

    step("待写入详情")
    out("  RVA       : 0x%X" % rva)
    out("  文件偏移  : 0x%X" % off)
    out("  原字节    : %s" % orig_bytes.hex(" "))
    out("  新字节    : %s" % new_bytes.hex(" "))

    if not args.yes:
        ans = input("\n  确认写入？(yes/no) ").strip().lower()
        if ans not in ("y", "yes"):
            warn("已取消，未修改任何字节")
            return 1

    bak = backup_file(pe.path)
    ok("已备份 -> %s" % bak)

    data = bytearray(pe.raw)
    data[off: off + len(new_bytes)] = new_bytes
    patched = bytes(data)

    # 规则 3：PE 三件事
    if not args.no_pe_fix:
        step("PE 结构修复")
        patched, report = fix_pe_structure(patched, pe)
        for line in report:
            ok(line)
    else:
        warn("--no-pe-fix：跳过结构修复（仅调试用，正式使用必须做）")

    # 原子写：先写临时文件再替换，中途失败不会留下半截文件
    tmp = pe.path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(patched)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, pe.path)
    ok("写入完成，新 MD5 %s" % md5_of(patched))

    # 记录到清单
    if mf is None:
        mf = {"tool": "idm_pe.py", "version": TOOL_VERSION,
              "exe": os.path.abspath(pe.path), "exe_md5": cur_md5,
              "generated_at": datetime.now().isoformat(timespec="seconds"),
              "aob": None, "hits": [], "patches": []}
    mf.setdefault("patches", []).append({
        "rva": rva,
        "file_offset": off,
        "orig_bytes": orig_bytes.hex(" "),
        "patched_bytes": new_bytes.hex(" "),
        "applied_at": datetime.now().isoformat(timespec="seconds"),
        "backup": os.path.basename(bak),
    })
    mf["exe_md5_after_patch"] = md5_of(patched)
    save_manifest(pe.path, mf)

    step("下一步")
    out("  1) 启动 IDM 看注册状态是否变化")
    out("  2) 核对补丁状态：python idm_pe.py --exe \"%s\" --verify" % pe.path)
    out("  3) 打错了还原：python idm_pe.py --exe \"%s\" --restore" % pe.path)
    out("  4) 关掉自动更新，否则升级会覆盖补丁（tools/disable_update.ps1）")
    return 0


def cmd_fixed(pe, args):
    step("只修 PE 结构（不写字节补丁）")
    bak = backup_file(pe.path)
    ok("已备份 -> %s" % bak)
    patched, report = fix_pe_structure(pe.raw, pe)
    for line in report:
        ok(line)
    tmp = pe.path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(patched)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, pe.path)
    ok("写入完成，新 MD5 %s" % md5_of(patched))
    return 0


def cmd_verify(pe, args):
    step("补丁状态验证")
    mf = load_manifest(pe.path)
    if not mf:
        err("找不到清单 %s，请先执行 --aob 或 --patch" % MANIFEST_NAME)
        return 1

    cur_md5 = md5_of(pe.raw)
    out("  清单记录 MD5 : %s" % mf.get("exe_md5"))
    out("  打补丁后 MD5 : %s" % mf.get("exe_md5_after_patch", "(未记录)"))
    out("  当前文件 MD5 : %s" % cur_md5)

    patches = mf.get("patches", [])
    if not patches:
        warn("清单里没有补丁记录")
        return 0

    out("")
    out("  RVA        文件偏移   期望字节         当前字节         状态")
    out("  ---------- ---------- ---------------- ---------------- --------")
    all_applied = True
    for p in patches:
        off = p["file_offset"]
        cur = pe.raw[off: off + len(bytes.fromhex(p["patched_bytes"].replace(" ", "")))]
        cur_hex = cur.hex(" ")
        if cur_hex == p["patched_bytes"]:
            state = "已应用"
        elif cur_hex == p["orig_bytes"]:
            state = "未应用"
            all_applied = False
        else:
            state = "冲突"
            all_applied = False
        out("  0x%-8X 0x%-8X %-16s %-16s %s"
            % (p["rva"], off, p["patched_bytes"], cur_hex, state))

    out("")
    if all_applied:
        ok("全部补丁处于已应用状态")
    else:
        warn("存在未应用或冲突的补丁。冲突通常意味着 IDM 自动更新覆盖了文件")
    return 0 if all_applied else 1


def cmd_restore(pe, args):
    step("还原备份")
    d = os.path.dirname(os.path.abspath(pe.path))
    base = os.path.basename(pe.path)
    baks = sorted([f for f in os.listdir(d) if f.startswith(base + ".") and f.endswith(".bak")])
    if not baks:
        err("目录下没有找到 %s.*.bak" % base)
        return 1
    out("  可用备份：")
    for i, b in enumerate(baks, 1):
        out("    %d) %s" % (i, b))
    pick = args.restore
    if pick is None or pick == "latest":
        target = baks[-1]
    elif pick.isdigit():
        n = int(pick)
        if n < 1 or n > len(baks):
            err("序号超出范围")
            return 1
        target = baks[n - 1]
    else:
        target = pick

    src = os.path.join(d, target)
    if not os.path.isfile(src):
        err("备份不存在：%s" % src)
        return 1
    with open(src, "rb") as f:
        data = f.read()
    tmp = pe.path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, pe.path)
    ok("已还原：%s" % target)
    ok("当前 MD5 %s" % md5_of(data))
    mfp = manifest_path(pe.path)
    if os.path.isfile(mfp):
        os.remove(mfp)
        ok("旧清单已删除（避免 MD5 失配）")
    return 0


def cmd_info(pe, args):
    step("文件概览")
    out("  路径      : %s" % pe.path)
    out("  MD5       : %s" % md5_of(pe.raw))
    out("  大小      : %d 字节" % len(pe.raw))
    out("  架构      : %s" % ("x64 (PE32+)" if pe.is64 else "x86 (PE32)"))
    out("  imagebase : 0x%X" % pe.imagebase)
    out("  入口 RVA  : 0x%X" % pe.pe.OPTIONAL_HEADER.AddressOfEntryPoint)
    chk = struct.unpack_from("<I", pe.raw, pe.checksum_off)[0]
    calc = calc_pe_checksum(pe.raw, pe.checksum_off)
    out("  Checksum  : 记录 0x%08X / 实算 0x%08X %s"
        % (chk, calc, "(一致)" if chk == calc else "(不一致 — 文件改过但没重算)"))
    sec_off, sec_size, _ = pe.security_dir()
    out("  签名块    : %s" % ("偏移 0x%X / %d 字节" % (sec_off, sec_size) if sec_size else "无"))
    out("")
    out("  区段表：")
    out("    名称      VA          虚拟大小    文件偏移    原始大小   熵")
    for name, s in pe.sections():
        import math
        d = pe.raw[s.PointerToRawData: s.PointerToRawData + s.SizeOfRawData]
        if d:
            freq = [0] * 256
            for b in d:
                freq[b] += 1
            ent = 0.0
            for c in freq:
                if c:
                    p = c / float(len(d))
                    ent -= p * math.log(p, 2)
        else:
            ent = 0.0
        flag = "  <-- 可能加壳" if ent > 7.2 else ""
        out("    %-8s 0x%-10X %-11d 0x%-9X %-10d %.3f%s"
            % (name, s.VirtualAddress, s.Misc_VirtualSize,
               s.PointerToRawData, s.SizeOfRawData, ent, flag))
    return 0


# ---------------------------------------------------------------- main

def main(argv=None):
    ap = argparse.ArgumentParser(
        description="IDM PE 补丁器：AOB 定位 / 字节补丁 / PE 结构修复 / 事后验证",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "示例：\n"
            "  python idm_pe.py --exe IDMan.exe --info\n"
            "  python idm_pe.py --exe IDMan.exe --aob \"48 8B 05 ?? ?? ?? ?? 48 85 C0 74\"\n"
            "  python idm_pe.py --exe IDMan.exe --aob \"...\" --list-jcc 1 --jcc-radius 64\n"
            "  python idm_pe.py --exe IDMan.exe --patch 0x12345 --bytes \"EB 0B\"\n"
            "  python idm_pe.py --exe IDMan.exe --verify\n"
            "  python idm_pe.py --exe IDMan.exe --restore\n"
        ))
    ap.add_argument("--exe", required=True, help="目标 PE 文件（IDMan.exe）")
    ap.add_argument("--info", action="store_true", help="打印文件概览：架构、Checksum 一致性、签名块、区段熵")
    ap.add_argument("--aob", help="AOB 特征码，如 '48 8B 05 ?? ?? ?? ?? 48 85 C0 74'")
    ap.add_argument("--list-jcc", nargs="+", type=int, metavar="N", help="列出第 N 个 AOB 命中点附近的条件跳转（1-based）")
    ap.add_argument("--jcc-radius", type=int, default=64, help="跳转搜索半径字节数（默认 64）")
    ap.add_argument("--patch", type=lambda s: int(s, 0), metavar="RVA", help="要写入的 RVA（支持 0x 前缀）")
    ap.add_argument("--bytes", help="要写入的新字节，如 \"EB 0B\" 或 \"90 90\"")
    ap.add_argument("--fixed", action="store_true", help="只做 PE 结构修复（清签名目录 + 截断签名 + 重算 Checksum）")
    ap.add_argument("--verify", action="store_true", help="按清单核对补丁状态")
    ap.add_argument("--restore", nargs="?", const="latest", help="还原备份，可指定序号或文件名")
    ap.add_argument("--no-pe-fix", action="store_true", help="跳过 PE 结构修复（仅调试）")
    ap.add_argument("--yes", "-y", action="store_true", help="跳过写入前确认")
    ap.add_argument("--force", action="store_true", help="强制绕过 MD5 与唯一性校验（危险）")
    ap.add_argument("--version", action="version", version="idm_pe.py %s" % TOOL_VERSION)
    args = ap.parse_args(argv)

    if not os.path.isfile(args.exe):
        sys.stderr.write("文件不存在：%s\n" % args.exe)
        return 2

    try:
        pe = PE(args.exe)
    except Exception as e:
        sys.stderr.write("PE 解析失败：%s\n" % e)
        return 2

    if args.info:
        return cmd_info(pe, args)
    if args.aob:
        return cmd_aob(pe, args.aob, args)
    if args.patch is not None:
        if not args.bytes:
            sys.stderr.write("--patch 必须配合 --bytes 使用\n")
            return 2
        return cmd_patch(pe, args)
    if args.fixed:
        return cmd_fixed(pe, args)
    if args.verify:
        return cmd_verify(pe, args)
    if args.restore is not None:
        return cmd_restore(pe, args)

    ap.print_help()
    return 0


if __name__ == "__main__":
    sys.exit(main())
