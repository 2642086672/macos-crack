<#
.SYNOPSIS
    自动发现 IDM 试用状态写入点（快照对比法）

.DESCRIPTION
    原理（为什么需要这个工具）
    --------------------------
    trial_reset.ps1 的清理点来自"已知的"IDM 行为：DownloadManager 主键、若干 CLSID。
    但 IDM 每个大版本都可能新增写入位置（新键、新值名、新文件），让固定清单失效。
    要长期可靠，就需要一个"不预设位置"的发现手段。

    做法是时间切片对比：
      阶段 A：清理干净后，导出 HKCU\Software 全量快照 snapshot-A.txt
      →  提示用户正常启动 IDM，使用几分钟（让它把所有试用相关状态写出来）
      阶段 B：再次导出 snapshot-B.txt
      →  逐值比对，A 中不存在而 B 中出现的 = 新增写入点；
           键相同、值名相同但内容变化 = 被修改的写入点（通常是计时器 / 计数）。
      输出差异清单 → 人工筛选出"与试用判断相关"的项，补进 trial_reset.ps1。

    为什么不用 reg export 的 .reg 文本直接 diff：
      .reg 导出带十六进制长串，顺序与编码受系统区域影响，diff 噪音极大。
      这里改为"每个注册表值一行"的规范化文本（键路径 \t 值名 \t 类型 \t 内容哈希），
      diff 干净，且二进制值只存 SHA1，避免输出爆炸。

.PARAMETER Mode
    A / B / Both。默认 Both 会先做 A 快照，交互等待用户操作 IDM，再做 B 并出报告。
    若想手动分两次跑（比如隔天对比），用 -Mode A 和 -Mode B 各跑一次。

.PARAMETER OutDir
    快照与报告输出目录，默认 D:\idm-unlock\backup。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File find_writes.ps1
    # 全程引导式，一路回车即可

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File find_writes.ps1 -Mode A
    # 只做第一次快照
#>

[CmdletBinding()]
param(
    [ValidateSet('A', 'B', 'Both')]
    [string]$Mode = 'Both',
    [string]$OutDir = 'D:\idm-unlock\backup',
    [string]$SnapshotRoot = 'HKCU:\Software'
)

$ErrorActionPreference = 'Continue'

function Write-Step { param([string]$m) Write-Host ("[*] " + $m) -ForegroundColor Cyan }
function Write-Ok   { param([string]$m) Write-Host ("    [OK] " + $m) -ForegroundColor Green }
function Write-Info { param([string]$m) Write-Host ("    " + $m) -ForegroundColor Gray }

if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}

$snapA = Join-Path $OutDir 'snapshot-A.txt'
$snapB = Join-Path $OutDir 'snapshot-B.txt'

# ---------------------------------------------------------------------------
# 快照核心：递归遍历注册表，把每个值写一行
# 行格式：键路径<TAB>值名<TAB>类型<TAB>内容摘要
#   值名用 (default) 表示默认值
#   内容摘要：字符串直接存原文（截断 200 字符）；二进制/多字符串存 SHA1 + 长度
# ---------------------------------------------------------------------------
# PSDrive 全名太长，报告里统一缩成 HKCU:\ 形式，便于阅读
function Format-RegPath {
    param([string]$p)
    if ([string]::IsNullOrEmpty($p)) { return $p }
    $r = $p -replace '^Microsoft\.PowerShell\.Core\\Registry::HKEY_CURRENT_USER', 'HKCU:'
    $r = $r -replace '^Microsoft\.PowerShell\.Core\\Registry::HKEY_LOCAL_MACHINE', 'HKLM:'
    $r = $r -replace '^Microsoft\.PowerShell\.Core\\Registry::', ''
    return $r
}

function Take-Snapshot {
    param(
        [string]$RootPath,
        [string]$OutFile
    )

    Write-Info ("开始遍历: " + $RootPath + "（大分支可能耗时数十秒）")
    $sw = New-Object System.IO.StreamWriter($OutFile, $false, [System.Text.Encoding]::UTF8)
    $count = 0
    $stack = New-Object System.Collections.Stack
    $stack.Push($RootPath)

    # 统计用
    $keyCount = 0

    try {
        while ($stack.Count -gt 0) {
            $cur = $stack.Pop()
            $key = Get-Item -LiteralPath $cur -ErrorAction SilentlyContinue
            if ($null -eq $key) { continue }
            $keyCount++

            # 取本层所有值
            $props = Get-ItemProperty -LiteralPath $cur -ErrorAction SilentlyContinue
            if ($props) {
                foreach ($p in $props.PSObject.Properties) {
                    if ($p.Name -like 'PS*') { continue }

                    $valName = $p.Name
                    # 默认值在 PS 里名字是 '(default)'
                    $val = $p.Value
                    $typeName = 'Unknown'
                    $summary = ''

                    if ($null -eq $val) {
                        $typeName = 'Null'
                        $summary = '<null>'
                    } elseif ($val -is [byte[]]) {
                        $typeName = 'Binary'
                        $sha1 = [System.Security.Cryptography.SHA1]::Create()
                        $hash = [BitConverter]::ToString($sha1.ComputeHash($val)).Replace('-', '')
                        $sha1.Dispose()
                        $summary = ('len=' + $val.Length + ';sha1=' + $hash)
                    } elseif ($val -is [string]) {
                        $typeName = 'String'
                        if ($val.Length -gt 200) {
                            $summary = ('len=' + $val.Length + ';sha1=' +
                                (Get-StringHash $val))
                        } else {
                            $summary = $val
                        }
                    } elseif ($val -is [array]) {
                        $typeName = 'MultiString'
                        $joined = ($val -join '|')
                        if ($joined.Length -gt 200) {
                            $summary = ('len=' + $joined.Length + ';sha1=' + (Get-StringHash $joined))
                        } else {
                            $summary = $joined
                        }
                    } else {
                        $typeName = 'Scalar'
                        $summary = [string]$val
                    }

                    $line = (Format-RegPath $cur) + "`t" + $valName + "`t" + $typeName + "`t" + $summary
                    $sw.WriteLine($line)
                    $count++
                }
            }

            # 压入子键（倒序压入以保证输出顺序稳定，便于肉眼对比）
            $subs = @(Get-ChildItem -LiteralPath $cur -ErrorAction SilentlyContinue)
            for ($i = $subs.Count - 1; $i -ge 0; $i--) {
                $stack.Push($subs[$i].PSPath)
            }
        }
    } finally {
        $sw.Flush()
        $sw.Close()
        $sw.Dispose()
    }

    Write-Ok ("快照完成: " + (Split-Path $OutFile -Leaf) + "  键=" + $keyCount + "  值=" + $count)
    return $count
}

# 字符串哈希辅助（避免大字符串撑爆行）
function Get-StringHash {
    param([string]$s)
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($s)
    $h = [BitConverter]::ToString($sha1.ComputeHash($bytes)).Replace('-', '')
    $sha1.Dispose()
    return $h
}

# ---------------------------------------------------------------------------
# 差异分析
# ---------------------------------------------------------------------------
function Compare-Snapshots {
    param(
        [string]$FileA,
        [string]$FileB,
        [string]$ReportFile
    )

    Write-Step '比对两份快照'

    # 解析为字典：key = 键路径 + '||' + 值名
    # value = @{ Type=类型; Sum=摘要 }
    function Read-Snapshot {
        param([string]$f)
        $dict = New-Object 'System.Collections.Generic.Dictionary[string,object]'
        $reader = New-Object System.IO.StreamReader($f, [System.Text.Encoding]::UTF8)
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                if ([string]::IsNullOrEmpty($line)) { continue }
                $parts = $line.Split("`t")
                if ($parts.Length -lt 4) { continue }
                $k = $parts[0] + '||' + $parts[1]
                $dict[$k] = @{ Type = $parts[2]; Sum = ($parts[3..($parts.Length - 1)] -join "`t") }
            }
        } finally {
            $reader.Close()
        }
        return $dict
    }

    $a = Read-Snapshot $FileA
    $b = Read-Snapshot $FileB

    # 用对象存差异，避免后续再按 tab 拆字符串出错
    $added    = New-Object System.Collections.ArrayList   # B 有 A 无
    $removed  = New-Object System.Collections.ArrayList   # A 有 B 无
    $modified = New-Object System.Collections.ArrayList   # 都有但内容变

    foreach ($k in $b.Keys) {
        if (-not $a.ContainsKey($k)) {
            [void]$added.Add([pscustomobject]@{
                Key = $k; Type = $b[$k].Type; Sum = $b[$k].Sum
            })
        } elseif ($a[$k].Sum -ne $b[$k].Sum) {
            [void]$modified.Add([pscustomobject]@{
                Key = $k
                AType = $a[$k].Type; ASum = $a[$k].Sum
                BType = $b[$k].Type; BSum = $b[$k].Sum
            })
        }
    }
    foreach ($k in $a.Keys) {
        if (-not $b.ContainsKey($k)) {
            [void]$removed.Add([pscustomobject]@{
                Key = $k; Type = $a[$k].Type; Sum = $a[$k].Sum
            })
        }
    }

    # 写报告
    $sw = New-Object System.IO.StreamWriter($ReportFile, $false, [System.Text.Encoding]::UTF8)
    try {
        $sw.WriteLine('# IDM 写入点差异报告')
        $sw.WriteLine('# 生成时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        $sw.WriteLine('# 含义: 新增/修改 的项 = IDM 在运行期间写下的状态，优先怀疑试用相关')
        $sw.WriteLine('# 键路径||值名 —— 可直接对照修改 trial_reset.ps1')
        $sw.WriteLine('')
        $sw.WriteLine('===== 新增值 (' + $added.Count + ') =====')
        foreach ($o in $added) { $sw.WriteLine($o.Key + "`t" + $o.Type + "`t" + $o.Sum) }
        $sw.WriteLine('')
        $sw.WriteLine('===== 修改值 (' + $modified.Count + ') =====')
        foreach ($o in $modified) {
            $sw.WriteLine($o.Key + "`t" + $o.AType + "`t" + $o.ASum + "`t=>`t" + $o.BType + "`t" + $o.BSum)
        }
        $sw.WriteLine('')
        $sw.WriteLine('===== 消失值 (' + $removed.Count + ') =====')
        $sw.WriteLine('# 注意: 消失值多为缓存/临时项，一般不涉及试用判断，仅供排查')
        foreach ($o in $removed) { $sw.WriteLine($o.Key + "`t" + $o.Type + "`t" + $o.Sum) }
    } finally {
        $sw.Flush(); $sw.Close(); $sw.Dispose()
    }

    Write-Ok ('报告已生成: ' + $ReportFile)
    Write-Host ''
    Write-Host ('  新增值: ' + $added.Count) -ForegroundColor Green
    Write-Host ('  修改值: ' + $modified.Count) -ForegroundColor Yellow
    Write-Host ('  消失值: ' + $removed.Count) -ForegroundColor DarkGray
    Write-Host ''

    # 控制台直接打印前 40 条新增，方便当场判断
    if ($added.Count -gt 0) {
        Write-Host '  --- 新增值预览（前 40 条）---' -ForegroundColor Cyan
        $show = [math]::Min(40, $added.Count)
        for ($i = 0; $i -lt $show; $i++) {
            $o = $added[$i]
            Write-Host ('  + ' + $o.Key) -ForegroundColor Green
            Write-Host ('      [' + $o.Type + '] ' + $o.Sum) -ForegroundColor DarkGreen
        }
        if ($added.Count -gt 40) {
            Write-Host ('  ... 其余 ' + ($added.Count - 40) + ' 条见报告文件') -ForegroundColor DarkGray
        }
    }

    if ($modified.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- 被修改的值（往往是计时/计数，最可能是试用核心）---' -ForegroundColor Cyan
        $show = [math]::Min(30, $modified.Count)
        for ($i = 0; $i -lt $show; $i++) {
            $o = $modified[$i]
            Write-Host ('  ~ ' + $o.Key) -ForegroundColor Yellow
            Write-Host ('      [' + $o.AType + '] ' + $o.ASum + '  ->  ' + $o.BSum) -ForegroundColor DarkYellow
        }
        if ($modified.Count -gt 30) {
            Write-Host ('  ... 其余 ' + ($modified.Count - 30) + ' 条见报告文件') -ForegroundColor DarkGray
        }
    }
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host '  IDM 试用写入点自动发现  find_writes.ps1' -ForegroundColor Yellow
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host ''
Write-Host '  工作方式：' -ForegroundColor Gray
Write-Host '    1) 在"干净状态"下拍快照 A' -ForegroundColor Gray
Write-Host '    2) 启动 IDM 正常使用几分钟，让它写遍所有状态' -ForegroundColor Gray
Write-Host '    3) 拍快照 B，diff 出它到底写了哪些键值' -ForegroundColor Gray
Write-Host ''

if ($Mode -eq 'A' -or $Mode -eq 'Both') {
    Write-Step '阶段 A：拍摄基线快照'
    Write-Host '    建议先跑一次 trial_reset.ps1，确保当前是"干净"状态' -ForegroundColor DarkGray
    Write-Host ''
    if ($Mode -eq 'Both') {
        Write-Host '    按回车开始拍摄快照 A ...' -ForegroundColor Yellow
        Read-Host | Out-Null
    }
    [void](Take-Snapshot -RootPath $SnapshotRoot -OutFile $snapA)
    Write-Host ''
}

if ($Mode -eq 'B' -or $Mode -eq 'Both') {
    if ($Mode -eq 'Both') {
        Write-Step '阶段 B：请在另一个窗口启动 IDM 并正常使用'
        Write-Host ''
        Write-Host '    操作指引：' -ForegroundColor Yellow
        Write-Host '      · 双击桌面/开始菜单的 IDM 图标启动' -ForegroundColor Gray
        Write-Host '      · 随便下载一两个小文件（触发状态写入）' -ForegroundColor Gray
        Write-Host '      · 打开 选项/关于 页面看一眼试用剩余天数' -ForegroundColor Gray
        Write-Host '      · 保持运行至少 2 分钟，然后关闭 IDM' -ForegroundColor Gray
        Write-Host ''
        Write-Host '    完成后按回车拍摄快照 B ...' -ForegroundColor Yellow
        Read-Host | Out-Null
    }

    if (-not (Test-Path -LiteralPath $snapB) -and $Mode -eq 'A') {
        Write-Host '    [!!] 阶段 A 尚未生成，无法对比' -ForegroundColor Red
        exit 2
    }

    Write-Step '阶段 B：拍摄对比快照'
    [void](Take-Snapshot -RootPath $SnapshotRoot -OutFile $snapB)
    Write-Host ''

    if (-not (Test-Path -LiteralPath $snapA)) {
        Write-Host '    [!!] 找不到快照 A (' + $snapA + ')，请先跑 -Mode A' -ForegroundColor Red
        exit 2
    }

    $report = Join-Path $OutDir ('writes-diff-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
    Compare-Snapshots -FileA $snapA -FileB $snapB -ReportFile $report

    Write-Host ''
    Write-Host '==============================================' -ForegroundColor Yellow
    Write-Host '  下一步' -ForegroundColor Yellow
    Write-Host '==============================================' -ForegroundColor Yellow
    Write-Host '  1. 打开报告，重点看"修改值"里带时间戳/计数的项' -ForegroundColor Gray
    Write-Host '  2. 把其中与试用相关的键 → 补进 trial_reset.ps1 的清理段' -ForegroundColor Gray
    Write-Host ('  3. 报告路径: ' + $report) -ForegroundColor Gray
    Write-Host ''
}

exit 0
