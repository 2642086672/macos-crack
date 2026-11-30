<#
.SYNOPSIS
    IDM 解锁工具 —— 完整还原（对应 macOS 项目的 revert.sh）

.DESCRIPTION
    按「先撤网络层、再恢复文件」的顺序还原：
      1. 移除防火墙出站阻断规则（IDM-BLOCK-*）
      2. 移除 hosts 封锁块
      3. 恢复被锁的更新程序写权限
      4. 从 .bak 还原 IDMan.exe（取最新一份）
      5. 从 .reg 还原注册表（列出备份，由用户选择是否导入）

    注册表不自动导入：备份里可能是测试数据，盲目覆盖会让状态更乱。
    需要还原时按提示手动 reg import。

.PARAMETER IdmDir
    IDM 安装目录，默认自动探测（ExePath → Program Files → x86）

.PARAMETER WhatIf
    预览模式，只列出将要执行的动作

.EXAMPLE
    .\revert.ps1
    全部还原
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$IdmDir = ''
)

$ErrorActionPreference = 'Continue'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ToolsDir  = Join-Path $ScriptDir 'tools'
$BackupDir = Join-Path (Split-Path -Parent $ScriptDir) 'backup'

function Write-Step { param([string]$T) Write-Host "`n[>] $T" -ForegroundColor Cyan }
function Write-Ok   { param([string]$T) Write-Host "  [OK] $T" -ForegroundColor Green }
function Write-Warn2{ param([string]$T) Write-Host "  [!]  $T" -ForegroundColor Yellow }
function Write-Err2 { param([string]$T) Write-Host "  [X]  $T" -ForegroundColor Red }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-IdmDir {
    param([string]$Hint)
    if ($Hint -and (Test-Path (Join-Path $Hint 'IDMan.exe'))) { return $Hint }
    $dmExe = (Get-ItemProperty 'HKCU:\Software\DownloadManager' -Name 'ExePath' -ErrorAction SilentlyContinue).ExePath
    if ($dmExe -and (Test-Path -LiteralPath $dmExe)) { return (Split-Path -Parent $dmExe) }
    foreach ($c in @((Join-Path $env:ProgramFiles 'Internet Download Manager'),
                     (Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager'))) {
        if ($c -and (Test-Path (Join-Path $c 'IDMan.exe'))) { return $c }
    }
    return $null
}

Write-Host ''
Write-Host '================================================' -ForegroundColor Cyan
Write-Host '  IDM 解锁工具  revert.ps1' -ForegroundColor Cyan
Write-Host '================================================' -ForegroundColor Cyan

$admin = Test-Admin
$dir = Find-IdmDir -Hint $IdmDir

# ---- 1. 防火墙 ----
Write-Step '防火墙规则'
if (-not $admin) {
    Write-Err2 '需要管理员权限，跳过防火墙还原'
} else {
    $rules = Get-NetFirewallRule -DisplayName 'IDM-BLOCK-*' -ErrorAction SilentlyContinue
    if (-not $rules) {
        Write-Ok '没有 IDM-BLOCK-* 规则'
    } else {
        foreach ($r in $rules) {
            if ($PSCmdlet.ShouldProcess($r.DisplayName, '删除防火墙规则')) {
                Remove-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue
                Write-Ok ("已删除 " + $r.DisplayName)
            }
        }
    }
}

# ---- 2. hosts ----
Write-Step 'hosts 封锁块'
if (-not $admin) {
    Write-Err2 '需要管理员权限，跳过 hosts 还原'
} else {
    $n = Join-Path $ToolsDir 'netblock.ps1'
    if (Test-Path $n) {
        if ($PSCmdlet.ShouldProcess('hosts', '移除 IDM-BLOCK 块')) {
            & $n -Action remove
        }
    } else {
        Write-Warn2 "缺少 netblock.ps1，手动编辑 hosts 删除 # >>> IDM-BLOCK >>> 段落"
    }
}

# ---- 3. 更新程序写权限 ----
Write-Step '更新程序写权限'
if (-not $admin) {
    Write-Err2 '需要管理员权限，跳过'
} elseif ($dir) {
    $updaters = Get-ChildItem $dir -Filter '*update*' -File -ErrorAction SilentlyContinue
    if (-not $updaters) {
        Write-Ok '没有独立的更新程序文件'
    } else {
        foreach ($u in $updaters) {
            try {
                $acl = Get-Acl $u.FullName
                $deny = $acl.Access | Where-Object { $_.AccessControlType -eq 'Deny' }
                foreach ($r in $deny) { [void]$acl.RemoveAccessRule($r) }
                Set-Acl -Path $u.FullName -AclObject $acl
                Write-Ok ("已恢复 " + $u.Name)
            } catch {
                Write-Warn2 ("恢复 " + $u.Name + " 失败: " + $_.Exception.Message)
            }
        }
    }
}

# ---- 4. IDMan.exe ----
Write-Step 'IDMan.exe 还原'
if (-not $dir) {
    Write-Err2 '找不到 IDM 安装目录，跳过'
} else {
    Get-Process -Name 'IDMan','IDMIntegrator64','idmBroker' -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Kill(); Write-Ok ("已结束 " + $_.ProcessName) }
    Start-Sleep -Seconds 1

    $exe = Join-Path $dir 'IDMan.exe'
    $baks = Get-ChildItem $dir -Filter 'IDMan.exe.*.bak' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
    if (-not $baks) {
        Write-Warn2 '没有找到 IDMan.exe.*.bak 备份'
        Write-Host '    若之前用过独立备份，可手动复制：' -ForegroundColor Gray
        Write-Host '      Copy-Item "<你的备份>" "' -ForegroundColor Gray -NoNewline
        Write-Host $exe -ForegroundColor Gray
    } else {
        $src = $baks[0]
        Write-Host ("    最新备份: " + $src.Name + "  " + $src.LastWriteTime) -ForegroundColor Gray
        if ($PSCmdlet.ShouldProcess($exe, '从备份还原')) {
            Copy-Item $src.FullName $exe -Force
            Write-Ok ("已还原，MD5 " + (Get-FileHash $exe -Algorithm MD5).Hash)
        }
    }
}

# ---- 5. 注册表备份（只列出，不自动导入）----
Write-Step '注册表备份'
if (Test-Path $BackupDir) {
    $regs = Get-ChildItem $BackupDir -Filter 'reg-*.reg' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 5
    if ($regs) {
        Write-Host '    可用备份（按时间倒序，前 5 份）：' -ForegroundColor Gray
        foreach ($r in $regs) {
            Write-Host ("      " + $r.Name + "   " + $r.LastWriteTime.ToString('yyyy-MM-dd HH:mm')) -ForegroundColor Gray
        }
        Write-Host ''
        Write-Host '    不自动导入：备份里可能含测试数据，覆盖会比现状更乱。' -ForegroundColor Yellow
        Write-Host '    确需还原时手动执行（会覆盖整个 DownloadManager 键）：' -ForegroundColor Gray
        Write-Host ('      reg import "' + $regs[0].FullName + '"') -ForegroundColor White
    } else {
        Write-Ok '没有 .reg 备份'
    }
} else {
    Write-Ok '备份目录不存在，从未产生过注册表备份'
}

Write-Host ''
Write-Host '------------------------------------------------' -ForegroundColor DarkGray
Write-Host '  还原完成。建议重启 IDM 确认状态。' -ForegroundColor Gray
Write-Host '------------------------------------------------' -ForegroundColor DarkGray
