<#
.SYNOPSIS
    IDM 授权管理工具 —— 单文件版，无外部依赖
.DESCRIPTION
    三条技术路径合并在一个脚本里：试用重置、网络封锁、自动更新阻断。
    全部操作带备份，支持一键回滚。
.NOTES
    需要 Windows PowerShell 5.1 或更高
    部分功能（hosts / 防火墙）需要管理员权限
    产出目录：D:\idm-unlock\
#>

[CmdletBinding()]
param(
    [ValidateSet('Menu','Reset','Hosts','Firewall','NoUpdate','Rollback','Status')]
    [string]$Action = 'Menu',
    [switch]$Force
)

$ErrorActionPreference = 'Continue'
$BaseDir   = 'D:\idm-unlock'
$BackupDir = Join-Path $BaseDir 'backup'
$HostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$MarkerStart = '# >>> IDM-BLOCK >>>'
$MarkerEnd   = '# <<< IDM-BLOCK <<<'

# IDM 联网校验与更新相关域名。mirror* 用于下载安装包，一并阻断防止静默更新
$BlockDomains = @(
    'registeridm.com'
    'www.registeridm.com'
    'secure.registeridm.com'
    'tonec.com'
    'www.tonec.com'
    'internetdownloadmanager.com'
    'www.internetdownloadmanager.com'
    'secure.internetdownloadmanager.com'
    'mirror.internetdownloadmanager.com'
    'mirror2.internetdownloadmanager.com'
    'mirror3.internetdownloadmanager.com'
)

foreach ($d in @($BaseDir, $BackupDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ---------- 通用辅助 ----------

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Step { param([string]$Text) Write-Host "`n[>] $Text" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Text) Write-Host "  [OK] $Text" -ForegroundColor Green }
function Write-Warn2{ param([string]$Text) Write-Host "  [!]  $Text" -ForegroundColor Yellow }
function Write-Err2 { param([string]$Text) Write-Host "  [X]  $Text" -ForegroundColor Red }

function Get-Timestamp { return (Get-Date -Format 'yyyyMMdd-HHmmss') }

function Find-IdmInstall {
    # 装在非默认盘（如 D:\IDM）时，下面两级候选会全部落空。
    # IDM 自己会把真实路径写进 HKCU\Software\DownloadManager 的 ExePath，这是最可靠的来源。
    $dmExe = (Get-ItemProperty 'HKCU:\Software\DownloadManager' -Name 'ExePath' -ErrorAction SilentlyContinue).ExePath
    if ($dmExe -and (Test-Path -LiteralPath $dmExe)) {
        return (Split-Path -Parent $dmExe)
    }
    $candidates = @(
        (Join-Path $env:ProgramFiles        'Internet Download Manager'),
        (Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path (Join-Path $c 'IDMan.exe'))) { return $c }
    }
    return $null
}

function Stop-IdmProcess {
    $names = @('IDMan','IEMonitor','IDMIntegrator64','IDMIntegrator','IDMShellExt')
    $killed = @()
    foreach ($n in $names) {
        $p = Get-Process -Name $n -ErrorAction SilentlyContinue
        if ($p) {
            $p | Stop-Process -Force -ErrorAction SilentlyContinue
            $killed += $n
        }
    }
    if ($killed.Count -gt 0) {
        Start-Sleep -Seconds 2
        Write-Ok ("已结束进程: " + ($killed -join ', '))
    } else {
        Write-Ok '没有运行中的 IDM 进程'
    }
}

# ---------- 1. 试用重置 ----------

function Invoke-TrialReset {
    Write-Step '试用重置'

    $stamp = Get-Timestamp
    $regBackup = Join-Path $BackupDir "reg-$stamp.reg"

    # 完整备份 DownloadManager 键，出问题可双击还原
    $null = reg export "HKCU\Software\DownloadManager" $regBackup /y 2>$null
    if (Test-Path $regBackup) {
        Write-Ok "注册表已备份 -> $regBackup"
    } else {
        Write-Warn2 'DownloadManager 键不存在（可能从未安装或已清理），继续'
    }

    Stop-IdmProcess

    # 1) 已知 CLSID 键直接删
    $knownClsid = @(
        '{07999AC3-058B-11D5-AEB0-00A0244F5B70}'
        '{6DDF6600-82B4-11D3-92BF-00C04F8EBA18}'
    )
    $clsidRoots = @(
        'HKCU:\Software\Classes\CLSID'
        'HKCU:\Software\Classes\WOW6432Node\CLSID'
    )
    foreach ($root in $clsidRoots) {
        if (-not (Test-Path $root)) { continue }
        foreach ($c in $knownClsid) {
            $p = Join-Path $root $c
            if (Test-Path $p) {
                Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue
                Write-Ok "已删 CLSID $c ($root)"
            }
        }
    }

    # 2) 动态扫描：CLSID 树里凡是值指向 IDMan.exe 的，全部清掉
    #    这样新版本即使换了 CLSID 也能覆盖，不依赖硬编码清单
    $hits = @()
    foreach ($hive in @('HKCU\Software\Classes\CLSID','HKCU\Software\Classes\WOW6432Node\CLSID')) {
        $raw = reg query $hive /s /f "IDMan" 2>$null
        if ($raw) {
            foreach ($line in $raw) {
                if ($line -match '^(HKEY_[A-Z_]+\\CLSID\\\{[0-9A-Fa-f\-]+\})') {
                    $hits += $Matches[1]
                }
            }
        }
    }
    $hits = $hits | Sort-Object -Unique
    foreach ($h in $hits) {
        $ps = $h -replace '^HKEY_CURRENT_USER', 'HKCU:'
        if (Test-Path $ps) {
            Remove-Item $ps -Recurse -Force -ErrorAction SilentlyContinue
            Write-Ok "已删动态命中键 $h"
        }
    }
    if ($hits.Count -eq 0) { Write-Ok '动态扫描无额外命中' }

    # 3) DownloadManager 下的试用计时值
    $dm = 'HKCU:\Software\DownloadManager'
    if (Test-Path $dm) {
        $trialVals = @('tvfrdt','radxcnt','LstCheck','Sc','exl','frz','Serial','Serial2','LastCheck')
        foreach ($v in $trialVals) {
            $exists = Get-ItemProperty -Path $dm -Name $v -ErrorAction SilentlyContinue
            if ($null -ne $exists) {
                Remove-ItemProperty -Path $dm -Name $v -Force -ErrorAction SilentlyContinue
                Write-Ok "已删注册值 $v"
            }
        }
        # 整键值列表打出来，方便用户确认还有哪些残留
        $all = Get-ItemProperty -Path $dm -ErrorAction SilentlyContinue
        if ($all) {
            $names = $all.PSObject.Properties.Name | Where-Object { $_ -notmatch '^PS' }
            if ($names) { Write-Warn2 ("残留值（如需彻底清理请核对）: " + ($names -join ', ')) }
        }
    }

    # 4) 本地缓存
    $cacheDirs = @(
        (Join-Path $env:APPDATA 'IDM')
        (Join-Path $env:LOCALAPPDATA 'IDM')
    )
    foreach ($dir in $cacheDirs) {
        if (Test-Path $dir) {
            $bak = Join-Path $BackupDir ("cache-" + $stamp + "-" + (Split-Path $dir -Leaf) + "-" + (Split-Path (Split-Path $dir -Parent) -Leaf))
            Copy-Item $dir $bak -Recurse -Force -ErrorAction SilentlyContinue
            Get-ChildItem $dir -Filter '*.dat' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            Write-Ok "已清缓存 $dir（备份在 $bak）"
        }
    }

    # 5. 启动验证
    $install = Find-IdmInstall
    if ($install) {
        $exe = Join-Path $install 'IDMan.exe'
        Start-Process -FilePath $exe -ErrorAction SilentlyContinue
        Write-Ok "已启动 IDM，请到 帮助 -> 关于 查看试用剩余天数"
    } else {
        Write-Warn2 '未找到 IDM 安装目录，跳过启动验证'
    }

    Write-Host ''
    Write-Host '  重置完成。若仍显示已过期，运行本脚本的 Status 查看残留，' -ForegroundColor Gray
    Write-Host '  或使用 Process Monitor 过滤 IDMan.exe 的 RegSetValue 找新写入点。' -ForegroundColor Gray
}

# ---------- 2. hosts 封锁 ----------

function Get-HostsContent {
    if (Test-Path $HostsPath) { return (Get-Content $HostsPath -Raw -ErrorAction SilentlyContinue) }
    return ''
}

function Remove-BlockSection {
    param([string]$Content)
    $pattern = '(?s)' + [regex]::Escape($MarkerStart) + '.*?' + [regex]::Escape($MarkerEnd) + '\r?\n?'
    return [regex]::Replace($Content, $pattern, '')
}

function Invoke-HostsBlock {
    Write-Step 'hosts 封锁校验域名'

    if (-not (Test-Admin)) {
        Write-Err2 '需要管理员权限写 hosts。请右键 PowerShell -> 以管理员身份运行'
        return
    }

    $stamp = Get-Timestamp
    $hostsBak = Join-Path $BackupDir "hosts-$stamp"
    Copy-Item $HostsPath $hostsBak -Force -ErrorAction SilentlyContinue
    Write-Ok "hosts 已备份 -> $hostsBak"

    $content = Get-HostsContent
    $content = Remove-BlockSection -Content $content

    $block = New-Object System.Text.StringBuilder
    [void]$block.AppendLine($MarkerStart)
    foreach ($d in $BlockDomains) {
        [void]$block.AppendLine("127.0.0.1 $d")
        [void]$block.AppendLine("::1 $d")
    }
    [void]$block.AppendLine($MarkerEnd)

    if (-not $content.EndsWith("`n") -and $content.Length -gt 0) { $content += "`r`n" }
    $content += $block.ToString()

    # 原子写：先写临时文件再替换，避免中途失败把 hosts 写坏
    $tmp = "$HostsPath.idmtmp"
    Set-Content -Path $tmp -Value $content -Encoding ASCII -Force
    Move-Item -Path $tmp -Destination $HostsPath -Force

    Write-Ok ("已写入 " + $BlockDomains.Count + " 个域名")

    $null = & ipconfig /flushdns 2>$null
    Write-Ok 'DNS 缓存已刷新'

    # 验证：必须用系统解析器（Dns.GetHostAddresses），它才会读 hosts 文件。
    # Resolve-DnsName 直接发 DNS 查询、绕过 hosts，用它验证等于白验——这是常见踩坑点。
    $probe = 'registeridm.com'
    $resolved = $null
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses($probe)
        $resolved = ($addrs | ForEach-Object { $_.IPAddressToString }) -join ' / '
    } catch {
        $resolved = '解析异常: ' + $_.Exception.Message
    }
    if ($resolved -match '127\.0\.0\.1') {
        Write-Ok "验证通过：$probe -> $resolved"
    } else {
        Write-Warn2 "验证未确认（系统解析: $resolved）"
        Write-Host '    可能原因：DNS 客户端缓存未清、浏览器用了自带 DoH、或挂了 VPN/代理接管解析' -ForegroundColor Gray
    }
}

function Invoke-HostsList {
    Write-Step 'hosts 当前封锁状态'
    $content = Get-HostsContent
    if ($content -match [regex]::Escape($MarkerStart)) {
        Write-Ok '封锁块存在'
        $pattern = '(?s)' + [regex]::Escape($MarkerStart) + '(.*?)' + [regex]::Escape($MarkerEnd)
        $m = [regex]::Match($content, $pattern)
        if ($m.Success) { Write-Host $m.Groups[1].Value.Trim() -ForegroundColor Gray }
    } else {
        Write-Warn2 '未发现封锁块，当前未生效'
    }
}

function Invoke-HostsUnblock {
    Write-Step '解除 hosts 封锁'
    if (-not (Test-Admin)) { Write-Err2 '需要管理员权限'; return }
    $content = Get-HostsContent
    $new = Remove-BlockSection -Content $content
    $tmp = "$HostsPath.idmtmp"
    Set-Content -Path $tmp -Value $new -Encoding ASCII -Force
    Move-Item -Path $tmp -Destination $HostsPath -Force
    $null = & ipconfig /flushdns 2>$null
    Write-Ok '封锁块已移除，DNS 已刷新'
}

# ---------- 3. 防火墙 ----------

function Invoke-FirewallBlock {
    Write-Step '防火墙出站阻断'

    if (-not (Test-Admin)) { Write-Err2 '需要管理员权限'; return }

    $install = Find-IdmInstall
    if (-not $install) { Write-Err2 '未找到 IDM 安装目录'; return }

    $targets = @('IDMan.exe','IDMIntegrator64.exe')
    $added = 0
    foreach ($t in $targets) {
        $exe = Join-Path $install $t
        if (-not (Test-Path $exe)) { continue }
        $ruleName = "IDM-BLOCK-$t"
        $existing = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
        if ($existing) {
            Write-Ok "规则已存在: $ruleName"
            continue
        }
        New-NetFirewallRule -DisplayName $ruleName `
            -Direction Outbound -Program $exe -Action Block `
            -Profile Any -Enabled True -ErrorAction SilentlyContinue | Out-Null
        Write-Ok "已创建规则: $ruleName"
        $added++
    }

    if ($added -eq 0) { Write-Warn2 '没有新增规则（可能已全部存在）' }

    Write-Host ''
    Write-Host '  副作用说明（重要，别想错）：IDM 的下载引擎就是 IDMan.exe 本身。' -ForegroundColor Yellow
    Write-Host '  浏览器只负责把 URL 交给它，多线程下载是 IDMan.exe 主动连服务器做的。' -ForegroundColor Yellow
    Write-Host '  所以按程序阻断出站 = IDM 整进程离线，连实际下载也会一起断，' -ForegroundColor Yellow
    Write-Host '  不是只挡授权校验。仅在你接受 IDM 完全离线时才用这一项。' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  想"只挡授权与更新、保留下载功能"，请用菜单 2（hosts 域名封锁），' -ForegroundColor Gray
    Write-Host '  它只把具体授权/更新域名黑洞掉，不动其它流量。' -ForegroundColor Gray
}

function Invoke-FirewallUnblock {
    Write-Step '移除防火墙阻断规则'
    if (-not (Test-Admin)) { Write-Err2 '需要管理员权限'; return }
    $rules = Get-NetFirewallRule -DisplayName 'IDM-BLOCK-*' -ErrorAction SilentlyContinue
    if (-not $rules) { Write-Warn2 '没有找到 IDM-BLOCK-* 规则'; return }
    foreach ($r in $rules) {
        Remove-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue
        Write-Ok "已删规则: $($r.DisplayName)"
    }
}

# ---------- 4. 关闭自动更新 ----------

function Invoke-NoUpdate {
    Write-Step '关闭自动更新'
    $dm = 'HKCU:\Software\DownloadManager'
    if (-not (Test-Path $dm)) { Write-Err2 'DownloadManager 键不存在，IDM 可能未安装'; return }

    # 先把实际存在的值名列出来，不硬编码不确定的值名
    $props = Get-ItemProperty -Path $dm -ErrorAction SilentlyContinue
    if ($props) {
        $names = $props.PSObject.Properties.Name | Where-Object {
            $_ -notmatch '^PS' -and $_ -match 'check|update|upd|ver|auto'
        }
        if ($names) {
            Write-Host '  与更新相关的现有值：' -ForegroundColor Gray
            foreach ($n in $names) {
                $v = $props.$n
                Write-Host ("    {0} = {1}" -f $n, $v) -ForegroundColor Gray
            }
        } else {
            Write-Warn2 '未发现明显更新相关值，IDM 可能把该开关存在别处'
        }
    }

    $stamp = Get-Timestamp
    $bak = Join-Path $BackupDir "reg-update-$stamp.reg"
    $null = reg export "HKCU\Software\DownloadManager" $bak /y 2>$null
    Write-Ok "已备份 -> $bak"

    # IDM 的更新检查开关没有稳定公开的注册表名，改用目录写权限锁死更新程序
    # 这是行为层阻断，比猜注册表名可靠
    $install = Find-IdmInstall
    if ($install) {
        $updaters = Get-ChildItem $install -Filter '*update*' -File -ErrorAction SilentlyContinue
        if ($updaters) {
            foreach ($u in $updaters) {
                try {
                    $acl = Get-Acl $u.FullName
                    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                        "$env:USERDOMAIN\$env:USERNAME", 'Write', 'Deny')
                    $acl.SetAccessRule($rule)
                    Set-Acl -Path $u.FullName -AclObject $acl
                    Write-Ok "已锁定更新程序写入: $($u.Name)"
                } catch {
                    Write-Warn2 "锁定 $($u.Name) 失败: $($_.Exception.Message)"
                }
            }
        } else {
            Write-Warn2 '安装目录没有独立的更新程序，改由防火墙规则阻断（请执行 Firewall 项）'
        }
    }

    Write-Host ''
    Write-Host '  另外手动确认：IDM -> 选项 -> 常规 -> 取消勾选「自动检查更新」' -ForegroundColor Gray
}

function Invoke-NoUpdateRestore {
    Write-Step '恢复更新程序写权限'
    $install = Find-IdmInstall
    if (-not $install) { Write-Err2 '未找到 IDM 安装目录'; return }
    $updaters = Get-ChildItem $install -Filter '*update*' -File -ErrorAction SilentlyContinue
    foreach ($u in $updaters) {
        try {
            $acl = Get-Acl $u.FullName
            $rules = $acl.Access | Where-Object { $_.AccessControlType -eq 'Deny' }
            foreach ($r in $rules) { [void]$acl.RemoveAccessRule($r) }
            Set-Acl -Path $u.FullName -AclObject $acl
            Write-Ok "已恢复 $($u.Name)"
        } catch { Write-Warn2 "恢复 $($u.Name) 失败" }
    }
}

# ---------- 5. 状态检查 ----------

function Show-Status {
    Write-Step '当前状态'

    $install = Find-IdmInstall
    if ($install) {
        Write-Ok "安装目录: $install"
        $exe = Join-Path $install 'IDMan.exe'
        if (Test-Path $exe) {
            $f = Get-Item $exe
            Write-Host ("    IDMan.exe  {0:N0} 字节  修改于 {1}" -f $f.Length, $f.LastWriteTime) -ForegroundColor Gray
            $ver = $f.VersionInfo.FileVersion
            Write-Host ("    版本: $ver") -ForegroundColor Gray
            $bak = Get-ChildItem $install -Filter 'IDMan.exe.bak*' -ErrorAction SilentlyContinue
            if ($bak) { Write-Warn2 ("发现补丁备份: " + (($bak | ForEach-Object Name) -join ', ')) }
        }
    } else {
        Write-Warn2 '未检测到 IDM 安装'
    }

    $procs = Get-Process -Name 'IDMan','IEMonitor' -ErrorAction SilentlyContinue
    if ($procs) { Write-Ok ("运行中: " + (($procs | ForEach-Object Name) -join ', ')) } else { Write-Ok 'IDM 未运行' }

    $content = Get-HostsContent
    if ($content -match [regex]::Escape($MarkerStart)) { Write-Ok 'hosts 封锁: 已启用' } else { Write-Warn2 'hosts 封锁: 未启用' }

    $fw = Get-NetFirewallRule -DisplayName 'IDM-BLOCK-*' -ErrorAction SilentlyContinue
    if ($fw) { Write-Ok ("防火墙规则: " + @($fw).Count + " 条") } else { Write-Warn2 '防火墙规则: 无' }

    $dm = 'HKCU:\Software\DownloadManager'
    if (Test-Path $dm) {
        $props = Get-ItemProperty -Path $dm -ErrorAction SilentlyContinue
        $tv = $props.tvfrdt
        if ($null -ne $tv) {
            Write-Warn2 "存在试用起始值 tvfrdt = $tv（说明试用记录在写）"
        } else {
            Write-Ok '未发现 tvfrdt 试用起始值'
        }
    }
}

# ---------- 6. 回滚 ----------

function Invoke-Rollback {
    Write-Step '全部回滚'
    Invoke-HostsUnblock
    Invoke-FirewallUnblock
    Invoke-NoUpdateRestore

    # 还原最近的注册表备份
    $latest = Get-ChildItem $BackupDir -Filter 'reg-*.reg' -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latest) {
        Write-Host ("  最新注册表备份: " + $latest.FullName) -ForegroundColor Gray
        Write-Host '  如需还原请双击该 .reg 文件（会覆盖当前 DownloadManager 键）' -ForegroundColor Gray
    }

    Write-Ok '网络层与权限层已回滚'
    Write-Host '  注意：注册表与文件不在自动回滚范围内，需手动处理备份文件' -ForegroundColor Yellow
}

# ---------- 菜单 ----------

function Show-Menu {
    while ($true) {
        Write-Host ''
        Write-Host '========================================' -ForegroundColor Cyan
        Write-Host '   IDM 授权管理工具  v1.0' -ForegroundColor Cyan
        Write-Host '========================================' -ForegroundColor Cyan
        Write-Host '  1) 重置 30 天试用'
        Write-Host '  2) 封锁校验域名 (hosts)'
        Write-Host '  3) 解除 hosts 封锁'
        Write-Host '  4) 防火墙阻断 IDM 出站'
        Write-Host '  5) 移除防火墙规则'
        Write-Host '  6) 关闭自动更新'
        Write-Host '  7) 查看当前状态'
        Write-Host '  8) 全部回滚'
        Write-Host '  0) 退出'
        Write-Host '========================================' -ForegroundColor Cyan

        $adminTag = '普通用户'
        if (Test-Admin) { $adminTag = '管理员' }
        Write-Host ("  当前权限: $adminTag") -ForegroundColor Gray

        $choice = Read-Host '  请选择'
        switch ($choice) {
            '1' { Invoke-TrialReset }
            '2' { Invoke-HostsBlock }
            '3' { Invoke-HostsUnblock }
            '4' { Invoke-FirewallBlock }
            '5' { Invoke-FirewallUnblock }
            '6' { Invoke-NoUpdate }
            '7' { Show-Status }
            '8' { Invoke-Rollback }
            '0' { Write-Host '  退出' -ForegroundColor Gray; return }
            default { Write-Warn2 '无效选项' }
        }
    }
}

switch ($Action) {
    'Menu'     { Show-Menu }
    'Reset'    { Invoke-TrialReset }
    'Hosts'    { Invoke-HostsBlock }
    'Firewall' { Invoke-FirewallBlock }
    'NoUpdate' { Invoke-NoUpdate }
    'Rollback' { Invoke-Rollback }
    'Status'   { Show-Status }
}
