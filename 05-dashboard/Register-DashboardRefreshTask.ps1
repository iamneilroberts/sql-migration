<#
.SYNOPSIS
    Creates (or updates) a Windows scheduled task that runs Publish-MigrationDashboard.ps1
    in Live mode every 1 to 2 minutes, so the bookmarked dashboard page is near-live.
    With -Mode Static it runs the self-contained page instead (for a SharePoint folder).

.DESCRIPTION
    SERVER:      the Windows host that runs the refresh (a utility server, or the inventory
                 server's own Windows host). NOT a production SQL Server.
    ENVIRONMENT: UAT / tooling. Changes Windows Task Scheduler on this host only.
    SQL SERVERS: READ-ONLY. The task only runs the dashboard script, which runs SELECTs on
                 SQLMigrationInventory and DBA.dbo.LogShipStatusCurrent on each
                 destination. It never connects to a source (production) server.
    DRY RUN:     the default. Without -Execute it shows what it would do and changes nothing.
    IDEMPOTENT:  re-running with the same settings reports "No change". Different settings
                 replace the task (Register-ScheduledTask -Force).

    Why Task Scheduler and not a SQL Agent job: a job every minute writes about 2,880 history
    rows a day (job outcome + step) into msdb. The Agent history log is capped (by default 1,000
    rows in total and 100 per job), so this job would take a share of history that the other
    jobs on that server use. A SQL Agent job works too; give it a longer interval.

    The run-as account needs:
      - db_datareader (or SELECT on the objects listed in Publish-MigrationDashboard.ps1) in
        SQLMigrationInventory on the inventory server
      - CONNECT, and SELECT on DBA.dbo.LogShipStatusCurrent, on each destination server
      - Modify on the dashboard folder (it writes <name>.html, <name>-status.js, -storage.csv
        and their .tmp files)
      - "Log on as a batch job" on this host (gMSAs and most service accounts already have it
        through policy; check with your Windows team)

    Needs Windows Server 2016 / Windows 10 or later: the repetition has no end date, which is
    what an omitted -RepetitionDuration means on those versions.

.EXAMPLE
    # Dry run: shows the task it would create
    .\Register-DashboardRefreshTask.ps1 -OutputPath \\fileserver\DBA\Migration\SQLMigrationStatus.html `
        -RunAs 'CORP\svc_migdash$'

.EXAMPLE
    # Create it, running as a group managed service account (no password stored)
    .\Register-DashboardRefreshTask.ps1 -OutputPath \\fileserver\DBA\Migration\SQLMigrationStatus.html `
        -RunAs 'CORP\svc_migdash$' -Execute

.EXAMPLE
    # Create it, running as an ordinary domain account (prompts for its password)
    .\Register-DashboardRefreshTask.ps1 -OutputPath \\fileserver\DBA\Migration\SQLMigrationStatus.html `
        -RunAs 'CORP\svc_migdash' -Credential (Get-Credential 'CORP\svc_migdash') -Execute

.EXAMPLE
    # Run only while you are logged on (no password stored)
    .\Register-DashboardRefreshTask.ps1 -OutputPath \\fileserver\DBA\Migration\SQLMigrationStatus.html `
        -RunAs 'CORP\you.admin' -WhenLoggedOn -Execute

.EXAMPLE
    # Same, with no console window at all (wscript .vbs launcher)
    .\Register-DashboardRefreshTask.ps1 -OutputPath \\fileserver\DBA\Migration\SQLMigrationStatus.html `
        -RunAs 'CORP\you.admin' -WhenLoggedOn -HiddenLauncher -Execute

.EXAMPLE
    # A second task, beside the Live one: the Static page into a OneDrive-synced SharePoint
    # folder every 15 minutes. OneDrive must be signed in as the same account (-RunAs).
    # Copy the folder path from File Explorer (right-click the folder > Copy as path).
    .\Register-DashboardRefreshTask.ps1 -TaskName 'SQL Migration Dashboard SharePoint' -Mode Static `
        -IntervalMinutes 15 -OutputPath 'C:\Users\you.admin\<synced library folder>\SQLMigrationStatus.html' `
        -RunAs 'CORP\you.admin' -WhenLoggedOn -HiddenLauncher -Execute
    # Rollback for it: -Remove with the same -TaskName and -Mode Static (removes its launcher too)
    .\Register-DashboardRefreshTask.ps1 -TaskName 'SQL Migration Dashboard SharePoint' -Mode Static -Remove -Execute

.EXAMPLE
    # Rollback: remove the task (dry run first, then -Execute)
    .\Register-DashboardRefreshTask.ps1 -Remove
    .\Register-DashboardRefreshTask.ps1 -Remove -Execute

.NOTES
    Verify (on this host, after -Execute; wait 2-3 minutes):
        Get-ScheduledTask -TaskName 'SQL Migration Dashboard refresh' |
            Select-Object TaskName, State                      # expect State = Ready or Running
        Get-ScheduledTaskInfo -TaskName 'SQL Migration Dashboard refresh' -TaskPath '\DBA\' |
            Select-Object LastRunTime, LastTaskResult, NextRunTime
                                                               # expect LastTaskResult = 0, LastRunTime within IntervalMinutes
                                                               # 2147942667 (0x8007010B) = a path on a mapped drive; use a local or UNC path
        Get-Item '\\fileserver\DBA\Migration\SQLMigrationStatus-status.js' | Select-Object LastWriteTime
                                                               # expect within the last 1-2 minutes
        Open the .html page: the header shows "Data written less than a minute ago" (or 1 minute),
        with no yellow "The status file was written ... ago" notice.
    Rollback:
        .\Register-DashboardRefreshTask.ps1 -Remove -Execute
        The page files stay. To go back to the static page, run Publish-MigrationDashboard.ps1
        without -Mode Live to the same -OutputPath (it overwrites the shell), and delete
        <name>-status.js.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'SQL Migration Dashboard refresh',
    [string]$TaskPath = '\DBA\',
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'Publish-MigrationDashboard.ps1'),
    [string]$OutputPath,                                  # UNC path recommended: mapped drives (H:) do not exist for a task
    [string]$InventoryInstance,                           # server that hosts SQLMigrationInventory
    [ValidateRange(1, 60)][int]$IntervalMinutes = 1,
    # Live (default): page shell + status.js, for a file share. Static: one self-contained page
    # that works with scripts blocked, for a OneDrive-synced SharePoint folder. Run 15 or more
    # minutes apart there: every upload is a new SharePoint version of the file.
    [ValidateSet('Live', 'Static')][string]$Mode = 'Live',
    [string]$RunAs,                                       # DOMAIN\account, or DOMAIN\gmsa$ (ends in $)
    [System.Management.Automation.PSCredential]$Credential,
    [string]$ExtraArguments = '',                         # any other Publish-MigrationDashboard.ps1 parameters
    [string]$PowerShellExe = 'powershell.exe',            # or pwsh.exe
    # Run only while -RunAs is logged on to this machine (a disconnected RDP session counts).
    # No password is stored, and the task uses that logon's own network connections.
    [switch]$WhenLoggedOn,
    # Start PowerShell through a small .vbs launcher (wscript.exe), so no window appears at all.
    # -WindowStyle Hidden alone still flashes a console on the desktop of a -WhenLoggedOn task.
    # The launcher is written beside Publish-MigrationDashboard.ps1. VBScript is deprecated by
    # Microsoft but still installed on current Windows; without it, drop this switch.
    [switch]$HiddenLauncher,
    [switch]$Remove,
    [switch]$Execute
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$runMode = if ($Execute) { 'EXECUTE' } else { 'DRY RUN (add -Execute to make the change)' }
Write-Host "Register-DashboardRefreshTask: $runMode on $env:COMPUTERNAME"

$existing = Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue

# ---- rollback --------------------------------------------------------------
if ($Remove) {
    if (-not $existing) { Write-Host "No change: task $TaskPath$TaskName does not exist."; return }
    if (-not $Execute) { Write-Host "WOULD REMOVE task $TaskPath$TaskName."; return }
    Unregister-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Confirm:$false
    Write-Host "Removed task $TaskPath$TaskName."
    $vbs = Join-Path (Split-Path -Parent $ScriptPath) $(if ($Mode -eq 'Live') { 'Publish-MigrationDashboard-hidden.vbs' } else { 'Publish-MigrationDashboard-hidden-static.vbs' })
    if (Test-Path -LiteralPath $vbs) { Remove-Item -LiteralPath $vbs; Write-Host "Removed launcher $vbs." }
    return
}

# ---- checks ----------------------------------------------------------------
if (-not $OutputPath) { throw '-OutputPath is required (the .html page to bookmark).' }
if (-not $InventoryInstance) { throw '-InventoryInstance is required: the server that hosts SQLMigrationInventory.' }
if (-not $RunAs) { throw '-RunAs is required: the account the task runs as.' }
if (-not (Test-Path -LiteralPath $ScriptPath)) { throw "Publish-MigrationDashboard.ps1 not found at $ScriptPath." }
$ScriptPath = (Resolve-Path -LiteralPath $ScriptPath).ProviderPath
# Mapped drives (H: etc.) belong to an interactive logon; the task cannot see them and fails
# with 0x8007010B "The directory name is invalid".
foreach ($pair in @(@('-ScriptPath', $ScriptPath), @('-OutputPath', $OutputPath))) {
    if ($pair[1] -match '^([A-Za-z]):') {
        $drive = New-Object System.IO.DriveInfo $Matches[1]
        if ($drive.DriveType -eq 'Network') {
            throw "$($pair[0]) '$($pair[1])' is on mapped drive $($Matches[1]):, which the task cannot see. Use a local folder (e.g. C:\Scripts\MigrationDashboard) or a UNC path."
        }
    }
}
if ($OutputPath -notmatch '\.html?$') {
    throw "-OutputPath must be the page's file name ending in .html, e.g. '$(Join-Path $OutputPath 'SQLMigrationStatus.html')'."
}
$isGmsa = $RunAs.EndsWith('$')
if (-not $isGmsa -and -not $WhenLoggedOn -and -not $Credential -and $Execute) {
    throw "$RunAs is not a gMSA (no trailing `$), so pass -Credential for it, or use -WhenLoggedOn."
}
$logonType = if ($isGmsa) { 'Password' } elseif ($WhenLoggedOn) { 'Interactive' } else { 'Password' }

# ---- the task we want --------------------------------------------------------
# -WindowStyle Hidden: a -WhenLoggedOn task runs on your desktop, so its console would pop up
# every run. Windows still flashes the window for a moment before PowerShell hides it.
$arguments = "-NoProfile -NonInteractive -WindowStyle Hidden -File `"$ScriptPath`" -Mode $Mode -OutputPath `"$OutputPath`" -InventoryInstance `"$InventoryInstance`""
if ($ExtraArguments) { $arguments += " $ExtraArguments" }
$interval = New-TimeSpan -Minutes $IntervalMinutes
$wantInterval = 'PT{0}M' -f $IntervalMinutes

$taskExe = $PowerShellExe; $taskArgs = $arguments; $vbsPath = $null; $vbsText = $null; $vbsChange = $false
if ($HiddenLauncher) {
    # Run(command, 0 = no window, True = wait), and pass PowerShell's exit code back to the task.
    # One launcher per mode, so a Live task and a Static task can run side by side.
    $vbsPath = Join-Path (Split-Path -Parent $ScriptPath) $(if ($Mode -eq 'Live') { 'Publish-MigrationDashboard-hidden.vbs' } else { 'Publish-MigrationDashboard-hidden-static.vbs' })
    $dq = [string][char]34
    $vbsCmd = ($PowerShellExe + ' ' + $arguments).Replace($dq, $dq + $dq)   # VBScript doubles quotes inside a string
    $vbsText = "' Starts Publish-MigrationDashboard.ps1 with no window. Written by Register-DashboardRefreshTask.ps1.`r`n" +
               'WScript.Quit CreateObject("WScript.Shell").Run("' + $vbsCmd + '", 0, True)' + "`r`n"
    $vbsChange = -not (Test-Path -LiteralPath $vbsPath) -or ([System.IO.File]::ReadAllText($vbsPath) -cne $vbsText)
    $taskExe = 'wscript.exe'
    $taskArgs = "//B //Nologo `"$vbsPath`""
}
$action   = New-ScheduledTaskAction -Execute $taskExe -Argument $taskArgs -WorkingDirectory (Split-Path -Parent $ScriptPath)
$trigger  = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval $interval
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -DontStopIfGoingOnBatteries -AllowStartIfOnBatteries
$desc = "Runs Publish-MigrationDashboard.ps1 -Mode $Mode. Read-only on SQL Server. Created by Register-DashboardRefreshTask.ps1."

Write-Host ''
Write-Host "Task      : $TaskPath$TaskName"
Write-Host "Runs as   : $RunAs $(if ($isGmsa) { '(gMSA, no password stored)' } elseif ($WhenLoggedOn) { '(only while logged on to this machine; no password stored)' } else { '(password stored by Task Scheduler)' })"
Write-Host "Every     : $IntervalMinutes minute(s), no end date; a run still going when the next is due is skipped"
Write-Host "Command   : $taskExe $taskArgs"
if ($HiddenLauncher) { Write-Host "Launcher  : $vbsPath$(if ($vbsChange) { ' (will be written)' } else { ' (current)' })"; Write-Host "  runs    : $PowerShellExe $arguments" }

# ---- idempotency: compare with what is there ---------------------------------
if ($existing) {
    $a = @($existing.Actions)[0]; $t = @($existing.Triggers)[0]
    $same = ($a.Execute -eq $taskExe) -and ($a.Arguments -eq $taskArgs) -and
            ($null -ne $t.Repetition -and $t.Repetition.Interval -eq $wantInterval) -and
            ($existing.Principal.UserId -eq $RunAs -or $existing.Principal.UserId -eq ($RunAs -split '\\')[-1]) -and
            ([string]$existing.Principal.LogonType -eq $logonType)
    if ($same -and -not $vbsChange) { Write-Host ''; Write-Host 'No change: the task already exists with these settings.'; return }
    if ($same) {
        if (-not $Execute) { Write-Host ''; Write-Host "WOULD REWRITE the launcher $vbsPath (the task itself is current)."; return }
        [System.IO.File]::WriteAllText($vbsPath, $vbsText, [System.Text.Encoding]::Unicode)
        Write-Host ''; Write-Host "Rewrote the launcher $vbsPath. The task itself was already current."; return
    }
    Write-Host ''
    Write-Host "Existing task differs and will be replaced:"
    Write-Host "  now: $($a.Execute) $($a.Arguments) | every $($t.Repetition.Interval) | as $($existing.Principal.UserId)"
}

if (-not $Execute) { Write-Host ''; Write-Host "WOULD $(if ($existing) { 'REPLACE' } else { 'CREATE' }) the task above."; return }

if ($HiddenLauncher -and $vbsChange) {
    # UTF-16 with a byte-order mark: wscript reads it whatever characters the paths contain.
    [System.IO.File]::WriteAllText($vbsPath, $vbsText, [System.Text.Encoding]::Unicode)
    Write-Host "Wrote launcher $vbsPath"
}

if ($isGmsa -or $WhenLoggedOn) {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAs -LogonType $logonType -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Description $desc -Force | Out-Null
}
else {
    Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger `
        -Settings $settings -User $Credential.UserName -Password $Credential.GetNetworkCredential().Password `
        -RunLevel Limited -Description $desc -Force | Out-Null
}
Write-Host ''
Write-Host "$(if ($existing) { 'Replaced' } else { 'Created' }) task $TaskPath$TaskName. Starting one run now."
Start-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath
Write-Host 'Check it with the Verify steps in this script''s help (Get-Help .\Register-DashboardRefreshTask.ps1 -Full).'
