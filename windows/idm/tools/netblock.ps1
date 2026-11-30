<#
.SYNOPSIS
    IDM 网络层封锁 —— hosts 管理工具。

.DESCRIPTION
    通过在系统 hosts 中写入一个可识别的标记块，把 IDM 的授权校验域名与更新域名
    指向黑洞地址 0.0.0.0。增删只操作 # >>> IDM-BLOCK >>> ... # <<< IDM-BLOCK <<< 
    之间的内容，绝不触碰用户已有的 hosts 条目。

    域名覆盖：
      - registeridm.com 及 www/secure 子域
      - tonec.com 及 www/secure 子域
      - internetdownloadmanager.com 及 www/secure 子域
      - mirror.internetdownloadmanager.com 与 mirror0 ~ mirror20 子域
        （hosts 不支持通配符，mirror* 已逐个展开写死）
      - update.internetdownloadmanager.com （版本检查/更新域）
      - 存疑附加: register.idm.net / tuneup.idm.net （仅单一社区来源，加入无害，
        不作为主要依据；依据见 docs/auth-mechanism.md 附录 B-7）

    【能挡住什么 / 挡不住什么 —— 能力边界，别高估 hosts】
    能挡（这些判定由服务端触发，断网即无法完成）：
      - 序列号归属 / 黑名单查询（弹窗的主要来源之一）
      - 服务端下发的 "fake serial" 标记
      - 多机使用检测 / 行为指纹上报
      - 版本更新检查（update.internetdownloadmanager.com 已被封锁）
    挡不住（纯本地执行，与是否联网无关）：
      - 序列号格式 + 四段整除校验（本地算术）
      - Serial 值的非对称公钥校验
      - CLSID 键与当前机器卷序列号的一致性比对
      - 试用时间戳差值计算
      - IDMan.exe / IDMGrHlp.exe / .psc 的自校验
      - 6.43 build 11.3+ 的"无 Serial 即弹注册框"分支
    结论：
      - 6.38–6.42 上弹窗触发权在服务端，hosts 封锁能显著减少/消除弹窗；
      - 6.43 起 IDM 有把判定前移到本地的趋势，此时 hosts 可能只能降低弹窗频率，
        无法消除。实测判别见 docs/verification-6.43.md。
      - 另注：社区有此报告，但标准用户权限下 IDMan.exe 无法写入该路径，
        机制存疑（见 docs/auth-mechanism.md 附录 B-11）。加只读/ACL 的真实理由是
        防用户误操作与其他软件，不是防 IDM。

.PARAMETER Action
    add    写入/更新标记块（重复执行安全，会先移除旧块）
    remove 仅删除标记块，保留其余 hosts 条目
    list   只读预览：显示当前标记块内容（默认）

.PARAMETER WhatIf
    安全预览：把将要写入的内容打印出来，不修改任何文件、不触发备份。

.PARAMETER HostsPath
    自定义 hosts 文件路径，默认取 %SystemRoot%\System32\drivers\etc\hosts。
    主要用于测试或便携场景。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File netblock.ps1 -Action list
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File netblock.ps1 -Action add -WhatIf
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File netblock.ps1 -Action add
#>
[CmdletBinding()]
param(
    [ValidateSet('add', 'remove', 'list')]
    [string]$Action = 'list',

    # 安全预览：只打印，不落盘
    [switch]$WhatIf,

    # 自定义 hosts 路径（留空则用系统 hosts）
    [string]$HostsPath = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ===== 标记块边界（增删判断靠这两行，务必保持原样）=====
$StartMarker = '# >>> IDM-BLOCK >>>'
$EndMarker   = '# <<< IDM-BLOCK <<<'

# ===== 封锁域名配置 =====
$BaseDomains = @('registeridm.com', 'tonec.com', 'internetdownloadmanager.com')
$MirrorCount = 20   # mirror0 ~ mirror20

# ===== 备份目录 =====
$BackupDir = 'D:\idm-unlock\backup'


# ---------------------------------------------------------------------------
# 域名清单：基础域 + www/secure 子域 + mirror 系列，去重保序
# ---------------------------------------------------------------------------
function Get-IdmDomains {
    $raw = New-Object System.Collections.Generic.List[string]
    foreach ($d in $BaseDomains) {
        $raw.Add($d)
        $raw.Add("www.$d")
        $raw.Add("secure.$d")
    }
    # 更新专用域（关闭自动更新的抓包都指向此域）
    $raw.Add('update.internetdownloadmanager.com')
    # 存疑域名：仅单一社区来源，未交叉验证；黑洞化无害，不列为主要依据
    $raw.Add('register.idm.net')
    $raw.Add('tuneup.idm.net')
    # mirror*.internetdownloadmanager.com —— 主机文件不支持通配符，显式展开
    $raw.Add('mirror.internetdownloadmanager.com')
    for ($i = 0; $i -le $MirrorCount; $i++) {
        $raw.Add("mirror$i.internetdownloadmanager.com")
    }

    $seen   = New-Object 'System.Collections.Generic.HashSet[string]'
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($h in $raw) {
        if ($seen.Add($h.ToLowerInvariant())) {
            $result.Add($h)
        }
    }
    return $result
}

# ---------------------------------------------------------------------------
# 管理员权限检测
# ---------------------------------------------------------------------------
function Test-IsAdministrator {
    try {
        $id    = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pri   = New-Object Security.Principal.WindowsPrincipal($id)
        return $pri.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# 读取 hosts（用 ANSI 编码，保持原文件不被破坏）
# ---------------------------------------------------------------------------
function Read-HostsLines {
    param([string]$Path)
    $list = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $Path)) {
        return $list
    }
    $enc = [System.Text.Encoding]::Default
    $arr = [System.IO.File]::ReadAllLines($Path, $enc)
    foreach ($l in $arr) { $list.Add($l) }
    return $list
}

# ---------------------------------------------------------------------------
# 写回 hosts（ANSI 编码，末尾补换行）
# ---------------------------------------------------------------------------
function Write-HostsLines {
    param(
        [string]$Path,
        [System.Collections.Generic.List[string]]$Lines
    )
    $enc = [System.Text.Encoding]::Default
    [System.IO.File]::WriteAllLines($Path, $Lines.ToArray(), $enc)
}

# ---------------------------------------------------------------------------
# 备份 hosts 到 D:\idm-unlock\backup\hosts-<时间戳>
# ---------------------------------------------------------------------------
function Backup-Hosts {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $BackupDir)) {
        New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dst   = Join-Path $BackupDir ("hosts-" + $stamp)
    Copy-Item -LiteralPath $Path -Destination $dst -Force
    return $dst
}

# ---------------------------------------------------------------------------
# 移除标记块：返回新行集合 + 是否删除过 + 是否遇到未闭合块
# ---------------------------------------------------------------------------
function Strip-IdmBlock {
    param([System.Collections.Generic.List[string]]$Lines)
    $out     = New-Object System.Collections.Generic.List[string]
    $inside  = $false
    $removed = $false

    foreach ($line in $Lines) {
        $t = $line.Trim()
        if (-not $inside) {
            if ($t -eq $StartMarker) {
                $inside  = $true
                $removed = $true
                continue
            }
            $out.Add($line)
        } else {
            # 块内所有行都丢弃，直到遇到结束标记
            if ($t -eq $EndMarker) {
                $inside = $false
            }
        }
    }

    return @{
        Lines       = $out
        Removed     = $removed
        Unterminated = $inside   # 为真表示找到开始标记但缺少结束标记
    }
}

# ---------------------------------------------------------------------------
# 生成标记块行
# ---------------------------------------------------------------------------
function Build-IdmBlock {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($StartMarker)
    $lines.Add('# 由 netblock.ps1 自动生成，请勿手动编辑本块内条目')
    # 黑洞用 0.0.0.0：语义上的无效地址。注意 Windows 栈会把 connect(0.0.0.0) 重写为
    # loopback，所以行为与 127.0.0.1 等价（不是"0.0.0.0 更安全"，见 B-12）。
    # 保留 0.0.0.0 只是惯例；两者可互换。
    foreach ($h in (Get-IdmDomains)) {
        $lines.Add("0.0.0.0 $h")
    }
    $lines.Add($EndMarker)
    return $lines
}

# ---------------------------------------------------------------------------
# 刷新 DNS 缓存
# ---------------------------------------------------------------------------
function Invoke-DnsFlush {
    try {
        & ipconfig /flushdns 2>&1 | Out-Null
    } catch {
        Write-Warning "ipconfig /flushdns 执行失败：$($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# 验证某个域名当前解析结果（Dns.GetHostAddresses 会读取 hosts 文件；
# 注意 Resolve-DnsName 走 DNS 查询，不读 hosts，所以这里用 GetHostAddresses）
# ---------------------------------------------------------------------------
function Get-DomainAddresses {
    param([string]$Domain)
    try {
        $ips = [System.Net.Dns]::GetHostAddresses($Domain)
        $strs = @()
        foreach ($ip in $ips) { $strs += $ip.IPAddressToString }
        return $strs
    } catch {
        return @()
    }
}


# ===========================================================================
# 主流程
# ===========================================================================

# 解析 hosts 路径
if ([string]::IsNullOrWhiteSpace($HostsPath)) {
    $root = $env:SystemRoot
    if ([string]::IsNullOrWhiteSpace($root)) { $root = 'C:\Windows' }
    $HostsPath = Join-Path $root 'System32\drivers\etc\hosts'
}

$domains   = Get-IdmDomains
$block     = Build-IdmBlock
$isAdmin   = Test-IsAdministrator

Write-Host ("=" * 64)
Write-Host " IDM hosts 封锁工具  |  动作: $Action"
Write-Host " hosts 路径 : $HostsPath"
Write-Host " 域名数量   : $($domains.Count)"
Write-Host " 管理员     : $isAdmin"
Write-Host ("=" * 64)


# ---------- list：只读预览 ----------
if ($Action -eq 'list') {
    $lines = Read-HostsLines -Path $HostsPath
    $inBlock  = $false
    $found    = $false
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -eq $StartMarker) { $inBlock = $true; $found = $true }
        if ($inBlock) { Write-Host $line }
        if ($t -eq $EndMarker) { $inBlock = $false }
    }
    if (-not $found) {
        Write-Host "[提示] 当前 hosts 中没有 IDM-BLOCK 标记块。可执行 -Action add 写入。"
    }
    return
}


# ---------- add / remove 需要管理员 ----------
if (-not $isAdmin -and -not $WhatIf) {
    throw "修改 hosts 需要管理员权限。请以管理员身份运行 PowerShell，或加 -WhatIf 预览。"
}

$existing = Read-HostsLines -Path $HostsPath
$stripped = Strip-IdmBlock -Lines $existing

if ($stripped.Unterminated) {
    Write-Warning "检测到未闭合的标记块（有开始标记但缺结束标记），将一并清理。"
}


# ---------- add ----------
if ($Action -eq 'add') {
    $newLines = New-Object System.Collections.Generic.List[string]
    foreach ($l in $stripped.Lines) { $newLines.Add($l) }

    # 去掉原有末尾空行，避免块前堆积大量空行
    while ($newLines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($newLines[$newLines.Count - 1])) {
        $newLines.RemoveAt($newLines.Count - 1)
    }
    if ($newLines.Count -gt 0) { $newLines.Add('') }

    foreach ($b in $block) { $newLines.Add($b) }

    if ($WhatIf) {
        Write-Host "`n[预览] 将写入以下内容到 $HostsPath ：`n"
        foreach ($b in $block) { Write-Host $b }
        Write-Host "`n[预览] 未修改任何文件。"
        return
    }

    if (Test-Path -LiteralPath $HostsPath) {
        $bak = Backup-Hosts -Path $HostsPath
        Write-Host "[备份] 原 hosts 已备份到: $bak"
    } else {
        Write-Warning "hosts 文件不存在，将新建：$HostsPath"
    }

    # 副作用提示：mirror*/update 域也是安装包/更新包的分发域，封锁后本机无法再
    # 下载或升级 IDM 安装包。若尚未安装 IDM，应先装好再执行本脚本。
    $idmDir = ''
    if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles(x86)})) {
        $idmDir = Join-Path ${env:ProgramFiles(x86)} 'Internet Download Manager'
    }
    if ([string]::IsNullOrWhiteSpace($idmDir) -or -not (Test-Path -LiteralPath $idmDir)) {
        Write-Warning "未检测到已安装的 IDM。注意：本次封锁同时黑洞化 mirror*.internetdownloadmanager.com 等安装包分发域，"
        Write-Warning "写入后本机将无法下载/升级 IDM 安装包。请先装好 IDM 再执行；需要装/升级时用 -Action remove 回滚。"
    }

    Write-HostsLines -Path $HostsPath -Lines $newLines
    Write-Host "[完成] 已写入 $($domains.Count) 条封锁域名。"

    # hosts 变更只对新建连接生效，IDM 常驻托盘时旧连接池仍用真实 IP，必须重启进程
    $running = Get-Process IDMan -ErrorAction SilentlyContinue
    if ($running) {
        Write-Warning "检测到 IDMan.exe 正在运行。hosts 变更只对新建连接生效，必须退出并重启 IDM 才完全生效。"
        Write-Warning "建议执行：taskkill /f /im IDMan.exe 后重新启动 IDM。"
    }
}
# ---------- remove ----------
elseif ($Action -eq 'remove') {
    if (-not $stripped.Removed) {
        Write-Host "[提示] 未发现 IDM-BLOCK 标记块，无需删除。"
        return
    }

    if ($WhatIf) {
        Write-Host "`n[预览] 将从 $HostsPath 删除 IDM-BLOCK 标记块，其余条目保持不变。"
        Write-Host "[预览] 未修改任何文件。"
        return
    }

    $bak = Backup-Hosts -Path $HostsPath
    Write-Host "[备份] 原 hosts 已备份到: $bak"

    Write-HostsLines -Path $HostsPath -Lines $stripped.Lines
    Write-Host "[完成] 已移除 IDM-BLOCK 标记块。"
}


# ---------- 刷新 + 验证 ----------
Invoke-DnsFlush

$samples = @('registeridm.com', 'tonec.com', 'internetdownloadmanager.com', 'mirror1.internetdownloadmanager.com')
Write-Host "`n[验证] 抽样解析结果（0.0.0.0 = 已封锁）："
$allBlocked = $true
foreach ($s in $samples) {
    $ips = Get-DomainAddresses -Domain $s
    if ($ips.Count -eq 0) {
        Write-Host ("  {0,-45} -> 无解析结果" -f $s)
        $allBlocked = $false
    } else {
        $joined = ($ips -join ', ')
        $mark = ''
        $blocked = $false
        foreach ($ip in $ips) { if ($ip -eq '0.0.0.0') { $blocked = $true } }
        if ($blocked) { $mark = '  [已封锁]' } else { $mark = '  [未封锁]'; $allBlocked = $false }
        Write-Host ("  {0,-45} -> {1}{2}" -f $s, $joined, $mark)
    }
}

if ($Action -eq 'add') {
    if ($allBlocked) {
        Write-Host "`n[结果] 全部抽样域名已指向 0.0.0.0，hosts 封锁生效。"
    } else {
        Write-Warning "部分域名未生效，可能是 DNS 缓存或上游代理，请重开浏览器/等待缓存过期后复查。"
    }
}
