# macOS + Windows 破解合集

我自己动手逆向 + 打补丁的软件合集。每个项目都是**纯脚本、可复现、带回滚**——不依赖别人的破解包，改了什么、改成什么，全部写在文档里。

仓库名带 `macos` 是历史原因（早期只放 macOS 项目），现在 Windows 项目在 [`windows/`](windows/) 下。

| 软件 | 平台 | 版本 | 破解内容 | 状态 |
|---|---|---|---|---|
| [Alfred 6](alfred6/) | macOS | 6.0.3 (3225) | 15 处二进制补丁解锁 Powerpack 全部功能页 + 运行时注入汉化 | ✅ 完整 |
| [BetterDisplay](betterdisplay/) | macOS | 4.3.7 | 6 处补丁解锁 Pro（主程序 4 处 CLI 拦截 + Paddle 2 处授权） | ✅ 功能可用 |
| [IDM](windows/idm/) | Windows | 6.43 b19 | 三条路径按版本分流：试用重置 / hosts 封锁 / 二进制补丁（含 1 处已验证补丁点） | ⚠️ 补丁已应用，过期场景待验 |
| [红警2 + 尤里的复仇](windows/ra2-yr/) | Windows（CrossOver） | RA2 1.006 / YR 1.001 | 免安装整合包装进 CrossOver 容器，cnc-ddraw 走 OpenGL，官方繁体中文只换两个 mix | ✅ 可玩 |

---

## [Alfred 6](alfred6/)

Alfred 的 Powerpack 是三层串行校验，只破一层没用：`CheckASig` 授权链 → 每个功能页的 `isPowerpack` → Preferences 里的 `frSg == aRan && ppCk` 防篡改双判断。第三层的 `ppCk` 只在 RSA 验签成功的路径上赋值，伪造 license 过不去，必须直接改判定。

15 处补丁（framework 13 + Preferences 2）打完之后，再叠一层注入 dylib 做中文界面，449 条词表。

```bash
git clone https://github.com/2642086672/macos-crack.git
cd macos-crack/alfred6
./install.sh
```

支持 `--no-localize`（只破解不汉化）、`--status`、`--revert`。首次运行会把原始 App 备份到 `~/.alfred6/backup/`，之后每次从备份重建，幂等。

📖 [详细教程](alfred6/USAGE.md)

---

## [BetterDisplay](betterdisplay/)

BetterDisplay 的 Pro 解锁卡在一个反直觉的地方：作者用 [Paddle](https://paddle.com) 做授权，但真正的拦截点不在 Paddle 里，而在 App 自己处理 CLI 请求时的一条 feature 判定链上——4 个跳转全部指向同一段 `Pro required.` 错误构造代码。

把 4 处跳转全部 `nop` 掉，Pro 命令就能执行；再补掉 Paddle 的 `activated` 与 `verifyActivationDetails`，避免授权框架的 nil 崩溃。

```bash
cd macos-crack/betterdisplay
./install.sh      # 打补丁
./revert.sh       # 还原官方原版
```

验证过的 Pro 功能：`protectResolution`、`protectRefreshRate`、`protectHDR`、`saveFavoriteMode` / `favoriteMode`、`darkMode`、`inputSourceList`（返回真实 DDC 数据）、`gpuDithering`。

**已知限制**：CLI 的 `proAvailable` 仍返回 `off`。这个标志不受 Paddle 的 `activated` 控制（改 `activated`、手动触发 `productActivated` 回调、KVC 写属性三种方式都试过，全部无效），它是纯 Swift 属性，存在 class metadata 的 vtable 里，ObjC runtime 够不到。功能本身不受影响，但界面上「专业版」面板可能仍显示未激活。

📖 [详细说明](betterdisplay/README.md)

---

## [IDM 6.43](windows/idm/) （Windows）

Internet Download Manager 的破解，三条路径按版本分流——因为 **6.43 build 11 之后，老的「删注册表重置试用」彻底失效**：

| 版本 | 试用重置 | hosts 封锁 | 二进制补丁 |
|---|---|---|---|
| 6.42 及以前 | ✅ 有效 | ✅ 有效 | 可用 |
| 6.43 b ≤ 10 | ⚠️ 大概率有效 | ⚠️ 检测加强 | 可用 |
| 6.43 b ≥ 11 | ❌ 无 Serial 即弹注册框 | ⚠️ 只降频 | ✅ 唯一可行 |

卡点有两个：

一是 **6.43 b11 的反向陷阱**——这个版本起，注册表里没有 `Serial` 值就直接弹注册对话框（资源 ID 138），连试用都不给。老的「删干净」玩法会把它打成「有安装记录但完全未注册」，比不动更糟。脚本遇到这种组合会**主动中止，一个字节都不删**。

二是 **联网校验参与判定**。6.43 b19 的过期判定链里有一条 `cmp [esi+0x33C8], 0x80090318`，`0x80090318` 是 SChannel 的 `SEC_E_*` 错误码——说明联网校验的结果码直接参与过期判断。这解释了为什么在 6.43 上屏蔽 hosts 时好时坏：连接被黑洞后返回的是另一种错误码，反而更容易走进 EXPIRED 分支。

```powershell
git clone https://github.com/2642086672/macos-crack.git
cd macos-crack\windows\idm

.\install.ps1                  # 自动探测版本并走对应路径
.\install.ps1 -Mode status     # 只看状态
.\revert.ps1                   # 全部还原
```

已应用 1 处补丁（`0F 85 E3 01 00 00` → `90 90 90 90 90 90`），工具自动截断签名块并重算 Checksum，IDM 正常启动。**过期场景未验证**——测试机还在 30 天试用期内，界面无差别。

顺带记一个工具层的坑：定位工具早期在 `.text` 的 3.7% 处就停止反汇编了（capstone 遇到无法解码的字节会结束整个迭代），修好覆盖率达到 100% 之后，命中引用从 1 处变成 24 处，候选从 1 个变成 5 个。**盲区里找判定点，找到的都不作数。**

📖 [详细说明](windows/idm/README.md)

---

---

## [红警2 + 尤里的复仇](windows/ra2-yr/)

不是破解（本来就没 DRM），是把 2000/2001 年的 Westwood 老游戏塞进 CrossOver 的**踩坑记录**。三个非直觉的点：

- **`ddraw=native` 不设，cnc-ddraw 等于没装**——游戏跑得起来、有声音，但整个画面被拉成全屏再 1:1 画在左上角，非常迷惑；
- **别照着源码写 `[game/wine]` 这种 Wine 专属段**，实测加上之后更糟；`fullscreen=true` 在 Wine 下也只撑窗口不缩放，最终只能走窗口模式；
- **中文只换 `language.mix` / `langmd.mix` 两个文件**，1.006/1.001 的英文 exe 直接就能渲染中文（字体在 mix 里）。麻烦处是台湾版光盘是 **2352 字节/扇区的裸 `.mdf`，`hdiutil` 认不出来**，所以写了个 `iso9660_raw.py` 直接按扇区读目录、抽 `GAME1.CAB`，再 `cabextract` 取语言文件。

```bash
cd macos-crack/windows/ra2-yr
./install.sh                 # 建容器 → 下载校验 → 解包 → cnc-ddraw → 注册表 → 启动器
./install.sh --lang cht      # 顺手换官方繁中
./install.sh --status        # 只看现状
./lang-cn.sh --restore       # 语言还原英文
```

结果：`~/Applications` 里两个 `.app`，双击进中文主菜单（版本 1.006 / 1.001），地图丢 `Maps/` 就能在遭遇战里选到。

📖 [详细说明](windows/ra2-yr/README.md)

## 通用前提

**macOS**

- 所有脚本都假设软件装在 `/Applications`，且是**未修改过的官方版本**
- 改过的手动版本先重装官方包再跑脚本，否则备份进去的是坏样本
- 脚本会做 ad-hoc 重签，`spctl` 校验会变 rejected，但本地双击/`open` 正常运行
- 每个项目都把原始 App 备份在 `~/.<name>-crack/backup/`，`--revert` / `revert.sh` 随时还原

**Windows**

- 需要 PowerShell 5.1+，hosts 与防火墙操作需要管理员权限
- 只对**未修改过的官方安装包**有效，装到非默认盘也能自动识别（读 `HKCU\Software\DownloadManager\ExePath`）
- 二进制补丁会让 Authenticode 签名失效，工具会自动截断签名块 + 重算 Checksum，本地运行不受影响
- IDM 自动更新会覆盖补丁，打完用 `tools/disable_update.ps1` 关掉

## 说明

这些是我自己机器上的学习记录，逆向过程、补丁位置、验证方法都写在各个 README 里。请支持正版——如果你长期使用某个软件，买一份授权。
