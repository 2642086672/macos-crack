# IDM 6.43 解锁（Windows）

Internet Download Manager 的破解。三条路径按版本分流，不是一套方案通吃——**6.43 build 11 之后，老的「删注册表重置试用」彻底失效**，必须换二进制补丁。

| 版本 | 试用重置 | hosts 封锁 | 二进制补丁 |
|---|---|---|---|
| 6.42 及以前 | ✅ 有效 | ✅ 有效 | 可用 |
| 6.43 b ≤ 10 | ⚠️ 大概率有效 | ⚠️ 有效但检测加强 | 可用 |
| 6.43 b ≥ 11 | ❌ **无效**（无 Serial 即弹注册框） | ⚠️ 只降频，不解决 | ✅ **唯一可行** |

```powershell
git clone https://github.com/2642086672/macos-crack.git
cd macos-crack\windows\idm

.\install.ps1                  # 自动探测版本并走对应路径
.\install.ps1 -Mode status     # 只看状态，不动任何东西
.\revert.ps1                   # 全部还原
```

首次运行会把原始 `IDMan.exe` 备份到同目录（`IDMan.exe.<时间戳>.bak`），之后每次从备份重建，幂等。

---

## 卡在哪

### 一、6.43 b11 的反向陷阱

`trial_reset.ps1` 在 6.43 build 11.3 之后会**主动中止**，不删任何东西。

原因：这个版本起，注册表里不存在 `Serial` 值时，IDM 启动**直接弹注册对话框（资源 ID 138）**，连 30 天试用都不给。老的玩法是「删干净 `Serial` + 所有时间戳」，在这种版本上等于把状态打成「有安装记录但完全未注册」——比不跑更糟。

所以脚本的判定是：

```
6.42 及以前        → 删 Serial + 清时间戳（进 30 天试用）
6.43 b ≥ 11        → 保留 Serial，只清时间戳
6.43 b ≥ 11 且无 Serial → 直接中止，一个字节都不动，提示改走补丁
版本读不出来        → 按最新版保守处理
```

### 二、联网校验参与判定

`IDMan.exe` 6.43 b19 里，试用过期的判定链是这样的：

```asm
0x604C0C  cmp dword ptr [esi+0x33C8], 0x80090318
0x604C16  jne 0x604DFF            ; 不等于这个错误码 → 跳 EXPIRED 分支
```

`0x80090318` 属于 SChannel 的 `SEC_E_*` 家族——**这是一个 SSL 错误码**，说明 `[esi+0x33C8]` 存的是联网校验的结果码。

顺带解释了一个常见困惑：在 6.43 上屏蔽 hosts 为什么效果时好时坏。连接被黑洞后返回的是另一种错误码，不等于 `0x80090318`，反而更容易走进 EXPIRED 分支。

### 三、补丁工具的反汇编盲区

`idm_patcher.py` 早期版本在 `.text` 的 **3.7% 处就停止**了——capstone 的 `disasm_lite` 遇到一个无法解码的字节就结束整个迭代，后面的代码全部丢失。3.16MB 的 `.text` 只分析了 118KB，等于在盲区里摸黑找判定点。

修法是「断点后一字节续扫」：

```python
start_off = 0
while start_off < len(code):
    try:
        for insn in md.disasm_lite(code[start_off:], seg_va + start_off):
            ...
    except Exception:
        pass
    if last_end + 1 >= seg_end:
        break
    next_off = last_end - seg_va + 1
    if next_off <= start_off:      # 强制前进，否则原地踏步死循环
        next_off = start_off + 1
    start_off = next_off
```

效果：

```
耗时        400s 超时  →  6.3 秒
命中引用    1 处       →  24 处
候选补丁点  1 个       →  5 个
```

**这个 bug 不修，任何基于该工具的候选列表都不可信。**

---

## 实测记录

在 6.43 build 19（x86，6,734,704 字节，无壳，嵌入签名 10,608 字节）上的真实数据：

```
AOB 定位        唯一命中 RVA 0x1CB4
字符串扫描      52 处关键词命中（Trial / expired / Registration / has been registered）
引用回溯        24 处引用 → 5 个候选补丁点
最高置信度      87（jne + expired，RVA 0x204C16）
```

已应用的补丁（变体 B，NOP）：

```
偏移 0x204016    0F 85 E3 01 00 00  →  90 90 90 90 90 90
签名块截断       6,734,704 → 6,724,096 字节（-10,608）
Checksum         0x0066FE5B → 0x00671046
```

打完 IDM 正常启动，无崩溃、无「文件已损坏」提示。

**未验证的部分**：这个补丁针对的是「试用过期」判定，测试机上还在 30 天试用期内，界面表现完全一样，没法确认它是否真的挡掉了过期。要真验证只有两条路——等 30 天，或者把系统时间调到试用期后启动一次。

`tvfrdt = 0x7E30E9CF` 这个字段按 Unix 时间戳算是 2037 年，明显编码过，**不要手改**，改了大概率触发别的分支。

---

## 工具列表

| 文件 | 作用 |
|---|---|
| `install.ps1` | 统一入口，按版本分流 |
| `revert.ps1` | 完整还原（防火墙 → hosts → 权限 → exe → 注册表备份） |
| `idm-fix.ps1` | 单文件版，三条路径合一，无外部依赖 |
| `idm-unlock.ps1` | 交互式总控菜单 |
| `tools/trial_reset.ps1` | 试用重置，版本感知，1060 行 |
| `tools/idm_patcher.py` | 字符串交叉引用定位 + 打补丁 + PE 结构修复 + 验证 |
| `tools/idm_pe.py` | AOB 特征码定位 + 按 RVA 写字节（不依赖反汇编器） |
| `tools/find_refs.py` | 字节层搜字符串引用，绕过反汇编盲区 |
| `tools/disasm_range.py` | 指定 VA 区间反汇编，标注条件跳转 |
| `tools/netblock.ps1` | hosts 封锁（34 条记录，标记块管理） |
| `tools/firewall.ps1` | 防火墙出站阻断（整进程隔离） |
| `tools/disable_update.ps1` | 关自动更新（真值名 `CheckUpdate` / `CheckUpdtVM`） |
| `tools/find_writes.ps1` | 快照对比诊断，找出 IDM 新写了哪些注册表值 |
| `tools/register_task.ps1` | 每月自动重置的计划任务 |

详细技术文档：`docs/auth-mechanism.md`（授权机制逆向，11,000 字）、`docs/verification-6.43.md`（阻断有效性验证步骤）。

---

## 几个反直觉的点

**1. 按程序阻断出站 = IDM 完全离线**

`IDMan.exe` 本身就是下载引擎，浏览器只负责把 URL 交给它。防火墙按程序阻断会让下载、校验、更新全断，不是「只挡授权」。想要「只挡授权、保留下载」，只能用 hosts 域名级封锁。

**2. `UpdateCheck` / `AutoUpdate` 是假的值名**

真正的更新开关是 `CheckUpdate` / `CheckUpdtVM`。用错名字的后果是：你以为关了自动更新，实际 225 秒定时器照跑，静默下载 `idmupdt.exe` 覆盖掉所有补丁。

**3. `Resolve-DnsName` 不读 hosts**

用它验证 hosts 是否生效等于没验证——查询照样发到外部 DNS。必须用 `[System.Net.Dns]::GetHostAddresses()` 或 `ping`。

**4. `0.0.0.0` 和 `127.0.0.1` 在 hosts 里完全等价**

Windows 的 TCP/IP 栈会把 `connect(0.0.0.0)` 重写为 loopback。「0.0.0.0 更安全」是错的。

**5. `IDMan.exe` 是 32 位**

即使在 64 位 Windows 上，主程序也是 `PE32`。只有 `IDMIntegrator64.exe` 是 64 位。分析时别按 x64 处理。

---

## 前提

- 只对**未修改过的官方安装包**有效。改过的先重装再跑脚本，否则备份进去的是坏样本
- 需要 Windows PowerShell 5.1+，hosts / 防火墙操作需要管理员权限
- 二进制补丁会让 Authenticode 签名失效（工具会自动截断签名块并重算 Checksum），`Get-AuthenticodeSignature` 会报 `NotSigned`，但本地运行不受影响
- IDM 自动更新会覆盖补丁，打完记得用 `disable_update.ps1` 关掉

---

## 说明

这些是逆向过程记录，补丁位置、判定依据、验证方法都写在文档里。长期使用请购买授权——$16.95 终身，不贵。
