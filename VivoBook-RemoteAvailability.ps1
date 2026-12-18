<#
.SYNOPSIS
    Configure and troubleshoot an ASUS VivoBook for unattended remote access.
.DESCRIPTION
    Audits Windows power and RDP logs, configures AC-only power policies,
    optionally enables Tailscale unattended mode and installs PowerToys,
    and optionally disables ASUS Optimization after diagnostic confirmation.
    Saves original AC settings and ASUS service state for rollback.
    Heartbeat mode installs, records, inspects or removes the integrated background monitor.
.EXAMPLE
    .\VivoBook-RemoteAvailability.ps1 -Mode Audit
.EXAMPLE
    .\VivoBook-RemoteAvailability.ps1 -Mode Configure -EnableTailscaleUnattended -DisableAsusOptimization
.EXAMPLE
    .\VivoBook-RemoteAvailability.ps1 -Mode Restore
.EXAMPLE
    .\VivoBook-RemoteAvailability.ps1 -Mode Heartbeat -HeartbeatAction Install
#>
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [ValidateSet('Audit','Configure','Restore','Heartbeat')]
    [string]$Mode = 'Audit',
    [ValidateSet('Install','Record','Status','Uninstall')]
    [string]$HeartbeatAction = 'Status',
    [switch]$EnableTailscaleUnattended,
    [switch]$InstallPowerToys,
    [switch]$DisableAsusOptimization,
    [ValidateRange(1,168)][int]$Hours = 24,
    [ValidateRange(0,1440)][int]$DisplayOffMinutes = 10
)
$ErrorActionPreference = 'Stop'
if ($Mode -eq 'Heartbeat') {
    $taskName = 'VivoBook-Heartbeat'
    # Program Files is used rather than a user-writable directory because the
    # scheduled task runs elevated. Never point a SYSTEM task at a Downloads script.
    $root = Join-Path $env:ProgramFiles 'VivoBookRemoteAvailability'
    $installedScript = Join-Path $root 'VivoBook-RemoteAvailability.ps1'
    $lastFile = Join-Path $root 'heartbeat-last.txt'
    $log = Join-Path $root ('heartbeat-' + [DateTime]::UtcNow.ToString('yyyy-MM-dd') + '.csv')

    function Get-ServiceState {
        param([string]$Name)
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { return 'NotFound' }
        [string]$service.Status
    }

    switch ($HeartbeatAction) {
        'Record' {
            # Use actual UTC timestamps rather than assuming a minute elapsed.
            # A missing heartbeat is possible during sleep, shutdown, or task failure.
            $now = [DateTimeOffset]::UtcNow
            $gapSeconds = $null
            if (Test-Path -LiteralPath $lastFile) {
                $previous = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse((Get-Content -LiteralPath $lastFile -Raw).Trim(), [ref]$previous)) {
                    $gapSeconds = [Math]::Round(($now - $previous).TotalSeconds,1)
                }
            }
            $heartbeatStatus = if ($null -eq $gapSeconds) { 'FirstRecord' }
                              elseif ($gapSeconds -lt 0) { 'ClockChanged' }
                              elseif ($gapSeconds -gt 90) { 'GapDetected' }
                              else { 'OnSchedule' }
            $os = Get-CimInstance Win32_OperatingSystem
            $battery = Get-CimInstance Win32_Battery | Select-Object -First 1
            $listener = 'Unknown'
            try {
                $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop |
                    Where-Object LocalPort -eq 3389)
                $listener = [string]($listeners.Count -gt 0)
            } catch { Write-Warning 'Unable to query TCP listener status.' }
            $record = [pscustomobject]@{
                TimestampUtc = $now.ToString('o')
                Status = $heartbeatStatus
                GapSeconds = $gapSeconds
                BootTimeUtc = $os.LastBootUpTime.ToUniversalTime().ToString('o')
                UptimeMinutes = [Math]::Round(($now.UtcDateTime - $os.LastBootUpTime.ToUniversalTime()).TotalMinutes,1)
                BatteryStatus = if ($battery) { $battery.BatteryStatus } else { $null }
                BatteryPercent = if ($battery) { $battery.EstimatedChargeRemaining } else { $null }
                Tailscale = Get-ServiceState 'Tailscale'
                RemoteDesktop = Get-ServiceState 'TermService'
                AsusOptimization = Get-ServiceState 'ASUSOptimization'
                RdpPort3389Listening = $listener
            }
            $record | Export-Csv -LiteralPath $log -Append -NoTypeInformation -Encoding UTF8
            $now.ToString('o') | Set-Content -LiteralPath $lastFile -Encoding ASCII
            # Retain today and the previous 13 days. Only matching heartbeat CSVs are touched.
            Get-ChildItem -LiteralPath $root -File -Filter 'heartbeat-????-??-??.csv' |
                Where-Object { $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.Date.AddDays(-13) } |
                Remove-Item -ErrorAction SilentlyContinue
            break
        }
        'Install' {
            New-Item -Path $root -ItemType Directory -Force | Out-Null
            $dirInfo = Get-Item -LiteralPath $root
            if ($dirInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Installation directory must not be a reparse point.'
            }
            # Protect code and logs from standard-user modification; SYSTEM runs the task.
            $acl = New-Object System.Security.AccessControl.DirectorySecurity
            $acl.SetAccessRuleProtection($true,$false)
            foreach ($sid in @('S-1-5-18','S-1-5-32-544','S-1-5-32-545')) {
                $identity = [System.Security.Principal.SecurityIdentifier]::new($sid)
                $rights = if ($sid -eq 'S-1-5-32-545') { 'ReadAndExecute' } else { 'FullControl' }
                $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
                    $identity, [System.Security.AccessControl.FileSystemRights]$rights,
                    [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit',
                    [System.Security.AccessControl.PropagationFlags]::None,
                    [System.Security.AccessControl.AccessControlType]::Allow)
                $acl.AddAccessRule($rule)
            }
            Set-Acl -LiteralPath $root -AclObject $acl
            # Stop any previous instance before replacing the protected worker.
            $existingTask = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
            if ($existingTask -and $existingTask.State -eq 'Running') {
                Stop-ScheduledTask -TaskName $taskName -TaskPath '\'
            }
            if ($PSCommandPath -ne $installedScript) {
                if (Test-Path -LiteralPath $installedScript) { Remove-Item -LiteralPath $installedScript -Force }
                Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript
            }
            # Installer must be reviewed and intentionally invoked by an administrator.
            Unblock-File -LiteralPath $installedScript
            $command = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $installedScript + '" -Mode Heartbeat -HeartbeatAction Record'
            # A repetition interval without a duration repeats indefinitely.
            $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
            if ($repeat.Repetition) { $repeat.Repetition.Duration = $null }
            $boot = New-ScheduledTaskTrigger -AtStartup
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 1)
            $action = New-ScheduledTaskAction -Execute $command -Argument $arguments
            Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Trigger @($repeat,$boot) -Principal $principal -Settings $settings -Description 'VivoBook local availability heartbeat, one minute interval.' -Force | Out-Null
            Start-ScheduledTask -TaskName $taskName -TaskPath '\'
            Write-Host "Installed $taskName. First record requested; logs: $root"
            break
        }
        'Status' {
            Get-ScheduledTask -TaskName $taskName -TaskPath '\' | Select-Object TaskName,State | Format-List
            Get-ScheduledTaskInfo -TaskName $taskName -TaskPath '\' |
                Select-Object LastRunTime,NextRunTime,LastTaskResult | Format-List
            $latest = Get-ChildItem -LiteralPath $root -Filter 'heartbeat-????-??-??.csv' -File |
                Sort-Object Name -Descending | Select-Object -First 1
            if ($latest) { Import-Csv -LiteralPath $latest.FullName | Select-Object -Last 10 | Format-Table -AutoSize }
            else { Write-Host 'No heartbeat data yet. Wait a minute and check again.' }
            break
        }
        'Uninstall' {
            if (Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue) {
                Stop-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false
            }
            Write-Host "Task removed. Script and logs retained in $root."
            break
        }
    }
    return
}
$stateDir = Join-Path $env:ProgramData 'VivoBookRemoteAvailability'
$stateFile = Join-Path $stateDir 'rollback.json'
$serviceName = 'ASUSOptimization'

# Power setting GUIDs and AC targets (timeouts in seconds).
$settings = @(
    @{ Name='Sleep'; Sub='238c9fa8-0aad-41ed-83f4-97be242c8f20'; Id='29f6c1db-86da-48c5-9fdb-f2b67b1f44da'; Target=0 },
    @{ Name='Hibernate'; Sub='238c9fa8-0aad-41ed-83f4-97be242c8f20'; Id='9d7815a6-7ee4-497e-8888-515a05f02364'; Target=0 },
    @{ Name='Lid close'; Sub='4f971e89-eebd-4455-a8de-9e59040e7347'; Id='5ca83367-6e45-459f-a27b-476b1d01c936'; Target=0 },
    @{ Name='Display timeout'; Sub='7516b95f-f776-4464-8c53-06167f40cc99'; Id='3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e'; Target=($DisplayOffMinutes * 60) }
)

function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    $output = & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command failed (exit $LASTEXITCODE): $($output -join ' ')" }
    $output
}
function Get-ActiveScheme {
    $output = Invoke-Checked 'powercfg.exe' @('/getactivescheme')
    $match = [regex]::Match(($output -join ' '), '(?i)[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}')
    if (!$match.Success) { throw 'Cannot read active power scheme.' }
    $match.Value
}
function Get-AcIndex {
    param([string]$Scheme,[string]$Sub,[string]$Id)
    $found = $false
    foreach ($line in (Invoke-Checked 'powercfg.exe' @('/qh',$Scheme,$Sub))) {
        if ($line -match '^\s*Power Setting GUID:\s*([0-9a-f-]+)') { $found = ($Matches[1] -eq $Id) }
        if ($found -and $line -match 'Current AC Power Setting Index:\s*0x([0-9a-f]+)') {
            return [Convert]::ToUInt32($Matches[1],16)
        }
    }
    throw "Cannot read AC value for $Id. English powercfg output is required."
}
function Get-RecentEvents {
    param([string]$Log,[int[]]$Ids,[string]$Provider = '')
    $filter = @{LogName=$Log; Id=$Ids; StartTime=(Get-Date).AddHours(-$Hours)}
    if ($Provider) { $filter.ProviderName = $Provider }
    try { Get-WinEvent -FilterHashtable $filter -ErrorAction Stop }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { Write-Host "No matching events in $Log." }
        else { Write-Warning "Cannot query $Log : $($_.Exception.Message)" }
    }
}

if ($Mode -eq 'Audit') {
    Write-Host '=== Computer and battery ==='
    Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer,Model | Format-List
    Get-CimInstance Win32_Battery | Select-Object BatteryStatus,EstimatedChargeRemaining | Format-List
    Write-Host '=== Sleep states and current power requests ==='
    Invoke-Checked 'powercfg.exe' @('/a')
    Invoke-Checked 'powercfg.exe' @('/requests')
    Invoke-Checked 'powercfg.exe' @('/qh','SCHEME_CURRENT','SUB_SLEEP')
    Invoke-Checked 'powercfg.exe' @('/qh','SCHEME_CURRENT','SUB_BUTTONS')
    Write-Host '=== Service and network status ==='
    Get-Service -Name 'Tailscale','TermService',$serviceName -ErrorAction SilentlyContinue |
        Select-Object Name,Status,StartType | Format-Table
    Get-NetAdapter | Select-Object Name,InterfaceDescription,Status | Format-Table
    Write-Host '=== Recent RDP session events ==='
    Get-RecentEvents 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational' @(21,23,24,25,39,40) |
        Select-Object TimeCreated,Id,Message | Format-List
    Write-Host '=== Recent power events ==='
    $events = @(Get-RecentEvents 'System' @(42,107,187,506,507,566) 'Microsoft-Windows-Kernel-Power')
    $events | Select-Object TimeCreated,Id,Message | Format-List
    Write-Host '=== Event 187: explicit power requests ==='
    foreach ($event in ($events | Where-Object Id -eq 187)) {
        $xml = [xml]$event.ToXml()
        $data = @{}
        foreach ($entry in $xml.Event.EventData.Data) { $data[[string]$entry.Name] = [string]$entry.'#text' }
        [pscustomobject]@{
            TimeCreated=$event.TimeCreated; ApiCallerName=$data['ApiCallerName']
            SystemAction=$data['SystemAction']; LightestSystemState=$data['LightestSystemState']
        } | Format-List
    }
    Write-Host 'Redact identifying information before publishing logs.'
    return
}

if ($Mode -eq 'Restore') {
    if (!(Test-Path -LiteralPath $stateFile)) { throw 'No rollback snapshot found.' }
    $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    if ($state.ComputerName -ne $env:COMPUTERNAME) { throw 'Snapshot belongs to a different computer.' }
    foreach ($item in $state.PowerSettings) {
        Invoke-Checked 'powercfg.exe' @('/setacvalueindex',$state.Scheme,$item.Sub,$item.Id,[string]$item.Original)
    }
    if ((Get-ActiveScheme) -eq $state.Scheme) { Invoke-Checked 'powercfg.exe' @('/setactive',$state.Scheme) }
    if ($state.AsusService) {
        $start = switch ($state.AsusService.StartMode) {
            'Auto' {'Automatic'}
            'Manual' {'Manual'}
            'Disabled' {'Disabled'}
            default {throw 'Unexpected original ASUS startup mode.'}
        }
        Set-Service -Name $serviceName -StartupType $start
        if ($start -eq 'Automatic' -and $state.AsusService.DelayedAutoStart) {
            Invoke-Checked 'sc.exe' @('config',$serviceName,'start=','delayed-auto')
        }
        if ($state.AsusService.WasRunning) { Start-Service -Name $serviceName }
        else { Stop-Service -Name $serviceName }
    }
    Remove-Item -LiteralPath $stateFile
    Write-Host 'Original AC settings and selected ASUS service state restored.'
    Write-Host 'Tailscale unattended mode and PowerToys installation are not reversed automatically.'
    return
}

if (Test-Path -LiteralPath $stateFile) {
    throw "Snapshot already exists at $stateFile. Audit or restore it before reconfiguring."
}
$scheme = Get-ActiveScheme
$snapshot = @(foreach ($item in $settings) {
    [pscustomobject]@{Name=$item.Name; Sub=$item.Sub; Id=$item.Id; Original=(Get-AcIndex $scheme $item.Sub $item.Id)}
})
$asusBackup = $null
if ($DisableAsusOptimization) {
    $asus = Get-CimInstance Win32_Service -Filter "Name='$serviceName'"
    if (!$asus) { throw 'ASUS Optimization service not found.' }
    if ($asus.StartMode -notin @('Auto','Manual','Disabled') -or $asus.State -notin @('Running','Stopped')) {
        throw 'Unexpected ASUS service state. Inspect manually.'
    }
    if ($asus.StartMode -eq 'Disabled' -and $asus.State -eq 'Running') { throw 'Service already disabled but running; inspect manually.' }
    $reg = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName"
    $asusBackup = @{
        StartMode=$asus.StartMode; WasRunning=($asus.State -eq 'Running')
        DelayedAutoStart=($reg.DelayedAutoStart -eq 1)
    }
    Write-Warning 'ASUS features may be affected. Use only on a diagnosed device with safe ventilation and physical recovery available.'
    if ((Read-Host 'Type DISABLE to proceed with stopping ASUS Optimization') -cne 'DISABLE') { throw 'Cancelled; no changes applied.' }
}
if ($EnableTailscaleUnattended) {
    $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($cmd) { $tailscale = $cmd.Source }
    else { $tailscale = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (!(Test-Path -LiteralPath $tailscale)) { throw 'Tailscale CLI not found.' }
}
if ($InstallPowerToys) { $winget = (Get-Command winget.exe -ErrorAction Stop).Source }

# Record initial values before making changes; do not overwrite an earlier snapshot.
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
@{ ComputerName=$env:COMPUTERNAME; Scheme=$scheme; PowerSettings=$snapshot; AsusService=$asusBackup } |
    ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $stateFile -Encoding UTF8

try {
    foreach ($item in $settings) {
        Invoke-Checked 'powercfg.exe' @('/setacvalueindex',$scheme,$item.Sub,$item.Id,[string]$item.Target)
    }
    Invoke-Checked 'powercfg.exe' @('/setactive',$scheme)
    foreach ($item in $settings) {
        $actual = Get-AcIndex $scheme $item.Sub $item.Id
        if ($actual -ne $item.Target) { throw "Verification failed: $($item.Name)" }
        Write-Host "Verified $($item.Name): $actual"
    }
    if ($EnableTailscaleUnattended) { Invoke-Checked $tailscale @('set','--unattended=true') }
    if ($InstallPowerToys) {
        Invoke-Checked $winget @('install','--id','Microsoft.PowerToys','--exact','--source','winget')
        Write-Host 'Configure Awake manually in PowerToys settings.'
    }
    if ($DisableAsusOptimization) {
        Stop-Service -Name $serviceName
        Set-Service -Name $serviceName -StartupType Disabled
        Get-Service -Name $serviceName | Select-Object Name,Status,StartType | Format-List
    }
    Write-Host "Configuration complete. Snapshot: $stateFile"
    Write-Host 'No reboot performed. Test connectivity and review new power events.'
} catch {
    Write-Warning "Partial configuration possible. Snapshot retained at $stateFile; use -Mode Restore to undo saved power and service settings."
    throw
}
