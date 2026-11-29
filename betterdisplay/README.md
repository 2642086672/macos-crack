# BetterDisplay 4.3.7 Pro 解锁

[BetterDisplay](https://github.com/waydabber/BetterDisplay) 的 Pro 功能解锁，6 处二进制补丁，纯脚本。

- **破解**：主程序 4 处 + Paddle 框架 2 处
- **平台**：macOS 13.x / Intel（x86_64）。Apple Silicon 需自行补 arm64 slice
- **幂等**：首次运行备份原始 App，之后每次从备份重建

---

## 一键使用

```bash
cd macos-crack/betterdisplay
./install.sh
```

```bash
./install.sh          # 打补丁
./install.sh --status # 查看当前状态
./revert.sh           # 还原官方原版
```

前提：已安装 BetterDisplay 4.3.7，未修改过。改过的先从官方 DMG 重装再跑。

---

## 破解原理

### 为什么拦截点不在 Paddle 里

BetterDisplay 用 Paddle 4.4.3 做授权。直觉上应该去破 Paddle 的 `-[PADProduct activated]`，但那样会失败：

`activated` 的实现是转发到一个 **C++ 控制器**的 vtable slot 11（`jmpq *0x58(%rcx)`），不是普通 ObjC 对象——用 `object_getClassName` 访问会直接崩。真正的校验在 C++ 层做 `MD5(常量串 + NSKeyedArchiver(license))` 与 `controller+0x18` 比对，而 license 数据存在 `~/Library/Application Support/BetterDisplay/762421.spadl` 里，是 480 字节的加密 blob，伪造不了。

即使把 `activated` 改成恒真并拦掉 `verifyActivationDetails`，App 的 Pro 状态也不会变。

### 真正的开关：CLI feature 判定链

App 处理 CLI 请求时，对每个 Pro 功能做 feature 名匹配。匹配成功就跳到同一段构造 `Pro required.` 错误的代码：

```
0x10032DC2E   jmp  0x100347EF1   (无条件)
0x10032E028   jne  0x100347EF1
0x10032E1AF   jne  0x100347EF1
0x10032E1BC   je   0x100347EF1
```

`0x100347EF1` 那段最后是 `xor ebx,ebx` + 返回 `"Pro required."` 字符串（Swift 内联 small string，长度 13 编码在 imm64 的高字节 `0xED` 里）。

**这 4 处全部改成 `nop`，Pro 命令就落到正常执行路径。** 这是整个破解的关键——功能层的锁在这里，不在授权框架里。

### 补丁清单

**主程序** (`Contents/MacOS/BetterDisplay`)，vaddr 是 x64 slice 内偏移：

| vaddr | 原字节 | 新字节 | 作用 |
|---|---|---|---|
| `0x10032DC2E` | `e9bea20100` | `90×5` | jmp → nop |
| `0x10032E028` | `0f85c39e0100` | `90×6` | jne → nop |
| `0x10032E1AF` | `0f853c9d0100` | `90×6` | jne → nop |
| `0x10032E1BC` | `0f842f9d0100` | `90×6` | je → nop |

**Paddle** (`Contents/Frameworks/Paddle.framework/Versions/A/Paddle`)：

| vaddr | 原字节 | 新字节 | 作用 |
|---|---|---|---|
| `0x0D2EE` | `554889` | `b001c3` | `-[PADProduct activated]` → `mov al,1; ret` |
| `0x0A9FB` | `55` | `c3` | `verifyActivationDetailsWithCompletion:` → `ret` |

第二处是防崩：`activated` 恒真后 App 会走"已激活"路径去校验激活详情，此时 `controller+0x10`/`+0x30` 是 nil，会在构造 `NSDictionary` 时抛 `NSInvalidArgumentException`。直接 `ret` 掉这个方法就不崩了。

---

## 验证

打完后用 [betterdisplaycli](https://github.com/waydabber/betterdisplaycli) 验证（App 需运行）：

```bash
CLI=./betterdisplaycli

# 这些原本报 "Failed. Pro required."，打补丁后执行成功
$CLI set -tagID=2 -protectResolution=on
$CLI set -tagID=2 -protectRefreshRate=on
$CLI set -tagID=2 -saveFavoriteMode=1
$CLI set -tagID=2 -favoriteMode=1
$CLI set -darkMode=on

# 返回真实 DDC 数据，证明功能真的在跑
$CLI get -tagID=2 -inputSourceList
# 1 - DisplayPort 1 [DDCController]
# 2 - DisplayPort 2 [DDCController]

$CLI get -darkMode
# on
```

`tagID` 用 `$CLI get -identifiers` 查自己的显示器。

---

## 已知限制

**`proAvailable` 仍返回 `off`**

这是个纯 UI 标志，不影响任何功能执行。试过三种方式都无法翻转：

| 方式 | 结果 |
|---|---|
| Paddle `activated` 恒真 + `verifyActivationDetails` 短路 | `proAvailable=off` |
| 运行时截获 Paddle delegate，手动调 `productActivated` | 调用成功无异常，`proAvailable=off` |
| KVC 写 `proAvailable` / `hasPro` / `needsPro` | `not key value coding-compliant` |

原因是 `BetterDisplay.Pro` 类的属性全是纯 Swift 的（`class_copyPropertyList` 和 `class_copyIvarList` 都返回 0），属性名只在 `__swift5_reflstr` 里留了痕迹（`proAvailable` / `_hasPro` / `needsPro` / `checkPro` / `_licensed`）。要改只能解析 Swift class metadata 的 vtable 拿到 getter，ObjC runtime 够不到。

**这只影响界面显示。** CLI 侧的所有 Pro 功能、菜单栏操作都正常。

---

## 附：2K 屏 HiDPI

跟破解没关系，但顺手记录——BetterDisplay 最有价值的 Pro 功能（自定义缩放）产物是一个系统级覆盖文件，**不依赖 App 是否解锁**：

```
/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<hex vendor>/
└── DisplayProductID-<hex product>
```

关键点：**文件名用十六进制**，不是十进制（`vendor 25001 → 61a9`，`product 10161 → 27b1`），写错了 macOS 静默忽略。配 `sudo defaults write /Library/Preferences/com.apple.windowserver DisplayResolutionEnabled -bool true`。

2560×1440 面板想跑 1920×1080 HiDPI，需要 `3840×2160` 渲染缓冲，`scale-resolutions` 里要同时写 8 字节基础条目和 16 字节 HiDPI 条目（带 `0x200000` 标记），只写 HiDPI 条目会被整组丢弃。

改完必须重启电脑——注销不够，WindowServer 是系统级进程，不随登录会话重启。
