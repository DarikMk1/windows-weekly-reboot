# Windows PowerShell 5.1, run elevated or as LocalSystem.
[CmdletBinding()]
param(
    [ValidateSet('Sunday','Monday','Tuesday','Wednesday','Thursday','Friday','Saturday')]
    [string]$Day = 'Sunday',
    [ValidateRange(0,23)][int]$Hour = 4,
    [ValidateRange(0,59)][int]$Minute = 0,
    [ValidateRange(30,600)][int]$GraceSeconds = 120,
    [switch]$TestNow
)
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this installer as Administrator or SYSTEM.'
}
$task = 'IT-WeeklyReboot'
$pf = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$dir = Join-Path $pf 'IT-WeeklyReboot'
$worker = Join-Path $dir 'Check-Reboot.ps1'
$view = if ([Environment]::Is64BitOperatingSystem) { 'Registry64' } else { 'Registry32' }
$base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $view)
$key = $base.CreateSubKey('SOFTWARE\IT-WeeklyReboot')
$now = Get-Date
$offset = (([int]$now.DayOfWeek - [int]([DayOfWeek]$Day) + 7) % 7)
$due = $now.Date.AddDays(-$offset).AddHours($Hour).AddMinutes($Minute)
if ($due -gt $now) { $due = $due.AddDays(-7) }
$slot = $due.ToString('yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture)
$schedule = "$Day/$Hour/$Minute"
$oldTask = Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
if ($oldTask -and $oldTask.State -eq 'Running') { throw 'Existing task is running; retry installation after it stops.' }
if (Test-Path -LiteralPath $dir) {
    $item = Get-Item -LiteralPath $dir -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Unexpected installation directory; inspect it first.'
    }
} else { New-Item -ItemType Directory -Path $dir | Out-Null }
# Restrict the directory to SYSTEM and local Administrators. No user-writable scripts.
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
foreach ($sidText in @('S-1-5-18','S-1-5-32-544')) {
    $sid = New-Object Security.Principal.SecurityIdentifier($sidText)
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
    $acl.AddAccessRule($rule)
}
$acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
Set-Acl -LiteralPath $dir -AclObject $acl
if (Test-Path -LiteralPath $worker) {
    if ((Get-Item -LiteralPath $worker -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected worker link.' }
    Remove-Item -LiteralPath $worker -Force
}
@'
[CmdletBinding()]
param(
    [string]$Day = 'Sunday', [int]$Hour = 4, [int]$Minute = 0, [int]$GraceSeconds = 120
)
$ErrorActionPreference = 'Stop'
$view = if ([Environment]::Is64BitOperatingSystem) { 'Registry64' } else { 'Registry32' }
$base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $view)
$key = $base.OpenSubKey('SOFTWARE\IT-WeeklyReboot', $true)
$log = Join-Path $PSScriptRoot 'reboot.log'
function Write-Log([string]$message) {
    try { Add-Content -LiteralPath $log -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $message) -Encoding UTF8 }
    catch { Write-Warning $_ }
}
function Save-State { $key.SetValue('State', ($state | ConvertTo-Json -Compress), 'String') }
function Clear-Pending { $state.PendingSlot = ''; $state.PendingBoot = 0; $state.PendingAt = 0 }
try {
    if ($null -eq $key) { throw 'State registry key missing. Reinstall.' }
    $raw = $key.GetValue('State')
    if (-not $raw) { throw 'State missing. Reinstall.' }
    $state = $raw | ConvertFrom-Json
    $now = Get-Date
    $offset = (([int]$now.DayOfWeek - [int]([DayOfWeek]$Day) + 7) % 7)
    $due = $now.Date.AddDays(-$offset).AddHours($Hour).AddMinutes($Minute)
    if ($due -gt $now) { $due = $due.AddDays(-7) }
    $slot = $due.ToString('yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture)
    if (-not $state.PendingSlot -and [string]::CompareOrdinal([string]$state.LastDone, $slot) -ge 0) { exit 0 }
    $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 30).LastBootUpTime.ToUniversalTime().Ticks
    $utc = [DateTime]::UtcNow.Ticks
    if ($state.PendingSlot) {
        $previousBoot = [long]$state.PendingBoot
        $requestAt = [long]$state.PendingAt
        # Confirm a new Windows kernel boot after the request, allowing small clock drift.
        if (($boot -gt ($previousBoot + [TimeSpan]::FromSeconds(10).Ticks)) -and
            ($boot -ge ($requestAt - [TimeSpan]::FromSeconds(30).Ticks))) {
            $state.LastDone = $state.PendingSlot
            Write-Log "Reboot confirmed for $($state.PendingSlot)."
            Clear-Pending
            Save-State
        } elseif (($utc -ge $requestAt) -and
                  (($utc - $requestAt) -lt [TimeSpan]::FromSeconds($GraceSeconds + 300).Ticks)) {
            exit 0
        } else {
            Write-Log 'Previous reboot not confirmed; retrying if still due.'
            Clear-Pending
            Save-State
        }
    }
    if ([string]::CompareOrdinal([string]$state.LastDone, $slot) -ge 0) { exit 0 }
    # Persist intent BEFORE calling shutdown; never mark it completed until the boot is confirmed.
    $state.PendingSlot = $slot
    $state.PendingBoot = $boot
    $state.PendingAt = $utc
    Save-State
    Write-Log "Requesting forced reboot for $slot; grace $GraceSeconds seconds."
    & "$env:SystemRoot\System32\shutdown.exe" /r /f /t $GraceSeconds /d p:0:0 /c 'Плановая перезагрузка компьютера. Сохраните документы.'
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        Clear-Pending
        Save-State
        throw "shutdown.exe failed: exit code $code"
    }
    exit 0
} catch {
    Write-Log "ERROR: $_"
    Write-Error -ErrorAction Continue $_
    exit 1
} finally {
    if ($key) { $key.Dispose() }
    $base.Dispose()
}
'@ | Set-Content -LiteralPath $worker -Encoding UTF8

# Initialize only on first installation or schedule change. Do not reboot immediately by default.
if (-not $key.GetValue('State') -or $key.GetValue('Schedule') -ne $schedule -or $TestNow) {
    $lastDone = if ($TestNow) { '' } else { $slot }
    $state = @{ LastDone = $lastDone; PendingSlot = ''; PendingBoot = 0; PendingAt = 0 }
    $key.SetValue('State', ($state | ConvertTo-Json -Compress), 'String')
}
$key.SetValue('Schedule', $schedule, 'String')
$key.Dispose()
$base.Dispose()
$start = $now.Date.ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
$weeklyStart = $due.ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
$command = [Security.SecurityElement]::Escape("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
$arguments = [Security.SecurityElement]::Escape("-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$worker`" -Day $Day -Hour $Hour -Minute $Minute -GraceSeconds $GraceSeconds")
$subscription = [Security.SecurityElement]::Escape('<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[Provider[@Name="Microsoft-Windows-Power-Troubleshooter"] and EventID=1]]</Select></Query></QueryList>')
$xml = @"
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Weekly forced Windows restart with catch-up after sleep or shutdown.</Description></RegistrationInfo>
  <Triggers>
    <CalendarTrigger><StartBoundary>$weeklyStart</StartBoundary><ScheduleByWeek><WeeksInterval>1</WeeksInterval><DaysOfWeek><$Day /></DaysOfWeek></ScheduleByWeek></CalendarTrigger>
    <CalendarTrigger><StartBoundary>$start</StartBoundary><Repetition><Interval>PT5M</Interval><Duration>P1D</Duration><StopAtDurationEnd>false</StopAtDurationEnd></Repetition><ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay></CalendarTrigger>
    <BootTrigger><Delay>PT20S</Delay></BootTrigger>
    <LogonTrigger><Delay>PT15S</Delay></LogonTrigger>
    <EventTrigger><Subscription>$subscription</Subscription><Delay>PT15S</Delay></EventTrigger>
  </Triggers>
  <Principals><Principal id="System"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT2M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="System"><Exec><Command>$command</Command><Arguments>$arguments</Arguments></Exec></Actions>
</Task>
"@
# Explicit TASK_LOGON_SERVICE_ACCOUNT (5) for LocalSystem; create or update (6).
$service = New-Object -ComObject 'Schedule.Service'
$service.Connect()
$root = $service.GetFolder('\')
$null = $root.RegisterTask($task, $xml, 6, 'SYSTEM', $null, 5, $null)
Write-Output "Installed $task. Schedule: $Day $($Hour.ToString('00')):$($Minute.ToString('00')); warning: $GraceSeconds seconds."
Write-Output "Worker: $worker"
Write-Output "Log: $(Join-Path $dir 'reboot.log') (created on first reboot attempt)"
if ($TestNow) {
    Write-Warning "TEST MODE: this computer will forcibly restart in approximately $GraceSeconds seconds."
    Start-ScheduledTask -TaskName $task
} else {
    Write-Output 'No immediate restart on first installation. Existing schedule state is retained on same-schedule reinstall.'
}
