# 红警2 + 尤里的复仇（Windows 游戏跑在 CrossOver/macOS）

把《命令与征服：红色警戒2》(1.006) 和资料片《尤里的复仇》(1.001) 装进 macOS 的 CrossOver 容器，界面换成官方繁体中文，双击 `~/Applications` 里的启动器直接玩。

Steam 上是官方版（约 $1.5，但得在容器里挂 Steam 客户端），这里走的是 archive.org 的**免安装整合包**：解压即玩、无 CD 检查、无安装器，最适合 Wine 这种「一个目录 = 一个游戏」的结构。

![红警2 中文主菜单](screenshots/ra2-menu-cn.jpg)

| 项 | 值 |
|---|---|
| 游戏包 | `command-conquer-red-alert-2-yuris-revenge-win-10-fixed-v-2-20221007T030043Z-001.zip`，1,545,802,419 B，MD5 `5288b67b3c6f385206c04e24d04d62c2` |
| 版本 | RA2 1.006 + YR 1.001（ENG 版 exe + 官方繁体中文文本） |
| 容器 | CrossOver 26.3，`winxp` 32 位模板，名 `RA2` |
| 渲染 | cnc-ddraw v7.1.0.0，`renderer=opengl`，窗口模式 1024×768 |
| 语言 | 官方繁体中文（只换 `language.mix` / `langmd.mix`，不动 exe） |
| 实测机 | Intel Mac（Iris Plus 645）+ macOS 13.7.8 + CrossOver 26.3 |

```bash
git clone https://github.com/2642086672/macos-crack.git
cd macos-crack/windows/ra2-yr

./install.sh                 # 建容器 → 下载校验 → 解包 → cnc-ddraw → 注册表 → 启动器
./install.sh --lang cht      # 顺手换官方繁中（多下 1.5 GiB 台湾版光盘镜像）
./install.sh --status        # 只看现状
./install.sh --remove        # 删容器 + 启动器
```

`install.sh` 可重入：已装好的步骤自动跳过，游戏包按 MD5 校验，重新跑不会二次污染。

---

## 卡在哪

### 一、`ddraw=native` 不设，cnc-ddraw 等于没装

游戏目录里放了 `ddraw.dll` 不代表 Wine 会加载它——Wine 默认用自带 ddraw。表现很迷惑：**游戏能跑、有声音，但整个画面被拉成全屏然后 1:1 画在左上角**。

```bash
wine --bottle RA2 reg add 'HKCU\Software\Wine\DllOverrides' /v ddraw /t REG_SZ /d native /f
```

### 二、别加 `[game/wine]` 这类"Wine 专属段"

cnc-ddraw 的源码里确实有「Wine 下优先匹配 `<exe名>/wine` 段」的逻辑，看起来很贴心，照着手册写 `[game/wine]`、`[gamemd/wine]` 之后实测**反而更糟**：窗口变成整块桌面大小，画面还是 1:1 缩在左上角。最后只用原生 `[ddraw]` 全局段，一切正常。

同理 `fullscreen=true`（独占或 `windowed=true` 的无边框全屏都一样）在 Wine 下**只撑窗口不缩放画面**。所以最终配置是**窗口模式**：

```ini
[ddraw]
renderer=opengl     ; macOS 上 direct3d9* / openglcore 都别用
windowed=true
fullscreen=false
maintas=true
adjmouse=true
maxfps=60
singlecpu=false     ; Wine 下强制 CPU0 反而卡
savesettings=0      ; 别让游戏回写窗口尺寸
```

要更大画面就改游戏内部分辨率（`RA2.INI` / `RA2MD.INI` 的 `[Video] ScreenWidth/ScreenHeight`），而不是指望窗口缩放。

### 三、中文只需要换两个文件

中文文本不在 exe 里，全在这两个 mix：

| 文件 | 内容 | 英文 | 繁中 |
|---|---|---|---|
| `language.mix` | 红警2 文本 | 53,116,040 | 52,905,640 |
| `langmd.mix` | 尤里文本 | 84,883,510 | 84,643,142 |

换成台湾版零售光盘里的同名文件，**1.006/1.001 的英文 exe 直接就能渲染中文**（字体在 mix 里，不需要换 exe、不需要重打破解）。

难点在光盘本身：archive.org 上的台湾版是 Alcohol 的 `.mdf`，**2352 字节/扇区的裸镜像，`hdiutil attach` 直接报"无法识别映像"**（头部是 `00 FF FF … 00` 的同步头，不是 ISO9660 的 16 个空扇区 + `CD001`）。`tools/iso9660_raw.py` 就是为这个写的：按 2352/16、2352/24、2048/0 三种布局试出正确的用户数据偏移，然后直接按扇区读目录，抽出 `INSTALL/GAME1.CAB`，再 `cabextract -F language.mix` 拿文件。全程不落盘转换，不用装 7z/bchunk。

### 四、开场动画每次都要等

`RA2.INI` / `RA2MD.INI` 的 `[Intro] Play=yes` 会让白宫那段每次重播（跳过键是 `Esc`）。`install.sh` 收尾会自动改成 `Play=no`。改完必须**完全退出游戏**再启动才生效。

---

## 复刻出来的东西

```
~/Library/Application Support/CrossOver/Bottles/RA2/
├── drive_c/Games/CNC-RA2/RA2/        # RA2 与 YR 共用一个目录（原版结构）
│   ├── ddraw.dll / ddraw.ini / Shaders/   # cnc-ddraw
│   ├── ddraw.aqrit.dll.bak           # 整合包自带的 aqrit helper，已备份
│   ├── language.mix / langmd.mix     # 当前语言
│   ├── language.mix.en / langmd.mix.en    # 英文原版备份
│   └── Maps/                         # 自加地图
└── system.reg 等

~/Applications/红色警戒2.app          # 双击启动（AppleScript 壳，不弹终端）
~/Applications/尤里的复仇.app
```

注册表（让游戏和以后的联机客户端认路径）：

```
HKLM\Software\Westwood\Red Alert 2      InstallPath / MapDir / SKU / Version=1.006
HKLM\Software\Westwood\Yuri's Revenge   InstallPath / MapDir / SKU / Version=1.001
HKCU\Software\Wine\DllOverrides         ddraw = native
```

## 验证

| 项目 | 结果 |
|---|---|
| RA2 启动 → 主菜单 | ✅ 版本 1.006，中文 |
| YR 启动 → 主菜单 | ✅ 版本 1.001，中文 |
| 遭遇战界面 / 地图名 | ✅ 中文（鄉村集、戰馬天堂、黃金之市…） |
| Bink 过场解码 | ✅ 正常播放 |
| 双击启动器 | ✅ 两个 `.app` 都能起窗口 |
| 实际打一局 / 声音 | ⚠️ 未验（画面、输入、中文已确认；Wine 音频走 CoreAudio） |
| 联机 CnCNet | ⚠️ 未做，`winxp` 容器装不了 .NET 4.8，要另建 `win10` 容器 |

![遭遇战界面](screenshots/ra2-skirmish-cn.jpg)
![尤里的复仇](screenshots/yr-menu-cn.jpg)

## 回滚

```bash
./install.sh --remove         # 删容器 + 启动器（下载缓存保留在 ~/Downloads/ra2-yr-src）
./lang-cn.sh --restore        # 只把语言还原成英文
```

## 文件清单

```
windows/ra2-yr/
├── install.sh               # 主流程：容器/下载/解包/cnc-ddraw/注册表/启动器
├── lang-cn.sh               # 语言：官方繁中（下光盘抽 CAB）/ --from 本地包 / --restore
├── tools/
│   ├── iso9660_raw.py       # 2352 字节裸 CD 镜像的 ISO9660 读取器（list/extract/cat）
│   └── tune_ddraw.py        # 把 cnc-ddraw 的 ddraw.ini 调成 Wine 下可用的值
└── screenshots/
```

## 说明

游戏本体和中文文本的版权都归 EA 所有，这里只记录**怎么把文件摆进容器才能跑**，不附带任何游戏文件。仓库里的脚本不含游戏数据，`lang-cn.sh` 也是按需从 Internet Archive 拉公开存档再抽取。