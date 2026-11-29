#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Alfred 6.0.3 完整破解补丁（framework + Preferences）

用法:
    python3 repatch_all.py framework  <输入 x64 slice> [输出]
    python3 repatch_all.py prefs      <输入 x64 slice> [输出]

输入必须是 lipo -thin x86_64 出来的原始 slice:
    framework  -> work/Fw_pristine.x64
    prefs      -> 从 Alfred Preferences-real lipo -thin 出来的 x64 部分

所有偏移都是 slice 内偏移（两者 __TEXT vmaddr 与文件偏移一致，prefs 的
PIE 基址 0x100000000 已在调用前扣除，见 PREF_OFFSET）。
"""
import sys, shutil

# ── Alfred Framework（x64 slice，vaddr == 文件偏移）──
FW_PATCHES = [
    # 授权判定四件套
    (0x271330, '48833d885e1900ff', 'b001c3',       '_cached__CheckASig -> YES'),
    (0x1482f3, '4885ff744355',     'b001c3',       '_isChkMuid        -> YES'),
    (0x14833e, '554889e54157',     'b001c3',       '_isChkVList       -> YES'),
    # license 验签链
    (0x691e2,  '7424',             '9090',         'license 验签失败跳转'),
    (0x2574e9, '0f84c7020000',     '909090909090', '公钥 SHA256 白名单'),
    (0x257790, '7424',             '9090',         'UI 层验签失败跳转'),
    # 功能页拦截（isPowerpack 恒 NO）
    # 注意：这 10 个方法里 LargeType/Previews/QueryHistory 本来就是 xor eax,eax，
    #       只有下面 7 个是 mov eax,1，需要改
    (0x8fdcb,  'b801000000', 'b800000000', 'AlfredFeatureUniversalActions isPowerpack -> NO'),
    (0xcfa1f,  'b801000000', 'b800000000', 'AlfredFeatureClipboard        isPowerpack -> NO'),
    (0xd5959,  'b801000000', 'b800000000', 'AlfredFeatureContacts         isPowerpack -> NO'),
    (0xdd567,  'b801000000', 'b800000000', 'AlfredFeature1Password        isPowerpack -> NO'),
    (0x10c7ad, 'b801000000', 'b800000000', 'AlfredFeatureiTunes           isPowerpack -> NO'),
    (0x150ff5, 'b801000000', 'b800000000', 'AlfredFeatureTerminal         isPowerpack -> NO'),
    (0x25452d, 'b801000000', 'b800000000', 'AlfredFeatureSnippets         isPowerpack -> NO'),
]

# ── Alfred Preferences（PIE，vaddr - 0x100000000 = 文件偏移）──
PREF_BASE = 0x100000000
PREF_PATCHES = [
    (0x13c77, '752f', '9090', 'Workflows: frSg != aRan  -> 不跳'),
    (0x13c80, '7526', '9090', 'Workflows: frSg != ppCk  -> 不跳'),
]


def apply(path, patches, label, out):
    data = bytearray(open(path, 'rb').read())
    changed = 0
    for va, exp, new, desc in patches:
        exp_b, new_b = bytes.fromhex(exp), bytes.fromhex(new)
        cur = bytes(data[va:va + len(exp_b)])
        if cur == new_b:
            print(f'skip  {va:#08x}  {desc}')
            continue
        assert cur == exp_b, (
            f'{desc}\n  地址 {va:#x} 期望 {exp} 实际 {cur.hex()}\n'
            f'  输入不是原始 {label} slice，或版本不对')
        data[va:va + len(new_b)] = new_b
        changed += 1
        print(f'OK    {va:#08x}  {desc}')
    if changed:
        if out == path:
            shutil.copy2(path, path + '.before-patch')
        open(out, 'wb').write(bytes(data))
        print(f'\n写入 {out}（{changed} 处）')
    else:
        print('\n无需修改')


def main():
    if len(sys.argv) < 3:
        print(__doc__); return 1
    kind, src = sys.argv[1], sys.argv[2]
    dst = sys.argv[3] if len(sys.argv) > 3 else src
    if kind == 'framework':
        apply(src, FW_PATCHES, 'framework', dst)
    elif kind == 'prefs':
        apply(src, PREF_PATCHES, 'prefs', dst)
    else:
        print('第一个参数必须是 framework 或 prefs'); return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
