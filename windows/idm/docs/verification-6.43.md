# IDM 6.43 阻断有效性验证步骤

> **⚠ 状态声明（务必先读）**
> 本文件是**交给用户的验证工具/方法论，不是我们已得出的结论**。
> 团队**手中没有 6.43 样本，本文所有关于"6.43 可能把判定前移到本地"的判断均属推论
> （对应 auth-mechanism.md v1.1 附录 B-3），未经实机验证**。
> 请把本文当作"如何亲手测出结论"的操作手册，切勿读成"6.43 已被证实如何"。
>
> 目的：判定「hosts / 防火墙阻断」在目标版本上到底挡不挡得住授权弹窗，并区分
> **「服务端判定」** 与 **「本地判定」** 两种失效模式。
> 适用对象：Windows 上的 Internet Download Manager 6.43（亦可回测 6.38–6.42 作对照）。
> 配套脚本：`D:\idm-unlock\tools\netblock.ps1`、`firewall.ps1`。
> 依据：`docs/auth-mechanism.md` **v1.1** —— 3.3 / 5.3 / 附录 B-3 / B-11 / B-12。
> （注意：引用请用 v1.1；v1.0 的 3.2 节含防火墙错误，已修订，勿再引 v1.0 旧节。）

---

## 0. 这份验证要回答的唯一问题

阻断只是砍掉「IDM 与服务端通话」这一条路。它**不可能**改变本地已经发生的判定。
所以验证的核心不是"弹不弹窗"，而是：

> **弹窗发生时，IDMan.exe 到底有没有向真实外部地址发起连接？**

- 弹窗 **伴随** 外部连接被切断而消失 → 弹窗由服务端驱动，阻断有效（6.38–6.42 模式）。
- 弹窗发生时 **完全没有** 外部连接（或只有对 0.0.0.0 / 127.0.0.1 的失败尝试）→
  判定已前移到本地，阻断无能为力（6.43 的 B-3 假设成立）。

下面所有步骤都是为了让这两个状态能被**肉眼区分**。

---

## 1. 前置条件

### 1.1 工具

| 工具 | 用途 | 获取 |
|---|---|---|
| Process Monitor (ProcMon) | 抓 IDMan.exe 的 TCP Connect / UDP Send | Sysinternals 官方 |
| 本仓库 `netblock.ps1` / `firewall.ps1` | 施加 / 撤销阻断 | `D:\idm-unlock\tools\` |
| 管理员 PowerShell | hosts 与防火墙都要提权 | 右键"以管理员身份运行" |
| 秒表 / 计时 | 记录弹窗出现时间（更新定时器约 225s 一轮） | — |

### 1.2 读版本与 build 号（决定你在测哪一代的判定逻辑）

两种方式，任选其一，**必须记录确切 build**（例：`6.43 build 19`）：

```powershell
# 方式一：文件版本
(Get-Item "$env:ProgramFiles(x86)\Internet Download Manager\IDMan.exe").VersionInfo |
    Format-List FileVersion,ProductVersion

# 方式二（更准，含 build）：打开 IDM → 菜单 Help → About，抄下完整版本串
```

> build 号很关键：6.43 **build 11.3 起**新增"注册表无 `Serial` 即弹注册框"（资源 ID 138）。
> b10 与 b11+ 的结论不能互相套用。

### 1.3 起始状态确认（三样都要查，缺一不可）

```powershell
# 1) IDM 必须完全退出，残留进程会污染抓包
Get-Process IDMan,IDMGrHlp,IDMIntegrator64 -ErrorAction SilentlyContinue | Stop-Process -Force

# 2) 确认当前没有任何阻断（干净基线）
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\netblock.ps1   -Action list
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\firewall.ps1   -Action list

# 3) 记录 IDM 授权状态（试用第几天 / 是否显示已注册 / 是否已在弹窗）
#    打开 IDM 看 About，或看注册表 Serial 是否存在（是否存在即可，不要改）
$k='HKCU:\Software\DownloadManager'
if (Test-Path $k) { (Get-Item $k).GetValueNames() } else { 'no key' }
```

**预期**：两个 list 均提示"没有 IDM-BLOCK"。若不是，先 `-Action remove` 清干净。

**不符合预期怎么排查**：
- `Get-Process` 报进程不存在 → 正常（已退出）。
- list 显示还有块 → 先 `netblock.ps1 -Action remove`、`firewall.ps1 -Action remove`，再复查。

### 1.4 每组执行前的固定三步（缺一步，结果作废）

每一组（含 C 组）在"启动 IDM 观察"之前，都必须按这个顺序做，否则测的是旧状态：

```powershell
# 步骤 1：彻底杀进程（IDM 常驻托盘时，旧连接池仍指向真实 IP，等于没改）
taskkill /f /im IDMan.exe        2>$null
taskkill /f /im IDMGrHlp.exe     2>$null
taskkill /f /im IDMIntegrator64.exe 2>$null
taskkill /f /im idmBroker.exe    2>$null   # 提权 broker（推断存在）：高权限、可能持独立连接、不随主程序退出，漏杀会造成假阳性

# 步骤 2：此时才施加/撤销本组阻断（hosts 或防火墙）

# 步骤 3：清 DNS 缓存，然后才启动 IDM
ipconfig /flushdns
```

> 为什么必须"先杀进程、再改 hosts、再启动"：hosts 变更只对**新建连接**生效。
> IDM 常在托盘常驻，不重启进程的话，验证看到的是旧连接池继续用真实 IP，
> 会得出"阻断无效"的**假阴性**。这条是硬前置，不是可选项。

### 1.5 关键指标：首次弹窗「延迟分布」（不是次数，也不是单一中位数）

判定是否前移到本地，最强证据是延迟是否随阻断而变。但**只报 5 个样本的中位数会出问题**：
若延迟呈双峰（例如"立即弹"和"约 225s 弹"两批），中位数会落在中间、看着"稳定"，实际掩盖了
两个不同的触发源。因此必须**记录全部原始值 + min/max**，用「区间是否重叠」判断，而不是单看中位数。

测量方法（每组至少跑 5 次，禁止单次结论，保留每个原始值）：

```powershell
# 半自动：记录 Start-Process 到"你看到弹窗"的秒数（人工在看到弹窗时回车）
$t0 = Get-Date
Start-Process "$env:ProgramFiles(x86)\Internet Download Manager\IDMan.exe"
Read-Host "看到弹窗后按回车" | Out-Null
$sec = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
Write-Host "本次首弹延迟: $sec 秒"
# 每次之间要 taskkill 全套进程 + ipconfig /flushdns，重跑满 5 次，抄下全部 5 个值
```

判读规则（区间重叠法，取代"比中位数"）：
- 阻断前 `[a1..a5]` 与阻断后 `[b1..b5]` **两个区间完全不重叠**，且 b 明显更长/弹窗消失 →
  说明确有一路触发依赖网络，被掐掉了。
- 两个区间**重叠** → 无法区分，只能说"部分触发源与网络有关"，**不能下强结论**。
- **正向锚点**：若阻断后首弹延迟恰聚在 **220–230 秒**附近，正是 IDM 的 `SetTimer` ≈225s 周期
  （单源确证，附录 B-9）。这基本可确认触发源就是这个**本地定时器**，与网络无关 ——
  这条比"频率不变"更硬。

### 1.6 排除项：区分「B-3 本地判定」与「hosts 没拦住但仍走服务端」

「弹窗频率不变」有**两个**解释，不能只认一个：
- 解释 A：判定已前移到本地（B-3 成立）。
- 解释 B：IDM 根本没走系统 DNS —— 内置域名→IP 映射、或自带 DoH 解析，hosts 拦不住，
  但判定仍在服务端（B-3 不成立）。

区分方法：施加阻断后启动 IDM，同时抓 DNS：

```powershell
# 方式一：Wireshark 过滤 dns，看 IDMan.exe 有没有发出 DNS 查询
# 方式二：看本机 53 端口上是谁在收发
Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue
```

- **有 DNS 查询**，且查询名被 hosts 改写后连接失败 → 走系统解析器、hosts 生效 →
  此时"频率不变"才是 B-3 成立。
- **完全没有 DNS 查询**，却有 443 出站 → 走了 IP 直连/自带解析 → hosts 这层失效，
  与 B-3 无关。此时要看 443 目的 IP 是否落在 Tonec 段才能判断是不是授权流量，
  并改用 IP 层阻断（附录 B-10）。

---

## 2. 三组对照设计

| 组 | 阻断方式 | 作用 |
|---|---|---|
| **C 组** | 全关（无 hosts、无防火墙） | **基线**：确认 IDM 本来就连哪些地址、本来怎么弹窗 |
| **A 组** | 仅 hosts 封锁 | 测「域名级」阻断是否够用 |
| **B 组** | hosts + 防火墙 双封 | 测「整进程离线」是否比 A 多挡住什么 |

> 顺序必须是 **先 C 后 A 后 B**：没有基线，后面两组"弹窗变少"无法量化。
> 每组之间必须 `-Action remove` 回落干净，并严格按 **1.4 节固定三步**
> （杀进程 → 施加/撤销阻断 → `ipconfig /flushdns` → 启动）执行。

> A/B 组会封锁 `mirror*.internetdownloadmanager.com`（安装包/更新包分发域），
> 期间本机**无法下载或升级 IDM 安装包**。测完务必 `-Action remove` 回滚，否则
> 想升级版本时会被自己锁死。

每组都要连续观察 **≥ 5 分钟**（更新定时器周期约 225 秒，短于 4 分钟会漏掉更新检查）。

---

## 3. C 组：基线（全关）

### 3.1 步骤

```powershell
# 0) 确保已清空所有阻断（见 1.3）
# 1) 开 ProcMon，设过滤（Filter → Filter...，逐条 Add）：
#    Process Name   is        IDMan.exe
#    Process Name   is        IDMGrHlp.exe
#    Process Name   is        IDMIntegrator64.exe
#    （以上三条之间是 OR）
#    Operation      is        TCP Connect
#    Operation      is        UDP Send
#    （这两条之间是 OR；与上面组合成 (进程∈IDM三件套) AND (TCP Connect 或 UDP Send)）
#
# 2) 清 DNS 缓存
ipconfig /flushdns
# 3) 启动 IDM，秒表开始计时，观察 5 分钟：
#    - ProcMon 里 IDMan.exe 的 TCP Connect 目标 IP:端口
#    - 是否弹出"注册/假序列号"窗口，记下出现时刻
```

### 3.2 观测点（必须逐条记录）

| 观测项 | 从哪看 | 记录什么 |
|---|---|---|
| DNS 查询 | ProcMon `UDP Send`，Detail 里的域名 | 查了哪些域名（registeridm / update / tonec…） |
| TCP 连接 | ProcMon `TCP Connect`，Detail 的 `域名:端口 -> IP:端口` | 实际连的外部 IP、端口（一般 443/80） |
| 弹窗 | 屏幕 | 有无、第几秒出现、文案（假序列号 / 注册 / 试用到期） |

### 3.3 预期结果

- 能看到 IDMan.exe 向**真实外部 IP**（注册/更新域解析出的地址）发起 TCP Connect；
- 若有授权问题，弹窗与这些连接在时间上相关（连接后不久弹）。

### 3.4 若不符合预期

- **完全没有网络活动**：IDM 可能处于"已注册且不检查更新"状态，基线不成立。
  换一台干净机/新用户配置文件，或先用假序列号制造"该弹窗"的状态，再重跑 C 组。
- **只看到 UDP 没有 TCP**：DNS 有了但没连出去，可能是代理拦截或网络不可达，先确认能正常上网。

---

## 4. A 组：仅 hosts 封锁

### 4.1 步骤

```powershell
# 1) 施加 hosts 封锁（会先备份到 D:\idm-unlock\backup\hosts-<时间戳>）
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\netblock.ps1 -Action add

# 2) 验证解析确实被劫持（用 GetHostAddresses：它会读 hosts；
#    注意 Resolve-DnsName 走 DNS 查询、不读 hosts，不能用来验证 hosts 生效）
powershell -NoProfile -Command "[System.Net.Dns]::GetHostAddresses('registeridm.com')"
powershell -NoProfile -Command "[System.Net.Dns]::GetHostAddresses('update.internetdownloadmanager.com')"

# 3) 清缓存 + 重启 IDM
ipconfig /flushdns
Get-Process IDMan -ErrorAction SilentlyContinue | Stop-Process -Force
# 4) ProcMon 用同一套过滤，启动 IDM，观察 5 分钟
```

### 4.2 判定标准（A 组关键）

| 现象 | 判定 |
|---|---|
| `GetHostAddresses` 返回 `0.0.0.0` | hosts 已生效（解析层） |
| ProcMon 里 TCP Connect 目标是 `0.0.0.0` / `127.0.0.1`，连接失败 | 连接被导向黑洞（hosts 生效） |
| ProcMon 里**没有任何到真实外部 IP** 的 TCP Connect | 服务端链路已被切断 |
| 仍出现到**真实外部 IP** 的 TCP Connect | **hosts 未生效** → 见 4.4 |

### 4.3 预期结果

- 解析全部归 `0.0.0.0`；
- 对比 C 组：到注册/更新域的外部连接消失，只剩对 `0.0.0.0` 的失败尝试或干脆没有；
- 弹窗**减少或消失**（这正是"服务端驱动"的表现）。

### 4.4 若不符合预期（仍有真实外部连接）

按顺序排查：
1. **hosts 被改回**：跑完 IDM 后重新 `netblock.ps1 -Action list`，看块是否还在。
   社区有 IDM 自行改写 hosts 的记录；若被改，需加只读保护或改用防火墙。
2. **DNS 缓存 / 上游 DoH**：`ipconfig /flushdns`；检查系统/浏览器是否开了 DoH 绕过。
3. **硬编码 IP**：若连接的 IP 与任何 DNS 解析都对不上，说明程序内置了 IP，hosts 管不到
   → 只能走防火墙按 IP 段阻断（对应附录 B-10，需另测）。
4. **IPv6 特例**：hosts 只写了 IPv4（0.0.0.0）。通常命中 hosts 后不再查该名 DNS；
   若实测仍见 IPv6 外部连接，说明走了例外路径，改用防火墙整进程阻断兜底。

---

## 5. B 组：hosts + 防火墙 双封

### 5.1 步骤

```powershell
# 承接 A 组（hosts 已在）；再叠加防火墙整进程出站阻断
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\firewall.ps1 -Action add

# 确认规则在
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\firewall.ps1 -Action list
# 或直接：
Get-NetFirewallRule -DisplayName 'IDM-BLOCK-*' | Format-Table DisplayName,Enabled,Direction,Action

# 清缓存、重启 IDM、ProcMon 观察 5 分钟
ipconfig /flushdns
Get-Process IDMan -ErrorAction SilentlyContinue | Stop-Process -Force
```

> 提醒：防火墙是**整进程**阻断，会连正常下载一起断。B 组只用于验证"彻底离线时弹窗行为"，
> 不代表日常可用配置。

### 5.2 判定标准

| 现象 | 判定 |
|---|---|
| 无任何成功的外部 TCP Connect（连接被防火墙立即拒绝） | B 组隔离到位 |
| 弹窗行为与 A 组**相同** | 防火墙未带来额外信息（要么 A 已够，要么判定在本地） |
| 弹窗行为与 A 组**不同**（B 更少/更多） | 说明 A 组 hosts 有漏网连接，被防火墙补上了 → 记录漏网目标 |

### 5.3 预期结果

- 外部连接彻底归零；
- 此时**如果仍然弹注册框**，几乎可以直接判为「本地判定」（见第 6 节）。

### 5.4 若不符合预期

- 规则没生效：确认 `Direction=Outbound`、`Action=Block`、`Enabled=True`，且程序路径确实指向本机 IDMan.exe。
- 仍能联网：可能是 32/64 位两套 exe，只挡了其中一个 → 确认 `IDMIntegrator64.exe` 也在规则里。

---

## 6. 结论判定（三档 + 延迟分布）

### 6.1 主判据：三档结论（不要再压成"有效/无效"二元）

以「阻断后（A 组 / B 组）相对 C 组基线」的变化落档：

| 现象（对比 C 组） | 判定 | 后续动作 |
|---|---|---|
| 弹窗**减少但未归零** | 判定**部分**前移到本地（服务端仍有份，本地也有判定源） | 阻断 + 补丁**都要**做 |
| 弹窗**完全消失** | 判定**未**前移（触发仍在服务端） | 阻断**够用** |
| 弹窗**频率基本不变** | **先做 1.6 排除项**，再落档：有 DNS 查询 → 判定**已完全**前移到本地（B-3 成立，必须靠补丁）；无 DNS 查询 → hosts 没拦住、仍在服务端（与 B-3 无关，换 IP 层阻断） | 见 1.6 结论 |

> 「频率不变」不能直接判 B-3 成立 —— 必须先排除"IDM 根本没走系统 DNS"这一支（§1.6）。

### 6.2 最强证据：首次弹窗「延迟分布区间重叠」

弹窗**次数**会受启动次数、操作影响；**启动到首次弹窗的延迟分布**才是干净的对照指标。
但**不要只报中位数**（双峰分布会被中位数掩盖），要记录全部原始值并用区间判断。每组按 1.5 节
各跑 5 次，记录 5 个原始值 + min/max：

| 组 | 5 次原始延迟（秒） | min – max 区间 |
|---|---|---|
| C 组 |  |  |
| A 组 |  |  |
| B 组 |  |  |

判读规则（区间重叠法）：
- 阻断组 `[b..]` 与 C 组 `[a..]` **完全不重叠**，且 b 明显更长/弹窗消失 → 确有一路触发依赖网络，被掐掉。
- 两区间**重叠** → 无法区分，只能说"部分触发源与网络有关"，**不能下强结论**。
- **正向锚点**：阻断后首弹延迟聚在 **220–230 秒**附近 → 命中 IDM 的 `SetTimer`≈225s 周期
  （附录 B-9），基本确认触发源是该本地定时器、与网络无关；这比"频率不变"更硬。

### 6.3 连接级佐证（解释三档背后的机制）

把 C / A / B 三组的 ProcMon 观测填进下表，用来解释 6.1 落档的原因：

| C 组（基线） | A 组（仅 hosts） | B 组（+防火墙） | 结论 |
|---|---|---|---|
| 有真实外部连接 + 弹窗 | 外部连接消失 + 弹窗消失/锐减 | 同 A | **服务端驱动**；hosts 有效（6.38–6.42 典型） |
| 有真实外部连接 + 弹窗 | 无真实外部连接（仅对 0.0.0.0 的失败尝试或全无）+ **仍弹窗** | 仍弹窗 | **本地判定已前移**（6.43 b11+，附录 B-3 成立）；hosts 挡不住，只能靠补丁 |
| 有真实外部连接 + 弹窗 | 仍有真实外部连接 + 弹窗 | 无连接 + 弹窗消失 | hosts 有漏网（硬编码 IP 等），是防火墙补上的；hosts 单独不可靠 |
| 有真实外部连接 + 弹窗 | 仍有真实外部连接 + 弹窗 | 无连接 + **仍弹窗** | 判定在本地，且 hosts 未生效；补丁是唯一解 |
| 无外部连接 + 弹窗 | 无外部连接 + 弹窗 | 无外部连接 + 弹窗 | 基线本身已是本地判定，hosts 无意义；直接上补丁 |

> **⚠ 本表"无外部连接 + 仍弹窗 → B-3 成立"这一行，必须与 §1.6 配合读：**
> 「无外部连接 + 仍弹窗」判 B-3 成立（判定已前移到本地）——**但须先通过 §1.6 排除项**：
> 确认 IDM 在这次运行中确实发起过 DNS 查询。若完全无 DNS 查询、却有 443 出站，说明
> hosts 这层根本没生效（内置域名→IP 或自带 DoH），此时**不能**归因到本地判定，应改用
> IP 层阻断（附录 B-10）再测一轮。别跳过 §1.6 直接拿本表下结论。

### 6.4 判据一句话

- 「连接没了、弹窗也没了」= 服务端链路是弹窗的必要条件 → 阻断有意义（→ 6.1 第 2 档）。
- 「连接没了、弹窗还在、延迟还一样」= 弹窗与本机联网无关 → 阻断无效，必须改本地判定（补丁）。

---

## 7. 结果记录模板

| 项 | C 组 | A 组 | B 组 |
|---|---|---|---|
| IDM 版本 / build |  |  |  |
| 起始授权状态 |  |  |  |
| DNS 查询域名（ProcMon UDP） |  |  |  |
| TCP 目标 IP:端口（真实外部） |  |  |  |
| 是否有对 0.0.0.0/127.0.0.1 的失败连接 |  |  |  |
| 首弹延迟（5 次原始值 + min–max 区间） |  |  |  |
| 弹窗消失/减少/不变 |  |  |  |
| 弹窗文案 |  |  |  |
| 三档结论（未前移 / 部分前移 / 完全前移） |  |  |  |

---

## 8. 收尾：回落干净

```powershell
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\firewall.ps1 -Action remove
powershell -ExecutionPolicy Bypass -File D:\idm-unlock\tools\netblock.ps1   -Action remove
ipconfig /flushdns
```

hosts 若需还原到封锁前，可从 `D:\idm-unlock\backup\hosts-<时间戳>` 取回。

---

## 9. 常见误判清单

1. **用 `Resolve-DnsName` 验证 hosts** —— 错。它查 DNS 服务器，不读 hosts。
   验证 hosts 必须用 `[System.Net.Dns]::GetHostAddresses()` 或 `ping`。
2. **观察不足 4 分钟就下结论** —— 更新定时器约 225s，短观察会漏掉更新连接。
3. **没清 DNS 缓存 / 没重启 IDM** —— 旧解析与旧进程状态会污染结果。
4. **C 组基线本身就"已注册不弹窗"** —— 此时"阻断后也不弹"是假阳性，基线不成立。
5. **把"弹窗变少"当成"有效"** —— 变少只说明部分触发在服务端；是否消除要看 A 组是否仍有弹窗。
6. **只看 hosts 文件在不在，不看解析结果** —— 必须实测 `GetHostAddresses` 归 0.0.0.0。
7. **纠结用 0.0.0.0 还是 127.0.0.1** —— 在 Windows 上二者**行为等价**：网络栈会把
   `connect(0.0.0.0)` 重写为 loopback，本机有服务监听 443 时两种写法都会被接住，
   "0.0.0.0 更安全"是错误说法（附录 B-12）。用 0.0.0.0 只是惯例，换成 127.0.0.1 结果一样。
8. **以为 IDM 会自己改 hosts 所以封锁不牢** —— 这个说法已降级为存疑点 B-11：
   IDMan.exe 以标准用户运行写不了 `System32\drivers\etc\hosts`（需管理员），机制上不成立；
   仅安装程序/更新程序/提权组件理论上可能。给 hosts 设只读/ACL 是防误操作与其他软件，
   不是防 IDM。

---

## 10. 与工具脚本的对应

| 验证动作 | 命令 |
|---|---|
| 施加/撤销 hosts 封锁 | `netblock.ps1 -Action add` / `-Action remove` |
| 预览 hosts 将写入内容 | `netblock.ps1 -Action add -WhatIf` |
| 查看当前 hosts 块 | `netblock.ps1 -Action list` |
| 施加/撤销防火墙阻断 | `firewall.ps1 -Action add` / `-Action remove` |
| 预览防火墙规则 | `firewall.ps1 -Action add -WhatIf` |
| 关闭/恢复自动更新（策略层，弱） | `disable_update.ps1 -Action disable` / `-Action restore` |
| 验证解析归零 | `[System.Net.Dns]::GetHostAddresses('registeridm.com')` |

> `disable_update.ps1` 只动策略层的更新开关值，**不参与**本节有效性判定；
> 更新是否真的被挡住，以 A/B 组里 `update.internetdownloadmanager.com` 是否还有连接为准。
