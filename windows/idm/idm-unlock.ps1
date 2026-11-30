#Requires -Version 5.1
<#
.SYNOPSIS
    IDM 解锁工具包 —— 交互式总控入口。

.DESCRIPTION
    把 tools\ 下的各个功能模块串成一个菜单。所有模块都是独立脚本，
    本文件只负责检测环境、拼参数、调用、汇总结果，不内联任何实际修改逻辑。

.PARAMETER Root
    工具包根目录，默认为本脚本所在目录。

.PARAMETER NoPause
    执行完动作后不等待回车，适合被其它脚本或 CI 调用。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\idm-unlock.ps1

.EXAMPLE
    .\idm-unlock.ps1 -NoPause
#>
[CmdletBinding()]
param(
    [string]$Root,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ---------------------------------------------------------------------------
# 路径初始化：$PSScriptRoot 在 -File 方式下可用，被 dot-source 时退回当前目录
# ---------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($Root)) {
    if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        $Root = (Get-Location).Path
    }
    else {
        $Root = $PSScriptRoot
    }
}

$script:Root      = (Resolve-Path -LiteralPath $Root).Path
$script:ToolsDir  = Join-Path $script:Root 'tools'
$script:BackupDir = Join-Path $script:Root 'backup'
$script:LogFile   = Join-Path $script:Root 'idm-unlock.log'
$script:IsAdmin   = $false

# ---------------------------------------------------------------------------
# 输出封装：控制台着色 + 同步落盘日志（日志一律 UTF-8，便于事后比对）
# ---------------------------------------------------------------------------
function Write-Log {
    param([string]$Level, [string]$Text)
    try {
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Text
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    catch {
        # 日志写不进去不能影响主流程
    }
}

function Write-Title {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=' * 62) -ForegroundColor DarkCyan
    Write-Host ("  " + $Text) -ForegroundColor Cyan
    Write-Host ('=' * 62) -ForegroundColor DarkCyan
    Write-Log 'TITLE' $Text
}

function Write-Step {
    param([string]$Text)
    Write-Host ("  -> " + $Text) -ForegroundColor Cyan
    Write-Log 'STEP' $Text
}

function Write-Ok {
    param([string]$Text)
    Write-Host ("  [OK] " + $Text) -ForegroundColor Green
    Write-Log 'OK' $Text
}

function Write-Warn {
    param([string]$Text)
    Write-Host ("  [!!] " + $Text) -ForegroundColor Yellow
    Write-Log 'WARN' $Text
}

function Write-Err {
    param([string]$Text)
    Write-Host ("  [XX] " + $Text) -ForegroundColor Red
    Write-Log 'ERROR' $Text
}

function Write-Dim {
    param([string]$Text)
    Write-Host ("       " + $Text) -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
# 环境检测
# ---------------------------------------------------------------------------
function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch {
        return $false
    }
}

function Assert-Admin {
    param([string]$Feature)
    if ($script:IsAdmin) {
        return $true
    }
    Write-Warn ("“" + $Feature + "” 需要管理员权限，当前会话不是管理员。")
    Write-Dim  '右键“以管理员身份运行” PowerShell 后重新启动本脚本，或执行：'
    Write-Dim ('Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile","-ExecutionPolicy","Bypass","-File","' + $PSCommandPath + '"')
    return $false
}

function Get-PythonCommand {
    # 优先 py -3（Windows 官方启动器），再退回 python；都不可用返回 $null
    $candidates = @(
        @{ Exe = 'py';     Prefix = @('-3') },
        @{ Exe = 'python'; Prefix = @() }
    )
    foreach ($c in $candidates) {
        $cmd = Get-Command $c.Exe -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            try {
                $probe = & $c.Exe @($c.Prefix + @('--version')) 2>&1
                if ($LASTEXITCODE -eq 0) {
                    return ,@($c.Exe, $c.Prefix)
                }
            }
            catch {
                continue
            }
        }
    }
    return $null
}

function Find-IdmPath {
    # 依次探测常见安装位置，找不到返回 $null，由用户手动输入
    $candidates = New-Object System.Collections.Generic.List[string]

    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, 'C:\Program Files', 'D:\Program Files')
    foreach ($r in $roots) {
        if ([string]::IsNullOrWhiteSpace($r)) { continue }
        $candidates.Add((Join-Path $r 'Internet Download Manager\IDMan.exe'))
    }

    # 注册表卸载项里取 InstallLocation（IDM 的键名是 IDMan）
    $regPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\IDMan',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\IDMan'
    )
    foreach ($rp in $regPaths) {
        try {
            $item = Get-ItemProperty -LiteralPath $rp -ErrorAction Stop
            if ($null -ne $item.InstallLocation -and $item.InstallLocation.Trim().Length -gt 0) {
                $candidates.Add((Join-Path $item.InstallLocation 'IDMan.exe'))
            }
        }
        catch {
            # 键不存在属正常情况
        }
    }

    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# 模块调用
# ---------------------------------------------------------------------------
function Resolve-ToolPath {
    param([string]$Name)
    $full = Join-Path $script:ToolsDir $Name
    if (Test-Path -LiteralPath $full) {
        return (Resolve-Path -LiteralPath $full).Path
    }
    return $null
}

<#
    调用约定（与各模块 param() 严格对齐，README 有完整表格）：
      trial_reset.ps1     -NoLaunch
      netblock.ps1        -Action add|remove|list
      firewall.ps1        -Action add|remove|list
      disable_update.ps1  -Action list|disable|restore
      register_task.ps1   -Time HH:mm | -Remove
      idm_patcher.py      --exe <路径> --scan-only|--apply N|--restore
    ps1 若抛参数绑定异常，降级为无参调用并留 WARN；py 不降级，非零退出即判失败。
#>
function Invoke-Tool {
    param(
        [string]$Name,
        [string[]]$Arguments = @()
    )

    $path = Resolve-ToolPath $Name
    if ($null -eq $path) {
        Write-Warn ("该模块未生成：tools\" + $Name)
        return $false
    }

    $ext = [System.IO.Path]::GetExtension($path).ToLowerInvariant()
    $display = 'tools\' + $Name
    if ($Arguments.Count -gt 0) {
        $display = $display + ' ' + ($Arguments -join ' ')
    }
    Write-Dim ("执行：" + $display)

    Push-Location $script:Root
    try {
        if ($ext -eq '.ps1') {
            try {
                & $path @Arguments
                if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
                    Write-Warn ($Name + " 返回码 " + $LASTEXITCODE)
                    return $false
                }
                Write-Ok ($Name + ' 执行完成')
                return $true
            }
            catch [System.Management.Automation.ParameterBindingException] {
                Write-Warn ($Name + ' 不接受上述参数，改为无参调用')
                & $path
                Write-Ok ($Name + ' 执行完成（无参模式）')
                return $true
            }
        }
        elseif ($ext -eq '.py') {
            $py = Get-PythonCommand
            if ($null -eq $py) {
                Write-Err '未找到 Python（py -3 / python 均不可用），无法运行 ' + $Name
                return $false
            }
            $exe    = $py[0]
            $prefix = $py[1]

            & $exe @($prefix + @($path) + $Arguments)
            if ($LASTEXITCODE -ne 0) {
                Write-Err ($Name + ' 执行失败，退出码 ' + $LASTEXITCODE)
                return $false
            }
            Write-Ok ($Name + ' 执行完成')
            return $true
        }
        else {
            Write-Err ('不支持的文件类型：' + $ext)
            return $false
        }
    }
    catch {
        Write-Err ($Name + ' 抛出异常：' + $_.Exception.Message)
        return $false
    }
    finally {
        Pop-Location
    }
}

function Confirm-Action {
    param([string]$Prompt)
    if ($NoPause) { return $true }
    $ans = Read-Host ("  " + $Prompt + " [y/N]")
    if ($null -eq $ans) { return $false }
    return ($ans.Trim().ToLowerInvariant() -eq 'y')
}

# ---------------------------------------------------------------------------
# 菜单动作
# ---------------------------------------------------------------------------
function Invoke-TrialReset {
    Write-Title '1) 重置试用期'
    if (-not (Assert-Admin '重置试用')) { return }

    Write-Step '结束 IDM 进程（避免注册表键被占用）'
    try {
        Get-Process -Name 'IDMan' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Get-Process -Name 'IDMBroker' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    catch {
        Write-Dim '进程结束阶段跳过。'
    }

    Write-Step '特征匹配清理 CLSID 注册项、回退试用计数、清空 AppData 缓存'
    $ok = Invoke-Tool 'trial_reset.ps1' @('-NoLaunch')

    if ($ok) {
        Write-Ok '试用期已重置。手动启动 IDM 后检查“关于”页的剩余天数。'
        Write-Dim '如需定位新版本新增的写入点，单独运行 tools\find_writes.ps1（交互式快照对比）。'
    }
    else {
        Write-Warn '重置未完成，请确认 tools\trial_reset.ps1 存在且管理员权限已生效。'
    }
}

function Invoke-Hosts {
    Write-Title '2) 修改 hosts（屏蔽授权校验域名）'
    if (-not (Assert-Admin '修改 hosts')) { return }

    Write-Step '备份 hosts 并写入屏蔽条目'
    $ok = Invoke-Tool 'netblock.ps1' @('-Action', 'add')

    if ($ok) {
        Write-Ok 'hosts 已更新，执行 ipconfig /flushdns 生效。'
        try {
            & ipconfig /flushdns | Out-Null
            Write-Ok 'DNS 缓存已刷新。'
        }
        catch {
            Write-Warn 'DNS 缓存刷新失败，可手动执行 ipconfig /flushdns。'
        }
    }
    else {
        Write-Warn 'hosts 写入失败，检查文件是否被安全软件锁定（见 README FAQ）。'
    }
}

function Invoke-Firewall {
    Write-Title '3) 添加防火墙规则（阻断授权服务器出站）'
    if (-not (Assert-Admin '添加防火墙规则')) { return }

    Write-Step '创建出站阻断规则'
    $ok = Invoke-Tool 'firewall.ps1' @('-Action', 'add')

    if ($ok) {
        Write-Ok '防火墙规则已创建，规则名前缀 IDM-BLOCK-，可用菜单 7 批量删除。'
    }
    else {
        Write-Warn '规则创建失败，确认 Windows Firewall 服务（MpsSvc）处于运行状态。'
    }
}

function Invoke-DisableUpdate {
    Write-Title '4) 关闭自动更新'
    if (-not (Assert-Admin '关闭自动更新')) { return }

    Write-Step '写入更新策略、停用更新检查计划任务'
    $ok = Invoke-Tool 'disable_update.ps1' @('-Action', 'disable')

    if ($ok) {
        Write-Ok '自动更新已关闭。'
    }
    else {
        Write-Warn '更新策略写入失败，可手动检查 IDM 选项 → 常规 → 取消“自动检查更新”。'
    }

    if (Confirm-Action '是否注册每月自动重置试用的计划任务（任务名 IDM-TrialReset，每月 1 号 03:00）？') {
        $task = Invoke-Tool 'register_task.ps1' @('-Time', '03:00')
        if ($task) {
            Write-Ok '计划任务已注册。'
        }
        else {
            Write-Warn '计划任务注册失败，可稍后单独运行 tools\register_task.ps1。'
        }
    }
}

function Invoke-Patch {
    Write-Title '5) 分析 PE 并打补丁'

    $idm = Find-IdmPath
    if ($null -eq $idm) {
        Write-Warn '未在默认路径找到 IDMan.exe。'
        $userPath = Read-Host '  请输入 IDMan.exe 完整路径（直接回车放弃）'
        if ([string]::IsNullOrWhiteSpace($userPath)) {
            Write-Warn '已取消。'
            return
        }
        $userPath = $userPath.Trim('"', ' ')
        if (-not (Test-Path -LiteralPath $userPath)) {
            Write-Err ('路径不存在：' + $userPath)
            return
        }
        $idm = (Resolve-Path -LiteralPath $userPath).Path
    }

    Write-Dim ('目标：' + $idm)
    $ver = '未知'
    try {
        $ver = (Get-Item -LiteralPath $idm).VersionInfo.FileVersion
    }
    catch {
        $ver = '未知'
    }
    Write-Dim ('版本：' + $ver)

    if (-not (Confirm-Action '打补丁前请确认 IDM 已完全退出，是否继续？')) { return }

    Write-Step '第一阶段：扫描特征，列出候选补丁点（只读，不写入）'
    $scanned = Invoke-Tool 'idm_patcher.py' @('--exe', $idm, '--scan-only', '-v')
    if (-not $scanned) {
        Write-Warn '扫描失败。常见原因：版本特征不匹配、文件被占用、Python 依赖缺失。'
        return
    }

    if ($NoPause) {
        Write-Dim '无交互模式：扫描完成即结束，写入请带 --apply 手动执行。'
        return
    }

    Write-Dim '请查看上方候选表（含序号、置信度、RVA、原字节）。'
    $pick = Read-Host '  输入要写入的候选序号（如 1 或 1,3，直接回车跳过写入）'
    if ([string]::IsNullOrWhiteSpace($pick)) {
        Write-Warn '已跳过写入，仅完成扫描。'
        return
    }
    $pick = $pick.Trim()

    if (-not (Assert-Admin '写入补丁（Program Files 需要写权限）')) { return }

    Write-Step ('第二阶段：应用候选 ' + $pick + '（自动备份原文件）')
    $applied = Invoke-Tool 'idm_patcher.py' @('--exe', $idm, '--apply', $pick)

    if ($applied) {
        Write-Ok '补丁已写入。原文件备份在 IDMan.exe 同目录（*.bak.<时间戳>）。'
        Write-Dim '验证：重新运行 --scan-only 看目标处字节是否已改变，再启动 IDM 看授权状态。'
    }
    else {
        Write-Warn '写入失败。可能被杀软拦截，或候选序号对应的字节已被占用（见 README FAQ）。'
    }
}

function Invoke-All {
    Write-Title '6) 全部执行'
    Write-Dim '将依次执行：重置试用 → 改 hosts → 防火墙 → 关更新 → PE 补丁'
    if (-not (Confirm-Action '确认按顺序执行上述全部步骤？')) {
        Write-Warn '已取消。'
        return
    }

    $results = New-Object System.Collections.Generic.List[string]

    try { Invoke-TrialReset } catch { Write-Err ('步骤 1 异常：' + $_.Exception.Message) }
    try { Invoke-Hosts }      catch { Write-Err ('步骤 2 异常：' + $_.Exception.Message) }
    try { Invoke-Firewall }   catch { Write-Err ('步骤 3 异常：' + $_.Exception.Message) }
    try { Invoke-DisableUpdate } catch { Write-Err ('步骤 4 异常：' + $_.Exception.Message) }
    try { Invoke-Patch }      catch { Write-Err ('步骤 5 异常：' + $_.Exception.Message) }

    Write-Title '执行完毕'
    Write-Dim '逐项结果见上方输出与 idm-unlock.log。'
}

function Restore-TrialRegistry {
    # trial_reset.ps1 把被删的注册表分支导出为 backup\reg-<时间戳>-<名称>.reg
    # 回滚就是把这些 .reg 按时间正序重新导入，恢复被删的键值
    if (-not (Test-Path -LiteralPath $script:BackupDir)) {
        Write-Warn '未找到 backup\ 目录，无注册表备份可导入。'
        return $false
    }

    $regs = @(Get-ChildItem -LiteralPath $script:BackupDir -Filter 'reg-*.reg' -File -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime)
    if ($regs.Count -eq 0) {
        Write-Warn 'backup\ 中没有 reg-*.reg 备份，试用注册表项无法自动还原。'
        return $false
    }

    $failed = 0
    foreach ($r in $regs) {
        Write-Dim ('导入 ' + $r.Name)
        try {
            & reg.exe import $r.FullName | Out-Null
            if ($LASTEXITCODE -ne 0) { $failed++ }
        }
        catch {
            $failed++
        }
    }

    if ($failed -gt 0) {
        Write-Warn ('有 ' + $failed + ' 个 .reg 导入失败，可能是权限不足或键被占用。')
        return $false
    }
    Write-Ok ('已导入 ' + $regs.Count + ' 个注册表备份。')
    return $true
}

function Invoke-RollbackAll {
    Write-Title '7) 回滚全部'
    if (-not (Assert-Admin '回滚')) { return }
    if (-not (Confirm-Action '将撤销计划任务、更新策略、防火墙、hosts、试用改动与二进制补丁，确认？')) {
        Write-Warn '已取消。'
        return
    }

    Write-Step '移除计划任务 IDM-TrialReset'
    Invoke-Tool 'register_task.ps1' @('-Remove') | Out-Null

    Write-Step '恢复自动更新策略'
    Invoke-Tool 'disable_update.ps1' @('-Action', 'restore') | Out-Null

    Write-Step '删除防火墙规则 IDM-BLOCK-*'
    Invoke-Tool 'firewall.ps1' @('-Action', 'remove') | Out-Null

    Write-Step '还原 hosts'
    Invoke-Tool 'netblock.ps1' @('-Action', 'remove') | Out-Null
    try {
        & ipconfig /flushdns | Out-Null
    }
    catch {
        Write-Dim 'DNS 缓存刷新跳过。'
    }

    Write-Step '导入试用重置前的注册表备份'
    Restore-TrialRegistry | Out-Null

    Write-Step '还原 IDMan.exe 备份'
    Invoke-Tool 'idm_patcher.py' @('--restore') | Out-Null

    Write-Ok '回滚流程结束。建议重启 IDM 验证状态。'
}

# ---------------------------------------------------------------------------
# 主菜单
# ---------------------------------------------------------------------------
function Show-Menu {
    Write-Host ''
    Write-Host '  ┌──────────────────────────────────────────────────────┐' -ForegroundColor DarkCyan
    Write-Host '  │            IDM 解锁工具包  ·  总控菜单               │' -ForegroundColor Cyan
    Write-Host '  ├──────────────────────────────────────────────────────┤' -ForegroundColor DarkCyan
    Write-Host '  │  1) 重置试用           2) 改 hosts                   │' -ForegroundColor White
    Write-Host '  │  3) 加防火墙规则       4) 关自动更新                 │' -ForegroundColor White
    Write-Host '  │  5) 分析 PE 并打补丁   6) 全部执行                   │' -ForegroundColor White
    Write-Host '  │  7) 回滚全部           0) 退出                       │' -ForegroundColor White
    Write-Host '  └──────────────────────────────────────────────────────┘' -ForegroundColor DarkCyan

    if ($script:IsAdmin) {
        Write-Host '   权限：管理员' -ForegroundColor Green
    }
    else {
        Write-Host '   权限：普通用户（1/2/3/4/7 需要管理员）' -ForegroundColor Yellow
    }
}

function Start-Main {
    Write-Title 'IDM 解锁工具包'
    Write-Dim ('根目录：' + $script:Root)

    if (-not (Test-Path -LiteralPath $script:ToolsDir)) {
        Write-Err '未找到 tools\ 目录，请确认脚本放在工具包根目录下。'
        return
    }

    $script:IsAdmin = Test-Admin
    if (-not $script:IsAdmin) {
        Write-Warn '当前不是管理员，涉及注册表/hosts/防火墙的项会被跳过。'
    }

    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($m in @('trial_reset.ps1', 'find_writes.ps1', 'netblock.ps1', 'firewall.ps1', 'disable_update.ps1', 'register_task.ps1', 'idm_patcher.py')) {
        if ($null -eq (Resolve-ToolPath $m)) { $missing.Add($m) }
    }
    if ($missing.Count -gt 0) {
        Write-Warn ('以下模块尚未生成：' + ($missing -join ', '))
        Write-Dim '对应菜单项会在执行时提示“该模块未生成”。'
    }

    $exit = $false
    while (-not $exit) {
        Show-Menu
        $sel = Read-Host '  请选择'
        if ($null -eq $sel) { $sel = '' }
        $sel = $sel.Trim()

        switch ($sel) {
            '1' { Invoke-TrialReset }
            '2' { Invoke-Hosts }
            '3' { Invoke-Firewall }
            '4' { Invoke-DisableUpdate }
            '5' { Invoke-Patch }
            '6' { Invoke-All }
            '7' { Invoke-RollbackAll }
            '0' { $exit = $true }
            default { Write-Warn ('无效选项：' + $sel) }
        }

        if (-not $exit -and -not $NoPause) {
            Read-Host '  按回车返回主菜单' | Out-Null
        }
    }

    Write-Host ''
    Write-Host '  已退出。日志：' -NoNewline -ForegroundColor DarkGray
    Write-Host $script:LogFile -ForegroundColor DarkGray
}

Start-Main
