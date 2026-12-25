<#
=====================================================================
 Build-SQL2025Server.ps1
 Server      : run ON the new destination VM (e.g. NEWSQL02), in an
               elevated Windows PowerShell 5.1 (or PowerShell 7) session.
 Environment : the destination's (UAT or PRODUCTION-before-go-live), from
               the settings file. The SOURCE (e.g. OLDSQL02) is
               production and is only READ: one SELECT of server properties
               and database list, and the server-objects export query.
 Read-only?  : NO when -Execute is given. Without -Execute it is a dry
               run: preflight checks run, every other phase only reports
               what it would do (SQL scripts run with @Execute = 0).

 WHAT IT DOES (one phase after another; every phase is safe to re-run)
   Preflight        OS, admin rights, drives, TLS 1.2, pending reboot,
                    installer and its config, backup share folders, source
                    collation against the Windows default, database sizes
                    against free space. Read-only.
   Install          Runs the build kit, SQLServerOfflineInstall.ps1
                    -SqlVersion 2025 with SQLServerBuildConfig.psd1 (setup, CU,
                    TCP port, firewall, Custom-PostInstall.sql,
                    Verify-PostInstall.sql). Skipped if the instance exists.
                    Then checks the target collation equals the source's and
                    stops before seeding if not (-AllowCollationMismatch).
   LogShipInstall   LogShip-Install.sql into DBA (tables, procs, Agent job).
   LogShipConfigure Checks the Engine service account can list the share,
                    previews dbo.LogShipConfigure (@Execute = 0), then runs
                    it (seeds each database from its newest FULL) and starts
                    the "DBA - LogShip Restore" job once.
   ServerObjects    Exports logins, jobs (created disabled), linked servers,
                    etc. from the source (read-only, Export-ServerObjects.sql)
                    to a file. Applies it only with -ApplyServerObjects; on a
                    UAT target the UAT linked server guard is installed first.
   Verify           LogShip status, restore job state, login comparison.

 USAGE
   # 1. dry run (changes nothing; read the log it writes)
   .\Build-SQL2025Server.ps1 -SettingsFile .\NEWSQL02.psd1
   # 2. build
   .\Build-SQL2025Server.ps1 -SettingsFile .\NEWSQL02.psd1 -Execute
   # one phase only, e.g. after a reboot
   .\Build-SQL2025Server.ps1 -SettingsFile .\NEWSQL02.psd1 -Phase LogShipConfigure,Verify -Execute

 FILES IT EXPECTS in ScriptsFolder (default: this script's folder)
   SQLServerOfflineInstall.ps1 and SQLServerBuildConfig.psd1 (the build kit,
                                   InstallerFolder in the settings file)
   LogShip-Install.sql             (07-log-shipping\)
   Export-ServerObjects.sql        (08-cutover\)     for ServerObjects
   UAT-LinkedServer-Guard.sql      (08-cutover\linked-servers\) for ServerObjects on UAT
   Compare-LoginMigration.ps1      (08-cutover\)     optional, for Verify

 Microsoft documentation
   Server collation defaults        https://learn.microsoft.com/sql/relational-databases/collations/collation-and-unicode-support
   SQL Server 2025 requirements      https://learn.microsoft.com/sql/sql-server/install/hardware-and-software-requirements-for-installing-sql-server-2025
   SQL Server 2025 known issues      https://learn.microsoft.com/sql/sql-server/sql-server-2025-known-issues  (setup fails if TLS 1.2 is disabled)
   Restore older backups on 2025     https://learn.microsoft.com/sql/database-engine/install-windows/supported-version-and-edition-upgrades-2025

 TEST STATUS: LogShipInstall, LogShipConfigure (seed and log restore),
 ServerObjects and Verify ran against SQL Server 2025 Linux containers,
 including a second run. The Windows-only parts (calling the installer,
 drives, registry, UNC share, service accounts) have NOT run anywhere yet.
 Run the dry run first.
=====================================================================
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SettingsFile,
    [ValidateSet('All','Preflight','Install','LogShipInstall','LogShipConfigure','ServerObjects','Verify')]
    [string[]] $Phase = 'All',
    [switch] $Execute,              # without it: dry run
    [switch] $ApplyServerObjects,   # also apply the exported logins/jobs/linked servers to the target
    [switch] $SkipSourceQuery,      # do not query the source at all
    [switch] $AllowCollationMismatch, # seed even if the target's server collation differs from the source's
    [string] $TargetInstance,       # override, e.g. for testing; default = this machine's instance
    [pscredential] $SqlCredential   # SQL login instead of Windows authentication (testing only)
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------- settings
$S = Import-PowerShellDataFile -Path $SettingsFile
$required = 'TargetServer','SourceServer','Environment','BackupRoot','InstanceName','InstallerFolder','SqlVersion'
foreach ($k in $required) { if (-not $S.ContainsKey($k) -or [string]::IsNullOrWhiteSpace([string]$S[$k])) { throw "Settings file is missing '$k'." } }
if ($S.Environment -notin 'UAT','PRODUCTION') { throw "Environment must be UAT or PRODUCTION, not '$($S.Environment)'." }

$scripts = if ($S.ScriptsFolder) { $S.ScriptsFolder } else { $PSScriptRoot }
$isDefault = ($S.InstanceName -eq 'MSSQLSERVER')
$serviceName = if ($isDefault) { 'MSSQLSERVER' } else { 'MSSQL$' + $S.InstanceName }
$agentService = if ($isDefault) { 'SQLSERVERAGENT' } else { 'SQLAgent$' + $S.InstanceName }
if (-not $TargetInstance) { $TargetInstance = if ($isDefault) { $env:COMPUTERNAME } else { "$env:COMPUTERNAME\$($S.InstanceName)" } }
$mode = if ($Execute) { 'EXECUTE' } else { 'DRY RUN' }
$all  = $Phase -contains 'All'
function Want([string]$p) { return ($all -or ($Phase -contains $p)) }

$logFolder = if ($S.LogFolder) { $S.LogFolder } else { Join-Path $PSScriptRoot 'logs' }
New-Item -ItemType Directory -Path $logFolder -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$transcript = Join-Path $logFolder "Build-$($S.TargetServer)-$stamp.log"
Start-Transcript -Path $transcript | Out-Null

$results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$phase, [string]$status, [string]$detail) {
    $results.Add([pscustomobject]@{ Phase = $phase; Status = $status; Detail = $detail })
    $color = switch ($status) { 'FAIL' { 'Red' } 'WARN' { 'Yellow' } 'OK' { 'Green' } default { 'Gray' } }
    Write-Host ("[{0,-4}] {1,-16} {2}" -f $status, $phase, $detail) -ForegroundColor $color
}
function Write-Phase([string]$name) { Write-Host ''; Write-Host "=== $name ($mode) $('=' * [Math]::Max(1, 60 - $name.Length))" -ForegroundColor Cyan }

# ---------------------------------------------------------------- SQL helpers (System.Data.SqlClient: no sqlcmd needed)
Add-Type -AssemblyName System.Data
function New-SqlConnection([string]$server, [string]$database = 'master') {
    $auth = if ($SqlCredential) { "User ID=$($SqlCredential.UserName);Password=$($SqlCredential.GetNetworkCredential().Password)" } else { 'Integrated Security=SSPI' }
    $cs = "Server=$server;Database=$database;$auth;Application Name=Build-SQL2025Server;Encrypt=False;TrustServerCertificate=True;Connect Timeout=15"
    $c = New-Object System.Data.SqlClient.SqlConnection $cs
    $c.add_InfoMessage({ param($s, $e) foreach ($m in $e.Errors) { Write-Host "    $($m.Message)" } })
    $c.Open()
    return $c
}
function Invoke-SqlQuery([string]$server, [string]$query, [string]$database = 'master', [hashtable]$params = @{}) {
    $c = New-SqlConnection $server $database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandText = $query; $cmd.CommandTimeout = 0
        foreach ($k in $params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $params[$k]) }
        $ds = New-Object System.Data.DataSet
        [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($ds)
        return ,$ds
    } finally { $c.Dispose() }
}
function Get-FailedRows($ds) {
    # dbo.LogShipConfigure returns one row per database with a 'result' column
    $bad = @()
    foreach ($t in $ds.Tables) {
        if ($t.Columns.Contains('result') -and $t.Columns.Contains('database_name')) {
            $bad += @($t.Rows | Where-Object { "$($_.result)" -match '^(FAILED|REFUSED|DROP REFUSED)$' } | ForEach-Object { "$($_.database_name): $($_.detail)" })
        }
    }
    return ,$bad
}
function Show-DataSet($ds) {
    foreach ($t in $ds.Tables) { if ($t.Rows.Count -gt 0) { $t | Format-Table -AutoSize | Out-String -Width 250 | Write-Host } }
}
# Runs a .sql file the way sqlcmd would: :setvar lines give defaults, $(Name) is
# replaced from -Variables (only names that are defined; Agent tokens are left alone),
# and the file is split into batches on GO lines.
function Invoke-SqlFile([string]$server, [string]$path, [string]$database = 'master', [hashtable]$variables = @{}, [switch]$ContinueOnError) {
    if (-not (Test-Path -LiteralPath $path)) { throw "Cannot find $path" }
    $text = [IO.File]::ReadAllText($path)
    $vars = @{}
    $lines = foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*:setvar\s+(\w+)\s+"?(.*?)"?\s*$') { $vars[$Matches[1]] = $Matches[2]; continue }
        $line
    }
    foreach ($k in $variables.Keys) { $vars[$k] = [string]$variables[$k] }
    $text = $lines -join "`n"
    foreach ($k in $vars.Keys) { $text = $text.Replace('$(' + $k + ')', $vars[$k]) }
    $batches = [regex]::Split($text, '(?im)^\s*GO\s*(?:--.*)?$') | Where-Object { $_.Trim() }
    $c = New-SqlConnection $server $database
    $errors = 0
    try {
        foreach ($b in $batches) {
            $cmd = $c.CreateCommand(); $cmd.CommandText = $b; $cmd.CommandTimeout = 0
            try {
                $ds = New-Object System.Data.DataSet
                [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($ds)
                Show-DataSet $ds
            } catch {
                $errors++
                Write-Host "    SQL ERROR: $($_.Exception.InnerException.Message)$(if (-not $_.Exception.InnerException) { $_.Exception.Message })" -ForegroundColor Red
                if (-not $ContinueOnError) { throw }
            }
        }
    } finally { $c.Dispose() }
    return $errors
}
function Test-InstanceUp {
    $svc = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
    return ($svc -and $svc.Status -eq 'Running')
}
function Get-Secret([string]$prompt) {
    $sec = Read-Host -Prompt $prompt -AsSecureString
    return [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
function Test-NeedsPassword([string]$account) {
    return -not ($account.EndsWith('$') -or $account -like 'NT SERVICE\*' -or $account -like 'NT AUTHORITY\*')
}

Write-Host "Build-SQL2025Server  $mode  target=$TargetInstance ($($S.Environment))  source=$($S.SourceServer)  log=$transcript"
if ($env:COMPUTERNAME -ne $S.TargetServer -and -not $PSBoundParameters.ContainsKey('TargetInstance')) {
    Stop-Transcript | Out-Null
    throw "This machine is $env:COMPUTERNAME but the settings file is for $($S.TargetServer). Run it on the target."
}

$sourceCollation = $null
$sourceDbs = $null
$installer    = $S.InstallerFolder.TrimEnd('\') + '\SQLServerOfflineInstall.ps1'
$installerCfg = $S.InstallerFolder.TrimEnd('\') + '\SQLServerBuildConfig.psd1'
$bc = $null
if ((Test-Path -LiteralPath $installer) -and (Test-Path -LiteralPath $installerCfg)) { $bc = Import-PowerShellDataFile -Path $installerCfg }
# Folders come from the installer's config, so the two never disagree
$dirs = [ordered]@{ Data = 'H:\MSSQL'; Log = 'L:\MSSQL'; TempDbData = 'T:\MSSQL'; TempDbLog = 'T:\MSSQL'; Backup = 'H:\MSSQL\Backup' }
if ($bc -and $bc.Paths) { foreach ($k in @($dirs.Keys)) { if ($bc.Paths[$k]) { $dirs[$k] = $bc.Paths[$k] } } }
$onLinux = (Test-Path variable:IsLinux) -and $IsLinux   # test runs only; $IsLinux does not exist in Windows PowerShell 5.1

try {
# ================================================================ Preflight (always read-only)
if (Want 'Preflight') {
    Write-Phase 'Preflight'
    if ($onLinux) {
        Add-Result 'Preflight' 'INFO' 'Not Windows: admin, OS, drive, TLS, reboot and media checks skipped (test run)'
    } else {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) { Add-Result 'Preflight' 'OK' 'Running elevated' } else { Add-Result 'Preflight' 'FAIL' 'Not running as Administrator' }
    $os = Get-CimInstance Win32_OperatingSystem
    $build = [int]$os.BuildNumber
    if ($build -ge 17763) { Add-Result 'Preflight' 'OK' "$($os.Caption) build $build (2025 needs Windows Server 2019 or later)" }
    else { Add-Result 'Preflight' 'FAIL' "$($os.Caption) build ${build}: SQL Server 2025 needs Windows Server 2019 (17763) or later" }
    $ramGB = [Math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
    Add-Result 'Preflight' 'INFO' "RAM $ramGB GB, logical CPUs $((Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors)"

    foreach ($d in ($dirs.Values | Select-Object -Unique)) {
        $drive = Split-Path -Qualifier $d
        $v = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$drive'"
        if (-not $v) { Add-Result 'Preflight' 'FAIL' "Drive $drive for $d does not exist" }
        else { Add-Result 'Preflight' 'OK' ("{0} {1:N0} GB free of {2:N0} GB ({3})" -f $drive, ($v.FreeSpace / 1GB), ($v.Size / 1GB), $d) }
    }

    $tlsBad = @()
    foreach ($side in 'Server','Client') {
        $k = "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\TLS 1.2\$side"
        if (Test-Path $k) {
            $p = Get-ItemProperty $k
            if (($p.PSObject.Properties.Name -contains 'Enabled' -and $p.Enabled -eq 0) -or
                ($p.PSObject.Properties.Name -contains 'DisabledByDefault' -and $p.DisabledByDefault -eq 1)) { $tlsBad += $side }
        }
    }
    if ($tlsBad) { Add-Result 'Preflight' 'FAIL' "TLS 1.2 disabled ($($tlsBad -join ', ')): 2025 setup fails (known issue)" }
    else { Add-Result 'Preflight' 'OK' 'TLS 1.2 not disabled in SCHANNEL' }

    $reboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
              (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    if ($reboot) { Add-Result 'Preflight' 'FAIL' 'A reboot is pending: setup will refuse to run. Reboot first.' }
    else { Add-Result 'Preflight' 'OK' 'No pending reboot' }

    if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) { Add-Result 'Preflight' 'INFO' "Instance service $serviceName already exists: Install will be skipped" }
    elseif (-not $bc) { Add-Result 'Preflight' 'FAIL' "Installer kit not found: $installer and $installerCfg" }
    else {
        $ver = $bc.Versions[$S.SqlVersion]
        if (-not $ver) { Add-Result 'Preflight' 'FAIL' "SQLServerBuildConfig.psd1 has no Versions.$($S.SqlVersion) entry" }
        else {
            $setupExe = Join-Path $ver.SqlMediaRoot 'setup.exe'
            if (Test-Path -LiteralPath $setupExe) { Add-Result 'Preflight' 'OK' "Media found: $setupExe" }
            else { Add-Result 'Preflight' 'FAIL' "No $setupExe. Run .\Expand-SQL-Media.ps1 -SqlVersion $($S.SqlVersion) first" }
            if ($ver.CumulativeUpdateExe -and -not (Test-Path -LiteralPath $ver.CumulativeUpdateExe)) { Add-Result 'Preflight' 'FAIL' "CU not found: $($ver.CumulativeUpdateExe)" }
        }
        Add-Result 'Preflight' 'INFO' "Installer accounts: Engine $($bc.Accounts.SqlServiceAccount), Agent $($bc.Accounts.AgentServiceAccount)"
    }
    }

    # Backup share, as the user running this script (the Engine account is checked later, from SQL)
    $srcDir = Join-Path $S.BackupRoot $S.SourceServer
    if (-not (Test-Path -LiteralPath $srcDir)) {
        Add-Result 'Preflight' 'FAIL' "Cannot see $srcDir as $env:USERNAME"
    } else {
        $rows = foreach ($db in Get-ChildItem -LiteralPath $srcDir -Directory) {
            $newest = @{}
            foreach ($kind in 'FULL','DIFF','LOG') {
                $f = Get-ChildItem -LiteralPath (Join-Path $db.FullName $kind) -File -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTime -Descending | Select-Object -First 1
                $newest[$kind] = if ($f) { $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm') } else { '' }
            }
            [pscustomobject]@{ Database = $db.Name; NewestFULL = $newest.FULL; NewestDIFF = $newest.DIFF; NewestLOG = $newest.LOG }
        }
        $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        Add-Result 'Preflight' 'OK' "$(@($rows).Count) database folders under $srcDir"
    }

    # Source: read-only queries (SQL Server 2005 and later syntax)
    if (-not $SkipSourceQuery) {
        try {
            $q = @"
SELECT CAST(SERVERPROPERTY('Collation') AS nvarchar(128)) AS collation,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS version,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition;
SELECT d.name, d.compatibility_level, d.recovery_model_desc, d.state_desc,
       CAST(SUM(CASE WHEN mf.type = 0 THEN mf.size END) * 8 / 1024 AS bigint) AS data_mb,
       CAST(SUM(CASE WHEN mf.type = 1 THEN mf.size END) * 8 / 1024 AS bigint) AS log_mb
FROM sys.databases d JOIN sys.master_files mf ON mf.database_id = d.database_id
WHERE d.database_id > 4
GROUP BY d.name, d.compatibility_level, d.recovery_model_desc, d.state_desc
ORDER BY d.name;
"@
            $ds = Invoke-SqlQuery $S.SourceServer $q
            $p = $ds.Tables[0].Rows[0]
            Add-Result 'Preflight' 'OK' "Source $($S.SourceServer): $($p.version) $($p.edition), collation $($p.collation)"
            $sourceCollation = [string]$p.collation
            $sourceDbs = $ds.Tables[1]
            $sourceDbs | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
            foreach ($r in $sourceDbs.Rows) {
                if ([int]$r.compatibility_level -lt 100) { Add-Result 'Preflight' 'WARN' "$($r.name) is at compatibility level $($r.compatibility_level): becomes 100 on 2025 (deviations log)" }
            }
            if (-not $onLinux) {
                $dataNeed = ($sourceDbs | Measure-Object data_mb -Sum).Sum
                $logNeed  = ($sourceDbs | Measure-Object log_mb -Sum).Sum
                foreach ($pair in @(@($dirs.Data, $dataNeed, 'data'), @($dirs.Log, $logNeed, 'log'))) {
                    $v = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$(Split-Path -Qualifier $pair[0])'"
                    if ($v) {
                        $free = [Math]::Floor($v.FreeSpace / 1MB)
                        $st = if ($free -ge $pair[1] + $S.LogShipHeadroomMB) { 'OK' } else { 'WARN' }
                        Add-Result 'Preflight' $st ("All source {0} files {1:N0} MB vs {2:N0} MB free on {3} (excluded databases still counted)" -f $pair[2], $pair[1], $free, $pair[0])
                    }
                }
            }
        } catch {
            Add-Result 'Preflight' 'WARN' "Could not query source $($S.SourceServer): $($_.Exception.Message)"
        }
    }
    # SQLServerOfflineInstall.ps1 passes no /SQLCOLLATION, so setup uses the Windows
    # system locale's default: SQL_Latin1_General_CP1_CI_AS for en-US.
    if ($sourceCollation -and -not $onLinux -and -not (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) {
        $loc = (Get-WinSystemLocale).Name
        if ($loc -ne 'en-US') { Add-Result 'Preflight' 'WARN' "Windows system locale is ${loc}: cannot predict setup's default collation; it is checked after install" }
        elseif ($sourceCollation -ne 'SQL_Latin1_General_CP1_CI_AS') { Add-Result 'Preflight' 'FAIL' "Source collation is $sourceCollation but setup will install SQL_Latin1_General_CP1_CI_AS (en-US default). Add /SQLCOLLATION to SQLServerOfflineInstall.ps1 first" }
        else { Add-Result 'Preflight' 'OK' "Source collation $sourceCollation matches the en-US setup default" }
    }

    if ($results | Where-Object { $_.Phase -eq 'Preflight' -and $_.Status -eq 'FAIL' }) {
        if ($Execute) { throw 'Preflight failed. Fix the FAIL lines above and run again.' }
        Add-Result 'Preflight' 'WARN' 'Preflight has FAIL lines: an -Execute run would stop here'
    }
}

# ================================================================ Install (kit\SQLServerOfflineInstall.ps1)
if (Want 'Install') {
    Write-Phase 'Install'
    if ($onLinux -or (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) {
        Add-Result 'Install' 'OK' "$serviceName already installed: skipped"
    } elseif (-not $Execute) {
        Add-Result 'Install' 'INFO' "Would run: $installer -ConfigPath `"$installerCfg`" -SqlVersion $($S.SqlVersion) (it prompts for the service account passwords)"
    } else {
        # The installer prints the generated sa password, so it runs outside this script's transcript.
        Stop-Transcript | Out-Null
        Write-Host "Transcript paused while SQLServerOfflineInstall.ps1 runs (it prints the generated sa password)."
        Push-Location (Split-Path -Parent $installer)
        $instArgs = @{ ConfigPath = $installerCfg; SqlVersion = $S.SqlVersion }
        try { & $installer @instArgs }
        finally { Pop-Location; Start-Transcript -Path $transcript -Append | Out-Null }
        if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) { Add-Result 'Install' 'OK' 'SQLServerOfflineInstall.ps1 finished (its own warnings are listed above it, outside this log)' }
        else { Add-Result 'Install' 'FAIL' "Service $serviceName not found after the installer"; throw 'Install failed' }
        if ((Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')) {
            Add-Result 'Install' 'WARN' 'Windows wants a reboot. Reboot, then re-run with -Phase LogShipInstall,LogShipConfigure,ServerObjects,Verify'
            throw 'Reboot required'
        }
    }
}

# Everything below needs a running instance
$up = $onLinux -or (Test-InstanceUp)
function Skip-IfDown([string]$phase) {
    if ($up) { return $false }
    Add-Result $phase 'INFO' "Instance not installed or not running: would run after Install"; return $true
}
function Test-SqlObject([string]$query, [string]$db = 'master') {
    try { return ((Invoke-SqlQuery $TargetInstance $query $db).Tables[0].Rows[0].id -ne [DBNull]::Value) } catch { return $false }
}
$dbaExists = $up -and (Test-SqlObject "SELECT DB_ID('DBA') AS id")
if ($up -and -not $dbaExists) { Add-Result 'Install' 'WARN' 'No DBA database on the target: Custom-PostInstall.sql creates it' }

# Collation gate: tempdb takes the server collation, so it must match the source before anything is seeded
$collationOk = $true
if ($up -and $sourceCollation) {
    $tc = (Invoke-SqlQuery $TargetInstance "SELECT CAST(SERVERPROPERTY('Collation') AS nvarchar(128)) AS c").Tables[0].Rows[0].c
    if ($tc -ne $sourceCollation) {
        $collationOk = $false
        Add-Result 'Install' $(if ($AllowCollationMismatch) { 'WARN' } else { 'FAIL' }) "Target collation $tc differs from source $sourceCollation (tempdb joins to user tables can fail with error 468)"
    } else { Add-Result 'Install' 'OK' "Target collation $tc matches the source" }
}

# ================================================================ LogShipInstall
if ((Want 'LogShipInstall') -and -not (Skip-IfDown 'LogShipInstall')) {
    Write-Phase 'LogShipInstall'
    if (-not $Execute -or -not $dbaExists) {
        $has = $dbaExists -and (Test-SqlObject "SELECT OBJECT_ID('dbo.LogShipConfigure') AS id" 'DBA')
        Add-Result 'LogShipInstall' 'INFO' "Would run LogShip-Install.sql in DBA ($(if ($has) { 'upgrade in place' } else { 'new install' }))"
    } else {
        [void](Invoke-SqlFile $TargetInstance (Join-Path $scripts 'LogShip-Install.sql') 'DBA')
        Add-Result 'LogShipInstall' 'OK' 'LogShip objects and job "DBA - LogShip Restore" in place'
    }
}

$lsExists = $dbaExists -and (Test-SqlObject "SELECT OBJECT_ID('dbo.LogShipConfigure') AS id" 'DBA')

# ================================================================ LogShipConfigure
if ((Want 'LogShipConfigure') -and -not (Skip-IfDown 'LogShipConfigure')) {
    Write-Phase 'LogShipConfigure'
    if (-not $lsExists) {
        Add-Result 'LogShipConfigure' 'INFO' 'LogShip objects not installed yet: would preview, then configure'
    } elseif (-not $collationOk -and -not $AllowCollationMismatch) {
        Add-Result 'LogShipConfigure' 'FAIL' 'Not seeding: server collation differs from the source (see Install). Fix it, or pass -AllowCollationMismatch'
        if ($Execute) { throw 'Collation mismatch' }
    } else {
        $srcDir = ($S.BackupRoot.TrimEnd('\')) + '\' + $S.SourceServer
        $ds = Invoke-SqlQuery $TargetInstance @"
CREATE TABLE #d (subdirectory nvarchar(512), depth int, isfile int);
INSERT #d EXEC master.sys.xp_dirtree @p, 1, 1;
SELECT COUNT(*) AS n FROM #d WHERE isfile = 0;
SELECT service_account FROM sys.dm_server_services WHERE servicename LIKE 'SQL Server (%';
"@ 'master' @{ '@p' = $srcDir }
        $n = [int]$ds.Tables[0].Rows[0].n
        $acct = if ($ds.Tables.Count -gt 1 -and $ds.Tables[1].Rows.Count -gt 0) { $ds.Tables[1].Rows[0].service_account } else { '(Engine service account)' }
        if ($n -eq 0) { Add-Result 'LogShipConfigure' 'FAIL' "Engine account $acct sees no folders in $srcDir. Grant it read on the share."; if ($Execute) { throw 'Share not readable by the Engine service account' } }
        else { Add-Result 'LogShipConfigure' 'OK' "Engine account $acct lists $n database folders in $srcDir" }

        $call = "EXEC dbo.LogShipConfigure @SourceServer = @src, @BackupRoot = @root, @Exclude = @excl, @IncludeSimple = @simple, @HeadroomMB = @head, @Execute = @exec;"
        $prm = @{ '@src' = $S.SourceServer; '@root' = $S.BackupRoot; '@excl' = $(if ($S.LogShipExclude) { $S.LogShipExclude } else { [DBNull]::Value })
                  '@simple' = [bool]$S.LogShipIncludeSimple; '@head' = [long]$S.LogShipHeadroomMB; '@exec' = $false }
        Write-Host '--- preview (@Execute = 0) ---'
        $ds = Invoke-SqlQuery $TargetInstance $call 'DBA' $prm
        Show-DataSet $ds
        $bad = Get-FailedRows $ds
        if ($bad.Count -gt 0) {
            Add-Result 'LogShipConfigure' 'FAIL' ("Preview reports problems: " + ($bad -join ' | '))
            if ($Execute) { throw 'LogShipConfigure preview failed. Fix the problems above, then re-run -Phase LogShipConfigure.' }
        }
        if ($Execute) {
            Write-Host '--- configure and seed (@Execute = 1). Seeding restores each FULL now; large databases take a while ---'
            $prm['@exec'] = $true
            $ds = Invoke-SqlQuery $TargetInstance $call 'DBA' $prm
            Show-DataSet $ds
            $bad = Get-FailedRows $ds
            if ($bad.Count -gt 0) { Add-Result 'LogShipConfigure' 'FAIL' ("Configure reports problems: " + ($bad -join ' | ')) }
            try { [void](Invoke-SqlQuery $TargetInstance "EXEC msdb.dbo.sp_start_job @job_name = N'DBA - LogShip Restore';" 'msdb') }
            catch { Write-Host "    Restore job not started now ($($_.Exception.InnerException.Message)); its schedule will run it." }
            if ($bad.Count -eq 0) { Add-Result 'LogShipConfigure' 'OK' 'Configured and seeded; restore job started once (then every 15 min)' }
        } else { Add-Result 'LogShipConfigure' 'INFO' 'Preview only' }
    }
}

# ================================================================ ServerObjects
if (Want 'ServerObjects') {
    Write-Phase 'ServerObjects'
    $root = if ($S.ServerObjectsRoot) { $S.ServerObjectsRoot } else { Join-Path $logFolder 'ServerObjects' }
    $safe = $S.SourceServer -replace '[\\/:*?"<>|]', '_'
    $outDir = Join-Path $root $safe; New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    $outFile = Join-Path $outDir "$safe - ServerObjects.sql"
    if ($SkipSourceQuery) { Add-Result 'ServerObjects' 'INFO' 'Source query skipped (-SkipSourceQuery)' }
    else {
        # Read-only on the source: Export-ServerObjects.sql only SELECTs and returns script lines
        $c = New-SqlConnection $S.SourceServer 'master'
        try {
            $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 0
            $cmd.CommandText = [IO.File]::ReadAllText((Join-Path $scripts 'Export-ServerObjects.sql'))
            $ds = New-Object System.Data.DataSet; [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($ds)
        } finally { $c.Dispose() }
        $t = $ds.Tables[$ds.Tables.Count - 1]
        $t.Rows | ForEach-Object { [string]$_[0] } | Set-Content -LiteralPath $outFile -Encoding UTF8
        Add-Result 'ServerObjects' 'OK' "Exported $($t.Rows.Count) lines to $outFile (holds password hashes: restricted folder)"
    }
    if ($ApplyServerObjects -and $Execute -and $up -and (Test-Path -LiteralPath $outFile)) {
        if ($S.Environment -eq 'UAT') {
            if (-not (Test-SqlObject "SELECT OBJECT_ID('dbo.UatLinkedServerGuard') AS id" 'DBA')) {
                [void](Invoke-SqlFile $TargetInstance (Join-Path $scripts 'UAT-LinkedServer-Guard.sql') 'DBA')
                Add-Result 'ServerObjects' 'OK' 'UAT linked server guard installed first (empty policy = every link BLOCK)'
            }
        }
        $errs = Invoke-SqlFile $TargetInstance $outFile 'master' @{} -ContinueOnError
        $st = if ($errs -eq 0) { 'OK' } else { 'WARN' }
        Add-Result 'ServerObjects' $st "Applied to $TargetInstance with $errs batch errors (jobs are created disabled; links to production are rolled back by the guard on UAT)"
    } else {
        Add-Result 'ServerObjects' 'INFO' 'Not applied (needs -ApplyServerObjects -Execute). Review the file first.'
    }
}

# ================================================================ Verify
if ((Want 'Verify') -and -not (Skip-IfDown 'Verify') -and $lsExists) {
    Write-Phase 'Verify'
    Show-DataSet (Invoke-SqlQuery $TargetInstance "EXEC dbo.LogShipStatus;" 'DBA')
    $j = (Invoke-SqlQuery $TargetInstance @"
SELECT j.enabled, (SELECT COUNT(*) FROM msdb.dbo.sysjobschedules s WHERE s.job_id = j.job_id) AS schedules,
       (SELECT COUNT(*) FROM sys.databases WHERE state_desc = 'RESTORING') AS restoring
FROM msdb.dbo.sysjobs j WHERE j.name = N'DBA - LogShip Restore';
"@).Tables[0]
    if ($j.Rows.Count -eq 1 -and $j.Rows[0].enabled -eq 1) { Add-Result 'Verify' 'OK' "Restore job enabled, $($j.Rows[0].schedules) schedule(s), $($j.Rows[0].restoring) databases RESTORING" }
    else { Add-Result 'Verify' 'WARN' 'Restore job missing or disabled' }
    $agent = if ($onLinux) { $null } else { Get-Service -Name $agentService -ErrorAction SilentlyContinue }
    if ($agent -and $agent.Status -eq 'Running' -and $agent.StartType -eq 'Automatic') { Add-Result 'Verify' 'OK' 'SQL Agent running, Automatic' }
    elseif (-not $onLinux) { Add-Result 'Verify' 'WARN' 'SQL Agent not running or not Automatic: the restore job will not run' }
    $cmp = Join-Path $scripts 'Compare-LoginMigration.ps1'
    if ((Test-Path $cmp) -and -not $SkipSourceQuery) {
        try { & $cmp -SourceInstance $S.SourceServer -TargetInstance $TargetInstance -OutputPath (Join-Path $logFolder "LoginCompare-$stamp.csv"); Add-Result 'Verify' 'OK' 'Login comparison written to the log folder' }
        catch { Add-Result 'Verify' 'WARN' "Login comparison failed: $($_.Exception.Message)" }
    }
}
}
finally {
    Write-Host ''
    Write-Host "=== Summary ($mode) ===" -ForegroundColor Cyan
    $results | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host
    Write-Host "Log: $transcript"
    Stop-Transcript | Out-Null
}

<# ====================================================================
 VERIFY (passing results, after an -Execute run)
   Summary has no FAIL lines; Configure, LogShipInstall, LogShipConfigure OK.
   On the target:
     EXEC DBA.dbo.LogShipConfigure @Action = 'STATUS';   -- every database OK or CATCHING UP, none BROKEN
     SELECT name, state_desc FROM sys.databases WHERE database_id > 4;   -- shipped databases RESTORING
     SELECT CAST(SERVERPROPERTY('Collation') AS sysname);   -- equals the source's collation
   Re-running the whole script with -Execute changes nothing and reports OK / already exists.

 ROLLBACK
   Before go-live nothing depends on this server, so the cleanest rollback
   is to rebuild the VM. Piece by piece:
     Log shipping : EXEC DBA.dbo.LogShipConfigure @Action = 'REMOVE', @Databases = N'<db>', @DropDatabase = 1;
                    EXEC msdb.dbo.sp_delete_job @job_name = N'DBA - LogShip Restore';
     Server objects: see the Rollback section of Export-ServerObjects.sql.
     Instance     : setup.exe /Q /ACTION=Uninstall /FEATURES=SQLENGINE,FULLTEXT /INSTANCENAME=MSSQLSERVER
                    (data files on H:, L:, T: are left behind; delete them by hand).
     Firewall     : Remove-NetFirewallRule -DisplayName 'SQL Server TCP 1433'  (created by the installer)
   Nothing on the source server is changed by this script, so there is
   nothing to roll back there.
==================================================================== #>
