<#
.SYNOPSIS
    IDM 网络层封锁 —— Windows 防火墙出站规则管理。

.DESCRIPTION
    为 IDM 主程序 IDMan.exe 与集成模块 IDMIntegrator64.exe（存在时一并包含）
    创建出站阻断规则，规则名统一以 IDM-BLOCK- 前缀命名，便于批量删除。

    【副作用说明 —— 重要，与最初设想不同】
    本规则是「按程序」阻断 IDMan.exe 的全部出站 TCP/UDP，等于把 IDM 整个进程
    断网。IDM 的下载引擎就是 IDMan.exe 自己：浏览器把 URL 交给 IDM 后，是
    IDMan.exe 主动连下载服务器做多线程下载的，并不走浏览器/系统栈。所以：
      - 断掉：授权校验（registeridm.com / tonec.com）、版本更新检查
              （update.internetdownloadmanager.com）、浏览器接管握手、
              IDM 网络统计 —— 以及 **IDM 的实际下载本身**，全部无法联网。
      - 结论：这是把 IDM 彻底离线的粗粒度手段。想「只挡授权/更新、保留正常
              下载」，请用 netblock.ps1 做域名级 hosts 封锁，那才是精确到
              端点的方案；本脚本适合在「接受 IDM 完全离线」或需要双保险时使用。
    如需恢复联网，执行 -Action remove 即可。

.PARAMETER Action
    add    创建/重建出站阻断规则（重复执行安全，会先删除同名旧规则）
    remove 删除所有 IDM-BLOCK- 前缀规则
    list   只读预览：列出当前 IDM-BLOCK- 规则（默认）

.PARAMETER WhatIf
    安全预览：只打印将要创建/删除的规则，不实际改动防火墙。

.PARAMETER IdmDir
    手动指定 IDM 安装目录（当自动探测失败时使用）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File firewall.ps1 -Action list
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File firewall.ps1 -Action add -WhatIf
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File firewall.ps1 -Action add
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File firewall.ps1 -Action remove
#>
[CmdletBinding()]
param(
    [ValidateSet('add', 'remove', 'list')]
    [string]$Action = 'list',

    # 安全预览
    [switch]$WhatIf,

    # 手动指定 IDM 安装目录
    [string]$IdmDir = ''
)

$ErrorActionPreference = 'Stop'
# 关闭 cmdlet 进度条，避免批量删除时输出被进度条刷乱
$ProgressPreference = 'SilentlyContinue'

# 规则名前缀：批量删除靠它
$RulePrefix = 'IDM-BLOCK-'
# 需要封锁的可执行文件名
$TargetExeNames = @('IDMan.exe', 'IDMIntegrator64.exe', 'IDMIntegrator.exe')


# ---------------------------------------------------------------------------
# 管理员检测
# ---------------------------------------------------------------------------
function Test-IsAdministrator {
    try {
        $id  = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pri = New-Object Security.Principal.WindowsPrincipal($id)
        return $pri.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# 探测 IDM 可执行文件路径
# ---------------------------------------------------------------------------
function Find-IdmExecutables {
    param([string]$DirHint)

    $dirs = @()
    if (-not [string]::IsNullOrWhiteSpace($DirHint)) { $dirs += $DirHint }
    # 装在非默认盘时上面两级会落空；IDM 自己记录的 ExePath 能反推出真实目录
    $dmExe = (Get-ItemProperty 'HKCU:\Software\DownloadManager' -Name 'ExePath' -ErrorAction SilentlyContinue).ExePath
    if ($dmExe -and (Test-Path -LiteralPath $dmExe)) {
        $dirs += (Split-Path -Parent $dmExe)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        $dirs += (Join-Path $env:ProgramFiles 'Internet Download Manager')
    }
    if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles(x86)})) {
        $dirs += (Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager')
    }

    $found = @()
    foreach ($dir in $dirs) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($name in $TargetExeNames) {
            $p = Join-Path $dir $name
            if (Test-Path -LiteralPath $p) { $found += $p }
        }
        if ($found.Count -gt 0) { break }   # 命中首个有效目录即停止
    }
    return , $found
}

# ---------------------------------------------------------------------------
# 列出 IDM-BLOCK- 规则
# ---------------------------------------------------------------------------
function Get-IdmBlockRules {
    try {
        return @(Get-NetFirewallRule -DisplayName ($RulePrefix + '*') -ErrorAction Stop)
    } catch {
        return @()
    }
}


# ===========================================================================
# 主流程
# ===========================================================================
$isAdmin = Test-IsAdministrator

Write-Host ("=" * 64)
Write-Host " IDM 防火墙出站封锁  |  动作: $Action"
Write-Host " 规则前缀 : $RulePrefix"
Write-Host " 管理员   : $isAdmin"
Write-Host ("=" * 64)

# 检查防火墙服务是否可用
$netCmd = Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue
if ($null -eq $netCmd -and $Action -ne 'list') {
    throw "未找到 NetSecurity 模块（New-NetFirewallRule）。请确认系统为 Windows 8/Server 2012 及以上。"
}


# ---------- list ----------
if ($Action -eq 'list') {
    $rules = Get-IdmBlockRules
    if ($rules.Count -eq 0) {
        Write-Host "[提示] 当前没有 IDM-BLOCK- 规则。可执行 -Action add 创建。"
        return
    }
    Write-Host "`n已存在的 IDM-BLOCK 规则："
    foreach ($r in $rules) {
        $prog = ''
        try {
            $af = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $r -ErrorAction Stop
            $prog = $af.Program
        } catch { $prog = '(未知)' }
        Write-Host ("  {0}  方向={1}  动作={2}  启用={3}  程序={4}" -f `
            $r.DisplayName, $r.Direction, $r.Action, $r.Enabled, $prog)
    }
    return
}


# ---------- add / remove 需要管理员 ----------
if (-not $isAdmin -and -not $WhatIf) {
    throw "创建/删除防火墙规则需要管理员权限。请以管理员身份运行，或加 -WhatIf 预览。"
}


# ---------- add ----------
if ($Action -eq 'add') {
    $exes = Find-IdmExecutables -DirHint $IdmDir
    if ($exes.Count -eq 0) {
        if ($WhatIf) {
            Write-Host "`n[预览] 未探测到 IDM 安装目录，以下为默认候选路径（正式执行时需真实存在）："
            if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
                Write-Host ("  " + (Join-Path $env:ProgramFiles 'Internet Download Manager') + "\IDMan.exe")
            }
            if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles(x86)})) {
                Write-Host ("  " + (Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager') + "\IDMan.exe")
                Write-Host ("  " + (Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager') + "\IDMIntegrator64.exe")
            }
            Write-Host "  可用 -IdmDir 指定实际安装目录后重试。"
            return
        }
        throw "未找到 IDMan.exe。请用 -IdmDir 指定 IDM 安装目录，例如 -IdmDir 'C:\Program Files (x86)\Internet Download Manager'。"
    }

    Write-Host "`n将封锁以下程序："
    foreach ($e in $exes) { Write-Host "  $e" }

    $plan = @()
    foreach ($exe in $exes) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($exe)
        $ruleName = $RulePrefix + $base + '-Out'
        $plan += [pscustomobject]@{ RuleName = $ruleName; Exe = $exe }
    }

    if ($WhatIf) {
        Write-Host "`n[预览] 将创建/重建以下出站阻断规则（未改动防火墙）："
        foreach ($p in $plan) {
            Write-Host ("  {0}  ->  Block Outbound  {1}" -f $p.RuleName, $p.Exe)
        }
        return
    }

    foreach ($p in $plan) {
        # 先清同名旧规则，保证幂等且属性最新
        Get-NetFirewallRule -DisplayName $p.RuleName -ErrorAction SilentlyContinue |
            Remove-NetFirewallRule -ErrorAction SilentlyContinue

        New-NetFirewallRule `
            -DisplayName $p.RuleName `
            -Direction Outbound `
            -Program $p.Exe `
            -Action Block `
            -Profile Any `
            -Enabled True `
            -Description 'IDM-BLOCK: 整进程出站阻断(含授权/更新/下载)' | Out-Null

        Write-Host "[完成] 已创建规则: $($p.RuleName)  ($($p.Exe))"
    }

    Write-Host "`n[提示] 规则立即生效。注意：这是整进程阻断，IDM 的全部联网（含实际下载）都会被切断。"
    Write-Host "[提示] 只想挡授权/更新、保留下载：改用 netblock.ps1 的域名级 hosts 封锁。"
    Write-Host "[提示] 如需恢复联网：-Action remove"
    return
}


# ---------- remove ----------
if ($Action -eq 'remove') {
    $rules = Get-IdmBlockRules
    if ($rules.Count -eq 0) {
        Write-Host "[提示] 没有可删除的 IDM-BLOCK- 规则。"
        return
    }

    if ($WhatIf) {
        Write-Host "`n[预览] 将删除以下规则（未改动防火墙）："
        foreach ($r in $rules) { Write-Host ("  {0}" -f $r.DisplayName) }
        return
    }

    foreach ($r in $rules) {
        Remove-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue
        Write-Host "[完成] 已删除规则: $($r.DisplayName)"
    }
    return
}
