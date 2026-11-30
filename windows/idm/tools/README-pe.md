# PE 补丁工具使用说明

两个工具现在都能独立完成「定位 → 打补丁 → 修 PE → 验证」全流程，区别在入口：

| 工具 | 强项 | 适用场景 |
|---|---|---|
| `idm_patcher.py`（1886 行） | 字符串交叉引用回溯、分支语义推断、置信度打分、AOB | **不知道改哪**：靠关键词找候选，选序号打 |
| `idm_pe.py`（883 行） | AOB 定位、按 RVA 精确写入、PE 结构修复 | **已经知道改哪**：直接给 RVA 和字节 |

选哪个不影响结果，两者做的 PE 三件事完全相同（清 Security 目录 / 截断签名块 / 重算 Checksum）。

> **历史说明**：早期 `idm_patcher.py --apply` 有「序号漂移」缺陷——不继承扫描时的 `--keywords`，会回退默认词表重扫后按置信度重排，并列候选顺序可能变化。该缺陷已在 1886 行版本修复：排序固定为 `(-score, rva)`，扫描结果落盘缓存，apply 读缓存并校验文件 MD5 与 8 字节指纹。

---

## 为什么需要两个工具

IDM 6.43 build 10 → 11 的代码段位移实测是 **−896 ~ +64 字节的不规则跳变**。这意味着：

- 任何硬编码 RVA 的方案在 6.43 上必死
- 补丁必须靠 AOB 特征码现场扫描
- 打完字节补丁的 PE 不做结构修复，部分环境会报「文件已损坏」

`idm_patcher.py` 解决「找到该改哪」，`idm_pe.py` 解决「改完不出事」。

---

## idm_pe.py 完整用法

### 1. 先看文件概况

```bash
python idm_pe.py --exe "C:\Program Files (x86)\Internet Download Manager\IDMan.exe" --info
```

输出包含架构、入口 RVA、**Checksum 一致性**、**签名块状态**、区段表与各段熵值。

熵值 > 7.2 的区段标记为「可能加壳」——看到这个就别往下走，先脱壳。

### 2. AOB 特征码定位

```bash
python idm_pe.py --exe IDMan.exe --aob "48 8B 05 ?? ?? ?? ?? 48 85 C0 74"
```

- 支持 `??` 整字节通配、`4?` / `?F` 半字节通配
- 半字节通配用掩码实现，不会把 `4?` 放宽成 `??` 导致满屏误命中
- 输出每处命中的 RVA、文件偏移、前后各 16 字节上下文
- **命中数必须为 1** 才好打补丁；多处命中说明特征码不够独特
- 扫描结果自动落盘 `idm_pe_manifest.json`（与 exe 同目录），供后续步骤使用

### 3. 查看命中点附近的跳转（辅助决策）

```bash
python idm_pe.py --exe IDMan.exe --aob "..." --list-jcc 1 --jcc-radius 64
```

输出半径内所有条件跳转，每条给出三组字节：

```
RVA       类型   指令   原字节          改JMP           改NOP
0x12340   short  je     74 1D           EB 1D           90 90
0x12356   near   jne    0F 85 A2 00 00  E9 A2 00 00 00  90 90 90 90 90 90
```

- **改 JMP**：无条件跳转到原分支目标（适合「让失败路径变成成功路径」）
- **改 NOP**：抹掉跳转，继续执行下一条指令（适合「跳过检查继续往下走」）

选哪个取决于分支语义。判断方法见 `idm_patcher.py --verbose` 的分支语义分析，或看反汇编上下文。

### 4. 写字节补丁

```bash
python idm_pe.py --exe IDMan.exe --patch 0x12340 --bytes "EB 1D"
```

执行顺序（每步都有输出）：

1. **缓存一致性**：清单记录的 MD5 与当前文件比对，不一致即拒绝
2. **原字节指纹**：偏移处实际字节与清单记录比对，不符即拒绝
3. **唯一性校验**：原字节序列在全文件出现次数，> 1 即拒绝
4. **交互确认**：打印 RVA / 偏移 / 原字节 / 新字节，要输入 `yes`
5. **备份**：`IDMan.exe.<时间戳>.bak`
6. **写入**：先写 `.tmp` 再原子替换，中途失败不留半截文件
7. **PE 三件事**（自动）：见下节

`-y` 跳过确认，`--force` 绕过前三项校验（危险，仅调试用）。

### 5. PE 三件事（补丁后自动执行）

| 步骤 | 做什么 | 不做的后果 |
|---|---|---|
| 截断签名块 | 按 SECURITY 目录记录截掉 overlay 里的 Authenticode 签名 | 签名与实际内容不符，部分环境报「文件已损坏」 |
| 清 Security 目录 | 数据目录索引 4 的两个字段置 0 | 加载器仍按旧偏移找签名，找不到即报错 |
| 重算 Checksum | 标准算法重算 OptionalHeader.CheckSum | 内核与部分安装器校验失败 |

**关键坑**：SECURITY 目录的 `VirtualAddress` 是**文件偏移**，不是 RVA。签名块在 overlay 里，不属于任何 section，这是 PE 规范的特例。写错就会截错位置。

单独执行（不写字节补丁）：

```bash
python idm_pe.py --exe IDMan.exe --fixed
```

### 6. 事后验证

```bash
python idm_pe.py --exe IDMan.exe --verify
```

按清单核对每个补丁位点，三种状态：

- `已应用`：当前字节 == 记录的补丁后字节
- `未应用`：当前字节 == 记录的原字节（补丁丢了）
- `冲突`：两者都不等（文件被 IDM 自动更新覆盖了）

同时比对 MD5，能看出文件是否被外部改动。

### 7. 还原

```bash
python idm_pe.py --exe IDMan.exe --restore        # 还原最新备份
python idm_pe.py --exe IDMan.exe --restore 2      # 还原第 2 个备份
```

还原后自动删除清单（避免 MD5 失配导致下次 verify 误报）。

---

## 实测记录

以下数据来自本机实跑，不是估算：

**AOB 扫描**（notepad.exe，200,704 字节）
```
特征码 "48 83 EC 28 48 8B" → 11 处命中
```
上下文清晰可读，能直接看出 `sub rsp, 28h` 开头的函数序言。

**PE 三件事**（mDNSResponder.exe，带 6,416 字节嵌入签名）
```
修复前：462,096 字节  Checksum 0x00080AAC 签名块 偏移 0x6F400 / 6,416 字节
修复后：455,680 字节  Checksum 0x00079670 签名块 无
差值：6,416 字节 —— 正好等于签名块大小
```

**还原完整性**
```
原始 MD5  b5c2f92ee1106dfe7bb1cce4d35b6037
还原 MD5  b5c2f92ee1106dfe7bb1cce4d35b6037   ← 完全一致
```

**唯一性校验拦截**
```
--patch 0x1000 --bytes "CC CC CC CC"
[X] 原字节序列 `0f b6 11 80` 在全文件出现 3 次，无法保证改的是正确位置
文件 MD5 未变（安全退出）
```

**catalog 签名的特别说明**
Windows 系统文件（cmd.exe、notepad.exe 等）多数用 **catalog 签名**——签名放在 `System32\CatRoot` 的 `.cat` 文件里，PE 内部 `DATA_DIRECTORY[4]` 为 0。这类文件跑 `--fixed` 时文件大小不会变，是正常现象，不是 bug。要验证截断逻辑得找带嵌入签名的第三方 exe。

---

## 与 idm_patcher.py 的配合

两者都能完成全流程，选一个用即可。混合使用也可以：

```bash
# 路线 A：不确定改哪 —— 用 idm_patcher 找候选
python idm_patcher.py --exe IDMan.exe --scan-only --verbose
# 看候选列表，选定序号后
python idm_patcher.py --exe IDMan.exe --apply 3 -y

# 路线 B：已经知道 RVA —— 用 idm_pe 直接写
python idm_pe.py --exe IDMan.exe --patch 0x12340 --bytes "EB 1D"

# 路线 C：手上有 AOB 特征码，但不知道命中后该改什么
python idm_patcher.py --exe IDMan.exe --aob "48 8B 05 ?? ?? ?? ?? 48 85 C0 74"
# 它会在命中点附近做反汇编，给出分支语义与候选补丁字节
```

如果已经有稳定的 AOB 特征码（比如从社区拿到的、或自己从某个 build 提取的），`idm_pe.py` 可以独立完成全流程，不需要前者。

---

## 排查表

| 现象 | 原因 | 处理 |
|---|---|---|
| AOB 0 命中 | 特征码对不上这个 build | 换更长/更短的序列；先 `--info` 看熵值是否加壳 |
| AOB 多处命中 | 特征码不够独特 | 补字节；加前后固定字节提高特异性 |
| `--patch` 报「原字节不符」 | 文件已被改过（更新覆盖/别的补丁） | 重新 `--aob` 扫描生成新清单 |
| `--patch` 报「序列出现 N 次」 | 原字节太常见 | 用更长的 `--bytes` 覆盖到相邻固定字节 |
| `--verify` 报「冲突」 | IDM 自动更新覆盖了文件 | 关掉自动更新（`disable_update.ps1`）后重打 |
| 打完补丁程序启动报「文件损坏」 | PE 三件事没做全 | 跑 `--fixed` 补做；确认没用 `--no-pe-fix` |
| 补丁生效但下次启动失效 | 自校验或更新定时器还原了文件 | 检查 `--verify` 是否报冲突；关更新 |
| `--info` 显示 Checksum 不一致 | 文件被改过但没重算 | 跑 `--fixed` |
