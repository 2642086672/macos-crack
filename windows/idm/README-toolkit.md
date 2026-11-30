# IDM 解锁工具包

一套解除 Internet Download Manager 30 天试用限制、阻断授权校验与自动更新的本地工具集：七个可独立运行的模块 + 一个交互式总控菜单。

所有改动都落在本机——注册表、hosts、Windows 防火墙、计划任务、以及 `IDMan.exe` 自身。没有联网组件，也不常驻后台（除非你主动注册每月重置任务）。每个动作都能单独撤销。

---

## 目录结构

```
idm-unlock/
├── idm-unlock.ps1          总控菜单
├── README.md               本文档
├── .gitignore
├── tools/
│   ├── idm_patcher.py      PE 特征定位与二进制补丁
│   ├── trial_reset.ps1     试用计数回退
│   ├── find_writes.ps1     写入点扫描（快照对比，交互式）
│   ├── netblock.ps1        hosts 管理
│   ├── firewall.ps1        防火墙出站规则
│   ├── disable_update.ps1  关闭自动更新
│   └── register_task.ps1   每月自动重置的计划任务
├── docs/
│   └── auth-mechanism.md   授权机制分析报告
├── backup/                 自动生成的备份（.gitignore 已忽略）
└── idm-unlock.log          操作日志
```

---

## 三条技术路径对比

| 维度 | 试用重置 | 序列号 + hosts | 二进制补丁 |
|---|---|---|---|
| 作用对象 | HKCU 注册表、CLSID 项、AppData 缓存 | `hosts`、防火墙出站规则 | `IDMan.exe` 代码段 |
| 原理 | 让 IDM 认为 30 天试用重新开始 | 让授权校验请求发不出去，本地判定放行 | 改掉校验分支的条件跳转 |
| 生效速度 | 重启 IDM 即生效 | `ipconfig /flushdns` 后立即生效 | 需先完全退出 IDM（含托盘） |
| 持久性 | 30 天后需重跑，可用计划任务自动化 | 高，除非手动清理 hosts | 高，除非程序被更新覆盖 |
| 回滚方式 | `backup\reg-*.reg` 重新导入 | 删掉 hosts 标记块 + 删 `IDM-BLOCK-*` 规则 | `--restore` 取最近一份 `.bak` |
| 主要风险 | 新版本新增写入点，需重新扫描 | 误伤 CDN 域名会拖慢下载 | 版本更新后特征偏移，匹配数变 0 |
| 推荐组合 | 应急 | 与补丁叠加最稳 | 长效方案，必须先关更新 |

三条路径互不冲突，可以叠加。菜单 `6) 全部执行` 就是按 试用重置 → hosts → 防火墙 → 关更新 → 补丁 的顺序串跑。

---

## 环境要求

- Windows 10 / 11 x64。Windows 7 未验证。
- Windows PowerShell 5.1 或 7+。总控脚本刻意避开 `??`、`?:`、`&&`、`||`，5.1 直接可跑。
- 注册表、hosts、防火墙、计划任务、`Program Files` 写入均需**管理员**。
- `idm_patcher.py` 需要 Python 3.8+（`py -3` 或 `python` 在 PATH 中）。
- 执行前从托盘彻底退出 IDM，否则文件被占用，补丁写入必定失败。

---

## 快速上手

**第一步：以管理员身份开 PowerShell**

```powershell
Start-Process powershell -Verb RunAs
```

**第二步：进目录，解除当前进程的执行策略限制**

```powershell
cd D:\idm-unlock
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

**第三步：启动总控**

```powershell
.\idm-unlock.ps1
```

按 `6` 走全部流程，或按编号单项执行。每步结束回车回主菜单，`0` 退出。

---

## 各模块独立用法

总控只是壳，模块都能脱离菜单单跑。**独立调用同样要管理员 PowerShell。**

### idm-unlock.ps1 —— 总控菜单

```powershell
.\idm-unlock.ps1                       # 交互模式
.\idm-unlock.ps1 -NoPause              # 执行完不等待回车，便于批处理
.\idm-unlock.ps1 -Root D:\idm-unlock   # 显式指定根目录
```

菜单项：`1` 重置试用、`2` 改 hosts、`3` 加防火墙规则、`4` 关自动更新、`5` 分析 PE 并打补丁、`6` 全部执行、`7` 回滚全部、`0` 退出。

启动时自动做三件事：检测管理员权限、探测 `IDMan.exe` 路径（注册表卸载项 + 常见安装目录）、列出缺失模块。缺哪个模块，对应菜单项执行时提示“该模块未生成”，不中断其它功能。

管理员检测在进入动作前做，不是启动时一刀切。菜单 `5` 的补丁流程分两段：先 `--scan-only` 列出候选（序号、置信度、RVA、原字节），你选序号后才 `--apply` 落盘。这是刻意的，盲打补丁写错偏移会让程序直接起不来。

### find_writes.ps1 —— 写入点扫描

时间切片对比法：先导出 `HKCU\Software` 全量快照 A，让你正常用几分钟 IDM，再导出快照 B，diff 出新增/变化的注册表写入点。用于在 IDM 升级后重新定位试用状态的落点，结果可人工筛进 `trial_reset.ps1`。

```powershell
.\tools\find_writes.ps1              # 引导式，A→用 IDM→B，一路回车
.\tools\find_writes.ps1 -Mode A      # 只做第一次快照
.\tools\find_writes.ps1 -Mode B      # 只做第二次快照并出报告
.\tools\find_writes.ps1 -OutDir D:\idm-unlock\backup
```

交互式脚本，会停下来等你操作 IDM，所以总控菜单不调用它，需要时单独跑。

### trial_reset.ps1 —— 试用重置

不做硬编码 CLSID 列表，而是遍历 `HKCU\Software\Classes\CLSID` 全部子键，按 `DefaultIcon` / `InprocServer32` / `LocalServer32` 指向 `IDMan.exe` 或含 `DownloadManager`、`IDM` 字符串来判定 IDM 组件，命中即删除；再清 `DownloadManager` 主键下的试用值（`tvf`、`rad`、`Serial`、`LastCheckTS` 等），并清空 `%APPDATA%\IDM`、`%LOCALAPPDATA%\IDM` 缓存。删除前把整棵注册表分支导出为 `backup\reg-<时间戳>-<名称>.reg`。

```powershell
.\tools\trial_reset.ps1 -WhatIf              # 只预览，不动任何键
.\tools\trial_reset.ps1                      # 执行重置（结束时会拉起 IDM）
.\tools\trial_reset.ps1 -NoLaunch            # 执行重置但不自动启动 IDM
.\tools\trial_reset.ps1 -BackupDir D:\bak    # 自定义备份目录
```

回滚 = 把 `backup\reg-*.reg` 按时间正序 `reg import` 回去，菜单 `7` 已封装。

### netblock.ps1 —— hosts 管理

在系统 hosts 写入一个带标记的块，把授权校验域名与更新域名指向 `127.0.0.1`。只动标记块内的行，用户自己的条目一行不碰。写入前备份到 `backup\hosts-<时间戳>`，保持 ANSI 编码避免 BOM 破坏解析。

```powershell
.\tools\netblock.ps1 -Action add      # 写入屏蔽条目
.\tools\netblock.ps1 -Action remove   # 仅删除标记块
.\tools\netblock.ps1 -Action list     # 查看当前屏蔽项（默认）
.\tools\netblock.ps1 -Action add -HostsPath D:\test\hosts
ipconfig /flushdns                    # 改完必须刷新缓存
```

### firewall.ps1 —— 防火墙规则

比 hosts 更硬：按程序路径为 `IDMan.exe`、`IDMIntegrator64.exe`、`IDMIntegrator.exe` 建出站阻断规则，规则名统一 `IDM-BLOCK-` 前缀，重复执行会先删旧规则再建，幂等。

**注意副作用**：IDM 的下载引擎就是 `IDMan.exe` 本身，浏览器只负责把 URL 交给它。所以按程序阻断出站 = **IDM 整进程离线，连实际下载一起断**，不是只挡授权校验。只有在你接受「IDM 完全离线」或需要双保险时才用这个模块；要「只挡授权与更新、保留正常下载」，用 hosts 域名封锁。

```powershell
.\tools\firewall.ps1 -Action add
.\tools\firewall.ps1 -Action add -WhatIf       # 预览将建哪些规则
.\tools\firewall.ps1 -Action remove
.\tools\firewall.ps1 -Action list
Get-NetFirewallRule -DisplayName 'IDM-BLOCK-*' | Select DisplayName,Enabled,Direction
```

### disable_update.ps1 —— 关闭自动更新

写 IDM 更新策略注册表项，停用更新检查计划任务。不打这一步，补丁撑不过一次自动更新。

```powershell
.\tools\disable_update.ps1 -Action list      # 只看当前状态
.\tools\disable_update.ps1 -Action disable   # 关闭
.\tools\disable_update.ps1 -Action disable -WhatIf
.\tools\disable_update.ps1 -Action restore   # 恢复
```

### register_task.ps1 —— 每月自动重置

注册计划任务 `IDM-TrialReset`，每月 1 号 03:00 以当前用户身份（不是 SYSTEM，因为清的是 HKCU）跑一次 `trial_reset.ps1`，`RunLevel Highest`，窗口隐藏，错过则补跑。

```powershell
.\tools\register_task.ps1                 # 注册，默认 03:00
.\tools\register_task.ps1 -Time 04:30     # 改时间
.\tools\register_task.ps1 -Remove         # 卸载
Get-ScheduledTask -TaskName 'IDM-TrialReset'
```

### idm_patcher.py —— PE 补丁

字符串/特征定位授权校验判断点，回溯分支，给出候选补丁（改条件跳转或改返回值）。默认**只扫描不写入**，必须显式 `--apply` 才落盘；写入前把原文件备份成 `IDMan.exe.<时间戳>.bak`，写后重算 PE 校验和。

```powershell
python tools\idm_patcher.py --exe "C:\Program Files (x86)\Internet Download Manager\IDMan.exe" --scan-only -v
python tools\idm_patcher.py --exe "...\IDMan.exe" --list-strings
python tools\idm_patcher.py --exe "...\IDMan.exe" --apply 1
python tools\idm_patcher.py --exe "...\IDMan.exe" --apply 1,3 --variant a
python tools\idm_patcher.py --exe "...\IDMan.exe" --restore
python tools\idm_patcher.py --exe "...\IDMan.exe" --restore "C:\...\IDMan.exe.20261130-101500.bak"
```

`--scan-only` 输出：PE 头、节表、节熵、特征匹配到的 RVA 与文件偏移、回溯到的比较指令、候选序号与置信度。**先看扫描结果再 apply** 是硬规矩。

---

## 调用约定

总控调用各模块时按下面这张表传参，与各脚本自身的 `param()` 完全一致。

| 模块 | 总控传入 |
|---|---|
| `find_writes.ps1` | 不调用（交互式，需人工介入） |
| `trial_reset.ps1` | `-NoLaunch` |
| `netblock.ps1` | `-Action add` / `-Action remove` |
| `firewall.ps1` | `-Action add` / `-Action remove` |
| `disable_update.ps1` | `-Action disable` / `-Action restore` |
| `register_task.ps1` | `-Time 03:00` / `-Remove` |
| `idm_patcher.py` | `--exe <路径> --scan-only -v` / `--exe <路径> --apply <序号>` / `--restore` |

`*.ps1` 若因接口变动抛参数绑定异常，总控捕获后降级为无参调用并在日志留 `WARN`；`*.py` 不做降级，退出码非零直接判失败，避免“参数写错被静默吞掉”。

自己加模块：丢进 `tools\`、实现上表开关，菜单即可驱动。

---

## 回滚方法

**单模块回滚**

```powershell
.\tools\register_task.ps1 -Remove
.\tools\disable_update.ps1 -Action restore
.\tools\firewall.ps1 -Action remove
.\tools\netblock.ps1 -Action remove
python tools\idm_patcher.py --exe "...\IDMan.exe" --restore
reg import D:\idm-unlock\backup\reg-20261130-101500-XXX.reg
ipconfig /flushdns
```

**一键回滚**：菜单按 `7`，依次撤销计划任务、更新策略、防火墙规则、hosts、导入 `backup\reg-*.reg` 恢复被删注册表分支、`--restore` 还原 `IDMan.exe`。

**手工兜底**：`backup\` 存 `reg-*.reg`、`hosts-<时间戳>`；`IDMan.exe.<时间戳>.bak` 就在程序目录。直接复制覆盖/双击导入即可。

回滚后重启 IDM，看“关于”页授权状态确认改动已撤销。注意：`trial_reset` 删掉的 AppData 缓存不做文件级还原，只还原注册表。

---

## 常见问题

**Q1：重置后仍显示“试用已过期”怎么办？**

按序查三项。一是 IDM 没真退出——托盘退出后任务管理器里可能还有 `IDMan.exe` 残留，结束进程再启动（菜单 1 已自动做这一步）。二是新版本把试用状态换了落点，`trial_reset.ps1 -WhatIf` 看它实际要删哪些键，再用 `find_writes.ps1` 做一次快照对比，把新增键补进清除清单。三是残留缓存，清 `%APPDATA%\IDM` 下的 `*.ddl` 注册文件（先整目录备份），重启 IDM 会重走首次启动。

**Q2：补丁被自动更新覆盖了怎么办？**

最常见的失效方式。先菜单 `4` 关更新（`disable_update.ps1 -Action disable`），再菜单 `5` 重打。判断是否被覆盖：看 `IDMan.exe` 版本号或修改时间是否变了。覆盖后旧偏移必然失效，必须重跑 `--scan-only` 确认新版本特征还匹配——匹配数为 0 就是特征库没覆盖这个版本，别硬写，写错偏移程序直接起不来。

**Q3：下载变慢、部分站点下不动怎么排查？**

多半是 hosts 或防火墙误伤。先 `netblock.ps1 -Action list` 看清单，确认没把 CDN/视频站域名一起指到 `127.0.0.1`；再临时 `firewall.ps1 -Action remove` 测速，恢复即说明规则范围过宽（规则按进程阻断，一般不会误伤，除非把浏览器进程加进去了）。另外 IDM 多线程分段对某些服务器本就不友好，连接数从 32 降到 8 再试，能区分是网络问题还是规则问题。

**Q4：hosts 写入失败怎么办？**

四种情况。一是没管理员权限，写直接被拒。二是文件被安全软件实时防护锁定，加白名单或临时关闭。三是属性问题，`attrib -r -s -h C:\Windows\System32\drivers\etc\hosts` 去掉只读/系统/隐藏再写。四是编码问题，hosts 必须是 ANSI 或带 BOM 的 UTF-8，用记事本另存 UTF-8 可能引入 BOM 导致解析异常，改回 ANSI。写完 `ipconfig /flushdns`，用 `ping <屏蔽域名>` 看是否解析到 `127.0.0.1` 验证。

**Q5：杀软报毒、补丁写不进去？**

`idm_patcher.py` 改的是已签名程序的代码段，写入瞬间会被实时防护拦。把 `IDMan.exe` 所在目录与 `tools\` 加排除，或临时关实时防护再打。补丁后文件签名失效，部分版本启动会弹“文件已损坏”，属预期现象，`--restore` 即可回退。

**Q6：怎么确认补丁真的生效？**

打完重跑 `--scan-only`，看目标偏移处字节是否已是补丁值；再启动 IDM 看“关于”页授权状态与实际下载是否受限。字节对 + 行为对才算成功，只看字节不改行为等于没验证。

---

## 文件清单

| 文件 | 类型 | 作用 | 需要管理员 | 可回滚 |
|---|---|---|---|---|
| `idm-unlock.ps1` | 入口 | 交互菜单、环境检测、模块调度 | 部分功能 | — |
| `tools/idm_patcher.py` | 补丁 | PE 特征定位、代码段改写、`.bak` 备份还原 | 是 | 是 |
| `tools/trial_reset.ps1` | 重置 | 特征匹配清理 CLSID、回退试用计数、清 AppData 缓存 | 是 | 部分（注册表可还原） |
| `tools/find_writes.ps1` | 辅助 | 注册表快照对比，定位新增写入点 | 否 | 无需 |
| `tools/netblock.ps1` | 网络 | hosts 标记块，屏蔽授权/更新域名 | 是 | 是 |
| `tools/firewall.ps1` | 网络 | `IDM-BLOCK-*` 出站阻断规则 | 是 | 是 |
| `tools/disable_update.ps1` | 策略 | 关闭/恢复自动更新 | 是 | 是 |
| `tools/register_task.ps1` | 自动化 | 每月 1 号自动重置试用 | 是 | 是 |
| `docs/auth-mechanism.md` | 文档 | 授权机制逆向分析 | 否 | — |

---

## 日志与排错

每次运行往 `idm-unlock.log` 追加带时间戳的记录，格式 `时间 [级别] 内容`，级别 `TITLE / STEP / OK / WARN / ERROR`。动作失败先看日志末尾几行，再对照 FAQ 定位。

调单个模块时直接单跑，别经菜单，输出更干净。补丁类问题一定先 `--scan-only`，看清匹配数和字节表再决定是否 `--apply`。
