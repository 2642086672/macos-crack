<#
.SYNOPSIS
    IDM 解锁工具 —— 一键入口（对应 macOS 项目的 install.sh）

.DESCRIPTION
    自动检测 IDM 安装位置与版本，按版本选择成功率最高的路径：

      6.42 及以前   → 试用重置（有效）
      6.43 b<=10    → 试用重置（大概率有效，检测强度已提高）
      6.43 b>=11    → 二进制补丁（该版本无 Serial 即弹注册框，重置失效）
      任意版本      → hosts 封锁（零侵入，只降频不解决）

    不做任何"猜测式"操作：找不到 exe、读不出元数据，一律中止并说明原因。

.PARAMETER Mode
    auto   按版本自动选择（默认）
    trial  只做试用重置
    patch  只做二进制补丁（需要先扫描定位）
    hosts  只做 hosts 封锁
    status 只查看当前状态

.PARAMETER IdmDir
    IDM 安装目录。默认依次探测 Program Files、Program Files (x86) 与注册表 ExePath。

.PARAMETER WhatIf
    预览模式，不写入任何内容。

.EXAMPLE
    .\install.ps1
    自动检测版本并走对应路径

.EXAMPLE
    .\install.ps1 -Mode status
    只看状态，不动任何东西

.NOTES
    需要 Windows PowerShell 5.1 或更高。hosts 与防火墙操作需要管理员权限。
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('auto', 'trial', 'patch', 'hosts', 'status')]
    [string]$Mode = 'auto',

    [string]$IdmDir = '',

    [switch]$NoLaunch
)

$ErrorActionPreference = 'Continue'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ToolsDir  = Join-Path $ScriptDir 'tools'

function Write-Step { param([string]$T) Write-Host "`n[>] $T" -ForegroundColor Cyan }
function Write-Ok   { param([string]$T) Write-Host "  [OK] $T" -ForegroundColor Green }
function Write-Warn2{ param([string]$T) Write-Host "  [!]  $T" -ForegroundColor Yellow }
function Write-Err2 { param([string]$T) Write-Host "  [X]  $T" -ForegroundColor Red }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 依次探测：显式参数 → 注册表 ExePath → 两个标准安装目录
function Find-IdmDir {
    param([string]$Hint)

    if ($Hint -and (Test-Path (Join-Path $Hint 'IDMan.exe'))) { return $Hint }

    $reg = 'HKCU:\Software\DownloadManager'
    if (Test-Path $reg) {
        $exePath = (Get-ItemProperty -Path $reg -Name 'ExePath' -ErrorAction SilentlyContinue).ExePath
        if ($exePath -and (Test-Path $exePath)) { return (Split-Path -Parent $exePath) }
    }

    $cands = @(
        (Join-Path $env:ProgramFiles 'Internet Download Manager'),
        (Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path (Join-Path $c 'IDMan.exe'))) { return $c }
    }
    return $null
}

# 读版本：FileVersion 可能带 " (build 11)" 后缀，必须用正则取前三段
function Get-IdmVersion {
    param([string]$ExePath)
    $r = [pscustomobject]@{ Raw = $null; Major = 0; Minor = 0; Build = 0; Parsed = $false }
    if (-not (Test-Path $ExePath)) { return $r }
    $vi = (Get-Item $ExePath).VersionInfo
    $raw = $vi.FileVersion
    if ([string]::IsNullOrEmpty($raw)) { $raw = $vi.ProductVersion }
    if ([string]::IsNullOrEmpty($raw)) { return $r }
    $r.Raw = $raw
    $m = [regex]::Match($raw, '^\s*(\d+)[\.,]\s*(\d+)[\.,]\s*(\d+)')
    if ($m.Success) {
        $r.Major = [int]$m.Groups[1].Value
        $r.Minor = [int]$m.Groups[2].Value
        $r.Build = [int]$m.Groups[3].Value
        $r.Parsed = $true
    }
    return $r
}

# 给出该版本适合走哪条路
function Get-RecommendedMode {
    param($Ver)
    if (-not $Ver.Parsed) { return 'patch' }
    if ($Ver.Major -gt 6) { return 'patch' }
    if ($Ver.Major -eq 6 -and $Ver.Minor -gt 43) { return 'patch' }
    if ($Ver.Major -eq 6 -and $Ver.Minor -eq 43 -and $Ver.Build -ge 11) { return 'patch' }
    return 'trial'
}

# ---------- 主流程 ----------

Write-Host ''
Write-Host '================================================' -ForegroundColor Cyan
Write-Host '  IDM 解锁工具  install.ps1' -ForegroundColor Cyan
Write-Host ('  时间 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
Write-Host '================================================' -ForegroundColor Cyan

Write-Step '环境检查'
$admin = Test-Admin
if ($admin) { Write-Ok '管理员权限' } else { Write-Warn2 '普通用户权限（hosts / 防火墙操作会失败）' }

$dir = Find-IdmDir -Hint $IdmDir
if (-not $dir) {
    Write-Err2 '找不到 IDM 安装目录'
    Write-Host '    已尝试：注册表 ExePath、Program Files、Program Files (x86)' -ForegroundColor Gray
    Write-Host '    装在其他位置的，用 -IdmDir 显式指定，例如：' -ForegroundColor Gray
    Write-Host '      .\install.ps1 -IdmDir "D:\IDM\Internet Download Manager"' -ForegroundColor Gray
    exit 2
}
$exe = Join-Path $dir 'IDMan.exe'
Write-Ok "安装目录 $dir"

$ver = Get-IdmVersion -ExePath $exe
if ($ver.Parsed) {
    Write-Ok ('版本 ' + $ver.Raw + '  (' + $ver.Major + '.' + $ver.Minor + '.' + $ver.Build + ')')
} else {
    Write-Warn2 '版本读取失败，后续按最新版保守处理'
}

$recommend = Get-RecommendedMode -Ver $ver
Write-Ok "推荐路径 $recommend"

if ($Mode -eq 'auto') { $Mode = $recommend }

Write-Step ('执行模式 ' + $Mode)
switch ($Mode) {
    'status' {
        & (Join-Path $ScriptDir 'idm-fix.ps1') -Action Status
    }
    'trial' {
        $t = Join-Path $ToolsDir 'trial_reset.ps1'
        if (-not (Test-Path $t)) { Write-Err2 "缺少 $t"; exit 2 }
        $args = @('-IdmDir', $dir)
        if ($NoLaunch) { $args += '-NoLaunch' }
        if ($ver.Parsed) { $args += @('-AssumeVersion', $ver.Raw) }
        & $t @args
    }
    'patch' {
        $p = Join-Path $ToolsDir 'idm_patcher.py'
        if (-not (Test-Path $p)) { Write-Err2 "缺少 $p"; exit 2 }
        Write-Host '  二进制补丁需要两步：先扫描定位，再确认写入' -ForegroundColor Gray
        Write-Host "  第 1 步（只读，不修改）：" -ForegroundColor Gray
        Write-Host "    python `"$p`" --exe `"$exe`" --scan-only --verbose" -ForegroundColor White
        Write-Host "  第 2 步（确认候选后写入）：" -ForegroundColor Gray
        Write-Host "    python `"$p`" --exe `"$exe`" --apply <序号>" -ForegroundColor White
        Write-Host ''
        Write-Host '  为什么不在脚本里自动挑候选：改错位置的代价比不改大得多，' -ForegroundColor Gray
        Write-Host '  序号必须由人看过上下文再决定。' -ForegroundColor Gray
    }
    'hosts' {
        $n = Join-Path $ToolsDir 'netblock.ps1'
        if (-not (Test-Path $n)) { Write-Err2 "缺少 $n"; exit 2 }
        & $n -Action add
    }
}

Write-Host ''
Write-Host '------------------------------------------------' -ForegroundColor DarkGray
Write-Host '  后续：' -ForegroundColor Gray
Write-Host '    查看状态    .\install.ps1 -Mode status' -ForegroundColor Gray
Write-Host '    还原全部    .\revert.ps1' -ForegroundColor Gray
Write-Host '    技术细节    README.md / docs\' -ForegroundColor Gray
Write-Host '------------------------------------------------' -ForegroundColor DarkGray
