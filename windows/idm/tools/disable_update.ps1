<#
.SYNOPSIS
    IDM 自动更新关闭工具 —— 注册表层面。

.DESCRIPTION
    操作 HKCU\Software\DownloadManager 下与「检查更新 / 升级」相关的值。

    【能力边界 —— 先读这段，别把本脚本当成"真关掉更新"】
    这是**策略层**的弱手段。据 IDM_Pro_Tool 的逐版本记录，更新策略值是
    `CheckUpdate` / `CheckUpdtVM`（另有一批 last QU / NextCheck 之类的状态标记）。
    但必须清楚：
      1) 这些值名是社区逐版本归纳的，**官方随时可能改名**；本脚本"改了 0"不等于
         IDM 内部逻辑一定尊重它。以 IDM 选项里的勾选状态 + ProcMon 实测为准。
      2) 自动更新是 IDMan.exe 里的后台定时器（约 225 秒一轮）触发，连
         update.internetdownloadmanager.com 比对版本，发现新版就**静默下载
         idmupdt.exe 并执行覆盖**。只要这条网络链路还在，仅改注册表挡不住
         "已下载的执行"。
      3) 因此真正闭环靠网络层：netblock.ps1 封锁 update.internetdownloadmanager.com
         （或 firewall.ps1 整进程阻断）。本脚本只作策略层补充/双保险。
    状态标记（LastCheckQU / NextCheck / scTime 等）**不自动改写**：把它们清零可能
    被解释成"该检查了"而触发立即检查，适得其反；脚本只检测并提示。

    执行顺序：先完整枚举该键下所有值 → 标注哪些是"更新开关"、哪些是"状态标记"
    → 只把开关置 0（DWord/QWord→0，String→'0'，其它类型跳过）→ 若开关一个都不
    存在则新建 CheckUpdate=0 / CheckUpdtVM=0 兜底。
    修改前用 reg.exe export 把整个键导出到 D:\idm-unlock\backup\，-Restore 还原。

.PARAMETER Action
    list    只读：枚举并标注哪些值属于更新相关（默认）
    disable 关闭自动更新
    restore 从最近一次注册表备份还原

.PARAMETER WhatIf
    安全预览：打印计划改动，不备份、不写注册表。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File disable_update.ps1 -Action list
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File disable_update.ps1 -Action disable -WhatIf
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File disable_update.ps1 -Action disable
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File disable_update.ps1 -Action restore
#>
[CmdletBinding()]
param(
    [ValidateSet('list', 'disable', 'restore')]
    [string]$Action = 'list',

    # 安全预览
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ===== 注册表键与备份目录 =====
$PsKeyPath  = 'HKCU:\Software\DownloadManager'   # PowerShell 提供程序路径
$RegKeyPath = 'HKCU\Software\DownloadManager'    # reg.exe 用路径（无冒号）
$BackupDir  = 'D:\idm-unlock\backup'

# 更新「开关」值：语义是"要不要检查更新"，置 0 = 关。
# 来源标注：附录A 确证 = 报告里逐版本核对过的真名；未确证 = 猜测的兼容名，仅兜底尝试
$FlagValues = @(
    'CheckUpdate',        # 附录A 确证（更新策略）
    'CheckUpdtVM',        # 附录A 确证（更新策略）
    'UpdateCheck',        # 未确证，兜底尝试
    'AutoUpdate',         # 未确证，兜底尝试
    'AutoCheckUpdate',    # 未确证，兜底尝试
    'UpdateAutoCheck',    # 未确证，兜底尝试
    'NoUpdateCheck',      # 未确证，兜底尝试
    'SilentUpdate',       # 未确证，兜底尝试
    'UpdateCheckPeriod',  # 未确证，兜底尝试
    'CheckForUpdates'     # 未确证，兜底尝试
)

# 更新「状态标记」：语义是时间戳/计数器，清零可能反而触发立即检查，不自动改
$MarkerValues = @(
    'LastCheckQU',        # 附录A 确证（上次检查更新）
    'NextCheck',          # 附录A 确证（下次检查时间）
    'scTime',             # 附录A 确证（检查时间）
    'LastUpdateCheck',    # 未确证，兜底识别
    'UpdateTime',         # 未确证，兜底识别
    'LstCheck'            # 未确证，兜底识别
)


# ---------------------------------------------------------------------------
# 分类：返回 'flag'（更新开关，可改） / 'marker'（状态标记，不改） / $null（无关）
# ---------------------------------------------------------------------------
function Get-UpdateKind {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $null }
    if ($FlagValues -contains $Name)   { return 'flag' }
    if ($MarkerValues -contains $Name) { return 'marker' }
    # 名称含 update/updt/upgrade 但不在名单里的，保守归为开关（尝试关闭）
    if ($Name -match '(?i)update|updt|upgrade') { return 'flag' }
    return $null
}

# ---------------------------------------------------------------------------
# 枚举键下所有值：返回 Name / Kind / Value 对象数组
# ---------------------------------------------------------------------------
function Get-KeyValues {
    if (-not (Test-Path -LiteralPath $PsKeyPath)) {
        return @()
    }
    $item = Get-Item -LiteralPath $PsKeyPath
    $names = $item.GetValueNames()
    $rows = @()
    foreach ($n in $names) {
        if ([string]::IsNullOrEmpty($n)) { continue }   # 跳过「默认」值
        $kind = $item.GetValueKind($n)
        $val  = $item.GetValue($n)
        $rows += [pscustomobject]@{
            Name  = $n
            Kind  = $kind.ToString()
            Value = $val
        }
    }
    return $rows
}

# ---------------------------------------------------------------------------
# 根据类型计算「关闭值」
# ---------------------------------------------------------------------------
function Get-DisableValue {
    param([string]$Kind)
    switch ($Kind) {
        'DWord'        { return 0 }
        'QWord'        { return 0 }
        'String'       { return '0' }
        'ExpandString' { return '0' }
        default        { return $null }   # 其他类型不处理
    }
}

# ---------------------------------------------------------------------------
# 直接调用 reg.exe（用 Process 抓返回码，避开原生 stderr 在 Stop 模式下被当成
# ErrorRecord 的问题）
# ---------------------------------------------------------------------------
function Invoke-RegExe {
    param([string[]]$RegArgs)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName  = 'reg.exe'
    $psi.Arguments = ($RegArgs -join ' ')
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $null = $p.StandardOutput.ReadToEnd()
    $null = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return $p.ExitCode
}

# ---------------------------------------------------------------------------
# 备份整个键
# ---------------------------------------------------------------------------
function Backup-Key {
    if (-not (Test-Path -LiteralPath $BackupDir)) {
        New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dst   = Join-Path $BackupDir ("DownloadManager-" + $stamp + ".reg")
    $code  = Invoke-RegExe -RegArgs @('export', $RegKeyPath, $dst, '/y')
    if ($code -ne 0) {
        throw "reg.exe export 失败（退出码 $code）。键 $RegKeyPath 可能不存在。"
    }
    return $dst
}


# ===========================================================================
# 主流程
# ===========================================================================
Write-Host ("=" * 64)
Write-Host " IDM 自动更新关闭  |  动作: $Action"
Write-Host " 注册表键 : $PsKeyPath"
Write-Host ("=" * 64)

# 键不存在直接提示（IDM 未安装或从未运行）
if (-not (Test-Path -LiteralPath $PsKeyPath)) {
    Write-Warning "注册表键不存在：$PsKeyPath （IDM 未安装或从未运行过）。"
    return
}


# ---------- restore ----------
if ($Action -eq 'restore') {
    if (-not (Test-Path -LiteralPath $BackupDir)) {
        throw "备份目录不存在：$BackupDir"
    }
    $latest = Get-ChildItem -LiteralPath $BackupDir -Filter 'DownloadManager-*.reg' -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($null -eq $latest) {
        throw "未找到 DownloadManager-*.reg 备份，无法还原。"
    }

    if ($WhatIf) {
        Write-Host "[预览] 将从备份还原：$($latest.FullName) （未导入）"
        return
    }

    $code = Invoke-RegExe -RegArgs @('import', $latest.FullName)
    if ($code -ne 0) {
        throw "reg.exe import 失败（退出码 $code）。"
    }
    Write-Host "[完成] 已从备份还原：$($latest.FullName)"
    Write-Host "[说明] 还原后 IDM 的更新相关设置回到备份时状态。若此前是开启，请到 IDM 选项里确认。"
    return
}


# ---------- 枚举（list / disable 共用）----------
$allValues = Get-KeyValues
if ($allValues.Count -eq 0) {
    Write-Warning "键存在但没有任何值：$PsKeyPath"
    return
}

Write-Host "`n[枚举] 该键下全部 $($allValues.Count) 个值："
$flagTargets   = @()
$markerTargets = @()
foreach ($v in $allValues) {
    $kind = Get-UpdateKind -Name $v.Name
    $tag = ''
    if ($kind -eq 'flag') {
        $tag = '  <== 更新开关值'
        $flagTargets += $v
    } elseif ($kind -eq 'marker') {
        $tag = '  <== 状态标记(不自动改)'
        $markerTargets += $v
    }
    Write-Host ("  {0,-24} {1,-14} {2}{3}" -f $v.Name, $v.Kind, $v.Value, $tag)
}

Write-Host ("`n[筛选] 更新开关值 {0} 个；状态标记 {1} 个。" -f $flagTargets.Count, $markerTargets.Count)


# ---------- list ----------
if ($Action -eq 'list') {
    Write-Host "`n[提示] 以上为只读枚举。执行 -Action disable 只会把『更新开关值』置 0；"
    Write-Host "       『状态标记』保持不动（清零可能触发立即检查）。"
    return
}


# ---------- disable ----------
if ($Action -eq 'disable') {
    # 预拼状态标记名串，供提示使用（避免在 Write-Host 里混用 -f 与 -join 造成歧义）
    $markerNames = ''
    if ($markerTargets.Count -gt 0) {
        $markerNames = ($markerTargets | ForEach-Object { $_.Name }) -join ', '
    }

    # 只对「开关值」生成计划；状态标记不动
    $plan = @()
    foreach ($t in $flagTargets) {
        $newVal = Get-DisableValue -Kind $t.Kind
        if ($null -eq $newVal) {
            Write-Warning "  跳过 $($t.Name)：类型 $($t.Kind) 不支持自动改写。"
            continue
        }
        $plan += [pscustomobject]@{ Name = $t.Name; Kind = $t.Kind; Old = $t.Value; New = $newVal }
    }

    # 一个开关都没命中时，按附录 A 确认的键名兜底
    $useFallback = ($plan.Count -eq 0)
    if ($useFallback) {
        $plan += [pscustomobject]@{ Name = 'CheckUpdate';  Kind = 'DWord'; Old = '(不存在)'; New = 0 }
        $plan += [pscustomobject]@{ Name = 'CheckUpdtVM';  Kind = 'DWord'; Old = '(不存在)'; New = 0 }
    }

    if ($WhatIf) {
        Write-Host "`n[预览] 计划改动（未写注册表）："
        foreach ($p in $plan) {
            Write-Host ("  {0,-24} {1,-14} {2}  ->  {3}" -f $p.Name, $p.Kind, $p.Old, $p.New)
        }
        if ($useFallback) {
            Write-Host "  (未发现已有更新开关值，将新建上述标准值)"
        }
        if ($markerTargets.Count -gt 0) {
            Write-Host ("`n[注意] 检测到 {0} 个状态标记（{1}），按设计不改写。" -f $markerTargets.Count, $markerNames)
        }
        return
    }

    # 备份
    $bak = Backup-Key
    Write-Host "`n[备份] 注册表键已导出：$bak"

    # 写入
    foreach ($p in $plan) {
        if ($p.Kind -eq 'DWord') {
            New-ItemProperty -LiteralPath $PsKeyPath -Name $p.Name -PropertyType DWord -Value ([int]$p.New) -Force | Out-Null
        } elseif ($p.Kind -eq 'QWord') {
            New-ItemProperty -LiteralPath $PsKeyPath -Name $p.Name -PropertyType QWord -Value ([int64]$p.New) -Force | Out-Null
        } elseif ($p.Kind -eq 'String' -or $p.Kind -eq 'ExpandString') {
            New-ItemProperty -LiteralPath $PsKeyPath -Name $p.Name -PropertyType String -Value ([string]$p.New) -Force | Out-Null
        }
        Write-Host "[完成] $($p.Name) : $($p.Old) -> $($p.New)"
    }

    Write-Host "`n[完成] 已关闭 $($plan.Count) 个更新开关值。"
    if ($markerTargets.Count -gt 0) {
        Write-Host ("[注意] 有 {0} 个状态标记未改动：{1}。清零可能触发立即检查，故保留。" -f $markerTargets.Count, $markerNames)
    }

    # 验证方法（诚实版）
    Write-Host "`n[验证方法]"
    Write-Host "  1) IDM -> 选项(Options) -> 常规/General，看『自动检查更新』是否未勾选。"
    Write-Host "  2) ProcMon 过滤 Process Name is IDMan.exe + Operation is TCP Connect，"
    Write-Host "     观察启动后 ~4 分钟内是否仍连 update.internetdownloadmanager.com。"
    Write-Host "     —— 若仍连，说明注册表开关未生效或值名已变，应改用网络层封锁。"
    Write-Host "  3) 想真正闭环：netblock.ps1 封锁 update.internetdownloadmanager.com。"
    Write-Host "  4) 如需恢复：-Action restore 导入最近备份。"
    return
}
