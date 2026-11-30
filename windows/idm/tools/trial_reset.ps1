<#
.SYNOPSIS
    IDM 30 天试用重置工具（主脚本）

.DESCRIPTION
    设计意图说明
    ------------
    IDM 判断"是否还在试用期"依赖两类痕迹：
      1) 注册表：HKCU\Software\DownloadManager 下记录首次安装时间 / 试用起始时间 /
         已用天数累计；另有一批 COM 注册项（CLSID）带 IDM 特征值，IDM 会扫描这些
         键判断组件是否"被重新安装"，删掉即视为全新安装。
      2) 文件：%APPDATA%\IDM、%LOCALAPPDATA%\IDM 下的缓存、日志、会话状态。

    本脚本不依赖任何固定 CLSID 列表或版本偏移 —— 这是关键设计取舍。
    IDM 每次升级都可能换 CLSID，硬编码列表必然失效。因此改为"特征匹配"：
    遍历 HKCU\Software\Classes\CLSID 全部子键，检查其 DefaultIcon / InprocServer32 /
    LocalServer32 的值，只要指向 IDMan.exe 或字符串含 DownloadManager / IDM，
    就判定为 IDM 组件并删除。对 WOW6432Node 分支同样处理（32 位注册视图）。

    安全措施：
      - 删除前把待删注册表分支整棵导出为 .reg 备份到 D:\idm-unlock\backup
      - 支持 -WhatIf 只预览不执行
      - 所有失败收集到 $errors，最后汇总，不中断后续步骤（部分成功也有价值）

    版本差异（重要，决定 Serial 删不删）
    ------------------------------------
    历史逻辑是"清空一切"，包括 HKCU\Software\DownloadManager 下的 Serial。
    但 6.43 build 11.3 起行为变了（调研确证）：
      · 注册表里没有 Serial 值时，IDM 启动直接弹"注册"对话框（资源 ID 138），
        根本不进 30 天试用。
      ⇒ 也就是说，在 6.43 b11+ 上删掉 Serial = 把 IDM 打成"完全未注册"，
        比不重置更糟。

    因此本脚本按版本分流：
      · 6.43 且 build >= 11（含所有 7.x）：保留 Serial，只删时间戳/计数器类值。
        若此时 Serial 本来就不存在 → 判定为"无法处理的状态"，主动放弃全部删除，
        以退出码 3 结束并提示改走二进制补丁路径（见 codingpass-pe-patcher 的补丁）。
      · 6.42 及以前：按原逻辑删，包括 Serial（老版本没有"无 Serial 弹框"的行为）。
      · 版本读不出来：按 6.43 保守处理（保留 Serial；Serial 缺失则放弃删除），
        因为"少删"只会让重置失效，"多删"会让软件不可用。

    判定方式：读 IDMan.exe 的 VersionInfo.FileVersion（形如 6.43.11.3），
    拆成 major.minor.build，用 minor>=43 判定大版本、第三段判定 build。

    -KeepSerial 可以强制保留 Serial（即使版本判定说可以删），
    -Discover 可以只列出 DownloadManager 下所有值并分类，不动任何东西。

.PARAMETER WhatIf
    预览模式：只打印将要执行的操作，不实际删除任何注册表键或文件。

.PARAMETER NoLaunch
    重置完成后不自动启动 IDMan.exe（用于计划任务场景，避免打扰用户）。

.PARAMETER BackupDir
    备份目录，默认 D:\idm-unlock\backup。

.PARAMETER KeepSerial
    强制保留 Serial 值。用于 6.43 b11+ 之外、但用户自行想保留注册信息的场景。

.PARAMETER Discover
    只做"值清单"：列出 HKCU\Software\DownloadManager 下全部值名、类型、当前值，
    并按 试用时间戳 / 注册信息 / 其他 分类，不删除任何东西。
    新版 IDM 加了新值名时，用这个模式先看清楚再改清理清单。

.PARAMETER AssumeVersion
    手动指定版本号（如 6.43.11.3），跳过从 IDMan.exe 读取。
    用于：便携版/非标准安装路径读不到版本，或需要按特定版本行为执行时。

.PARAMETER ExtraValues
    额外要清理的值名（逗号或数组）。配合 -Discover 使用：
    先用 -Discover 看清新版多了哪些值，人工确认是试用相关后，再用
    -ExtraValues 'foo','bar' 临时补进清理清单。这样脚本不必内置猜测的名字。

.PARAMETER DmKey
    覆盖目标注册表键，默认 HKCU:\Software\DownloadManager。
    仅用于自测（指向 DownloadManager_SELFTEST 之类的独立键）或特殊安装形态，
    正常使用不要改。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File trial_reset.ps1 -WhatIf

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File trial_reset.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File trial_reset.ps1 -Discover
    # 只列出 DownloadManager 全部值并分类，便于人工确认清理范围

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File trial_reset.ps1 -AssumeVersion 6.42.27.2
    # 便携安装读不到版本时，按 6.42 行为执行（会删 Serial）
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$NoLaunch,
    [string]$BackupDir = 'D:\idm-unlock\backup',
    [switch]$KeepSerial,
    [switch]$Discover,
    [string]$AssumeVersion = '',
    [string[]]$ExtraValues = @(),
    [string]$DmKey = 'HKCU:\Software\DownloadManager'
)

# ---------------------------------------------------------------------------
# 全局状态
# ---------------------------------------------------------------------------
$ErrorActionPreference = 'Continue'   # 单点失败不终止整体流程，靠 $errors 汇总
$ProgressPreference    = 'SilentlyContinue'
$script:errors   = New-Object System.Collections.ArrayList
$script:actions  = 0                  # 实际执行的动作计数
$script:skipped  = 0                  # WhatIf 下跳过的动作计数

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

# 尝试定位 IDMan.exe（多路径兜底，不硬编码用户名）
function Get-IdmExePath {
    # 0) 显式指定优先。装在非默认盘（如 D://IDM）的机器上，前两级探测都会落空，
    #    而 IDM 自己会把真实路径写在 HKCU\Software\DownloadManager\ExePath，
    #    这一项比 App Paths 可靠得多，所以提到最前面。
    if (-not [string]::IsNullOrEmpty($IdmExe)) {
        if (Test-Path -LiteralPath $IdmExe) { return (Resolve-Path -LiteralPath $IdmExe).Path }
        Write-Fail ("指定的 IdmExe 不存在: " + $IdmExe)
        return $null
    }
    $dmExe = (Get-ItemProperty -Path 'HKCU://Software//DownloadManager' -Name 'ExePath' -ErrorAction SilentlyContinue).ExePath
    if ($dmExe -and (Test-Path -LiteralPath $dmExe)) {
        return (Resolve-Path -LiteralPath $dmExe).Path
    }

    # 32 位系统上 ProgramFiles(x86) 为空，必须先判空再 Join-Path（空 ChildPath 会抛错）
    $candidates = New-Object System.Collections.ArrayList
    if ($env:ProgramFiles) {
        [void]$candidates.Add((Join-Path $env:ProgramFiles 'Internet Download Manager\IDMan.exe'))
    }
    $pf86 = ${env:ProgramFiles(x86)}
    if (-not [string]::IsNullOrEmpty($pf86)) {
        [void]$candidates.Add((Join-Path $pf86 'Internet Download Manager\IDMan.exe'))
    }
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    # 再兜底：从注册表 App Paths 或 Uninstall 项找安装目录
    $regProbe = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\IDMan.exe',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\IDMan.exe',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths\IDMan.exe'
    )
    foreach ($rp in $regProbe) {
        if (Test-Path -LiteralPath $rp) {
            $v = (Get-ItemProperty -LiteralPath $rp -ErrorAction SilentlyContinue).'(default)'
            if ($v -and (Test-Path -LiteralPath $v)) { return $v }
        }
    }
    return $null
}

function Write-Step {
    param([string]$Message)
    Write-Host ("[*] " + $Message) -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host ("    [OK] " + $Message) -ForegroundColor Green
}

function Write-Skip {
    param([string]$Message)
    Write-Host ("    [--] " + $Message) -ForegroundColor DarkGray
}

function Write-Fail {
    param([string]$Message)
    Write-Host ("    [!!] " + $Message) -ForegroundColor Red
}

function Add-Error {
    param([string]$Message)
    [void]$script:errors.Add($Message)
}

# PSDrive 全名太长，日志里统一缩成 HKCU:\ 形式
function Format-RegPath {
    param([string]$p)
    if ([string]::IsNullOrEmpty($p)) { return $p }
    $r = $p -replace '^Microsoft\.PowerShell\.Core\\Registry::HKEY_CURRENT_USER', 'HKCU:'
    $r = $r -replace '^Microsoft\.PowerShell\.Core\\Registry::HKEY_LOCAL_MACHINE', 'HKLM:'
    $r = $r -replace '^Microsoft\.PowerShell\.Core\\Registry::', ''
    return $r
}

# ---------------------------------------------------------------------------
# 版本探测：从 IDMan.exe 的 FileVersion 拆 major.minor.build
# ---------------------------------------------------------------------------
function Get-IdmVersionInfo {
    param([string]$ExePath)

    $result = [pscustomobject]@{
        Raw     = $null
        Major   = 0
        Minor   = 0
        Build   = 0
        Parsed  = $false
    }
    if ([string]::IsNullOrEmpty($ExePath) -or -not (Test-Path -LiteralPath $ExePath)) {
        return $result
    }
    try {
        $vi = (Get-Item -LiteralPath $ExePath).VersionInfo
        $raw = $vi.FileVersion
        if ([string]::IsNullOrEmpty($raw)) { $raw = $vi.ProductVersion }
        if ([string]::IsNullOrEmpty($raw)) { return $result }
        $result.Raw = $raw
        # FileVersion 可能带空格/逗号（"6.43.11.3 (build 11)"），先抓前三段数字
        $m = [regex]::Match($raw, '^\s*(\d+)[\.,]\s*(\d+)[\.,]\s*(\d+)')
        if ($m.Success) {
            $result.Major = [int]$m.Groups[1].Value
            $result.Minor = [int]$m.Groups[2].Value
            $result.Build = [int]$m.Groups[3].Value
            $result.Parsed = $true
        }
    } catch { }
    return $result
}

# 判断是否落在"6.43 build>=11"这个"删 Serial 就会弹注册框"的分支
function Test-NeedsSerialPresent {
    param($Ver)
    # 解析失败 → 按新版保守处理（见脚本头注释）
    if (-not $Ver.Parsed) { return $true }

    # 7.x 及以后一律按新版处理
    if ($Ver.Major -gt 6) { return $true }
    if ($Ver.Major -lt 6) { return $false }

    # 6.x：minor > 43（6.44/6.45...）已是更新分支 → 按新版处理
    if ($Ver.Minor -gt 43) { return $true }
    if ($Ver.Minor -lt 43) { return $false }

    # 恰好 6.43：build >= 11 才是"无 Serial 弹注册框"的行为
    return ($Ver.Build -ge 11)
}

# ---------------------------------------------------------------------------
# 值分类：供 -Discover 与删除清单共用
#
# 收录原则（over-delete 比 under-delete 更危险，宁可少删）：
#   只收录"来源可查"的名字，三类来源：
#     a) 核心键（IAS/社区长期验证 + qwen-auth-research 报告交叉确认）
#     b) qwen-auth-research 逐版本验证过的遥测计数器（10 个，确证级）
#     c) 用户自己用 -Discover 看到、确认后经 -ExtraValues 传入的名字
#   任何"听说 IDM 有这个词"的猜测（如 TrialStart / DayCount / ScaningTimes）
#   一律不写进来 —— 猜错就是删掉正常配置。
#   新版加值名时，用 -Discover 出清单人工判断，再用 -ExtraValues 补。
# ---------------------------------------------------------------------------
$script:trialExactNames = @(
    # a) 注册信息（6.42 及以前要删；6.43b11+ 保留，见 0.25 分支）
    'Serial', 'SerialAdv',
    # a) 试用核心：tvf/rad 是 IAS 与多份清理清单一致的试用标志与剩余天数块，
    #    LastCheckTS/InstallDate 是安装与检查时间
    'tvf', 'rad', 'LastCheckTS', 'InstallDate',
    # b) 遥测 / 交叉校验计数器（qwen-auth-research 逐版本确证）
    'scansk', 'tvfrdt', 'radxcnt', 'ptrk_scdt', 'LastCheckQU',
    'scTime', 'NextCheck', 'BList', 'md5pks', 'MData'
)
# 关键词只保留语义明确的：能确定是试用/注册/安装时间相关才写。
# 刻意去掉了 last/count/check/days/usage 这类会误伤正常配置的宽词。
$script:trialKeywords = @(
    'trial', 'serial', 'install', 'expire', 'licen', 'activat', 'regist'
)
$script:serialNames = @('Serial', 'SerialAdv', 'UserName', 'LastName', 'FirstName', 'Email')

# -ExtraValues：把用户现场确认过的名字并进清理清单（不写进脚本本体，避免沉淀猜测）
$script:extraAdded = New-Object System.Collections.ArrayList
if ($ExtraValues.Count -gt 0) {
    foreach ($ev in $ExtraValues) {
        if ([string]::IsNullOrWhiteSpace($ev)) { continue }
        $evTrim = $ev.Trim()
        $dup = $false
        foreach ($exist in $script:trialExactNames) { if ($exist -ieq $evTrim) { $dup = $true; break } }
        if (-not $dup) {
            $script:trialExactNames += $evTrim
            [void]$script:extraAdded.Add($evTrim)
        }
    }
}

function Get-ValueClass {
    param([string]$Name)
    foreach ($s in $script:serialNames) {
        if ($Name -ieq $s) { return '注册信息' }
    }
    foreach ($t in $script:trialExactNames) {
        if ($Name -ieq $t) { return '试用状态' }
    }
    $ln = $Name.ToLowerInvariant()
    foreach ($kw in $script:trialKeywords) {
        if ($ln.Contains($kw)) { return '试用状态' }
    }
    return '其他'
}

# 读 DownloadManager 下所有值（名字/类型/内容/分类），用 .NET 接口以便拿到真实类型
function Get-DmValueTable {
    param([string]$SubKeyPath)   # 相对 HKCU，例如 'Software\DownloadManager'

    $list = New-Object System.Collections.ArrayList
    $rk = $null
    try {
        $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKeyPath, $false)
        if ($null -eq $rk) { return $list }
        foreach ($n in $rk.GetValueNames()) {
            $kindName = 'Unknown'
            $valText = ''
            try {
                $kind = $rk.GetValueKind($n)
                $kindName = [string]$kind
                $raw = $rk.GetValue($n)
                if ($raw -is [byte[]]) {
                    # 二进制只展示长度 + 前 16 字节十六进制，避免刷屏
                    $preview = ($raw | Select-Object -First 16 | ForEach-Object { $_.ToString('X2') }) -join ' '
                    $valText = ('<' + $raw.Length + ' bytes> ' + $preview)
                    if ($raw.Length -gt 16) { $valText += ' ...' }
                } elseif ($null -eq $raw) {
                    $valText = '<null>'
                } else {
                    $valText = [string]$raw
                }
            } catch {
                $valText = '<读取失败>'
            }
            if ($valText.Length -gt 24) { $valText = $valText.Substring(0, 21) + '...' }
            $displayName = $n
            if ([string]::IsNullOrEmpty($n)) { $displayName = '(default)' }
            [void]$list.Add([pscustomobject]@{
                Name  = $displayName
                Raw   = $n
                Kind  = $kindName
                Value = $valText
                Class = (Get-ValueClass $n)
            })
        }
    } catch {
    } finally {
        if ($null -ne $rk) { $rk.Close() }
    }
    return $list
}

# ---------------------------------------------------------------------------
# 0. 前置检查
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host '  IDM 试用重置工具  trial_reset.ps1' -ForegroundColor Yellow
Write-Host ("  时间: " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Yellow
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host ''

Write-Step '前置检查'

if ($script:extraAdded.Count -gt 0) {
    Write-Host ('    清理清单已追加 ' + $script:extraAdded.Count + ' 项: ' + ($script:extraAdded -join ', ')) -ForegroundColor Cyan
}

# 0.1 管理员权限判断（只报告，不强制退出 —— HKCU 操作不需要管理员）
$isAdmin = $false
try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    $isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {
    $isAdmin = $false
}
if ($isAdmin) {
    Write-Ok '当前为管理员权限'
} else {
    Write-Skip '当前非管理员（HKCU 清理无需管理员，可继续）'
}

# 0.15 定位 IDMan.exe 并读版本 —— 必须在删除之前完成，因为 Serial 删不删由版本决定
$script:idmExe = Get-IdmExePath
$script:verInfo = Get-IdmVersionInfo -ExePath $script:idmExe

# 手动指定版本时覆盖探测结果（便携安装 / 测试用）
if (-not [string]::IsNullOrEmpty($AssumeVersion)) {
    $m = [regex]::Match($AssumeVersion, '^\s*(\d+)[\.,]\s*(\d+)[\.,]\s*(\d+)')
    if ($m.Success) {
        $script:verInfo = [pscustomobject]@{
            Raw    = $AssumeVersion
            Major  = [int]$m.Groups[1].Value
            Minor  = [int]$m.Groups[2].Value
            Build  = [int]$m.Groups[3].Value
            Parsed = $true
        }
        Write-Ok ('版本: 手动指定 ' + $AssumeVersion)
    } else {
        Write-Fail ('-AssumeVersion 格式无效: ' + $AssumeVersion + '（应形如 6.43.11.3），已忽略')
    }
}

if ($null -eq $script:idmExe) {
    if ($script:verInfo.Parsed -and -not [string]::IsNullOrEmpty($AssumeVersion)) {
        Write-Skip '未定位到 IDMan.exe，已按 -AssumeVersion 手动指定的版本执行'
    } elseif ($script:verInfo.Parsed) {
        Write-Skip '未定位到 IDMan.exe'
    } else {
        Write-Skip '未定位到 IDMan.exe（版本判定将按"未知版本"保守处理）'
    }
} else {
    Write-Ok ('程序: ' + $script:idmExe)
    if ($script:verInfo.Parsed -and [string]::IsNullOrEmpty($AssumeVersion)) {
        $verText = '' + $script:verInfo.Major + '.' + $script:verInfo.Minor + '.' + $script:verInfo.Build
        Write-Ok ('版本: ' + $script:verInfo.Raw + '  (解析为 ' + $verText + ')')
    } elseif (-not $script:verInfo.Parsed) {
        Write-Skip ('版本号无法解析（Raw=' + $script:verInfo.Raw + '），按新版保守处理')
    }
}

# 0.2 -Discover：只出清单，不动任何东西，直接结束
if ($Discover) {
    Write-Host ''
    Write-Step '值清单（-Discover 模式，不执行任何删除）'

    $dmRel = ($DmKey -replace '^HKCU:\\', '')
    $table = Get-DmValueTable -SubKeyPath $dmRel

    Write-Host ''
    Write-Host ('  ' + $DmKey) -ForegroundColor Cyan
    if ($table.Count -eq 0) {
        Write-Host '    （键不存在或无值）' -ForegroundColor DarkGray
    } else {
        # 固定列宽手排，总宽控制在 78 列内（兼容默认 80 列控制台，避免折行）
        $fmt = '    {0,-14} {1,-9} {2,-26} {3}'
        Write-Host ($fmt -f '值名', '类型', '当前值', '分类') -ForegroundColor Yellow
        Write-Host ('    ' + ('-' * 68)) -ForegroundColor DarkGray
        foreach ($row in ($table | Sort-Object Class, Name)) {
            $color = 'Gray'
            if ($row.Class -eq '试用状态') { $color = 'Green' }
            elseif ($row.Class -eq '注册信息') { $color = 'Magenta' }
            Write-Host ($fmt -f $row.Name, $row.Kind, $row.Value, $row.Class) -ForegroundColor $color
        }
        Write-Host ''
        Write-Host ('    合计 ' + $table.Count + ' 个值：' +
            (@($table | Where-Object { $_.Class -eq '试用状态' }).Count) + ' 试用状态 / ' +
            (@($table | Where-Object { $_.Class -eq '注册信息' }).Count) + ' 注册信息 / ' +
            (@($table | Where-Object { $_.Class -eq '其他' }).Count) + ' 其他') -ForegroundColor Cyan
    }

    # 顺带把另外两处状态位置也报一下，便于判断是否还有残留
    Write-Host ''
    Write-Host '  其他状态位置' -ForegroundColor Cyan
    $hklm = 'HKLM:\Software\DownloadManager'
    $hklmWow = 'HKLM:\Software\WOW6432Node\DownloadManager'
    if (Test-Path -LiteralPath $hklm) { Write-Host ('    [存在] ' + $hklm + '（需管理员才能清理）') -ForegroundColor Yellow }
    else { Write-Host ('    [无]   ' + $hklm) -ForegroundColor DarkGray }
    if (Test-Path -LiteralPath $hklmWow) { Write-Host ('    [存在] ' + $hklmWow + '（需管理员才能清理）') -ForegroundColor Yellow }
    else { Write-Host ('    [无]   ' + $hklmWow) -ForegroundColor DarkGray }

    foreach ($pd in @($env:APPDATA, $env:LOCALAPPDATA, $env:ProgramData)) {
        if ([string]::IsNullOrEmpty($pd)) { continue }
        $p = Join-Path $pd 'IDM'
        if (Test-Path -LiteralPath $p) {
            $psc = @(Get-ChildItem -LiteralPath $p -Filter '*.psc' -Force -ErrorAction SilentlyContinue)
            Write-Host ('    [存在] ' + $p + '  (.psc=' + $psc.Count + ')') -ForegroundColor Yellow
        } else {
            Write-Host ('    [无]   ' + $p) -ForegroundColor DarkGray
        }
    }

    Write-Host ''
    Write-Host '  说明：分类只是按名字模式推断，绿色=建议清理，品红=注册信息（按版本决定是否保留）。' -ForegroundColor Gray
    exit 0
}

# 0.25 读取 Serial 原值并决定"删还是留"—— 这一步的结论直接决定后续所有删除动作
$dmKey = $DmKey
$script:origSerial = $null
$serialExists = $false
if (Test-Path -LiteralPath $dmKey) {
    $dmProbe = Get-ItemProperty -LiteralPath $dmKey -ErrorAction SilentlyContinue
    if ($dmProbe) {
        foreach ($p in $dmProbe.PSObject.Properties) {
            if ($p.Name -ieq 'Serial') {
                $serialExists = $true
                $script:origSerial = $p.Value
                break
            }
        }
    }
}

$needsSerial = Test-NeedsSerialPresent -Ver $script:verInfo

if ($KeepSerial) {
    $script:keepSerial = $true
    $serialPolicy = '保留（-KeepSerial 强制指定）'
} elseif ($needsSerial) {
    $script:keepSerial = $true
    if ($script:verInfo.Parsed) {
        $serialPolicy = '保留（6.43 build>=11，删了会弹注册框）'
    } else {
        $serialPolicy = '保留（版本未知，保守处理）'
    }
} else {
    $script:keepSerial = $false
    $serialPolicy = '删除（6.42 及以前，删了才会进 30 天试用）'
}

Write-Skip ('Serial 策略: ' + $serialPolicy + '；当前是否存在: ' + $serialExists)

if ($script:keepSerial -and -not $serialExists) {
    # 该版本必须有 Serial 才能进试用，而它已经不存在 → 任何删除都会让它更糟
    Write-Host ''
    Write-Host '==============================================' -ForegroundColor Red
    Write-Host '  已中止：状态不可修复' -ForegroundColor Red
    Write-Host '==============================================' -ForegroundColor Red
    Write-Host '  6.43 build>=11 无 Serial 会直接弹注册框（资源 ID 138），本工具不处理此场景。' -ForegroundColor Red
    Write-Host '  此时删除时间戳只会让"有安装记录但无序列号"的矛盾更明显，比不跑更糟。' -ForegroundColor Red
    Write-Host '  本次未做任何删除。请改用 PE 补丁路径（codingpass-pe-patcher 的存在性判定位点）。' -ForegroundColor Yellow
    Write-Host ''
    exit 3
}

# 0.3 结束 IDM 相关进程（必须先杀，否则它会把状态写回去）
$procNames = @('IDMan', 'IEMonitor', 'IDMIntegrator64', 'IDMIntegrator')
foreach ($pn in $procNames) {
    $procs = @(Get-Process -Name $pn -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) {
        Write-Skip ("进程未运行: " + $pn)
        continue
    }
    if ($WhatIfPreference) {
        Write-Skip ("[WhatIf] 将结束进程: " + $pn + " (x" + $procs.Count + ")")
        $script:skipped++
        continue
    }
    try {
        $procs | Stop-Process -Force -ErrorAction Stop
        Start-Sleep -Milliseconds 300   # 给系统时间回收句柄
        Write-Ok ("已结束进程: " + $pn + " (x" + $procs.Count + ")")
        $script:actions++
    } catch {
        Write-Fail ("结束进程失败: " + $pn + " -> " + $_.Exception.Message)
        Add-Error ("结束进程 " + $pn + ": " + $_.Exception.Message)
    }
}

# ---------------------------------------------------------------------------
# 1. 导出备份
# ---------------------------------------------------------------------------
Write-Host ''
Write-Step '导出注册表备份'

if ([string]::IsNullOrEmpty($BackupDir)) {
    $scriptHome = Split-Path -Parent $PSScriptRoot
    $BackupDir = Join-Path $scriptHome 'backup'
}

if (-not (Test-Path -LiteralPath $BackupDir)) {
    if ($WhatIfPreference) {
        Write-Skip ("[WhatIf] 将创建备份目录: " + $BackupDir)
    } else {
        try {
            New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
            Write-Ok ("创建备份目录: " + $BackupDir)
        } catch {
            Write-Fail ("创建备份目录失败: " + $_.Exception.Message)
            Add-Error ("创建备份目录: " + $_.Exception.Message)
        }
    }
}

# 一次性把整个 DownloadManager 分支和 Classes\CLSID 导出，便于事后回滚
$dmRegPath = $DmKey -replace '^HKCU:\\', 'HKCU\'
$dmLeafName = ($DmKey -split '\\')[-1]
$backupTargets = @(
    @{ Key = $dmRegPath;                                              Name = $dmLeafName },
    @{ Key = 'HKCU\Software\Classes\CLSID';                            Name = 'Classes-CLSID' },
    @{ Key = 'HKCU\Software\Classes\WOW6432Node\CLSID';                Name = 'Classes-WOW6432-CLSID' }
)

foreach ($bt in $backupTargets) {
    $psKey = 'Registry::' + $bt.Key
    if (-not (Test-Path -LiteralPath $psKey)) {
        Write-Skip ("备份跳过（键不存在）: " + $bt.Key)
        continue
    }
    $regFile = Join-Path $BackupDir ('reg-' + $stamp + '-' + $bt.Name + '.reg')
    if ($WhatIfPreference) {
        Write-Skip ("[WhatIf] 将导出: " + $bt.Key + " -> " + $regFile)
        $script:skipped++
        continue
    }
    try {
        # reg.exe export 最稳，/y 覆盖。注意 reg.exe 的键名不带 PowerShell 的 PSDrive 前缀
        $out = & reg.exe export $bt.Key $regFile /y 2>&1
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $regFile)) {
            $sizeKb = [math]::Round((Get-Item -LiteralPath $regFile).Length / 1KB, 1)
            Write-Ok ("已导出: " + $bt.Key + " -> " + (Split-Path $regFile -Leaf) + " (" + $sizeKb + " KB)")
            $script:actions++
        } else {
            Write-Fail ("导出失败: " + $bt.Key + " -> " + ($out -join ' '))
            Add-Error ("导出备份 " + $bt.Key + ": " + ($out -join ' '))
        }
    } catch {
        Write-Fail ("导出异常: " + $bt.Key + " -> " + $_.Exception.Message)
        Add-Error ("导出备份 " + $bt.Key + ": " + $_.Exception.Message)
    }
}

# ---------------------------------------------------------------------------
# 2. 清理带 IDM 特征的 CLSID（两处注册视图）
# ---------------------------------------------------------------------------
Write-Host ''
Write-Step '扫描并清理 IDM 组件 CLSID（特征匹配，不依赖固定列表）'

# 判定一个 CLSID 子键是否为 IDM 组件：
#   遍历该键及其子键下的字符串值，只要出现 IDMan.exe / DownloadManager 特征
#   即判定命中。CLSID 结构通常是 {GUID} 下有 DefaultIcon / InprocServer32 /
#   LocalServer32 子键，值可能是默认值或命名值，两种都要看。
function Test-IdmClsidKey {
    param([string]$KeyPath)   # 形如 HKCU:\Software\Classes\CLSID\{GUID}
    $hitFiles = @('idman.exe', 'downloadmanager')
    try {
        # 递归取该键下所有值（Get-Item . 只看本层，子键单独递归）
        $stack = New-Object System.Collections.Stack
        $stack.Push($KeyPath)
        while ($stack.Count -gt 0) {
            $cur = $stack.Pop()
            $key = Get-Item -LiteralPath $cur -ErrorAction SilentlyContinue
            if ($null -eq $key) { continue }
            # 检查本层所有值的字符串内容
            try {
                $item = Get-ItemProperty -LiteralPath $cur -ErrorAction SilentlyContinue
                if ($item) {
                    foreach ($prop in $item.PSObject.Properties) {
                        if ($prop.Name -like 'PS*') { continue }
                        $val = [string]$prop.Value
                        if ([string]::IsNullOrEmpty($val)) { continue }
                        $lv = $val.ToLowerInvariant()
                        foreach ($hf in $hitFiles) {
                            if ($lv.Contains($hf)) { return $true }
                        }
                    }
                }
            } catch { }
            # 压入子键
            try {
                $subKeys = Get-ChildItem -LiteralPath $cur -ErrorAction SilentlyContinue
                foreach ($sk in $subKeys) { $stack.Push($sk.PSPath) }
            } catch { }
        }
    } catch { }
    return $false
}

$clsidRoots = @(
    'HKCU:\Software\Classes\CLSID',
    'HKCU:\Software\Classes\WOW6432Node\CLSID'
)

$matchedClsid = New-Object System.Collections.ArrayList   # 收集命中的完整路径

foreach ($root in $clsidRoots) {
    if (-not (Test-Path -LiteralPath $root)) {
        Write-Skip ("CLSID 根键不存在: " + $root)
        continue
    }
    $children = @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)
    Write-Skip ("扫描 " + $root + " 下 " + $children.Count + " 个 CLSID...")
    foreach ($child in $children) {
        if (Test-IdmClsidKey -KeyPath $child.PSPath) {
            [void]$matchedClsid.Add($child.PSPath)
            Write-Host ("    [命中] " + (Format-RegPath $child.PSPath)) -ForegroundColor Magenta
        }
    }
}

if ($matchedClsid.Count -eq 0) {
    Write-Skip '未发现 IDM 特征 CLSID（可能已清理过或 IDM 未装 COM 组件）'
} else {
    foreach ($mKey in $matchedClsid) {
        $showKey = Format-RegPath $mKey
        # 转成 reg.exe 认识的键名格式做删除（Remove-Item 对 CLSID 也有效，但统一用 Remove-Item）
        if ($WhatIfPreference) {
            Write-Skip ("[WhatIf] 将删除注册表键: " + $showKey)
            $script:skipped++
            continue
        }
        try {
            Remove-Item -LiteralPath $mKey -Recurse -Force -ErrorAction Stop
            Write-Ok ("已删除: " + $showKey)
            $script:actions++
        } catch {
            Write-Fail ("删除失败: " + $showKey + " -> " + $_.Exception.Message)
            Add-Error ("删除 CLSID " + $showKey + ": " + $_.Exception.Message)
        }
    }
}

# ---------------------------------------------------------------------------
# 3. 清理 HKCU:\Software\DownloadManager 下的试用相关值
# ---------------------------------------------------------------------------
Write-Host ''
Write-Step ('清理 ' + $dmKey + ' 试用状态值')

# IDM 在此键下记录：
#   tvf  = 试用版本标志 / 首次安装时间戳（二进制或 FILETIME）
#   rad  = 剩余天数相关的二进制块
#   Serial / SerialAdv = 注册序列号（删不删由版本决定，见 0.25）
#   LastCheckTS / InstallDate = 安装时间
#   ScaningTimes / radxcnt / scansk 等 = 重置次数与扫描计数器
#   tvfrdt / md5pks / BList / MData = 交叉校验用的日期、签名缓存、黑名单
# 清理清单在脚本前部统一定义（$script:trialExactNames / $script:trialKeywords），
#  -Discover 与这里的删除共用同一套分类，避免两处规则漂移。
if (Test-Path -LiteralPath $dmKey) {
    $dmProps = Get-ItemProperty -LiteralPath $dmKey -ErrorAction SilentlyContinue
    $toDelete = New-Object System.Collections.ArrayList

    if ($dmProps) {
        foreach ($prop in $dmProps.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            $nm = $prop.Name

            $isMatch = $false
            foreach ($ex in $script:trialExactNames) {
                if ($nm -ieq $ex) { $isMatch = $true; break }
            }
            if (-not $isMatch) {
                $lnm = $nm.ToLowerInvariant()
                foreach ($kw in $script:trialKeywords) {
                    if ($lnm.Contains($kw)) { $isMatch = $true; break }
                }
            }
            if ($isMatch) { [void]$toDelete.Add($nm) }
        }
    }

    # 版本分支落在"清单级"：6.43b11+ 直接把 Serial / SerialAdv 从待删表里剔除，
    # 而不是在删除循环里临时跳过 —— 这样打印出来的待删清单就是最终会执行的清单。
    if ($script:keepSerial -and $toDelete.Count -gt 0) {
        $filtered = New-Object System.Collections.ArrayList
        $removedNames = New-Object System.Collections.ArrayList
        foreach ($n in $toDelete) {
            if ($n -ieq 'Serial' -or $n -ieq 'SerialAdv') { [void]$removedNames.Add($n) }
            else { [void]$filtered.Add($n) }
        }
        if ($removedNames.Count -gt 0) {
            Write-Skip ('从清理清单剔除 ' + ($removedNames -join ' / ') + ' —— ' + $serialPolicy)
        }
        $toDelete = $filtered
    }

    if ($toDelete.Count -eq 0) {
        Write-Skip 'DownloadManager 下未发现试用相关值'
    } else {
        foreach ($vName in $toDelete) {
            if ($WhatIfPreference) {
                Write-Skip ("[WhatIf] 将删除值: " + $dmKey + " -> " + $vName)
                $script:skipped++
                continue
            }
            try {
                Remove-ItemProperty -LiteralPath $dmKey -Name $vName -Force -ErrorAction Stop
                Write-Ok ("已删除值: " + $vName)
                $script:actions++
            } catch {
                Write-Fail ("删除值失败: " + $vName + " -> " + $_.Exception.Message)
                Add-Error ("删除注册表值 " + $vName + ": " + $_.Exception.Message)
            }
        }
    }

    # 同时清理该键下的子键（如 IDM 存放的历史记录子项），但保留备份已含全部内容
    $dmSubs = @(Get-ChildItem -LiteralPath $dmKey -ErrorAction SilentlyContinue)
    if ($dmSubs.Count -gt 0) {
        Write-Skip ("DownloadManager 下有 " + $dmSubs.Count + " 个子键，尝试清理试用相关子键")
        foreach ($sub in $dmSubs) {
            $ln = $sub.PSChildName.ToLowerInvariant()
            $isTrialSub = $false
            foreach ($kw in $script:trialKeywords) {
                if ($ln.Contains($kw)) { $isTrialSub = $true; break }
            }
            if (-not $isTrialSub) { continue }
            if ($WhatIfPreference) {
                Write-Skip ("[WhatIf] 将删除子键: " + (Format-RegPath $sub.PSPath))
                $script:skipped++
                continue
            }
            try {
                Remove-Item -LiteralPath $sub.PSPath -Recurse -Force -ErrorAction Stop
                Write-Ok ("已删除子键: " + $sub.PSChildName)
                $script:actions++
            } catch {
                Write-Fail ("删除子键失败: " + $sub.PSChildName + " -> " + $_.Exception.Message)
                Add-Error ("删除子键 " + $sub.PSChildName + ": " + $_.Exception.Message)
            }
        }
    }
} else {
    Write-Skip 'HKCU\Software\DownloadManager 不存在（可能从未运行过 IDM）'
}

# ---------------------------------------------------------------------------
# 3.5 HKLM 视图：部分安装（尤其 32 位包）会把状态写到机器级分支，需管理员才能清
# ---------------------------------------------------------------------------
Write-Host ''
Write-Step '检查 HKLM 侧 DownloadManager（机器级残留）'

$hklmKeys = @('HKLM:\Software\DownloadManager', 'HKLM:\Software\WOW6432Node\DownloadManager')
foreach ($hk in $hklmKeys) {
    if (-not (Test-Path -LiteralPath $hk)) {
        Write-Skip ('不存在: ' + $hk)
        continue
    }
    if (-not $isAdmin) {
        Write-Fail ('存在但无管理员权限，跳过: ' + $hk + '（请以管理员重跑）')
        Add-Error ('HKLM 残留未清理（缺管理员）: ' + $hk)
        continue
    }
    # 只删试用相关值 + 同名子键，不动整个键（HKLM 下可能有合法安装信息）
    $hkProps = Get-ItemProperty -LiteralPath $hk -ErrorAction SilentlyContinue
    if ($hkProps) {
        foreach ($prop in $hkProps.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            $nm = $prop.Name
            if (($nm -ieq 'Serial' -or $nm -ieq 'SerialAdv') -and $script:keepSerial) { continue }
            $isMatch = $false
            foreach ($ex in $script:trialExactNames) { if ($nm -ieq $ex) { $isMatch = $true; break } }
            if (-not $isMatch) {
                $lnm = $nm.ToLowerInvariant()
                foreach ($kw in $script:trialKeywords) { if ($lnm.Contains($kw)) { $isMatch = $true; break } }
            }
            if (-not $isMatch) { continue }

            if ($WhatIfPreference) {
                Write-Skip ('[WhatIf] 将删除 HKLM 值: ' + $hk + ' -> ' + $nm)
                $script:skipped++
                continue
            }
            try {
                Remove-ItemProperty -LiteralPath $hk -Name $nm -Force -ErrorAction Stop
                Write-Ok ('已删除 HKLM 值: ' + $nm)
                $script:actions++
            } catch {
                Write-Fail ('删除 HKLM 值失败: ' + $nm + ' -> ' + $_.Exception.Message)
                Add-Error ('删除 HKLM 值 ' + $nm + ': ' + $_.Exception.Message)
            }
        }
    }
}

# ---------------------------------------------------------------------------
# 4. 清理文件缓存（保留 DwnlData 下载记录）
# ---------------------------------------------------------------------------
Write-Host ''
Write-Step '清理本地缓存文件（保留 DwnlData 下载记录）'

$cacheRoots = @()
if ($env:APPDATA)      { $cacheRoots += (Join-Path $env:APPDATA 'IDM') }
if ($env:LOCALAPPDATA) { $cacheRoots += (Join-Path $env:LOCALAPPDATA 'IDM') }

# 明确保留的目录名（小写比较）
$keepDirs = @('dwndata')

function Clear-CacheDir {
    param([string]$DirPath)
    if (-not (Test-Path -LiteralPath $DirPath)) {
        Write-Skip ("缓存目录不存在: " + $DirPath)
        return
    }
    $items = @(Get-ChildItem -LiteralPath $DirPath -Force -ErrorAction SilentlyContinue)
    if ($items.Count -eq 0) {
        Write-Skip ("缓存目录为空: " + $DirPath)
        return
    }
    foreach ($it in $items) {
        $isKeep = $false
        if ($it.PSIsContainer) {
            $ln = $it.Name.ToLowerInvariant()
            foreach ($kd in $keepDirs) {
                if ($ln -eq $kd) { $isKeep = $true; break }
            }
        } else {
            # 文件层面：DwnlData 也可能是个文件（旧版本），同名保留
            $ln = $it.Name.ToLowerInvariant()
            foreach ($kd in $keepDirs) {
                if ($ln -eq $kd -or $ln.StartsWith($kd)) { $isKeep = $true; break }
            }
        }
        if ($isKeep) {
            Write-Skip ("保留: " + $it.Name)
            continue
        }
        if ($WhatIfPreference) {
            Write-Skip ("[WhatIf] 将删除: " + $it.FullName)
            $script:skipped++
            continue
        }
        try {
            Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop
            Write-Ok ("已删除: " + $it.Name)
            $script:actions++
        } catch {
            # 部分文件被占用属正常（IDM 尝驻留），记录但不致命
            Write-Fail ("删除失败(可能被占用): " + $it.Name + " -> " + $_.Exception.Message)
            Add-Error ("删除文件 " + $it.FullName + ": " + $_.Exception.Message)
        }
    }
}

foreach ($cr in $cacheRoots) {
    Clear-CacheDir -DirPath $cr
}

# ProgramData\IDM 是机器级目录，不能整目录删（可能含共享组件），
# 只清 .psc 状态缓存 —— qwen-auth-research 确证 .psc 也携带"装过"的痕迹。
if ($env:ProgramData) {
    $pdIdm = Join-Path $env:ProgramData 'IDM'
    if (Test-Path -LiteralPath $pdIdm) {
        $pscFiles = @(Get-ChildItem -LiteralPath $pdIdm -Filter '*.psc' -Force -ErrorAction SilentlyContinue)
        if ($pscFiles.Count -eq 0) {
            Write-Skip ('ProgramData\IDM 下无 .psc: ' + $pdIdm)
        } else {
            foreach ($f in $pscFiles) {
                if ($WhatIfPreference) {
                    Write-Skip ('[WhatIf] 将删除 .psc: ' + $f.FullName)
                    $script:skipped++
                    continue
                }
                try {
                    Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                    Write-Ok ('已删除 .psc: ' + $f.Name)
                    $script:actions++
                } catch {
                    Write-Fail ('删除 .psc 失败（多半缺管理员）: ' + $f.Name + ' -> ' + $_.Exception.Message)
                    Add-Error ('删除 ProgramData .psc ' + $f.FullName + ': ' + $_.Exception.Message)
                }
            }
        }
    } else {
        Write-Skip ('ProgramData\IDM 不存在: ' + $pdIdm)
    }
}

# ---------------------------------------------------------------------------
# 5. 验证：启动 IDMan.exe
# ---------------------------------------------------------------------------
Write-Host ''
Write-Step '验证阶段'

$idmExe = $script:idmExe
if ($null -eq $idmExe) { $idmExe = Get-IdmExePath }

if ($null -eq $idmExe) {
    if ($WhatIfPreference) {
        # 预览模式下验证阶段本就不执行，未找到安装路径不算失败
        Write-Skip '未找到 IDMan.exe（预览模式，跳过验证）'
    } else {
        Write-Fail '未找到 IDMan.exe，无法自动验证（请手动确认安装路径）'
        Add-Error '验证：未找到 IDMan.exe'
    }
} else {
    Write-Ok ("定位到: " + $idmExe)
    if ($NoLaunch) {
        Write-Skip '已指定 -NoLaunch，跳过启动'
    } elseif ($WhatIfPreference) {
        Write-Skip ("[WhatIf] 将启动: " + $idmExe)
        $script:skipped++
    } else {
        try {
            Start-Process -FilePath $idmExe -ErrorAction Stop
            Start-Sleep -Seconds 2
            $running = @(Get-Process -Name 'IDMan' -ErrorAction SilentlyContinue).Count
            if ($running -gt 0) {
                Write-Ok ('IDMan.exe 已启动，请在弹出的窗口中确认试用天数已重置')
            } else {
                Write-Fail '已尝试启动但进程未出现，可能被安全软件拦截'
                Add-Error '验证：IDMan.exe 启动后进程未出现'
            }
        } catch {
            Write-Fail ("启动失败: " + $_.Exception.Message)
            Add-Error ("启动 IDMan.exe: " + $_.Exception.Message)
        }
    }
}

# ---------------------------------------------------------------------------
# 6. 结果汇总
# ---------------------------------------------------------------------------
# 版本适配建议：只打印与当前判定版本对应的那一条，不是三条全打。
# 为什么要打到终端而不是只写注释：用户装的是 6.43 b11+ 时，跑完重置可能发现
# 没用；如果脚本一句解释都没有，他会以为是工具坏了或自己操作错了，然后反复
# 重跑、反复折腾注册表。提前说清"这条路在这版可能不通"是工具该做的事。
function Write-VersionAdvice {
    param($Ver)

    Write-Host ''
    Write-Host '  [版本适配建议]' -ForegroundColor Cyan

    if (-not $Ver.Parsed) {
        Write-Host '  · 版本未能识别：无法判断适配性。建议先看 -Discover 的清理结果，' -ForegroundColor Yellow
        Write-Host '    再观察 IDM 首次启动表现；若弹注册框，请改走 tools/idm_patcher.py。' -ForegroundColor Yellow
        return
    }

    if ($Ver.Major -lt 6 -or ($Ver.Major -eq 6 -and $Ver.Minor -lt 43)) {
        # 6.42 及以前
        Write-Host '  · 6.42 及以前：重置路径有效，跑完重开 IDM 应见 30 天试用' -ForegroundColor Green
        return
    }

    if ($Ver.Major -eq 6 -and $Ver.Minor -eq 43 -and $Ver.Build -le 10) {
        # 6.43 build <= 10
        Write-Host '  · 6.43 build <= 10：大概率有效，但检测强度已提高，建议跑完观察首次弹窗时间' -ForegroundColor Yellow
        return
    }

    # 6.43 build>=11，以及 6.44+/7.x（继承同一套"无 Serial 即弹注册框"行为）
    Write-Host '  · 6.43 build >= 11：重置可能无效 —— 该版本新增"无 Serial 即弹注册框"，' -ForegroundColor Red
    Write-Host '    且可能把试用状态与 Serial 绑定。删时间戳后 IDM 仍可能判定为已过期。' -ForegroundColor Red
    Write-Host '    此版本首选二进制补丁路径（tools/idm_patcher.py），重置仅作为兜底尝试。' -ForegroundColor Red
}

Write-Host ''
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host '  执行结果汇总' -ForegroundColor Yellow
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host ("  实际执行动作: " + $script:actions) -ForegroundColor Green
Write-Host ("  Serial 处理: " + $serialPolicy) -ForegroundColor Cyan
if ($WhatIfPreference) {
    Write-Host ("  [WhatIf] 跳过动作: " + $script:skipped) -ForegroundColor DarkGray
}

Write-VersionAdvice -Ver $script:verInfo

if ($script:errors.Count -eq 0) {
    Write-Host '  失败项: 0  —— 全部成功' -ForegroundColor Green
    Write-Host ''
    Write-Host '  提示：若 IDM 仍显示试用已过期，多半是它还有未覆盖的写入点，' -ForegroundColor Yellow
    Write-Host '        请运行 find_writes.ps1 做快照对比，找出新增的注册表痕迹。' -ForegroundColor Yellow
    exit 0
} else {
    Write-Host ("  失败项: " + $script:errors.Count) -ForegroundColor Red
    $i = 0
    foreach ($e in $script:errors) {
        $i++
        Write-Host ("    " + $i + ". " + $e) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host ("  备份位于: " + $BackupDir + " (可用 reg import 回滚)") -ForegroundColor Yellow
    # 返回非零便于计划任务判断；但部分失败不影响核心功能，故用 2 区分完全失败
    exit 2
}
