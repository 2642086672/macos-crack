#!/usr/bin/env python3
"""把 cnc-ddraw 的 ddraw.ini 调成「在 CrossOver / Wine + macOS 上真能跑」的那套值。

背景：cnc-ddraw 默认是给原生 Windows 的。直接在 Wine 下用会遇到两个坑：
  1. 不设 `ddraw=native` 覆盖，Wine 用自带 ddraw，cnc-ddraw 根本不被加载；
  2. 不要写 `[game/wine]` / `[gamemd/wine]` 这类 Wine 专属段——实测写进去之后
     窗口会被撑到整个桌面大小、画面 1:1 画在左上角，比不写更糟；
  3. `fullscreen=true` 在 Wine 下同样只撑窗口不缩放，所以最终选窗口模式。

用法：
    tune_ddraw.py <ddraw.ini> [windowed|fullscreen]
默认 windowed。
"""
import re
import sys

KEYS = {
    "windowed": {
        "fullscreen": "false", "windowed": "true", "width": "0", "height": "0",
    },
    "fullscreen": {
        "fullscreen": "true", "windowed": "true", "width": "0", "height": "0",
    },
}
COMMON = {
    "renderer": "opengl",   # macOS 上别用 direct3d9* / openglcore
    "maintas": "true",
    "boxing": "false",
    "adjmouse": "true",
    "maxfps": "60",
    "minfps": "-1",
    "vsync": "false",
    "nonexclusive": "true",
    "noactivateapp": "true",
    "singlecpu": "false",   # Wine 下别强制 CPU0
    "savesettings": "0",    # 别让游戏回写窗口尺寸
    "resolutions": "2",
    "hook": "4",
    "inject_resolution": "",
}


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    path = argv[1]
    mode = argv[2] if len(argv) > 2 else "windowed"
    if mode not in KEYS:
        print(f"未知模式 {mode}，可选 windowed / fullscreen")
        return 2
    values = dict(KEYS[mode])
    values.update(COMMON)

    text = open(path, encoding="utf-8", errors="replace").read()
    # 只改 [ddraw] 段（它的结尾是第一个预置的游戏段，cnc-ddraw 里通常是 [legion]）
    cut = None
    for marker in ("[legion]", "[ddraw/game]"):
        idx = text.find(marker)
        if idx > 0:
            cut = idx if cut is None else min(cut, idx)
    head, rest = (text[:cut], text[cut:]) if cut else (text, "")

    for key, val in values.items():
        pattern = rf"(?m)^{re.escape(key)}=.*$"
        if re.search(pattern, head):
            head = re.sub(pattern, f"{key}={val}", head, count=1)
        else:  # 理论上都在，兜底追加到 [ddraw] 末尾
            head += f"{key}={val}\n"

    open(path, "w", encoding="utf-8").write(head + rest)
    print(f"{path}: 已按 {mode} 配置（renderer=opengl, 不加 Wine 专属段）")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))