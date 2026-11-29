# Alfred 6 破解 + 汉化

Alfred 6.0.3 (3225) 的授权绕过与中文界面，纯脚本方案，可复现。

- **破解**：15 处二进制补丁（framework 13 + Preferences 2），解锁全部 Powerpack 功能页
- **汉化**：启动器 + 注入 dylib，运行时替换 UI 文本并换字体，449 条词表

支持 Intel Mac（x86_64）。Apple Silicon 需自行补 arm64 slice。

---

## 一键使用

```bash
git clone https://github.com/2642086672/macos-crack.git
cd macos-crack/alfred6
./install.sh
```

首次运行会把原始 `Alfred.app` 备份到 `~/.alfred6/backup/`，之后每次改动都从备份重建——幂等，重复跑不会叠加。

```bash
./install.sh              # 破解 + 汉化
./install.sh --no-localize # 只破解，不装汉化
./install.sh --status      # 查看当前状态
./install.sh --revert      # 恢复原始 Alfred
```

前提：已安装 Alfred 6.0.3，未修改过。如果之前手动改过，先从官方 DMG 重装再跑。

📖 **详细使用教程 → [USAGE.md](USAGE.md)**（前置检查、常见场景、故障排查、FAQ）

---

## 破解

### 三层授权机制

Alfred 6 的 Powerpack 检查是三层串行的，只破一层没用：

| 层 | 位置 | 机制 |
|---|---|---|
| 1 | framework，41 处内联 | `CheckASig` → `ALic` → `isChkMuid` → `isChkVList` |
| 2 | framework，每个功能页 | `-[AlfredFeatureXxx isPowerpack]` 返回 YES 就渲染"需要增强包"占位 |
| 3 | Preferences，Workflows/设置页 | `frSg == aRan && frSg == ppCk` 防篡改双判断 |

`ppCk` 只在完整 RSA 验签成功路径上赋值，伪造 license 过不了，所以第 3 层要直接改判定。

### 补丁清单

**Alfred Framework**（`Contents/Frameworks/Alfred Framework.framework/Versions/A/Alfred Framework`）

vaddr 是 x64 slice 内偏移，fat 内偏移 = `0x4000 + vaddr`。

授权链（6 处）：

| vaddr | 原字节 | 新字节 | 作用 |
|---|---|---|---|
| `0x271330` | `48833d885e1900ff` | `b001c3` | `_cached__CheckASig` → YES |
| `0x1482f3` | `4885ff744355` | `b001c3` | `_isChkMuid` → YES |
| `0x14833e` | `554889e54157` | `b001c3` | `_isChkVList` → YES |
| `0x691e2` | `7424` | `9090` | license 验签失败不跳转 |
| `0x2574e9` | `0f84c7020000` | `90`×6 | 跳过公钥 SHA256 白名单 |
| `0x257790` | `7424` | `9090` | UI 层验签失败不跳转 |

功能页开关（7 处，`b801000000` → `b800000000`）：

| 位置 | 类 | 页面 |
|---|---|---|
| `0x8fdcb` | `AlfredFeatureUniversalActions` | 通用动作 |
| `0xcfa1f` | `AlfredFeatureClipboard` | 剪贴板历史 |
| `0xd5959` | `AlfredFeatureContacts` | 联系人 |
| `0xdd567` | `AlfredFeature1Password` | 1Password |
| `0x10c7ad` | `AlfredFeatureiTunes` | 音乐 |
| `0x150ff5` | `AlfredFeatureTerminal` | 终端 |
| `0x25452d` | `AlfredFeatureSnippets` | 片段 |

> `LargeType` / `Previews` / `QueryHistory` 本来就是 `xor eax,eax`（免费功能），不要改。

**Alfred Preferences**（`Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Alfred Preferences-real`）

PIE 二进制，文件偏移 = vaddr − `0x100000000`。

| vaddr | 文件偏移 | 原字节 | 新字节 |
|---|---|---|---|
| `0x100013c77` | `0x13c77` | `752f` | `9090` |
| `0x100013c80` | `0x13c80` | `7526` | `9090` |

位置：`-[AlfredPreferencesWorkflows awakeFromNib]`，nop 掉两个 `jne` 后无条件走 `workflowView`。

### 用法

```bash
# 1. 从原始 app 取出纯净 x64 slice
lipo -thin x86_64 "/Applications/Alfred.app/Contents/Frameworks/Alfred Framework.framework/Versions/A/Alfred Framework" -o fw.x64
lipo -thin arm64  "/Applications/Alfred.app/Contents/Frameworks/Alfred Framework.framework/Versions/A/Alfred Framework" -o fw.a64

# 2. 打补丁
python3 src/repatch_all.py framework fw.x64 fw_patched.x64

# 3. 合并 + 替换 + 重签
lipo -create fw_patched.x64 fw.a64 -o fw.fat
cp fw.fat "/Applications/Alfred.app/Contents/Frameworks/Alfred Framework.framework/Versions/A/Alfred Framework"
codesign --force --sign - "/Applications/Alfred.app/Contents/Frameworks/Alfred Framework.framework"
codesign --force --sign - "/Applications/Alfred.app"
```

Preferences 同理（`src/repatch_all.py prefs <slice> <out>`）。

### license 文件

路径：`~/Library/Application Support/Alfred/powerpack6.<序列号>.dat`

```
---- BEGIN ALFRED LICENSE ----
PPSG<base64>
---- END ALFRED LICENSE ----
```

前 4 字符是类型码（`PPSG` 单用户 / `PPFM` 家庭 / `PPFR` 朋友 / `PPCR` 企业），同时会被解析器丢弃。

base64 解码后的二进制格式（小端）：

| 字段 | 格式 |
|---|---|
| email | `u16` 长度 + UTF8（含 `@`） |
| licenseId | `u16` 长度 + UTF8（非空） |
| issue | `u8`（1-255） |
| source | `u8`（1-255） |
| macSerial | `u16` 长度 + UTF8（本机 `IOPlatformSerialNumber`） |
| signature | 剩余全部（非空） |

**三个坑**：

1. 解析前会删掉所有不属于 `[A-Za-z0-9_]` 的字符，所以 base64 不能含 `+` `/` `=` 填充
2. 过滤后还有 `substringFromIndex:4`，前 4 个字符无条件丢弃
3. Alfred 判定无效会删除该文件，记得 `chflags uchg` 保护

生成：`python3 src/mklic2.py`

---

## 汉化

### 为什么不能直接改字符串

试过，不行：

- `zh.lproj` 里只有一个 92 字节的 `InfoPlist.strings`，UI 文案全部硬编码在 `__cstring`
- `Localizable.strings` 数量为 0，`NSLocalizedString` 导入符号也是 0
- 原地替换受原字符串长度约束（地址被 `lea` 硬引用，缩短会让后续全部错位）
- **最致命**：控件用固定西文字体，中文渲染成方块

### 方案：launcher + 注入 dylib

```
Dock 点击
 └→ Contents/MacOS/Alfred（shell）
     └→ Alfred-launcher（C）
         ├─ setenv("DYLD_INSERT_LIBRARIES", ".../libzh.dylib")
         └→ execv(".../Alfred-real", argv)
             └→ constructor 里同步 swizzle
```

`install_name_tool` 不支持新增 `LC_LOAD_DYLIB`，所以用启动器。

### hook 矩阵

| 对象 | 方法 |
|---|---|
| `NSTextField` | `setStringValue:` / `setPlaceholderString:` / `setAttributedStringValue:` |
| `NSButton` | `setTitle:` / `setAttributedTitle:` |
| `NSMenuItem` / `NSCell` | `setTitle:` / `setStringValue:` |
| `NSWindow` / `NSViewController` | `setTitle:` |
| `NSTextView` | `setString:` |
| `NSString` | `drawAtPoint:withAttributes:` / `drawInRect:withAttributes:` |
| `NSAttributedString` | `drawAtPoint:` / `drawInRect:` |

**导航栏靠最后两行** —— 它不是控件，是 `drawRect` 里直接画的字符串。

两个关键点：

1. swizzle 必须在 `constructor` 里**同步**执行，放 `dispatch_async` 就晚了
2. 命中翻译时同步换字体为系统字体，否则中文出方块

### 用法

```bash
# 编译
clang -dynamiclib -fobjc-arc -framework Cocoa -o libzh.dylib src/localize.m
clang -O2 -o launcher src/launcher.c
codesign --force --sign - libzh.dylib
codesign --force --sign - launcher

APP="/Applications/Alfred.app"
cp libzh.dylib src/zhmap.plist "$APP/Contents/Resources/"
cp launcher "$APP/Contents/MacOS/Alfred-launcher"

# 主程序入口换成 shell
mv "$APP/Contents/MacOS/Alfred" "$APP/Contents/MacOS/Alfred-real"
cat > "$APP/Contents/MacOS/Alfred" <<'SH'
#!/bin/sh
exec "/Applications/Alfred.app/Contents/MacOS/Alfred-launcher" \
  "/Applications/Alfred.app/Contents/Resources/libzh.dylib" \
  "/Applications/Alfred.app/Contents/MacOS/Alfred-real" "$@"
SH
chmod +x "$APP/Contents/MacOS/Alfred"

# Preferences 同样处理，然后由内向外重签
codesign --force --deep --sign - "$APP/Contents/Preferences/Alfred Preferences.app"
codesign --force --sign - "$APP/Contents/MacOS/Alfred-real"
codesign --force --sign - "$APP/Contents/MacOS/Alfred-launcher"
codesign --force --sign - "$APP/Contents/Resources/libzh.dylib"
codesign --force --sign - "$APP"
```

### 词表

`src/zhmap.plist`，扁平字典，key = 英文原文，value = 中文。改完重启即生效，不用重编 dylib。

支持 `*` 结尾前缀匹配：

```xml
<key>You are using Alfred*</key><string>你正在使用 Alfred*</string>
```

注意中文省略号 `…` 和三个点 `...` 是不同字符，词表 key 必须和运行时字符串完全一致。

### 已知问题

各页面的**长描述句**仍是英文。它们不走 AppKit 控件方法也不走 `NSString` 绘制方法。试过 `CTLineCreateWithAttributedString` 做 interpose，导致界面卡死，已回退。

---

## 目录

```
src/
├── repatch_all.py    15 处补丁（framework / prefs）
├── mklic2.py         license 生成
├── localize.m        汉化 dylib 源码
├── launcher.c        启动器
└── zhmap.plist       词表（449 条）
```

## 注意

- 只打了 x86_64 slice，Apple Silicon 需自行补 arm64
- 自动更新会覆盖全部改动，Update 页记得关掉自动检查
- adhoc 签名后 `spctl` 会 rejected，本地 `open` 正常

## 免责

仅供技术研究与学习。请支持正版软件。所有操作请在自有设备上进行，请勿传播或用于商业用途。
