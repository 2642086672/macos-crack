<#
.SYNOPSIS
    注册 / 卸载"每月自动重置 IDM 试用"的计划任务

.DESCRIPTION
    设计意图
    --------
    IDM 试用状态是"到期即失效"，手工重置容易忘。用 Windows 计划任务每月 1 号
    凌晨自动跑一次 trial_reset.ps1，可以长期保持可用，且不用常驻后台进程。

    关键设定：
      · 任务名固定 IDM-TrialReset，便于识别与卸载
      · 以"当前登录用户"身份运行 —— 因为要清理的是 HKCU（当前用户注册表），
        用 SYSTEM 跑会清到错误的用户分支，这是最容易踩的坑
      · RunLevel Highest —— 结束 IDMan 进程需要足够权限（尤其 UAC 下）
      · 隐藏窗口 —— 用 PowerShell -WindowStyle Hidden 跑，避免每月弹黑框
      · 触发器：每月 1 号 03:00，错过则尽快补跑（StartWhenAvailable）

    为什么不用 schtasks.exe：
      Register-ScheduledTask 是 PowerShell 原生 cmdlet，参数语义清晰，
      设置项（RunLevel / 隐藏 / 错过补跑）能一次性表达，不用拼一长串 XML。

.PARAMETER Remove
    卸载任务（删除 IDM-TrialReset），不创建。

.PARAMETER Time
    每月执行的时刻，默认 03:00。格式 HH:mm。

.PARAMETER ResetScript
    trial_reset.ps1 的完整路径，默认与本脚本同目录。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File register_task.ps1
    # 注册任务（需要管理员权限）

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File register_task.ps1 -Remove
    # 卸载任务

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File register_task.ps1 -Time 04:30
    # 改为每月 1 号 04:30 执行
#>

[CmdletBinding()]
param(
    [switch]$Remove,
    [string]$Time = '03:00',
    [string]$ResetScript = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Unregister 等 cmdlet 的进度条会污染输出
$TaskName = 'IDM-TrialReset'

function Write-Step { param([string]$m) Write-Host ("[*] " + $m) -ForegroundColor Cyan }
function Write-Ok   { param([string]$m) Write-Host ("    [OK] " + $m) -ForegroundColor Green }
function Write-Fail { param([string]$m) Write-Host ("    [!!] " + $m) -ForegroundColor Red }

Write-Host ''
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host '  IDM 试用重置 — 计划任务注册  register_task.ps1' -ForegroundColor Yellow
Write-Host '==============================================' -ForegroundColor Yellow
Write-Host ''

# 管理员校验（注册/删除系统计划任务必须有管理员权限）
$isAdmin = $false
try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    $isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $isAdmin = $false }

if (-not $isAdmin) {
    Write-Fail '需要管理员权限。请右键 PowerShell -> 以管理员身份运行，再执行本脚本。'
    exit 1
}

# ---------------------------------------------------------------------------
# 卸载模式
# ---------------------------------------------------------------------------
if ($Remove) {
    Write-Step ('卸载计划任务: ' + $TaskName)
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $existing) {
        Write-Fail '任务不存在，无需卸载。'
        exit 0
    }
    try {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Ok '已删除任务 IDM-TrialReset'
        exit 0
    } catch {
        Write-Fail ('卸载失败: ' + $_.Exception.Message)
        exit 2
    }
}

# ---------------------------------------------------------------------------
# 创建模式
# ---------------------------------------------------------------------------
# 1) 确定 trial_reset.ps1 路径
if ([string]::IsNullOrEmpty($ResetScript)) {
    $ResetScript = Join-Path $PSScriptRoot 'trial_reset.ps1'
}
if (-not (Test-Path -LiteralPath $ResetScript)) {
    Write-Fail ('找不到 trial_reset.ps1: ' + $ResetScript)
    Write-Host '    请用 -ResetScript 指定正确路径。' -ForegroundColor Gray
    exit 1
}
$ResetScript = (Resolve-Path -LiteralPath $ResetScript).Path
Write-Ok ('重置脚本: ' + $ResetScript)

# 2) 校验时间格式 HH:mm（随后直接拼进 Task XML 的 StartBoundary）
if ($Time -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') {
    Write-Fail ('时间格式错误: ' + $Time + '，应为 HH:mm，例如 03:00')
    exit 1
}

# 3) 组装执行命令
# 用 powershell.exe 隐藏窗口跑，-NoProfile 避免用户 profile 干扰，
# -ExecutionPolicy Bypass 防执行策略拦截，-NoLaunch 避免计划任务里弹 IDM 窗口。
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $ResetScript + '" -NoLaunch'

# 4) 用 任务XML 注册
# —— 为什么不用 New-ScheduledTaskTrigger：
#    PS 5.1 没有"每月 N 号"的原生触发器，CIM 的 MSFT_TaskMonthlyTrigger 在 5.1
#    下对 DaysOfMonth 赋值会抛 "adapter cannot set the value of property"，
#    改用 schtasks /SC MONTHLY 又无法表达 StartWhenAvailable 等设置项。
#    直接产出标准 Task Scheduler 2.0 XML 最稳：触发器、设置、主体一次写全，
#    任何 Windows 7+ 都能吃。
$xmlEsc = [System.Security.SecurityElement]
$exeEsc  = $xmlEsc::Escape($psExe)
$argEsc  = $xmlEsc::Escape($argLine)
$usrEsc  = $xmlEsc::Escape([Security.Principal.WindowsIdentity]::GetCurrent().Name)

$startBoundary = (Get-Date -Format 'yyyy-MM-dd') + 'T' + $Time + ':00'

$taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>每月 1 号自动重置 IDM 30 天试用状态（清理注册表与缓存）</Description>
    <URI>\$TaskName</URI>
  </RegistrationInfo>
  <Triggers>
    <CalendarTrigger>
      <StartBoundary>$startBoundary</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByMonth>
        <DaysOfMonth>
          <Day>1</Day>
        </DaysOfMonth>
        <Months>
          <January /><February /><March /><April /><May /><June />
          <July /><August /><September /><October /><November /><December />
        </Months>
      </ScheduleByMonth>
    </CalendarTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$usrEsc</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT30M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$exeEsc</Command>
      <Arguments>$argEsc</Arguments>
    </Exec>
  </Actions>
</Task>
"@

$currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
Write-Ok ('触发器: 每月 1 号 ' + $Time + '（StartBoundary=' + $startBoundary + '）')
Write-Ok ('身份: ' + $currentUser + '  InteractiveToken / HighestAvailable')

Write-Step ('注册任务: ' + $TaskName)
try {
    # 若已存在则先删，保证幂等
    $exist = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $exist) {
        Write-Host '    已存在同名任务，先移除旧任务...' -ForegroundColor Gray
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }

    Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -User $currentUser -Force | Out-Null
    Write-Ok '任务注册成功'
} catch {
    Write-Fail ('注册失败: ' + $_.Exception.Message)
    exit 2
}

# 7) 回读确认
$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($null -ne $t) {
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    Write-Host ''
    Write-Host '  --- 任务信息 ---' -ForegroundColor Cyan
    Write-Host ('    名称:   ' + $t.TaskName) -ForegroundColor Gray
    Write-Host ('    状态:   ' + $t.State) -ForegroundColor Gray
    Write-Host ('    身份:   ' + $currentUser + '  (最高权限)') -ForegroundColor Gray
    if ($info -and $info.NextRunTime) {
        Write-Host ('    下次:   ' + $info.NextRunTime) -ForegroundColor Gray
    }
}

Write-Host ''
Write-Host '  提示：' -ForegroundColor Yellow
Write-Host '    · 立即测试一次: Start-ScheduledTask -TaskName IDM-TrialReset' -ForegroundColor Gray
Write-Host '    · 查看运行结果: Get-ScheduledTaskInfo -TaskName IDM-TrialReset' -ForegroundColor Gray
Write-Host '    · 卸载:        本脚本加 -Remove' -ForegroundColor Gray
Write-Host ''

exit 0
