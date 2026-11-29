# 使用教程

从零开始把 Alfred 6.0.3 变成「功能全解锁 + 中文界面」，全程一条命令。

---

## 目录

- [1. 前置条件](#1-前置条件)
- [2. 三步搞定](#2-三步搞定)
- [3. 脚本到底做了什么](#3-脚本到底做了什么)
- [4. 参数说明](#4-参数说明)
- [5. 常见场景](#5-常见场景)
- [6. 怎么确认成功了](#6-怎么确认成功了)
- [7. 出问题怎么办](#7-出问题怎么办)
- [8. 卸载与还原](#8-卸载与还原)
- [9. 常见问题](#9-常见问题)

---

## 1. 前置条件

| 项 | 要求 | 怎么确认 |
|---|---|---|
| 系统 | macOS，**Intel 芯片** | 左上角  → 关于本机 → 处理器 |
| Alfred | **6.0.3**，已安装在 `/Applications` | `defaults read /Applications/Alfred.app/Contents/Info.plist CFBundleShortVersionString` |
| 状态 | **未修改过**（没手动改过二进制） | 不存在 `/Applications/Alfred.app/Contents/MacOS/Alfred-real` |
| 工具 | `git`、`python3`、`clang`、`codesign` | 见下方命令 |

检查工具是否齐全：

```bash
for c in git python3 clang codesign lipo; do
  command -v $c >/dev/null && echo "✓ $c" || echo "✗ $c 缺失"
done
```

> `clang` 来自 Xcode Command Line Tools。没装的话跑 `xcode-select --install`。
> 缺 `clang` 不会让脚本失败，只是会**跳过汉化**，只做破解。

**Apple Silicon（M1/M2/M3）不适用** —— 项目只编了 x86_64。真要跑得自己补 arm64 slice。

---

## 2. 三步搞定

```bash
# 1. 下载
git clone https://github.com/2642086672/macos-crack.git

# 2. 进目录
cd macos-crack/alfred6

# 3. 跑
./install.sh
```

就这样。中途 Alfred 会自动退出再重启，别慌。

**正常输出长这样**：

```
· 首次运行，备份原始 Alfred
✓ 备份到 /Users/you/.alfred6/backup/Alfred.app.orig
· 退出 Alfred
· 从备份还原
· 打 framework 补丁（13 处）
OK    0x0271330  _cached__CheckASig -> YES
OK    0x01482f3  _isChkMuid        -> YES
OK    0x014833e  _isChkVList       -> YES
OK    0x00691e2  license 验签失败跳转
OK    0x02574e9  公钥 SHA256 白名单
OK    0x0257790  UI 层验签失败跳转
OK    0x008fdcb  AlfredFeatureUniversalActions isPowerpack -> NO
...（共 13 处）
✓ framework 补丁完成
· 打 Preferences 补丁（2 处，Workflows 解锁）
OK    0x013c77  Workflows: frSg != aRan  -> 不跳
OK    0x013c80  Workflows: frSg != ppCk  -> 不跳
✓ Preferences 补丁完成
· 生成 license
✓ license: powerpack6.FVFCD12BL411.dat
· 编译汉化组件
✓ 汉化组件已部署
· 重签（由内向外）
✓ 签名有效
· 启动 Alfred

✓ 完成。打开「Alfred 偏好设置 → 功能」应能看到剪贴板历史、片段等功能页正常进入。
   界面应为中文（个别长句仍英文）。
   回滚：./install.sh --revert
```

看到最后的 `✓ 完成` 就成了。

---

## 3. 脚本到底做了什么

按顺序执行 8 步，任一步失败会立刻停下：

| 步骤 | 做什么 | 产物 |
|---|---|---|
| 1. 检查 | 版本是不是 6.0.3、工具齐不齐 | — |
| 2. 备份 | 首次运行时把原始 app 存起来 | `~/.alfred6/backup/Alfred.app.orig` |
| 3. 还原 | 从备份复制一份干净的到 `/Applications` | — |
| 4. 打 framework 补丁 | 13 处字节替换 | 功能页解锁 |
| 5. 打 Preferences 补丁 | 2 处字节替换 | Workflows 页解锁 |
| 6. 生成 license | 造一个能被解析的离线授权文件 | `~/Library/Application Support/Alfred/powerpack6.<序列号>.dat` |
| 7. 装汉化 | 编译 dylib + 启动器，替换程序入口 | 中文界面 |
| 8. 重签 + 启动 | 由内向外重新签名 | — |

**为什么每次都从备份重建**：这样重复跑不会叠加补丁、也不会因为上一次改坏了导致下一次失败。你要做的任何调整，改完脚本重跑一遍就是干净的。

---

## 4. 参数说明

```bash
./install.sh                  # 破解 + 汉化（默认）
./install.sh --no-localize    # 只破解，不装汉化
./install.sh --status         # 查看当前状态，不做任何修改
./install.sh --revert         # 恢复原始 Alfred
./install.sh --help           # 显示用法
```

### `--status`

不动任何文件，只报告状态：

```
版本:   6.0.3
备份:   有 (/Users/you/.alfred6/backup/Alfred.app.orig)
破解:   是
汉化:   是
补丁:   已应用
运行:   运行中
```

排查问题时第一个跑这个。

### `--no-localize`

只破解不汉化。适合：喜欢英文界面、或者机器上没装 `clang`。

之后想补汉化，直接跑 `./install.sh` 就行（不带参数）。

### `--revert`

把 `/Applications/Alfred.app` 换回备份里的原始版本。备份不会被删，随时还能再装。

---

## 5. 常见场景

### 5.1 我只想破解，不要中文

```bash
./install.sh --no-localize
```

### 5.2 Alfred 自动更新了，功能又锁上了

自动更新会整体替换 `/Applications/Alfred.app`，补丁和汉化全丢。

**先关掉自动更新**：偏好设置 → Update → 取消勾选「Automatically check for updates」。

然后重跑：

```bash
./install.sh
```

⚠️ 如果更新后版本**不再是 6.0.3**，补丁偏移可能对不上，脚本会在补丁阶段报 `原字节不匹配`。这时候别硬来，等仓库适配新版本。

### 5.3 换一台 Mac

新机器上：

```bash
# 1. 正常安装 Alfred 6.0.3
# 2. clone 并运行
git clone https://github.com/2642086672/macos-crack.git && cd macos-crack/alfred6 && ./install.sh
```

脚本会自动读新机器的序列号生成对应的 license 文件，不用手工改。

### 5.4 我手动改过 Alfred，脚本报「无法确定原始状态」

```bash
# 从官方 DMG 重装，然后再跑
rm -rf /Applications/Alfred.app
open ~/Downloads/Alfred_6.0.3_3225.dmg    # 拖 Alfred 到 Applications
./install.sh
```

### 5.5 想重复跑

可以，随便跑。每次都从备份重建，结果一致。

### 5.6 汉化词表想自己改

词表在 `/Applications/Alfred.app/Contents/Resources/zhmap.plist`，改完**重启 Alfred 就生效**，不用重编。

但注意：重跑 `./install.sh` 会从仓库的 `src/zhmap.plist` 覆盖回去。想长期保留，改仓库里那份再重跑。

---

## 6. 怎么确认成功了

### 方法一：看状态

```bash
./install.sh --status
```

期望：

```
破解:   是
汉化:   是
补丁:   已应用
```

### 方法二：看功能页

打开 **Alfred 偏好设置 → 功能**，依次点这些：

- 剪贴板历史 → 应该看到 `Keep Plain Text` / `Viewer Hotkey` 等设置项
- 联系人、音乐、1Password、终端、片段 → 同理

**不应该**再出现「此功能需要增强包」的占位页。

再点左侧的 **工作流**，应该能看到「入门指南 / 新建工作流 / 从模板创建工作流」那一栏。

### 方法三：看界面语言

导航栏应该是中文：常规 / 功能 / 工作流 / 外观 / 遥控 / 高级 / 增强包 / 使用统计 / 帮助 / 更新。

### 方法四：看日志

```bash
log show --last 2m --predicate 'process == "Alfred"' 2>/dev/null | grep '\[zh\]'
```

期望有一行：

```
[zh] loaded 449 entries from /Applications/Alfred.app/Contents/Resources/zhmap.plist
```

有这行说明汉化 dylib 加载成功了。

---

## 7. 出问题怎么办

| 现象 | 原因 | 解决 |
|---|---|---|
| `./install.sh` 只打印用法 | 老版本的 bug（已修） | `git pull` 更新到最新 |
| `✗ 找不到 /Applications/Alfred.app` | 没装 Alfred | 先装 6.0.3 |
| `✗ 当前 Alfred 已是修改版` | 之前手动改过 | 从官方 DMG 重装后重跑 |
| 补丁阶段 `原字节不匹配` | 版本不是 6.0.3 | 装回 6.0.3，或等仓库适配 |
| `✗ 汉化 dylib 编译失败` | 缺 clang | `xcode-select --install`，或先用 `--no-localize` |
| `! 签名校验未通过` | adhoc 签名的正常现象 | 忽略，能启动就行 |
| Alfred 起不来 | 签名或文件权限 | 跑 `--revert` 恢复，再重试 |
| 界面全英文 | 汉化没加载 | 检查 `--status` 的「汉化」是不是「是」 |
| 中文显示成方块 | 字体替换没生效 | 重跑脚本；仍不行就反馈 |
| 功能页还是提示需要增强包 | 补丁没打全 | `--status` 看「补丁」，重新跑一次 |
| license 文件过一会儿消失 | 被 Alfred 判定无效后删了 | 脚本已加 `chflags uchg` 保护，重跑即可 |

**万能恢复**：

```bash
./install.sh --revert     # 回到原版
./install.sh              # 重新装一次
```

---

## 8. 卸载与还原

### 恢复原始 Alfred（保留备份）

```bash
./install.sh --revert
```

### 彻底清理（连备份一起删）

```bash
./install.sh --revert
rm -rf ~/.alfred6
```

`~/.alfred6/` 里只有备份的原始 app，删了之后想再装就得重新从 DMG 备份。

---

## 9. 常见问题

**Q：会不会影响 Alfred 的正常使用？**

不会。改的是授权判定和界面文本，功能逻辑没动。剪贴板、工作流、片段这些照常用。

**Q：能用多久？**

直到 Alfred 自动更新为止。关掉自动更新就一直能用。

**Q：Apple Silicon 能用吗？**

不能。项目只编了 x86_64。要支持得补 arm64 的补丁和重新编译组件。

**Q：为什么 Powerpack 设置页还显示「激活」输入框？**

那是展示层，需要官方 RSA 私钥才能过。绕过的代价大于收益，功能不受影响，忽略即可。

**Q：为什么有些说明文字还是英文？**

部分长句走的是 SwiftUI/CoreText 渲染路径，不在当前 hook 范围内。详见仓库 README 的「已知问题」。

**Q：安全吗？**

脚本只做三件事：改二进制字节、生成一个本地 license 文件、编译两个小 dylib。没有联网行为，不收集任何信息。全部源码都在 `src/` 里，可以直接读。

---

有问题欢迎提 Issue。
