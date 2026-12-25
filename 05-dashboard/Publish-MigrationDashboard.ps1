<#
.SYNOPSIS
    Writes a single self-contained HTML page showing SQL Server migration status:
    readiness, blockers and migration plans from the SQLMigrationInventory database,
    and log shipping status read from each destination server.

.DESCRIPTION
    Read-only. It runs SELECT statements only, against:
      - <InventoryInstance>.<InventoryDatabase> (SQLMigrationInventory):
          dbo.Instances                  in-scope servers, wave, target, planned cutover
          dbo.vw_StatusReport            readiness status and open-item counts per server
          dbo.vw_ReadinessActionsOpen    open blockers, questions, build steps, decisions
          dbo.Databases + MigrationPlans per-database method, plan status, size, UAT sign-off
          dbo.ServerTlsReadiness, dbo.AssessmentImports   TLS 1.2 and assessment facts
          dbo.vw_LinkOrderingConstraints cutover order rules between linked servers
          dbo.vw_MigrationDeviations     deviations log: findings to carry into the real plan
      - each target server (dbo.Instances.TargetBuildName): <DbaDatabase>.dbo.LogShipStatusCurrent
        (the snapshot table the log shipping job refreshes on every run)

    Only dbo.Instances must be readable. Every other source is optional: if one fails,
    the page is still written and says which part is missing.

    Every in-scope server appears on the page whether or not log shipping is set up.
    A target that cannot be reached, or has no log shipping objects, is shown as such.

    If SQLMigrationInventory cannot be reached, the server list is read from
    -ServerListPath (CSV) instead and the page says so.

    Storage to provision, data (H:) and log (L:), for the databases that will move, in two tiers.
    g = (1 + StorageGrowthPct/100) ^ StorageYears (compound growth), f = 1 - StorageFreePct/100.
      Migrate now:    H: = sum(data allocated) / f        L: = sum(log allocated) / f
                      Allocated, not used: RESTORE creates every file at its allocated size.
      3-year growth:  H: = sum per database of max(data allocated, data used x g) / f
                      L: = sum(log allocated) x g / f
                      Growth is applied to the data actually stored, so empty space in a file
                      absorbs growth first. Used space comes from dbo.Databases.DataUsedGB
                      (Update-InventorySpaceUsed.ps1); where it is missing, allocated is used.
      Each drive is rounded up to StorageRoundGB.
    The page shows a "Storage for new servers" table, and a CSV of it is written beside
    the page (-StorageCsvPath) to hand to the server team.

    Two output modes (-Mode):
      Static (default)  One self-contained HTML page, as before. Refreshing it in the
                        browser shows the same data until the script runs again.
                        It also works where scripts are blocked, such as a page opened
                        from a SharePoint document library: servers open and close (HTML
                        <details>), the deviations Open / Open + test pending / All switch
                        is radio buttons and CSS, and the server chips and table links
                        jump with <label for> a hidden radio, not #fragment links (the
                        SharePoint viewer ignores those; with no script the server is
                        marked but stays closed, one click opens it). Without
                        scripts the filter box and Expand all / Collapse all are hidden and
                        a Ctrl+F hint shows instead, the stale-page warning cannot appear,
                        and the deviations view is not remembered between visits.
      Live              Two files in the same folder:
                          <OutputPath>             a small page shell (bookmark this one)
                          <name>-status.js         the rendered dashboard, as
                                                   window.migStatus = {...}
                        Schedule the script every 1 to 2 minutes. Each time the page is
                        opened or refreshed (F5, the Refresh button, or the optional
                        auto-refresh) it loads the latest status.js, so it is as current as
                        the last run. It works when opened from a file share (file:// or a
                        UNC path) with no web server: the data is loaded with a <script>
                        tag, which browsers allow for local files, not with fetch().
                        The Refresh button and auto-refresh keep expanded servers, the
                        filter and the scroll position. The shell is rewritten only when
                        its content changes.

    Works in Windows PowerShell 5.1 and PowerShell 7. No modules required.
    Connections use Windows authentication with TrustServerCertificate=True.

.EXAMPLE
    .\Publish-MigrationDashboard.ps1 -InventoryInstance INVENTORY01 `
        -OutputPath \\fileserver\DBA\MigrationStatus.html

.EXAMPLE
    # Near-live page: run every 1-2 minutes (see Register-DashboardRefreshTask.ps1)
    .\Publish-MigrationDashboard.ps1 -InventoryInstance INVENTORY01 -Mode Live `
        -OutputPath \\fileserver\DBA\Migration\SQLMigrationStatus.html
    # writes SQLMigrationStatus.html (shell) and SQLMigrationStatus-status.js (data)

.EXAMPLE
    # SharePoint: sync the document library folder with OneDrive, then write the Static page
    # into the synced folder. OneDrive uploads it after each run.
    .\Publish-MigrationDashboard.ps1 -InventoryInstance INVENTORY01 -Mode Static `
        -OutputPath "C:\Users\you.admin\<synced library folder>\SQLMigrationStatus.html"

.EXAMPLE
    # Inventory unavailable: use the CSV only
    .\Publish-MigrationDashboard.ps1 -ServerListPath .\servers.csv `
        -OutputPath C:\Temp\MigrationStatus.html

.NOTES
    CSV columns: ServerName,SourceVersion,TargetInstance,TargetVersion,Wave,UATRequired,Status,Notes
#>
[CmdletBinding()]
param(
    # Server that hosts SQLMigrationInventory. Required, unless -ServerListPath is used alone.
    [Alias('MigrationInstance')]
    [string]$InventoryInstance,
    [Alias('MigrationDatabase')]
    [string]$InventoryDatabase = 'SQLMigrationInventory',
    [string]$ServerListPath,
    [Parameter(Mandatory)][string]$OutputPath,
    [string]$DbaDatabase = 'DBA',
    [int]$ConnectTimeoutSeconds = 5,
    [int]$QueryTimeoutSeconds = 60,
    # A destination whose status snapshot is older than this is flagged: its job is not running.
    [int]$StatusStaleMinutes = 90,
    # Storage to provision on the new servers (see DESCRIPTION).
    [ValidateRange(0, 200)][double]$StorageGrowthPct = 20,   # expected growth per year, percent
    [ValidateRange(0, 10)][int]$StorageYears = 3,            # years the new drives must last
    [ValidateRange(0, 90)][double]$StorageFreePct = 20,      # free space to keep on each drive, percent
    [ValidateRange(1, 1000)][int]$StorageRoundGB = 10,       # round each drive up to a multiple of this
    [string]$StorageCsvPath,                                 # default: <OutputPath without .html>-storage.csv
    # Shrink candidates: a data or log file set is listed when its unused space is at least
    # this many GB AND at least this share of its allocated size.
    [double]$ShrinkMinFreeGB = 5,
    [ValidateRange(0, 100)][double]$ShrinkMinFreePct = 30,
    [string]$Title = 'SQL Server migration status',
    # Live mode (see DESCRIPTION).
    [ValidateSet('Static', 'Live')][string]$Mode = 'Static',
    [string]$StatusJsPath,                                   # default: <OutputPath without .html>-status.js, same folder
    [ValidateRange(1, 1440)][int]$LiveStaleMinutes = 10,     # page warns when status.js is older than this
    [ValidateRange(15, 3600)][int]$AutoRefreshSeconds = 60,  # interval offered by the page's auto-refresh box
    # Errors are appended here (a scheduled task shows only an exit code). Local disk by default.
    [string]$LogPath = $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'Publish-MigrationDashboard.log' } else { $null })
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Data access
# ---------------------------------------------------------------------------
function Invoke-Sql {
    param([string]$Instance, [string]$Database = 'master', [string]$Query)
    $cs = "Server=$Instance;Database=$Database;Integrated Security=SSPI;TrustServerCertificate=True;" +
          "Connect Timeout=$ConnectTimeoutSeconds;Application Name=MigrationDashboard"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $QueryTimeoutSeconds
        $table = New-Object System.Data.DataTable
        $adapter = New-Object System.Data.SqlClient.SqlDataAdapter $cmd
        [void]$adapter.Fill($table)
        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($r in $table.Rows) {
            $o = [ordered]@{}
            foreach ($c in $table.Columns) {
                $v = $r[$c.ColumnName]
                if ($v -is [System.DBNull]) { $v = $null }
                $o[$c.ColumnName] = $v
            }
            $rows.Add([pscustomobject]$o)
        }
        # Rows go down the pipeline one by one; callers wrap the call in @() to get an array.
        return $rows.ToArray()
    }
    finally { $conn.Dispose() }
}

function Get-Prop {
    # Safe property read: CSV rows and SQL rows may not carry every column.
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    if ($p.Value -is [string] -and $p.Value.Trim() -eq '') { return $null }
    return $p.Value
}

function Test-True {
    param($Value)
    if ($null -eq $Value) { return $false }
    return ("$Value" -in '1', 'True', 'true', 'Yes', 'yes', 'Y', 'y')
}

function Group-ByServer {
    # Hashtable of ServerName -> array of rows. PowerShell hashtables ignore case, as SQL does here.
    param($Rows, [string]$Key = 'ServerName')
    $h = @{}
    foreach ($r in @($Rows)) {
        $k = [string](Get-Prop $r $Key)
        if (-not $k) { continue }
        if (-not $h.ContainsKey($k)) { $h[$k] = New-Object System.Collections.Generic.List[object] }
        $h[$k].Add($r)
    }
    return $h
}

function Get-FromGroup {
    param($Table, [string]$Key)
    # Emits the rows one by one (nothing for an unknown key); wrap the call in @().
    if ($Key -and $Table.ContainsKey($Key)) { return $Table[$Key].ToArray() }
}

function Get-LogShipState {
    # Returns the log shipping picture for one destination instance.
    param([string]$Target)
    $result = [ordered]@{ State = 'NotInstalled'; Error = $null; Version = $null; Rows = @() }
    $dbQuoted = '[' + $DbaDatabase.Replace(']', ']]') + ']'
    try {
        $probe = @(Invoke-Sql -Instance $Target -Query (
            "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(50)) AS ProductVersion, " +
            "OBJECT_ID(N'$($dbQuoted.Replace("'", "''")).dbo.LogShipStatusCurrent') AS ObjectId"))
        $result.Version = $probe[0].ProductVersion
        if ($null -ne $probe[0].ObjectId) {
            $rows = @(Invoke-Sql -Instance $Target -Query "SELECT * FROM $dbQuoted.dbo.LogShipStatusCurrent ORDER BY database_name")
            $result.Rows = @($rows)
            if (@($rows).Count -gt 0) { $result.State = 'Configured' } else { $result.State = 'NoDatabases' }
        }
    }
    catch {
        $result.State = 'Unreachable'
        $result.Error = $_.Exception.GetBaseException().Message
    }
    return [pscustomobject]$result
}

# Queries against SQLMigrationInventory. Only 'Servers' is required.
$script:InventoryQueries = [ordered]@{
    Servers = @'
SELECT i.ServerName, i.InstanceName, i.MigrationWave, i.TargetBuildName, i.TargetVersion,
       i.PlannedCutover, i.CutoverApproach, i.MajorVersion, i.ProductVersion, i.Edition,
       i.CollectionStatus, i.LastInventoryDate
FROM dbo.Instances AS i
WHERE i.InScope = 1
'@
    Status = @'
SELECT ServerName, SourceVersion, ReadinessStatus, OpenBlocking, OpenItems, OpenQuestions,
       OpenBuildSteps, Overdue, Unowned, ClosedLast7Days
FROM dbo.vw_StatusReport
'@
    Actions = @'
SELECT ActionID, ServerName, DatabaseName, Category, Phase, Blocking, Status, Description, ItemCount,
       Owner, DueDate, Overdue, ActionKey, LEFT(ObjectRef, 2000) AS ObjectRef, LEFT(Notes, 4000) AS Notes
FROM dbo.vw_ReadinessActionsOpen
'@
    Databases = @'
SELECT i.ServerName, d.DatabaseName, d.InScope, d.StateDesc, d.RecoveryModel, d.CompatibilityLevel,
       d.DataSizeGB, d.LogSizeGB, mp.TargetServer, mp.MigrationMethod, mp.CurrentStatus,
       mp.EstimatedDowntimeMinutes, mp.UATRequired, mp.UATCompleted, mp.ReadyForMigration,
       LEFT(mp.Notes, 1000) AS PlanNotes
FROM dbo.Instances AS i
JOIN dbo.Databases AS d ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.MigrationPlans AS mp ON mp.DatabaseID = d.DatabaseID
WHERE i.InScope = 1
  AND d.DatabaseName NOT IN (N'master', N'model', N'msdb', N'tempdb')
'@
    Facts = @'
SELECT i.ServerName, t.SqlTls12Capable, t.OsCaption,
       a.LastAssessment, a.AssessmentFiles
FROM dbo.Instances AS i
LEFT JOIN dbo.ServerTlsReadiness AS t ON t.InstanceID = i.InstanceID
LEFT JOIN (SELECT InstanceID,
                  CAST(MAX(AssessmentStartedOn) AS datetime2(0)) AS LastAssessment,
                  COUNT(*) AS AssessmentFiles
           FROM dbo.AssessmentImports GROUP BY InstanceID) AS a ON a.InstanceID = i.InstanceID
WHERE i.InScope = 1
'@
    Ordering = @'
SELECT Caller, Target, LinkName, CallerWave, TargetWave, RequiredOrder, OrderingRule, WaveViolation
FROM dbo.vw_LinkOrderingConstraints
WHERE RequiredOrder NOT LIKE 'Any order%' OR WaveViolation = 1
'@
    Space = @'
SELECT i.ServerName, d.DatabaseName, d.DataUsedGB, d.LogUsedGB, d.SpaceUsedCollectedAt
FROM dbo.Instances AS i
JOIN dbo.Databases AS d ON d.InstanceID = i.InstanceID
WHERE i.InScope = 1
'@
    Deviations = @'
SELECT DeviationKey, Area, ServerName, DatabaseNames, Finding, Evidence, PlanAction, Status,
       IsOpen, Owner, FoundDate, ModifiedDate
FROM dbo.vw_MigrationDeviations
WHERE Category = 'Deviation'
'@
}

$script:SourceLabels = @{
    Status    = 'Readiness status (dbo.vw_StatusReport)'
    Actions   = 'Open items (dbo.vw_ReadinessActionsOpen)'
    Databases = 'Databases and migration plans (dbo.Databases, dbo.MigrationPlans)'
    Facts     = 'TLS and assessment facts (dbo.ServerTlsReadiness, dbo.AssessmentImports)'
    Ordering  = 'Cutover ordering (dbo.vw_LinkOrderingConstraints)'
    Deviations = 'Deviations log (dbo.vw_MigrationDeviations)'
}

function Format-SqlVersion {
    # '2008 R2' from a status report, or worked out from the instance's version numbers.
    param($Reported, $Major, $ProductVersion)
    if ($Reported) { return [string]$Reported }
    if ($null -eq $Major) { return $null }
    switch ([int]$Major) {
        9  { return '2005' }
        10 { if ("$ProductVersion" -like '10.50*') { return '2008 R2' } else { return '2008' } }
        11 { return '2012' }
        12 { return '2014' }
        13 { return '2016' }
        14 { return '2017' }
        15 { return '2019' }
        16 { return '2022' }
        17 { return '2025' }
    }
    return "v$Major"
}

function Get-WaveInfo {
    # Display name and sort key for a wave value: '1' -> 'Wave 1'; CSV text is kept as written.
    param($Wave)
    if ($null -eq $Wave -or "$Wave".Trim() -eq '') { return @('No wave yet', 'zzz') }
    $w = "$Wave".Trim()
    $num = $null
    if ($w -match '^\d+$') { $num = [int]$w; $w = "Wave $w" }
    elseif ($w -match '(\d+)') { $num = [int]$Matches[1] }
    if ($null -ne $num) { return @($w, ('{0:D4}' -f $num)) }
    return @($w, "y$w")
}

function ConvertFrom-CsvServer {
    # Maps one servers.csv row onto the same shape the inventory produces.
    param($Row)
    $notes = Get-Prop $Row 'Notes'
    $items = @()
    if ($notes) {
        $items = @(([string]$notes) -split '\s*;\s*|\r?\n' | Where-Object { $_.Trim() } | ForEach-Object {
            [pscustomobject]@{ DatabaseName = $null; Category = 'Note'; Blocking = $false; Description = $_.Trim()
                               Owner = $null; DueDate = $null; Overdue = $false }
        })
    }
    return [pscustomobject]@{
        ServerName = [string](Get-Prop $Row 'ServerName'); Wave = Get-Prop $Row 'Wave'; Description = Get-Prop $Row 'Description'
        Target = Get-Prop $Row 'TargetInstance'; SourceVersion = Get-Prop $Row 'SourceVersion'
        TargetVersion = Get-Prop $Row 'TargetVersion'; PlannedCutover = $null; CutoverApproach = $null
        Readiness = Get-Prop $Row 'Status'; OpenBlocking = $null; OpenItems = $items.Count; Overdue = $null
        Unowned = $null; ClosedLast7Days = $null; Actions = $items; Databases = @(); Ordering = @(); Deviations = @()
        Tls = $null; OsCaption = $null; LastAssessment = $null; AssessmentFiles = $null
        LastInventory = $null; CollectionStatus = $null; UatRequiredFlag = Test-True (Get-Prop $Row 'UATRequired')
    }
}

function Get-DashboardData {
    $notices = New-Object System.Collections.Generic.List[string]
    $servers = @(); $projectItems = @(); $waveConflicts = @(); $deviations = @(); $readinessSource = $null
    $missing = New-Object System.Collections.Generic.List[string]

    if ($InventoryInstance) {
        $raw = @{}
        try {
            $raw.Servers = @(Invoke-Sql -Instance $InventoryInstance -Database $InventoryDatabase -Query $script:InventoryQueries.Servers)
            $readinessSource = "$InventoryInstance.$InventoryDatabase"
        }
        catch {
            $notices.Add("Inventory database $InventoryInstance.$InventoryDatabase could not be read: " +
                         $_.Exception.GetBaseException().Message)
        }

        if ($readinessSource) {
            foreach ($key in @('Status', 'Actions', 'Databases', 'Facts', 'Ordering', 'Deviations')) {
                try { $raw[$key] = @(Invoke-Sql -Instance $InventoryInstance -Database $InventoryDatabase -Query $script:InventoryQueries[$key]) }
                catch {
                    $raw[$key] = @()
                    $missing.Add($key)
                    $notices.Add("$($script:SourceLabels[$key]) could not be read, so that part of the page is empty: " +
                                 $_.Exception.GetBaseException().Message)
                }
            }

            # Space actually used (optional: the columns come from Install-InventoryDatabase.sql).
            $usedMap = @{}
            try {
                foreach ($r in @(Invoke-Sql -Instance $InventoryInstance -Database $InventoryDatabase -Query $script:InventoryQueries.Space)) {
                    $usedMap["$($r.ServerName)|$($r.DatabaseName)"] = $r
                }
            }
            catch {
                $notices.Add('Space used per database is not in the inventory yet, so the 3-year storage figures grow the allocated size. Run Install-InventoryDatabase.sql, then Update-InventorySpaceUsed.ps1.')
            }
            # Server descriptions (optional: Install-InventoryDatabase.sql + Update-InstanceDescriptions.ps1).
            $descMap = @{}
            try {
                foreach ($r in @(Invoke-Sql -Instance $InventoryInstance -Database $InventoryDatabase -Query 'SELECT ServerName, Description FROM dbo.Instances WHERE InScope = 1')) {
                    $descMap[[string]$r.ServerName] = Get-Prop $r 'Description'
                }
            }
            catch { Write-Verbose "No server descriptions: $($_.Exception.GetBaseException().Message)" }

            foreach ($r in $raw.Databases) {
                $u = $null; $k = "$($r.ServerName)|$($r.DatabaseName)"; if ($usedMap.ContainsKey($k)) { $u = $usedMap[$k] }
                $r | Add-Member -NotePropertyName DataUsedGB -NotePropertyValue (Get-Prop $u 'DataUsedGB') -Force
                $r | Add-Member -NotePropertyName LogUsedGB -NotePropertyValue (Get-Prop $u 'LogUsedGB') -Force
                $r | Add-Member -NotePropertyName SpaceUsedCollectedAt -NotePropertyValue (Get-Prop $u 'SpaceUsedCollectedAt') -Force
            }

            $status  = @{}; foreach ($r in $raw.Status) { $status[[string]$r.ServerName] = $r }
            $facts   = @{}; foreach ($r in $raw.Facts)  { $facts[[string]$r.ServerName] = $r }
            $actions = Group-ByServer $raw.Actions
            $dbs     = Group-ByServer $raw.Databases
            $ordCaller = Group-ByServer $raw.Ordering 'Caller'
            $ordTarget = Group-ByServer $raw.Ordering 'Target'
            $devs      = Group-ByServer $raw.Deviations

            $servers = foreach ($s in $raw.Servers) {
                $name = [string]$s.ServerName
                $st = $null; if ($status.ContainsKey($name)) { $st = $status[$name] }
                $f  = $null; if ($facts.ContainsKey($name))  { $f = $facts[$name] }
                $target = Get-Prop $s 'TargetBuildName'
                $myDbs = @(Get-FromGroup $dbs $name)
                if (-not $target) {
                    # Fall back to a target named on the database plans, if they agree on one.
                    $t = @($myDbs | ForEach-Object { Get-Prop $_ 'TargetServer' } | Where-Object { $_ } | Sort-Object -Unique)
                    if ($t.Count -eq 1) { $target = $t[0] }
                }
                $ord = @(@(Get-FromGroup $ordCaller $name) + @(Get-FromGroup $ordTarget $name))
                $act = @(@(Get-FromGroup $actions $name) | ForEach-Object {
                    [pscustomobject]@{ DatabaseName = Get-Prop $_ 'DatabaseName'; Category = Get-Prop $_ 'Category'
                                       Blocking = Test-True (Get-Prop $_ 'Blocking'); Description = Get-Prop $_ 'Description'
                                       Owner = Get-Prop $_ 'Owner'; DueDate = Get-Prop $_ 'DueDate'
                                       Overdue = Test-True (Get-Prop $_ 'Overdue')
                                       ActionID = Get-Prop $_ 'ActionID'; ObjectRef = Get-Prop $_ 'ObjectRef'; Notes = Get-Prop $_ 'Notes' }
                })
                [pscustomobject]@{
                    ServerName = $name; Wave = Get-Prop $s 'MigrationWave'; Target = $target
                    SourceVersion = Format-SqlVersion (Get-Prop $st 'SourceVersion') (Get-Prop $s 'MajorVersion') (Get-Prop $s 'ProductVersion')
                    TargetVersion = Get-Prop $s 'TargetVersion'
                    # 1900-01-01 is what '' becomes in a date column: treat it as no date.
                    PlannedCutover = $(if ((Get-Prop $s 'PlannedCutover') -is [datetime] -and ([datetime](Get-Prop $s 'PlannedCutover')).Year -le 1900) { $null } else { Get-Prop $s 'PlannedCutover' }); CutoverApproach = Get-Prop $s 'CutoverApproach'
                    Readiness = Get-Prop $st 'ReadinessStatus'
                    OpenBlocking = Get-Prop $st 'OpenBlocking'; OpenItems = Get-Prop $st 'OpenItems'
                    Overdue = Get-Prop $st 'Overdue'; Unowned = Get-Prop $st 'Unowned'
                    ClosedLast7Days = Get-Prop $st 'ClosedLast7Days'
                    Actions = $act; Databases = $myDbs; Ordering = $ord
                    Deviations = @(Get-FromGroup $devs $name)
                    Tls = Get-Prop $f 'SqlTls12Capable'; OsCaption = Get-Prop $f 'OsCaption'
                    LastAssessment = Get-Prop $f 'LastAssessment'; AssessmentFiles = Get-Prop $f 'AssessmentFiles'
                    LastInventory = Get-Prop $s 'LastInventoryDate'; CollectionStatus = Get-Prop $s 'CollectionStatus'
                    UatRequiredFlag = $null
                    Description = $(if ($descMap.ContainsKey($name)) { $descMap[$name] } else { $null })
                }
            }
            $servers = @($servers)

            $projectItems = @($raw.Actions | Where-Object {
                    $_.ServerName -eq '(project-wide)' -and ((Test-True $_.Blocking) -or $_.Category -in 'Decision', 'Question') })
            $waveConflicts = @($raw.Ordering | Where-Object { Test-True $_.WaveViolation })
            $deviations = @($raw.Deviations)
        }
    }

    if (-not $readinessSource) {
        if ($ServerListPath -and (Test-Path -LiteralPath $ServerListPath)) {
            $servers = @(Import-Csv -LiteralPath $ServerListPath | ForEach-Object { ConvertFrom-CsvServer $_ })
            $readinessSource = "file $(Split-Path -Leaf $ServerListPath)"
            $notices.Add("Server list and readiness come from $(Split-Path -Leaf $ServerListPath), not from the inventory database. Database plans, owners and due dates are not shown.")
        }
        else {
            # Say why: the inventory error collected above, and what happened to the CSV fallback.
            $why = @($notices) -join ' '
            if (-not $InventoryInstance) { $why = 'No -InventoryInstance was given.' }
            if (-not $ServerListPath) { $csvWhy = 'No -ServerListPath was given.' }
            else { $csvWhy = "-ServerListPath '$ServerListPath' was not found." }
            throw "No server list. $why $csvWhy"
        }
    }

    $logShip = @{}
    foreach ($s in $servers) {
        $target = $s.Target
        if ($target -and -not $logShip.ContainsKey([string]$target)) {
            Write-Verbose "Reading log shipping status from $target"
            $logShip[[string]$target] = Get-LogShipState -Target $target
        }
    }

    return [pscustomobject]@{
        GeneratedAt     = Get-Date
        ReadinessSource = $readinessSource
        Notices         = $notices.ToArray()
        Servers         = $servers
        ProjectItems    = $projectItems
        WaveConflicts   = $waveConflicts
        Deviations      = $deviations
        LogShip         = $logShip
    }
}

# ---------------------------------------------------------------------------
# Presentation helpers
# ---------------------------------------------------------------------------
function Format-Html { param($Value) if ($null -eq $Value) { return '' } return [System.Net.WebUtility]::HtmlEncode([string]$Value) }

function Get-ActionHtml {
    # Item cell for an open tracker row: "#ActionID" tag, the text, and a Details toggle
    # holding ObjectRef ("Affects") and Notes when either is filled. Returns the row id too,
    # so page.html#item-<ActionID> opens the server and jumps to the row.
    param($Action, [string]$Text)
    $aid = Get-Prop $Action 'ActionID'
    $html = Format-Html $Text
    $rowId = ''
    if ($null -ne $aid -and "$aid" -ne '') {
        $html = "<span class=`"aid`" title=`"Tracker ActionID`">#$(Format-Html $aid)</span> " + $html
        $rowId = " id=`"item-$(Format-Html $aid)`""
    }
    $ref = [string](Get-Prop $Action 'ObjectRef'); $notes = [string](Get-Prop $Action 'Notes')
    if ($ref.Trim() -or $notes.Trim()) {
        $mid = ''; if ($rowId) { $mid = " id=`"more-$(Format-Html $aid)`"" }
        $parts = ''
        if ($ref.Trim())   { $parts += "<dt>Affects</dt><dd>$((Format-Html $ref.Trim()) -replace "`r?`n", '<br>')</dd>" }
        if ($notes.Trim()) { $parts += "<dt>Notes</dt><dd>$((Format-Html $notes.Trim()) -replace "`r?`n", '<br>')</dd>" }
        $html += "<details class=`"more`"$mid><summary>Details</summary><dl>$parts</dl></details>"
    }
    return [pscustomobject]@{ Html = $html; RowId = $rowId }
}

function Format-When {
    param($Value)
    if ($null -eq $Value) { return '' }
    try { return ([datetime]$Value).ToString('yyyy-MM-dd HH:mm') } catch { return [string]$Value }
}

function Format-Day {
    param($Value)
    if ($null -eq $Value) { return '' }
    try { return ([datetime]$Value).ToString('yyyy-MM-dd') } catch { return [string]$Value }
}

function Format-Age {
    param($Minutes)
    if ($null -eq $Minutes) { return '' }
    $m = [int]$Minutes
    if ($m -lt 0) { $m = 0 }
    if ($m -lt 60)   { return "$m min" }
    if ($m -lt 1440) { return ('{0} h {1} min' -f [math]::Floor($m / 60), ($m % 60)) }
    return ('{0} d {1} h' -f [math]::Floor($m / 1440), [math]::Floor(($m % 1440) / 60))
}

function Format-GB {
    param($Value)
    if ($null -eq $Value) { return '' }
    $v = [double]$Value
    if ($v -ge 100) { return $v.ToString('N0') }
    return $v.ToString('N1')
}

function Get-DriveGB {
    # Drive size to ask for: space the files need, with free space kept, rounded up.
    param([double]$NeededGB)
    if ($NeededGB -le 0) { return 0 }
    $withFree = $NeededGB / (1 - $StorageFreePct / 100)
    return [int]([math]::Ceiling($withFree / $StorageRoundGB) * $StorageRoundGB)
}

function Get-GrowthFactor { return [math]::Pow(1 + $StorageGrowthPct / 100, $StorageYears) }

function Get-StorageRows {
    # One row per server for the storage table and the CSV, in wave order.
    param($Model)
    foreach ($m in ($Model | Sort-Object WaveSort, Name)) {
        [pscustomobject][ordered]@{
            ServerName         = $m.Name
            Wave               = $m.Wave
            NewServer          = $m.Target
            DatabasesMoving    = $m.Moving
            DataAllocatedGB    = [math]::Round($m.DataGB, 1)
            DataUsedGB         = $(if ($m.UsedKnown -gt 0) { [math]::Round($m.DataUsedGB, 1) } else { $null })
            UsedKnownFor       = "$($m.UsedKnown) of $($m.Moving)"
            LogAllocatedGB     = [math]::Round($m.LogGB, 1)
            H_MigrateNowGB     = Get-DriveGB $m.DataGB
            L_MigrateNowGB     = Get-DriveGB $m.LogGB
            H_ThreeYearGB      = Get-DriveGB $m.DataGrownGB
            L_ThreeYearGB      = Get-DriveGB ($m.LogGB * (Get-GrowthFactor))
            UndecidedGB        = [math]::Round($m.UndecidedGB, 1)
            GrowthPctPerYear   = $StorageGrowthPct
            Years              = $StorageYears
            FreePct            = $StorageFreePct
            Inventoried        = [bool]$m.HasDbInventory
        }
    }
}

function Format-TargetVersion {
    # 'SQL Server 2022' -> '2022', so the page can write "SQL 2022" without doubling the prefix.
    param($Value)
    if (-not $Value) { return $null }
    return ([string]$Value -replace '^(?i)\s*(microsoft\s+)?sql(\s+server)?\s*', '').Trim()
}

function Get-ReadinessClass {
    param([string]$Status)
    if (-not $Status) { return 'neutral' }
    $s = $Status.ToLowerInvariant()
    if ($s -match 'block')                                   { return 'bad' }
    if ($s -match 'action|progress|pending|partial|review')  { return 'warn' }
    if ($s -match 'ready|complete|migrated|cut ?over|done')  { return 'good' }
    return 'neutral'
}

function Get-PlanClass {
    param([string]$Status)
    if (-not $Status) { return 'neutral' }
    if ($Status -match '(?i)block|needs')                     { return 'bad' }
    if ($Status -match '(?i)owner decision')                  { return 'warn' }
    if ($Status -match '(?i)excluded')                        { return 'neutral' }
    if ($Status -match '(?i)complete|migrated|cut ?over|done'){ return 'good' }
    return 'info'
}

# Health values produced by dbo.LogShipStatus, worst first.
$script:HealthRank  = @{ 'BROKEN' = 6; 'ERROR' = 6; 'NO ACCESS' = 5; 'MISSING' = 5; 'NOT RESTORING' = 5
                         'LATE' = 4; 'SOURCE STALE' = 3; 'DISABLED' = 2; 'RECOVERED' = 1; 'OK' = 0 }
function Get-HealthClass {
    param([string]$Health)
    $rank = 5
    if ($script:HealthRank.ContainsKey($Health)) { $rank = $script:HealthRank[$Health] }
    if ($rank -ge 5) { return 'bad' }
    if ($rank -ge 2) { return 'warn' }
    if ($rank -eq 1) { return 'info' }
    return 'good'
}

function Get-ServerLogShipSummary {
    # Rolls the per-database rows of one destination up to a single line.
    param($Target, $State, [datetime]$Now)
    $o = [ordered]@{ Class = 'neutral'; Label = 'No target yet'; Detail = ''; MaxAge = $null; FullMaxAge = $null
                     Total = 0; Ok = 0; Attention = 0; Stale = $false }
    if (-not $Target)   { return [pscustomobject]$o }
    if ($null -eq $State) { $o.Label = 'Not checked'; return [pscustomobject]$o }

    switch ($State.State) {
        'Unreachable'  { $o.Label = 'Target unreachable'; $o.Detail = $State.Error; return [pscustomobject]$o }
        'NotInstalled' { $o.Label = 'Not set up'; $o.Detail = 'Target is reachable. Log shipping objects are not installed.'; return [pscustomobject]$o }
        'NoDatabases'  { $o.Label = 'No databases'; $o.Detail = 'Log shipping is installed but no database is configured.'; return [pscustomobject]$o }
    }

    $rows = @($State.Rows)
    $o.Total = $rows.Count
    $worst = 0; $worstName = 'OK'; $newest = $null
    foreach ($r in $rows) {
        $h = [string]$r.health
        $rank = 5; if ($script:HealthRank.ContainsKey($h)) { $rank = $script:HealthRank[$h] }
        if ($rank -gt $worst) { $worst = $rank; $worstName = $h }
        if ($rank -eq 0) { $o.Ok++ } elseif ($rank -ge 2) { $o.Attention++ }
        if ($h -notin 'RECOVERED', 'DISABLED', 'MISSING' -and $null -ne $r.data_age_min) {
            # Databases synced from the nightly full (SIMPLE recovery) are up to a day old by
            # design; keep their age apart so it does not hide how current the log-shipped ones are.
            if ((Get-Prop $r 'sync_method') -eq 'FULL') {
                if ($null -eq $o.FullMaxAge -or [int]$r.data_age_min -gt $o.FullMaxAge) { $o.FullMaxAge = [int]$r.data_age_min }
            }
            elseif ($null -eq $o.MaxAge -or [int]$r.data_age_min -gt $o.MaxAge) { $o.MaxAge = [int]$r.data_age_min }
        }
        if ($null -ne $r.captured_at -and ($null -eq $newest -or [datetime]$r.captured_at -gt $newest)) { $newest = [datetime]$r.captured_at }
    }
    $o.Class = Get-HealthClass $worstName
    if ($worst -eq 0)     { $o.Label = 'Shipping' ; $o.Detail = "$($o.Total) database(s), all current" }
    elseif ($worst -eq 1) { $o.Label = 'Recovered'; $o.Detail = "$($o.Total) database(s); recovered copies no longer accept logs" }
    else                  { $o.Label = $worstName.Substring(0,1) + $worstName.Substring(1).ToLowerInvariant()
                            $o.Detail = "$($o.Attention) of $($o.Total) database(s) need attention" }

    if ($null -ne $newest -and ($Now - $newest).TotalMinutes -gt $StatusStaleMinutes) {
        $o.Stale = $true
        if ($o.Class -in 'good', 'info') { $o.Class = 'warn'; $o.Label = 'Status stale' }
        $o.Detail = "Status last refreshed $(Format-When $newest). The restore job may not be running. " + $o.Detail
    }
    return [pscustomobject]$o
}

function Get-Mark {
    # A status mark: a shape plus a word, so it never relies on colour alone.
    param([string]$Class, [string]$Text)
    return "<span class=`"mark $Class`"><i></i>$(Format-Html $Text)</span>"
}

function Format-Health {
    param([string]$Health)
    if (-not $Health) { return '' }
    if ($Health -eq 'OK') { return 'OK' }
    return $Health.Substring(0, 1) + $Health.Substring(1).ToLowerInvariant()
}

function Get-Plural { param([int]$N, [string]$One, [string]$Many) if ($N -eq 1) { return "$N $One" } return "$N $Many" }

function Get-DeviationClass {
    # Mark for a deviation status: open findings stand out, settled ones recede.
    param($Status)
    switch -Regex ([string]$Status) {
        '^Open$'                       { return 'warn' }
        '^Test pending$'               { return 'info' }
        '^(Handled|Proven|Decided)'    { return 'good' }
        default                        { return 'neutral' }
    }
}

function Get-DeviationRank {
    # Sort order: Open, Test pending, then the settled statuses, then Info only.
    param($Status)
    $order = @('Open', 'Test pending', 'Decided', 'Handled in scripts', 'Proven on UAT', 'Info only')
    $i = [array]::IndexOf($order, [string]$Status)
    if ($i -lt 0) { return 99 }
    return $i
}

function Format-DeviationRow {
    # One <tr> of the deviations log. -WithServer adds the Server column.
    param($D, [switch]$WithServer)
    $dbs = Get-Prop $D 'DatabaseNames'
    $finding = Format-Html (Get-Prop $D 'Finding')
    if ($dbs) { $finding += "<span class=`"sub`">$(Format-Html $dbs)</span>" }
    $action = Format-Html (Get-Prop $D 'PlanAction')
    $ev = Get-Prop $D 'Evidence'
    if ($ev) { $action += "<span class=`"sub`">Evidence: $(Format-Html $ev)</span>" }
    $owner = Get-Prop $D 'Owner'
    $status = Get-Mark (Get-DeviationClass (Get-Prop $D 'Status')) (Get-Prop $D 'Status')
    if ($owner) { $status += "<span class=`"sub`">$(Format-Html $owner)</span>" }
    $server = ''
    if ($WithServer) { $server = "<td class=`"nowrap`">$(Format-Html (Get-Prop $D 'ServerName'))<span class=`"sub`">$(Format-Html (Get-Prop $D 'Area'))</span></td>" }
    $rank = Get-DeviationRank (Get-Prop $D 'Status')
    $dv = 'dv-set'; if ($rank -eq 0) { $dv = 'dv-open' } elseif ($rank -eq 1) { $dv = 'dv-test' }
    return "<tr class=`"$dv`"><td class=`"nowrap devkey`">$(Format-Html (Get-Prop $D 'DeviationKey'))</td>$server<td>$finding</td><td>$action</td><td class=`"nowrap`">$status</td></tr>"
}

function Get-DeviationViewControl {
    # Open / Open + test pending / All switch for every deviations table. Each choice is a
    # <label> for one of the three page-level radio buttons (Get-DeviationViewRadios), and CSS
    # does the hiding, so it works where scripts are blocked (SharePoint). When the page script
    # runs it also remembers the choice in this browser (default: Open).
    return '<span class="dvview" role="group" aria-label="Deviations shown">' +
           '<label for="dvm-open" class="dvl-open">Open</label>' +
           '<label for="dvm-test" class="dvl-test">Open + test pending</label>' +
           '<label for="dvm-all" class="dvl-all">All</label></span>'
}

function Get-DeviationViewRadios {
    # The radio buttons behind every Open / Open + test pending / All switch. They come first
    # in the page content so CSS sibling selectors (#dvm-x:checked ~ ...) reach every table.
    return '<input type="radio" name="dvm" id="dvm-open" class="dvr" value="open" checked aria-label="Deviations: open">' +
           '<input type="radio" name="dvm" id="dvm-test" class="dvr" value="test" aria-label="Deviations: open and test pending">' +
           '<input type="radio" name="dvm" id="dvm-all" class="dvr" value="all" aria-label="Deviations: all">'
}

function Get-DeviationTableClass {
    # Class for a deviations table. no-open / no-test mark a table with nothing to show in
    # that view, so CSS can swap it for the "Nothing in this view" line with no script.
    param($Rows)
    $ranks = @(@($Rows) | ForEach-Object { Get-DeviationRank (Get-Prop $_ 'Status') })
    $cls = 'devtab'
    if (@($ranks | Where-Object { $_ -eq 0 }).Count -eq 0) { $cls += ' no-open' }
    if (@($ranks | Where-Object { $_ -le 1 }).Count -eq 0) { $cls += ' no-test' }
    return $cls
}

function Get-JumpRadio {
    # In-page jumps (server chips, table links, "Whole log") are <label for="jump-x"> tied to
    # this hidden radio just before the target. Clicking the label focuses the radio, and the
    # browser scrolls it into view. Used instead of #fragment links because SharePoint's file
    # viewer ignores those (tested), and it needs no script. With the page script
    # running, the server it lands on is also opened (migWire).
    param([string]$Id, [string]$Name)
    return "<input type=`"radio`" name=`"jump`" class=`"jump`" id=`"jump-$Id`" tabindex=`"-1`" aria-label=`"$(Format-Html $Name)`">"
}

function Get-DeviationNone {
    # Shown under a deviations table when the current view hides all of its rows.
    return '<p class="devnone quiet">Nothing in this view. Choose another view above to see the rest.</p>'
}

function Get-DashboardHead {
    # <!DOCTYPE> through </head>: shared by the static page and the live shell.
    $stageCount = $script:StageNames.Count
    return @"
<!DOCTYPE html>
<html lang="en" class="nojs">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$(Format-Html $Title)</title>
<style>
/* Hull navy over a red waterline, on aluminium plate. Bahnschrift ships with
   Windows 10 and later; its condensed width does the work a display face would. */
:root{
  --hull:#14304d; --keel:#9b3324; --plate:#e3e7ea; --deck:#fbfcfc; --wash:#eef2f5;
  --ink:#1f2a35; --steel:#5c6b7a; --rule:#c9d1d8;
  --go:#1f7a5c; --caution:#f2b705; --stop:#9b3324; --note:#3f6f9f; --idle:#9aa6b1;
}
*{box-sizing:border-box}
html{scroll-behavior:smooth}
@media (prefers-reduced-motion:reduce){html{scroll-behavior:auto}}
body{margin:0;background:var(--plate);color:var(--ink);
  font:400 15px/1.45 Bahnschrift,"DIN Alternate","Barlow Semi Condensed","Roboto Condensed","Arial Narrow",Arial,sans-serif;
  font-variant-numeric:tabular-nums}
:focus-visible{outline:3px solid var(--caution);outline-offset:2px}

.hull{background:var(--hull);color:#fff;border-bottom:8px solid var(--keel)}
.hull .in{max-width:1240px;margin:0 auto;padding:30px 24px 26px}
h1{margin:0;font-size:46px;line-height:1;font-weight:700;font-stretch:75%}
.tally{list-style:none;margin:16px 0 0;padding:0;display:grid;grid-template-columns:max-content max-content;column-gap:18px;row-gap:1px;font-size:19px;line-height:1.35;color:#dbe4ec}
.tally li{display:contents}
.tally span::before{content:"";display:inline-block;width:7px;height:7px;margin-right:10px;background:var(--keel);transform:translateY(-2px)}
.tally b{color:#fff;font-weight:600;text-align:right}
.stamp{margin:12px 0 0;font-size:13.5px;color:#a9bccd}

.wrap{max-width:1240px;margin:0 auto;padding:0 24px 56px}
.notice{background:var(--caution);color:#201a00;padding:10px 14px;margin:16px 0 0;font-weight:600}
#old{display:none}

/* The board: one column per stage, every server standing where it has got to. */
.board{display:grid;grid-template-columns:repeat($stageCount,1fr);margin:26px 0 0;background:var(--deck);border-top:4px solid var(--hull)}
.berth{padding:14px 14px 18px;border-left:1px solid var(--rule)}
.berth:first-child{border-left:0}
.berth h2{margin:0 0 10px;display:flex;justify-content:space-between;align-items:baseline;gap:8px;
  font-size:19px;line-height:1.05;font-weight:700;font-stretch:75%;color:var(--hull)}
.berth h2 span{font-size:32px;line-height:1}
.chips{display:flex;flex-wrap:wrap;gap:6px}
.chip{display:inline-block;padding:4px 9px;background:#fff;color:var(--ink);text-decoration:none;
  font-size:14px;font-weight:600;font-stretch:87%;border:1px solid var(--idle);border-left-width:8px}
.chip.bad{border-color:var(--stop)} .chip.warn{border-color:var(--caution)} .chip.good{border-color:var(--go)}
.chip .to{display:block;font-weight:400;color:var(--steel);overflow-wrap:anywhere}
.chip:hover .to,.chip:focus-visible .to{color:#fff}
.chip:hover,.chip:focus-visible{background:var(--hull);color:#fff}
.none{color:var(--steel);font-size:14px}
.key{display:flex;flex-wrap:wrap;gap:6px 22px;margin:10px 0 0;font-size:13.5px;color:var(--steel)}
.key .mark{font-weight:400}

/* Project-wide items: a ruled log under a hull-coloured heading. */
.log{margin:30px 0 0}
.log>h2{margin:0 0 8px;font-size:26px;line-height:1.1;font-weight:700;font-stretch:75%;color:var(--hull)}
.log>h2 small{margin-left:8px;font-size:15px;font-weight:400;font-stretch:100%;color:var(--steel)}

/* Status marks: square stop, triangle caution, disc go, diamond note. */
.mark{display:inline-flex;align-items:baseline;gap:7px;font-weight:600}
.mark i{width:11px;height:11px;flex:none;background:var(--idle);transform:translateY(1px)}
.mark.bad i{background:var(--stop)}
.mark.warn i{background:var(--caution);clip-path:polygon(50% 0,100% 100%,0 100%);width:13px;height:12px}
.mark.good i{background:var(--go);border-radius:50%}
.mark.info i{background:var(--note);transform:translateY(1px) rotate(45deg) scale(.85)}
.mark.neutral{font-weight:400;color:var(--steel)}

.tools{display:flex;flex-wrap:wrap;gap:8px;margin:28px 0 0}
.tools input,.tools button{font:inherit;padding:8px 12px;border:2px solid var(--hull);border-radius:0;background:var(--deck);color:var(--ink)}
.tools input{flex:1 1 240px;max-width:360px}
.tools button{cursor:pointer;font-weight:600}
.tools button:hover{background:var(--hull);color:#fff}

.wave{margin:30px 0 0}
.wave>h2{margin:0 0 8px;font-size:26px;line-height:1.1;font-weight:700;font-stretch:75%;color:var(--hull)}
.wave>h2 small{margin-left:8px;font-size:15px;font-weight:400;font-stretch:100%;color:var(--steel)}
.sheet{background:var(--deck);border-top:4px solid var(--hull)}
.cols,.srv>summary{display:grid;gap:14px;align-items:center;padding-left:42px;padding-right:16px;
  grid-template-columns:minmax(170px,1.4fr) minmax(140px,1fr) minmax(170px,1.2fr) minmax(200px,1.8fr) 130px}
.cols{padding-top:8px;padding-bottom:6px;font-size:13px;color:var(--steel);border-bottom:1px solid var(--rule)}
.srv{border-bottom:1px solid var(--rule);scroll-margin-top:12px}
.srv:last-child{border-bottom:0}
.srv>summary{padding-top:12px;padding-bottom:12px;cursor:pointer;list-style:none;position:relative}
.srv>summary::-webkit-details-marker{display:none}
.srv>summary::before{content:"+";position:absolute;left:14px;top:50%;transform:translateY(-50%);
  width:18px;height:18px;line-height:16px;text-align:center;font-weight:700;color:var(--hull);border:2px solid var(--hull)}
.srv[open]>summary::before{content:"\2212";background:var(--hull);color:#fff}
.srv>summary:hover,.srv[open]>summary{background:var(--wash)}
.name{display:block;font-size:22px;line-height:1.05;font-weight:700;font-stretch:75%;color:var(--hull)}
.what{display:block;margin:2px 0 1px;font-size:14.5px;font-weight:600;color:var(--ink)}
.sub{display:block;font-size:13.5px;color:var(--steel);overflow-wrap:anywhere}
.track{display:flex;gap:3px;margin:0 0 5px}
.track i{width:21px;height:7px;background:var(--rule)}
.track i.on{background:var(--hull)}
.age{text-align:right;font-size:18px;font-weight:600;font-stretch:87%}
.age .sub{font-weight:400;font-stretch:100%;white-space:nowrap}

.body{padding:4px 16px 20px 42px;background:var(--wash)}
.body h3{margin:18px 0 6px;font-size:16px;font-weight:700;font-stretch:87%;color:var(--hull)}
.body p{margin:0}
.facts{display:flex;flex-wrap:wrap;gap:4px 24px;color:var(--steel);font-size:14px;margin:0 0 8px}
.facts b{color:var(--ink);font-weight:600}
.scroll{overflow-x:auto}
table{border-collapse:collapse;width:100%;font-size:14px;background:var(--deck)}
th,td{text-align:left;padding:7px 10px;vertical-align:top;border-bottom:1px solid var(--rule)}
th{font-size:13px;font-weight:400;color:var(--steel);border-bottom:2px solid var(--hull);white-space:nowrap}
td.num,th.num{text-align:right}
td.nowrap{white-space:nowrap}
td.late{color:var(--stop);font-weight:600}
tr.blocking td:first-child{box-shadow:inset 4px 0 0 var(--stop)}
.quiet{color:var(--steel)}
.small{font-size:13px;color:var(--steel)}
.aid{font-size:12px;font-weight:700;color:var(--steel);font-variant-numeric:tabular-nums}
details.more{margin:4px 0 0}
details.more>summary{cursor:pointer;display:inline-block;font-size:13px;font-weight:600;color:var(--hull);text-decoration:underline dotted}
details.more dl{margin:6px 0 2px;padding:8px 10px;background:var(--wash);border-left:3px solid var(--hull);font-size:13.5px}
details.more dt{font-weight:700;color:var(--hull);font-stretch:87%}
details.more dd{margin:0 0 6px;overflow-wrap:anywhere}
tr.hit>td,tr:target>td{background:#fff3cc}
.log>.lede{margin:0 0 10px;max-width:95ch;font-size:14px;color:var(--steel)}
.log>.lede b{color:var(--ink);font-weight:600}
#deviations td.devkey,.body td.devkey{font-weight:700;color:var(--hull)}
#deviations details{margin:0}
#deviations summary{cursor:pointer;padding:9px 12px;background:var(--deck);border-top:1px solid var(--rule);font-weight:600;color:var(--hull)}
#deviations summary:hover{background:var(--wash)}
.devbar{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:6px 18px;margin:0 0 10px}
.devbar .devsum{margin:0}
.devh{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 14px}
.devh .dvview{margin-left:auto}
.dvview{display:inline-flex;border:2px solid var(--hull);font-size:13px;font-weight:600;line-height:1}
.dvview label{font-stretch:87%;padding:5px 10px;background:var(--deck);color:var(--hull);cursor:pointer;user-select:none}
.dvview label+label{border-left:2px solid var(--hull)}
.dvview label:hover{background:var(--wash)}
/* The view switch is three radio buttons and CSS, so it works with scripts blocked. */
.dvr{position:fixed;top:0;left:0;width:1px;height:1px;margin:-1px;padding:0;overflow:hidden;clip:rect(0 0 0 0);border:0;opacity:0}
#dvm-open:checked~* .dvl-open,#dvm-test:checked~* .dvl-test,#dvm-all:checked~* .dvl-all{background:var(--hull);color:#fff}
#dvm-open:focus-visible~* .dvl-open,#dvm-test:focus-visible~* .dvl-test,#dvm-all:focus-visible~* .dvl-all{outline:3px solid var(--caution);outline-offset:-3px}
.devnone{display:none;padding:10px 12px;margin:0;background:var(--deck)}
#dvm-open:checked~* tr.dv-test,#dvm-open:checked~* tr.dv-set,#dvm-test:checked~* tr.dv-set{display:none}
#dvm-open:checked~* table.no-open,#dvm-test:checked~* table.no-test{display:none}
#dvm-open:checked~* table.no-open+.devnone,#dvm-test:checked~* table.no-test+.devnone{display:block}
/* Filter and Expand/Collapse need the page script; where scripts are blocked they are
   hidden and a hint about Ctrl+F shows instead. The script swaps html.nojs for html.js. */
html.nojs .jsonly{display:none!important}
html.js .nojsonly{display:none!important}
.nojsonly{margin:0;font-size:14px;color:var(--steel)}
.goto{display:block;height:0;scroll-margin-top:96px}
/* In-page jumps: a <label> focuses the hidden radio before its target (Get-JumpRadio). */
.jump{position:absolute;width:1px;height:1px;margin:0;padding:0;border:0;opacity:0;pointer-events:none}
label.jumpto{cursor:pointer}
td label.jumpto{color:var(--hull)}
td label.jumpto:hover,.small label.jumpto:hover{text-decoration:underline}
.small label.jumpto{color:var(--hull);font-weight:600}
.jump:checked+details.srv>summary{box-shadow:inset 6px 0 0 var(--keel);background:var(--wash)}
@media print{.dvview{display:none}}
.devsum{list-style:none;margin:0 0 10px;padding:0;display:flex;flex-wrap:wrap;gap:4px 22px;font-size:14px}
#storage td a,#shrink td a{color:var(--hull);text-decoration:none}
#storage td a:hover,#shrink td a:hover{text-decoration:underline}
td.ask,th.ask{text-align:right;background:#e4eaf0}
td.ask{font-weight:700;color:var(--hull)}
tfoot td{border-top:2px solid var(--hull);border-bottom:0;font-weight:700}
.dl{display:inline-block;margin:10px 0 0;padding:7px 12px;border:2px solid var(--hull);color:var(--hull);font-weight:600;text-decoration:none}
.dl:hover,.dl:focus-visible{background:var(--hull);color:#fff}
footer{margin:28px 0 0;max-width:80ch;color:var(--steel);font-size:13.5px}
footer p{margin:0 0 8px}

@media (max-width:980px){
  .board{grid-template-columns:repeat(3,1fr)}
  .berth:nth-child(3n+1){border-left:0}
  .berth:nth-child(n+4){border-top:1px solid var(--rule)}
}
@media (max-width:860px){
  h1{font-size:36px}
  .board{grid-template-columns:1fr 1fr}
  .berth{border-left:1px solid var(--rule)!important;border-top:0}
  .berth:nth-child(odd){border-left:0!important}
  .berth:nth-child(n+3){border-top:1px solid var(--rule)}
  .cols{display:none}
  .srv>summary{grid-template-columns:1fr 1fr}
  .age{text-align:left}
}
@media (max-width:480px){
  .board{grid-template-columns:1fr}
  .berth{border-left:0!important;border-top:1px solid var(--rule)}
  .berth:first-child{border-top:0}
  .srv>summary{grid-template-columns:1fr}
}
@media print{
  .tools,.live{display:none}
  .hull{background:#fff;color:#000;border-bottom:4px solid #000}
  .tally,.tally b,.stamp{color:#000}
  body{background:#fff}
  .srv{break-inside:avoid}
}
/* Live mode: refresh controls in the hull, under the stamp. */
.live{display:flex;flex-wrap:wrap;align-items:center;gap:6px 14px;margin:10px 0 0;font-size:13.5px;color:#a9bccd}
.live b{color:#fff;font-weight:600}
.live span:empty{display:none}
.live.late b{color:var(--caution)}
.live button{font:inherit;font-weight:600;padding:3px 12px;border:2px solid #dbe4ec;border-radius:0;background:transparent;color:#fff;cursor:pointer}
.live button:hover,.live button:focus-visible{background:var(--keel);border-color:var(--keel)}
.live button[disabled]{opacity:.55;cursor:default}
.live label{display:inline-flex;align-items:center;gap:6px;cursor:pointer}
.live input{accent-color:var(--keel);width:15px;height:15px;margin:0}
</style>
</head>

"@
}

$script:StageNames = @('Planning', 'Target assigned', 'Shipping logs', 'UAT signed off', 'Cut over')

function ConvertTo-DashboardHtml {
    # Static mode: the whole page. -BodyOnly: just the content inside <body> (no script),
    # for status.js in Live mode; -Live adds the slot the live page fills with its refresh controls.
    param($Data, [switch]$BodyOnly, [switch]$Live)
    $now = [datetime]$Data.GeneratedAt
    $sb = New-Object System.Text.StringBuilder
    $stageNames = $script:StageNames
    $stageCount = $stageNames.Count

    # ---- build the per-server model -------------------------------------
    $n = 0
    $model = foreach ($s in $Data.Servers) {
        $n++
        $target = $s.Target
        $state  = $null
        if ($target -and $Data.LogShip.ContainsKey([string]$target)) { $state = $Data.LogShip[[string]$target] }
        $waveInfo = Get-WaveInfo $s.Wave

        # Databases that will actually move: not excluded and not waiting on an owner decision.
        $moving = @($s.Databases | Where-Object { (Test-True (Get-Prop $_ 'InScope')) -and
                                                  (Get-Prop $_ 'MigrationMethod') -notin 'Exclude', 'Owner decision' })
        $uatNeeded = @($moving | Where-Object { Test-True (Get-Prop $_ 'UATRequired') })
        $uatDone   = @($uatNeeded | Where-Object { Test-True (Get-Prop $_ 'UATCompleted') })
        $planDone  = @($moving | Where-Object { [string](Get-Prop $_ 'CurrentStatus') -match '(?i)complete|migrated|cut ?over|done' })

        # Where the server is on the way across. Derived from recorded facts, not typed in by hand.
        $stage = 1
        if ($target) { $stage = 2 }
        if ($state -and $state.State -eq 'Configured') { $stage = 3 }
        if ($target -and $uatNeeded.Count -gt 0 -and $uatDone.Count -eq $uatNeeded.Count) { $stage = 4 }
        if ($state -and $state.State -eq 'Configured' -and
            @($state.Rows | Where-Object { $_.health -ne 'RECOVERED' }).Count -eq 0) { $stage = 5 }
        if ($moving.Count -gt 0 -and $planDone.Count -eq $moving.Count) { $stage = 5 }
        if ($s.Readiness -and ([string]$s.Readiness) -match '(?i)complete|migrated|cut ?over|done') { $stage = 5 }

        $dataGB = 0.0; $logGB = 0.0; $dataUsedGB = 0.0; $usedKnown = 0; $dataGrownGB = 0.0; $g = Get-GrowthFactor
        foreach ($d in $moving) {
            $alloc = [double](0 + (Get-Prop $d 'DataSizeGB'))
            $dataGB += $alloc; $logGB += [double](0 + (Get-Prop $d 'LogSizeGB'))
            # Growth lands in the data actually stored; empty space in the file absorbs it first.
            $used = Get-Prop $d 'DataUsedGB'
            if ($null -ne $used) { $usedKnown++; $dataUsedGB += [double]$used } else { $used = $alloc }
            $dataGrownGB += [math]::Max($alloc, [double]$used * $g)
        }
        $gb = $dataGB + $logGB
        # In scope but waiting on an owner decision: not counted, but shown so the server team can allow for it.
        $undecidedGB = 0.0
        foreach ($d in @($s.Databases | Where-Object { (Test-True (Get-Prop $_ 'InScope')) -and (Get-Prop $_ 'MigrationMethod') -eq 'Owner decision' })) {
            $undecidedGB += [double](0 + (Get-Prop $d 'DataSizeGB')) + [double](0 + (Get-Prop $d 'LogSizeGB'))
        }
        $downtime = 0; foreach ($d in $moving) { $downtime += [int](0 + (Get-Prop $d 'EstimatedDowntimeMinutes')) }

        [pscustomobject]@{
            Id = "srv-$n"; Name = $s.ServerName; Wave = $waveInfo[0]; WaveSort = $waveInfo[1]; Target = $target
            Stage = $stage; Src = $s; State = $state
            Ls = Get-ServerLogShipSummary -Target $target -State $state -Now $now
            Moving = $moving.Count; UatNeeded = $uatNeeded.Count; UatDone = $uatDone.Count
            MovingGB = $gb; Downtime = $downtime
            DataGB = $dataGB; LogGB = $logGB; DataUsedGB = $dataUsedGB; UsedKnown = $usedKnown; DataGrownGB = $dataGrownGB; UndecidedGB = $undecidedGB; HasDbInventory = (@($s.Databases).Count -gt 0)
        }
    }
    $model = @($model)

    # ---- headline tally ----------------------------------------------------
    $total     = $model.Count
    $blocked   = @($model | Where-Object { (Get-ReadinessClass $_.Src.Readiness) -eq 'bad' }).Count
    $ready     = @($model | Where-Object { (Get-ReadinessClass $_.Src.Readiness) -in 'good', 'warn' }).Count
    $shipping  = @($model | Where-Object { $_.Stage -eq 3 }).Count
    $dbTotal   = 0; $dbOk = 0; $dbAttn = 0
    foreach ($m in $model) { $dbTotal += $m.Ls.Total; $dbOk += $m.Ls.Ok; $dbAttn += $m.Ls.Attention }

    $tally = @(
        @('In scope', "$total"), @('Blocked', "$blocked"), @('Ready', "$ready"),
        @('Servers sync', "$shipping"), @('DBs sync', "$dbOk/$dbTotal"), @('Needs attention', "$dbAttn")
    )
    $lede = ($tally | ForEach-Object { "<li><span>$($_[0]):</span><b>$($_[1])</b></li>" }) -join ''
    $liveSlot = ''; if ($Live) { $liveSlot = "`n  <div class=`"live`" id=`"live`" aria-live=`"polite`"></div>" }

    [void]$sb.Append((Get-DeviationViewRadios) + "`n")
    [void]$sb.Append(@"
<div class="hull"><div class="in">
  <h1>$(Format-Html $Title)</h1>
  <ul class="tally">$lede</ul>
  <p class="stamp">Generated $(Format-When $now). Readiness from $(Format-Html $Data.ReadinessSource).</p>$liveSlot
</div></div>
<div class="wrap">
<div class="notice" id="old"></div>
"@)

    foreach ($note in $Data.Notices) { [void]$sb.Append("<div class=`"notice`">$(Format-Html $note)</div>`n") }

    # ---- the board -------------------------------------------------------
    [void]$sb.Append("<section class=`"board`" aria-label=`"Servers by stage`">`n")
    for ($i = 1; $i -le $stageCount; $i++) {
        # Target assigned lists every server that has a target, including those already further along.
        $here = @($model | Where-Object { $_.Stage -eq $i -or ($i -eq 2 -and $_.Target) } | Sort-Object Name)
        [void]$sb.Append("<div class=`"berth`"><h2>$(Format-Html $stageNames[$i - 1]) <span>$($here.Count)</span></h2>")
        if ($here.Count -eq 0) { [void]$sb.Append('<p class="none">None yet.</p>') }
        else {
            [void]$sb.Append('<div class="chips">')
            foreach ($m in $here) {
                $tip = $m.Src.Readiness; if (-not $tip) { $tip = 'Not assessed' }
                if ($m.Src.Description) { $tip = "$($m.Src.Description). $tip" }
                $to = ''; if ($i -ge 2 -and $m.Target) { $to = "<span class=`"to`">&rarr; $(Format-Html $m.Target)</span>" }
                [void]$sb.Append("<label class=`"chip jumpto $(Get-ReadinessClass $m.Src.Readiness)`" for=`"jump-$($m.Id)`" title=`"$(Format-Html $tip)`">$(Format-Html $m.Name)$to</label>")
            }
            [void]$sb.Append('</div>')
        }
        [void]$sb.Append("</div>`n")
    }
    [void]$sb.Append("</section>`n")
    [void]$sb.Append("<p class=`"key`"><span>Edge colour shows readiness:</span>$(Get-Mark 'bad' 'Blocked')$(Get-Mark 'warn' 'Ready with actions')$(Get-Mark 'good' 'Ready')$(Get-Mark 'neutral' 'Not assessed')</p>`n")

    # ---- project-wide blockers and decisions, and wave order conflicts ----
    $proj = @($Data.ProjectItems)
    $conf = @($Data.WaveConflicts)
    if ($proj.Count -gt 0 -or $conf.Count -gt 0) {
        $count = Get-Plural ($proj.Count + $conf.Count) 'item' 'items'
        [void]$sb.Append("<section class=`"log`"><h2>Project-wide<small>$count</small></h2><div class=`"sheet scroll`"><table><thead><tr><th>Item</th><th>Type</th><th>Owner</th><th>Due</th></tr></thead><tbody>")
        foreach ($c in $conf) {
            [void]$sb.Append("<tr class=`"blocking`"><td>$(Get-Mark 'bad' 'Wave order conflict') $(Format-Html "$($c.Caller) (wave $($c.CallerWave)) and $($c.Target) (wave $($c.TargetWave)): $($c.RequiredOrder).") <span class=`"small`">$(Format-Html $c.OrderingRule)</span></td><td>Ordering</td><td></td><td></td></tr>")
        }
        foreach ($p in ($proj | Sort-Object @{ Expression = { -[int](Test-True $_.Blocking) } }, Category)) {
            $isBlock = Test-True $p.Blocking
            $cls = ''; if ($isBlock) { $cls = ' class="blocking"' }
            $lead = ''; if ($isBlock) { $lead = (Get-Mark 'bad' 'Blocking') + ' ' }
            $due = Format-Day (Get-Prop $p 'DueDate'); $dueCls = 'nowrap'; if (Test-True (Get-Prop $p 'Overdue')) { $dueCls = 'nowrap late'; $due += ' overdue' }
            $owner = Get-Prop $p 'Owner'; $ownerHtml = Format-Html $owner; if (-not $owner) { $ownerHtml = '<span class="quiet">Unowned</span>' }
            $ah = Get-ActionHtml $p $p.Description
            [void]$sb.Append("<tr$($ah.RowId)$cls><td>$lead$($ah.Html)</td><td>$(Format-Html $p.Category)</td><td>$ownerHtml</td><td class=`"$dueCls`">$(Format-Html $due)</td></tr>")
        }
        [void]$sb.Append("</tbody></table></div></section>`n")
    }

    # ---- deviations log: findings to carry into the real migration plan ----
    $devAll = @($Data.Deviations)
    if ($devAll.Count -gt 0) {
        $devOpen = @($devAll | Where-Object { (Get-DeviationRank $_.Status) -le 1 } | Sort-Object @{ Expression = { Get-DeviationRank $_.Status } }, DeviationKey)
        $devRest = @($devAll | Where-Object { (Get-DeviationRank $_.Status) -gt 1 } | Sort-Object @{ Expression = { Get-DeviationRank $_.Status } }, DeviationKey)
        $byStatus = $devAll | Group-Object Status | Sort-Object @{ Expression = { Get-DeviationRank $_.Name } }
        $sumItems = ($byStatus | ForEach-Object { "<li>$(Get-Mark (Get-DeviationClass $_.Name) "$($_.Name) $($_.Count)")</li>" }) -join ''
        [void]$sb.Append((Get-JumpRadio 'deviations' 'Deviations log'))
        [void]$sb.Append("<section class=`"log`" id=`"deviations`"><h2>Deviations log<small>$(Get-Plural $devAll.Count 'finding' 'findings'), $($devOpen.Count) open</small></h2>")
        [void]$sb.Append("<p class=`"lede`">Things that behaved differently from the plan during rehearsals, kept for the real migration plan. Open items need an action or a test; settled ones are kept as the record.</p>")
        [void]$sb.Append("<div class=`"devbar`"><ul class=`"devsum`">$sumItems</ul>$(Get-DeviationViewControl)</div>")
        $head = '<thead><tr><th>#</th><th>Server</th><th>Finding</th><th>Action for the real plan</th><th>Status</th></tr></thead>'
        [void]$sb.Append("<div class=`"sheet scroll`">")
        [void]$sb.Append("<table class=`"$(Get-DeviationTableClass $devAll)`">$head<tbody>")
        foreach ($d in @($devOpen) + @($devRest)) { [void]$sb.Append((Format-DeviationRow $d -WithServer)) }
        [void]$sb.Append('</tbody></table>' + (Get-DeviationNone))
        [void]$sb.Append("</div></section>`n")
    }

    # ---- storage to provision on the new servers ---------------------------
    $storage = @(Get-StorageRows $model)
    $known = @($storage | Where-Object { $_.Inventoried })
    $script:StorageRows = @()
    if ($known.Count -gt 0) {
        $script:StorageRows = $storage
        $sum = @{ DA = 0.0; DU = 0.0; LA = 0.0; H1 = 0; L1 = 0; H3 = 0; L3 = 0; Und = 0.0; Known = 0; Moving = 0 }
        foreach ($r in $known) {
            $sum.DA += $r.DataAllocatedGB; $sum.LA += $r.LogAllocatedGB; if ($null -ne $r.DataUsedGB) { $sum.DU += $r.DataUsedGB }
            $sum.H1 += $r.H_MigrateNowGB; $sum.L1 += $r.L_MigrateNowGB; $sum.H3 += $r.H_ThreeYearGB; $sum.L3 += $r.L_ThreeYearGB
            $sum.Und += $r.UndecidedGB; $sum.Moving += $r.DatabasesMoving
        }
        foreach ($m in $model) { if ($m.HasDbInventory) { $sum.Known += $m.UsedKnown } }
        $g = Get-GrowthFactor
        $missing = $storage.Count - $known.Count
        $sizedWord = Get-Plural $known.Count 'server' 'servers'
        $free = $StorageFreePct.ToString('0.#'); $grow = $StorageGrowthPct.ToString('0.#')
        [void]$sb.Append("<section class=`"log`" id=`"storage`"><h2>Storage for new servers<small>H: data and L: log, $sizedWord sized</small></h2>")
        [void]$sb.Append("<p class=`"lede`"><b>Migrate now</b> is the allocated size of the data and log files of the databases that will move, plus $free% free space. " +
            "It uses allocated size, not used, because a restore creates every file at its allocated size; files can only be shrunk after they are restored. " +
            "<b>3-year growth</b> adds $grow% a year, compounded over $(Get-Plural $StorageYears 'year' 'years') (x $($g.ToString('0.000'))). " +
            "For data, the growth is applied to the space used in each database, and the allocated size is kept when that is larger, because empty space in a file absorbs growth first. " +
            "For logs, it is applied to the allocated size. Both keep $free% free. Each drive is rounded up to $StorageRoundGB GB. System databases and tempdb are not included.</p>")
        [void]$sb.Append('<div class="sheet scroll"><table><thead><tr><th>Server</th><th>Wave</th><th>New server</th><th class="num">Databases</th><th class="num">Data allocated, GB</th><th class="num">Data used, GB</th><th class="num">Log allocated, GB</th><th class="ask">H: now, GB</th><th class="ask">L: now, GB</th><th class="ask">H: 3-year, GB</th><th class="ask">L: 3-year, GB</th></tr></thead><tbody>')
        $byName = @{}; foreach ($m in $model) { $byName[[string]$m.Name] = $m }
        foreach ($r in $storage) {
            $m = $byName[[string]$r.ServerName]
            $sub = ''
            if ($r.UndecidedGB -gt 0) { $sub = "<span class=`"sub`">+$(Format-GB $r.UndecidedGB) GB awaiting an owner decision, not counted</span>" }
            $dsc = ''; if ($m.Src.Description) { $dsc = "<span class=`"sub`">$(Format-Html $m.Src.Description)</span>" }
            $name = "<label class=`"jumpto`" for=`"jump-$($m.Id)`"><b>$(Format-Html $r.ServerName)</b></label>$dsc$sub"
            $target = Format-Html $r.NewServer; if (-not $r.NewServer) { $target = '<span class="quiet">Not assigned</span>' }
            if ($r.Inventoried) {
                $usedHtml = '<span class="quiet">Not collected</span>'
                if ($null -ne $r.DataUsedGB) {
                    $usedHtml = Format-GB $r.DataUsedGB
                    if ($m.UsedKnown -lt $m.Moving) { $usedHtml += "<span class=`"sub`">$($m.UsedKnown) of $($m.Moving) databases</span>" }
                }
                [void]$sb.Append("<tr><td>$name</td><td class=`"nowrap`">$(Format-Html $r.Wave)</td><td>$target</td><td class=`"num`">$($r.DatabasesMoving)</td>" +
                    "<td class=`"num`">$(Format-GB $r.DataAllocatedGB)</td><td class=`"num`">$usedHtml</td><td class=`"num`">$(Format-GB $r.LogAllocatedGB)</td>" +
                    "<td class=`"ask`">$($r.H_MigrateNowGB.ToString('N0'))</td><td class=`"ask`">$($r.L_MigrateNowGB.ToString('N0'))</td>" +
                    "<td class=`"ask`">$($r.H_ThreeYearGB.ToString('N0'))</td><td class=`"ask`">$($r.L_ThreeYearGB.ToString('N0'))</td></tr>")
            } else {
                [void]$sb.Append("<tr><td>$name</td><td class=`"nowrap`">$(Format-Html $r.Wave)</td><td>$target</td><td colspan=`"8`" class=`"quiet`">No database inventory yet: collect it before sizing.</td></tr>")
            }
        }
        $undNote = ''; if ($sum.Und -gt 0) { $undNote = "<span class=`"sub`">+$(Format-GB $sum.Und) GB awaiting owner decisions</span>" }
        $usedTot = '<span class="quiet">Not collected</span>'; if ($sum.Known -gt 0) { $usedTot = Format-GB $sum.DU }
        [void]$sb.Append("</tbody><tfoot><tr><td colspan=`"3`">Total, $sizedWord$undNote</td><td class=`"num`">$($sum.Moving)</td><td class=`"num`">$(Format-GB $sum.DA)</td><td class=`"num`">$usedTot</td><td class=`"num`">$(Format-GB $sum.LA)</td>" +
            "<td class=`"ask`">$($sum.H1.ToString('N0'))</td><td class=`"ask`">$($sum.L1.ToString('N0'))</td><td class=`"ask`">$($sum.H3.ToString('N0'))</td><td class=`"ask`">$($sum.L3.ToString('N0'))</td></tr></tfoot></table></div>")
        $notes = New-Object System.Collections.Generic.List[string]
        if ($sum.Known -lt $sum.Moving) {
            $notes.Add("Space used is known for $($sum.Known) of $($sum.Moving) databases. Where it is not known, the 3-year data figure grows the allocated size instead, which overstates it when files have empty space. Run Update-InventorySpaceUsed.ps1 to collect it.")
        }
        if ($missing -gt 0) { $notes.Add("$(Get-Plural $missing 'server has' 'servers have') no database inventory and $(if ($missing -eq 1) { 'is' } else { 'are' }) not in the total.") }
        foreach ($t in $notes) { [void]$sb.Append("<p class=`"small`">$(Format-Html $t)</p>") }
        $csv = (@($storage | ConvertTo-Csv -NoTypeInformation) -join "`r`n") + "`r`n"
        [void]$sb.Append("<a class=`"dl`" download=`"migration-storage.csv`" href=`"data:text/csv;charset=utf-8,$([uri]::EscapeDataString($csv))`">Download as CSV for the server team</a>")
        [void]$sb.Append("</section>`n")
    }

    # ---- shrink candidates: unused space in data and log files ---------------
    # For deciding only: the page lists the space; it does not shrink anything.
    $cand = New-Object System.Collections.Generic.List[object]
    $usedSeen = 0; $oldest = $null
    foreach ($m in $model) {
        foreach ($d in @($m.Src.Databases | Where-Object { (Test-True (Get-Prop $_ 'InScope')) -and (Get-Prop $_ 'MigrationMethod') -notin 'Exclude', 'Owner decision' })) {
            $da = [double](0 + (Get-Prop $d 'DataSizeGB')); $la = [double](0 + (Get-Prop $d 'LogSizeGB'))
            $du = Get-Prop $d 'DataUsedGB'; $lu = Get-Prop $d 'LogUsedGB'
            if ($null -eq $du -and $null -eq $lu) { continue }
            $usedSeen++
            $at = Get-Prop $d 'SpaceUsedCollectedAt'; if ($at -and (-not $oldest -or [datetime]$at -lt $oldest)) { $oldest = [datetime]$at }
            $df = $null; $lf = $null; $dHit = $false; $lHit = $false
            if ($null -ne $du -and $da -gt 0) { $df = [math]::Max(0, $da - [double]$du); $dHit = ($df -ge $ShrinkMinFreeGB -and $df / $da * 100 -ge $ShrinkMinFreePct) }
            if ($null -ne $lu -and $la -gt 0) { $lf = [math]::Max(0, $la - [double]$lu); $lHit = ($lf -ge $ShrinkMinFreeGB -and $lf / $la * 100 -ge $ShrinkMinFreePct) }
            if ($dHit -or $lHit) {
                $cand.Add([pscustomobject]@{ Server = $m.Name; ServerId = $m.Id; Database = Get-Prop $d 'DatabaseName'; Recovery = Get-Prop $d 'RecoveryModel'
                    DataAlloc = $da; DataUsed = $du; DataFree = $df; DataHit = $dHit; LogAlloc = $la; LogUsed = $lu; LogFree = $lf; LogHit = $lHit
                    Reclaim = $(if ($dHit) { $df } else { 0 }) + $(if ($lHit) { $lf } else { 0 }) })
            }
        }
    }
    if ($usedSeen -gt 0) {
        $sumReclaim = 0.0; $sumH = 0.0; $sumL = 0.0
        foreach ($c in $cand) { $sumReclaim += $c.Reclaim; if ($c.DataHit) { $sumH += $c.DataFree }; if ($c.LogHit) { $sumL += $c.LogFree } }
        $asOf = ''; if ($oldest) { $asOf = " Space used read $(Format-When $oldest) or later." }
        [void]$sb.Append("<section class=`"log`" id=`"shrink`"><h2>Shrink candidates<small>$(Get-Plural $cand.Count 'database' 'databases'), $(Format-GB $sumReclaim) GB unused</small></h2>")
        [void]$sb.Append("<p class=`"lede`">Databases that will move with at least <b>$(Format-GB $ShrinkMinFreeGB) GB</b> and <b>$($ShrinkMinFreePct.ToString('0.#'))%</b> of a data or log allocation unused. " +
            "This list is for deciding which files to shrink before migration. Nothing here changes a server. " +
            "Unused data is allocated minus pages in use. Unused log is a point-in-time reading: it is highest just after a log backup, so a log that grows back every night is not a real saving.$(Format-Html $asOf)</p>")
        if ($cand.Count -gt 0) {
            [void]$sb.Append('<div class="sheet scroll"><table><thead><tr><th>Server</th><th>Database</th><th>Recovery</th><th class="num">Data allocated, GB</th><th class="num">Data used, GB</th><th class="ask">Data unused, GB</th><th class="num">Log allocated, GB</th><th class="num">Log used, GB</th><th class="ask">Log unused, GB</th></tr></thead><tbody>')
            foreach ($c in ($cand | Sort-Object @{ Expression = { $_.Reclaim }; Descending = $true }, Server, Database)) {
                $dfHtml = ''; if ($null -ne $c.DataFree) { $dfHtml = "$(Format-GB $c.DataFree) <span class=`"small`">$([math]::Round($c.DataFree / $c.DataAlloc * 100))%</span>"; if (-not $c.DataHit) { $dfHtml = "<span class=`"quiet`">$dfHtml</span>" } }
                $lfHtml = ''; if ($null -ne $c.LogFree)  { $lfHtml = "$(Format-GB $c.LogFree) <span class=`"small`">$([math]::Round($c.LogFree / $c.LogAlloc * 100))%</span>";  if (-not $c.LogHit)  { $lfHtml = "<span class=`"quiet`">$lfHtml</span>" } }
                [void]$sb.Append("<tr><td class=`"nowrap`"><label class=`"jumpto`" for=`"jump-$($c.ServerId)`">$(Format-Html $c.Server)</label></td><td class=`"nowrap`"><b>$(Format-Html $c.Database)</b></td><td>$(Format-Html $c.Recovery)</td>" +
                    "<td class=`"num`">$(Format-GB $c.DataAlloc)</td><td class=`"num`">$(Format-GB $c.DataUsed)</td><td class=`"ask`">$dfHtml</td>" +
                    "<td class=`"num`">$(Format-GB $c.LogAlloc)</td><td class=`"num`">$(Format-GB $c.LogUsed)</td><td class=`"ask`">$lfHtml</td></tr>")
            }
            [void]$sb.Append("</tbody><tfoot><tr><td colspan=`"5`">Total that meets the threshold</td><td class=`"ask`">$(Format-GB $sumH)</td><td colspan=`"2`"></td><td class=`"ask`">$(Format-GB $sumL)</td></tr></tfoot></table></div>")
            [void]$sb.Append("<p class=`"small`">Greyed figures are below the threshold and are shown for context only. Shrinking data files fragments indexes, so plan an index rebuild or reorganize afterwards.</p>")
        }
        else { [void]$sb.Append("<p class=`"quiet`">No database meets the threshold.</p>") }
        [void]$sb.Append("</section>`n")
    }

    [void]$sb.Append(@"
<div class="tools">
  <input id="q" class="jsonly" type="search" placeholder="Filter by server, status, owner or database" aria-label="Filter servers">
  <button type="button" id="open" class="jsonly">Expand all</button>
  <button type="button" id="shut" class="jsonly">Collapse all</button>
  <p class="nojsonly">Click a server to open it. To find a server, database or owner, press Ctrl+F: a closed server opens when the match is inside it.</p>
</div>
"@)

    # ---- one sheet per wave ----------------------------------------------
    foreach ($group in ($model | Group-Object WaveSort | Sort-Object Name)) {
        $first = $group.Group[0]
        $countWord = Get-Plural $group.Count 'server' 'servers'
        $cutovers = @($group.Group | ForEach-Object { $_.Src.PlannedCutover } | Where-Object { $_ } | Sort-Object)
        if ($cutovers.Count -gt 0) {
            $a = Format-Day $cutovers[0]; $b = Format-Day $cutovers[-1]
            if ($a -eq $b) { $countWord += ", cutover $a" } else { $countWord += ", cutovers $a to $b" }
        }
        [void]$sb.Append("<section class=`"wave`"><h2>$(Format-Html $first.Wave)<small>$(Format-Html $countWord)</small></h2>`n<div class=`"sheet`">`n")
        [void]$sb.Append("<div class=`"cols`" aria-hidden=`"true`"><div>Server</div><div>Stage</div><div>Readiness</div><div>Log shipping</div><div class=`"age`" style=`"font-size:inherit;font-weight:inherit`">Data age</div></div>`n")

        foreach ($m in ($group.Group | Sort-Object Name)) {
            $s = $m.Src
            $verFrom = $s.SourceVersion
            $verTo   = Format-TargetVersion $s.TargetVersion
            if (-not $verTo -and $m.State -and $m.State.Version) { $verTo = "build $($m.State.Version)" }
            $sub = 'No target assigned'
            if ($m.Target) { $sub = "to $($m.Target)" }
            if ($verFrom -and $verTo -and $m.Target) { $sub = "SQL $verFrom to $($m.Target), SQL $verTo" }
            elseif ($verFrom -and $m.Target) { $sub = "SQL $verFrom $sub" }
            elseif ($verFrom)                { $sub = "SQL $verFrom. $sub" }
            if ($s.PlannedCutover) { $sub += ". Cutover $(Format-Day $s.PlannedCutover)" }

            $descHtml = ''; if ($s.Description) { $descHtml = "<span class=`"what`">$(Format-Html $s.Description)</span>" }
            $statusText = $s.Readiness; if (-not $statusText) { $statusText = 'Not assessed' }
            $rdBits = New-Object System.Collections.Generic.List[string]
            if ($null -ne $s.OpenBlocking) { $rdBits.Add("$($s.OpenBlocking) blocking") }
            if ($null -ne $s.OpenItems)    { $rdBits.Add("$($s.OpenItems) open") }
            if ($null -ne $s.Overdue -and [int]$s.Overdue -gt 0) { $rdBits.Add("$($s.Overdue) overdue") }
            $rdSub = $rdBits -join ', '

            # Age column: log-shipped databases first; nightly-full databases on a line of their own.
            $ageHtml = ''
            if ($null -ne $m.Ls.MaxAge) {
                $ageHtml = "<span title=`"Oldest log-shipped database`">$(Format-Html (Format-Age $m.Ls.MaxAge))</span>"
                if ($null -ne $m.Ls.FullMaxAge) { $ageHtml += "<span class=`"sub`">nightly fulls $(Format-Html (Format-Age $m.Ls.FullMaxAge))</span>" }
            }
            elseif ($null -ne $m.Ls.FullMaxAge) {
                $ageHtml = "$(Format-Html (Format-Age $m.Ls.FullMaxAge))<span class=`"sub`">nightly full</span>"
            }
            $track = ''
            for ($i = 1; $i -le $stageCount; $i++) { if ($i -le $m.Stage) { $track += '<i class="on"></i>' } else { $track += '<i></i>' } }
            $words = @($m.Name, $s.Description, $m.Target, $s.Readiness, $m.Wave, $m.Ls.Label, $stageNames[$m.Stage - 1]) +
                     @($s.Actions | ForEach-Object { $_.Owner; $_.DatabaseName }) +
                     @($s.Databases | ForEach-Object { Get-Prop $_ 'DatabaseName' })
            if ($m.State) { $words += @($m.State.Rows | ForEach-Object { $_.database_name }) }
            $search = (@($words | Where-Object { $_ } | Sort-Object -Unique) -join ' ')

            [void]$sb.Append(@"
$(Get-JumpRadio $m.Id $m.Name)<details class="srv" id="$($m.Id)" data-s="$(Format-Html $search.ToLowerInvariant())">
<summary>
  <div><span class="name">$(Format-Html $m.Name)</span>$descHtml<span class="sub">$(Format-Html $sub)</span></div>
  <div><div class="track" aria-hidden="true">$track</div><span class="sub">$(Format-Html $stageNames[$m.Stage - 1])</span></div>
  <div>$(Get-Mark (Get-ReadinessClass $s.Readiness) $statusText)<span class="sub">$(Format-Html $rdSub)</span></div>
  <div>$(Get-Mark $m.Ls.Class $m.Ls.Label)<span class="sub">$(Format-Html $m.Ls.Detail)</span></div>
  <div class="age">$ageHtml</div>
</summary>
<div class="body"><span class="goto" id="go-$($m.Id)"></span>
"@)
            # --- open items and blockers ---
            $acts = @($s.Actions)
            [void]$sb.Append("<h3>Open items and blockers</h3>`n")
            if ($acts.Count -gt 0) {
                [void]$sb.Append('<div class="scroll"><table><thead><tr><th>Item</th><th>Type</th><th>Owner</th><th>Due</th></tr></thead><tbody>')
                $sorted = $acts | Sort-Object @{ Expression = { -[int]$_.Blocking } }, @{ Expression = { -[int]$_.Overdue } }, Category, DatabaseName
                foreach ($a in $sorted) {
                    $cls = ''; $lead = ''
                    if ($a.Blocking) { $cls = ' class="blocking"'; $lead = (Get-Mark 'bad' 'Blocking') + ' ' }
                    $text = $a.Description; if ($a.DatabaseName) { $text = "$($a.DatabaseName): $text" }
                    $due = Format-Day $a.DueDate; $dueCls = 'nowrap'; if ($a.Overdue) { $dueCls = 'nowrap late'; $due += ' overdue' }
                    $ownerHtml = Format-Html $a.Owner
                    if (-not $a.Owner -and $a.Category -ne 'Note') { $ownerHtml = '<span class="quiet">Unowned</span>' }
                    $ah = Get-ActionHtml $a $text
                    [void]$sb.Append("<tr$($ah.RowId)$cls><td>$lead$($ah.Html)</td><td>$(Format-Html $a.Category)</td><td>$ownerHtml</td><td class=`"$dueCls`">$(Format-Html $due)</td></tr>")
                }
                [void]$sb.Append("</tbody></table></div>`n")
                if ($null -ne $s.ClosedLast7Days -and [int]$s.ClosedLast7Days -gt 0) {
                    [void]$sb.Append("<p class=`"small`">$(Get-Plural ([int]$s.ClosedLast7Days) 'item' 'items') closed in the last 7 days.</p>`n")
                }
            } else { [void]$sb.Append("<p class=`"quiet`">None recorded.</p>`n") }

            # --- facts ---
            $facts = New-Object System.Collections.Generic.List[string]
            if ($s.PlannedCutover)  { $facts.Add("Planned cutover <b>$(Format-Day $s.PlannedCutover)</b>") }
            if ($s.CutoverApproach) { $facts.Add("Cutover approach <b>$(Format-Html $s.CutoverApproach)</b>") }
            if (@($s.Databases).Count -gt 0) {
                $facts.Add("Databases moving <b>$($m.Moving) of $(@($s.Databases).Count)</b>, <b>$(Format-GB $m.MovingGB) GB</b>")
                if ($m.DataGB -gt 0) {
                    $u = ''; if ($m.UsedKnown -gt 0) { $u = ", $(Format-GB $m.DataUsedGB) GB used" }
                    $facts.Add("Data (H:) <b>$(Format-GB $m.DataGB) GB</b> allocated$u; provision <b>$((Get-DriveGB $m.DataGB).ToString('N0')) GB</b> now, <b>$((Get-DriveGB $m.DataGrownGB).ToString('N0')) GB</b> for 3-year growth")
                }
                if ($m.LogGB -gt 0)  { $facts.Add("Log (L:) <b>$(Format-GB $m.LogGB) GB</b> allocated; provision <b>$((Get-DriveGB $m.LogGB).ToString('N0')) GB</b> now, <b>$((Get-DriveGB ($m.LogGB * (Get-GrowthFactor))).ToString('N0')) GB</b> for 3-year growth") }
                if ($m.Downtime -gt 0) { $facts.Add("Estimated downtime, one at a time <b>$(Format-Age $m.Downtime)</b>") }
                if ($m.UatNeeded -gt 0) { $facts.Add("UAT signed off <b>$($m.UatDone) of $($m.UatNeeded)</b>") }
            }
            elseif ($s.UatRequiredFlag) { $facts.Add('UAT required <b>Yes</b>') }
            if ($s.Tls)             { $facts.Add("TLS 1.2 capable <b>$(Format-Html $s.Tls)</b>") }
            if ($s.OsCaption)       { $facts.Add("OS <b>$(Format-Html $s.OsCaption)</b>") }
            if ($s.LastAssessment)  { $facts.Add("Last assessment <b>$(Format-Day $s.LastAssessment)</b>") }
            if ($s.LastInventory)   {
                $inv = Format-When $s.LastInventory
                if ($s.CollectionStatus -and $s.CollectionStatus -notmatch '(?i)^(success|succeeded|completed?|ok)$') { $inv += ", $($s.CollectionStatus)" }
                $facts.Add("Inventory collected <b>$(Format-Html $inv)</b>")
            }
            if ($m.State -and $m.State.Version) { $facts.Add("Target build <b>$(Format-Html $m.State.Version)</b>") }
            if ($facts.Count -gt 0) { [void]$sb.Append("<h3>Details</h3><div class=`"facts`"><span>" + ($facts -join '</span><span>') + "</span></div>`n") }

            # --- cutover ordering ---
            $ord = @($s.Ordering)
            if ($ord.Count -gt 0) {
                [void]$sb.Append('<h3>Cutover order with linked servers</h3><div class="scroll"><table><thead><tr><th>Link</th><th>Required order</th><th>Why</th></tr></thead><tbody>')
                foreach ($o in $ord) {
                    $req = Format-Html $o.RequiredOrder
                    if (Test-True $o.WaveViolation) { $req = (Get-Mark 'bad' 'Wave conflict') + ' ' + $req }
                    [void]$sb.Append("<tr><td class=`"nowrap`">$(Format-Html "$($o.Caller) to $($o.Target)")<span class=`"sub`">$(Format-Html $o.LinkName)</span></td><td>$req</td><td>$(Format-Html $o.OrderingRule)</td></tr>")
                }
                [void]$sb.Append("</tbody></table></div>`n")
            }

            # --- deviations recorded against this server ---
            $myDev = @(@($s.Deviations) | Sort-Object @{ Expression = { Get-DeviationRank $_.Status } }, DeviationKey)
            if ($myDev.Count -gt 0) {
                $openN = @($myDev | Where-Object { (Get-DeviationRank $_.Status) -le 1 }).Count
                [void]$sb.Append("<h3 class=`"devh`">Deviations <span class=`"small`">$(Get-Plural $myDev.Count 'finding' 'findings'), $openN open. <label class=`"jumpto`" for=`"jump-deviations`">Whole log</label></span>$(Get-DeviationViewControl)</h3>")
                [void]$sb.Append("<div class=`"scroll`"><table class=`"$(Get-DeviationTableClass $myDev)`">" + '<thead><tr><th>#</th><th>Finding</th><th>Action for the real plan</th><th>Status</th></tr></thead><tbody>')
                foreach ($d in $myDev) { [void]$sb.Append((Format-DeviationRow $d)) }
                [void]$sb.Append("</tbody></table>$(Get-DeviationNone)</div>`n")
            }

            # --- log shipping job line ---
            [void]$sb.Append("<h3>Databases</h3>`n")
            $lsRows = @{}
            if ($m.State -and $m.State.State -eq 'Configured') {
                $firstRow = @($m.State.Rows)[0]
                $jobBits = New-Object System.Collections.Generic.List[string]
                if ($null -ne $firstRow.job_enabled) { if ($firstRow.job_enabled) { $jobBits.Add('Restore job <b>enabled</b>') } else { $jobBits.Add('Restore job <b>disabled</b>') } }
                else { $jobBits.Add('Restore job <b>not found</b>') }
                if ($firstRow.job_last_run) { $jobBits.Add("Last run <b>$(Format-When $firstRow.job_last_run)</b>, $(Format-Html ([string]$firstRow.job_last_outcome).ToLowerInvariant())") }
                $jobBits.Add("Status captured <b>$(Format-When $firstRow.captured_at)</b>")
                [void]$sb.Append("<div class=`"facts`"><span>" + ($jobBits -join '</span><span>') + "</span></div>`n")
                foreach ($r in $m.State.Rows) { $lsRows[[string]$r.database_name] = $r }
            }
            elseif ($m.Target) {
                $text = $m.Ls.Label; if ($m.Ls.Detail) { $text = "$($m.Ls.Label). $($m.Ls.Detail)" }
                [void]$sb.Append("<p class=`"quiet`">Log shipping: $(Format-Html $text)</p>`n")
            }

            # --- one row per database: the plan from the inventory beside the live log shipping state ---
            $dbRows = New-Object System.Collections.Generic.List[object]
            $seen = @{}
            foreach ($d in @($s.Databases)) {
                $dn = [string](Get-Prop $d 'DatabaseName'); $seen[$dn] = $true
                $ls = $null; if ($lsRows.ContainsKey($dn)) { $ls = $lsRows[$dn] }
                $dbRows.Add([pscustomobject]@{ Name = $dn; Plan = $d; Ls = $ls })
            }
            foreach ($k in $lsRows.Keys) { if (-not $seen.ContainsKey($k)) { $dbRows.Add([pscustomobject]@{ Name = $k; Plan = $null; Ls = $lsRows[$k] }) } }

            if ($dbRows.Count -gt 0) {
                [void]$sb.Append('<div class="scroll"><table><thead><tr><th>Database</th><th>Method</th><th>Plan status</th><th class="num">GB</th><th class="num">Compat</th><th>UAT</th><th>Log shipping</th><th class="num">Age</th><th class="num">Waiting</th><th>Notes</th></tr></thead><tbody>')
                foreach ($row in ($dbRows | Sort-Object @{ Expression = { if ($_.Ls) { 0 } else { 1 } } }, Name)) {
                    $p = $row.Plan; $l = $row.Ls
                    $method = Get-Prop $p 'MigrationMethod'
                    if ($p -and -not (Test-True (Get-Prop $p 'InScope')) -and -not $method) { $method = 'Exclude' }
                    if ($p -and -not $method) { $method = 'No plan yet' }
                    $planStatus = Get-Prop $p 'CurrentStatus'
                    $planHtml = ''; if ($planStatus) { $planHtml = Get-Mark (Get-PlanClass $planStatus) $planStatus }
                    $size = $null
                    if ($p) { $size = [double](0 + (Get-Prop $p 'DataSizeGB')) + [double](0 + (Get-Prop $p 'LogSizeGB')) }
                    $uat = ''
                    if ($p -and (Test-True (Get-Prop $p 'UATRequired'))) { if (Test-True (Get-Prop $p 'UATCompleted')) { $uat = 'Signed off' } else { $uat = 'Required' } }
                    $lsHtml = '<span class="quiet">Not shipped</span>'; $lsAge = ''; $lsWait = ''
                    $notes = New-Object System.Collections.Generic.List[string]
                    if ($l) {
                        $lsHtml = Get-Mark (Get-HealthClass ([string]$l.health)) (Format-Health ([string]$l.health))
                        if ((Get-Prop $l 'sync_method') -eq 'FULL') { $lsHtml += '<span class="sub">nightly full</span>' }
                        $lsAge  = Format-Age $l.data_age_min
                        $lsWait = [string]$l.pending_files
                        if ($l.health_detail) { $notes.Add([string]$l.health_detail) }
                        if ($null -ne $l.last_applied_backup) { $notes.Add("Source data as of $(Format-When $l.last_applied_backup).") }
                    }
                    elseif (-not $m.Target) { $lsHtml = '' }
                    $pn = Get-Prop $p 'PlanNotes'; if ($pn) { $notes.Add([string]$pn) }
                    if ($p -and (Get-Prop $p 'StateDesc') -and (Get-Prop $p 'StateDesc') -ne 'ONLINE') { $notes.Add("Source state $(Get-Prop $p 'StateDesc').") }
                    [void]$sb.Append("<tr><td class=`"nowrap`"><b>$(Format-Html $row.Name)</b></td>" +
                        "<td>$(Format-Html $method)</td><td class=`"nowrap`">$planHtml</td>" +
                        "<td class=`"num`">$(Format-GB $size)</td><td class=`"num`">$(Format-Html (Get-Prop $p 'CompatibilityLevel'))</td>" +
                        "<td class=`"nowrap`">$(Format-Html $uat)</td><td class=`"nowrap`">$lsHtml</td>" +
                        "<td class=`"num nowrap`">$(Format-Html $lsAge)</td><td class=`"num`">$(Format-Html $lsWait)</td>" +
                        "<td>$(Format-Html (($notes | ForEach-Object { $t = $_.Trim(); if ($t -notmatch '[.!?]$') { $t += '.' }; $t }) -join ' '))</td></tr>")
                }
                [void]$sb.Append("</tbody></table></div>`n")
            }
            else { [void]$sb.Append("<p class=`"quiet`">No database inventory for this server.</p>`n") }

            [void]$sb.Append("</div>`n</details>`n")
        }
        [void]$sb.Append("</div></section>`n")
    }

    [void]$sb.Append(@"
<footer>
  <p>Stage is worked out from recorded facts. A server moves to Target assigned when the inventory names its new server, to Shipping logs when that server reports log shipping, to UAT signed off when every database that needs UAT is marked complete, and to Cut over when every shipped database has been recovered there or every migrating database's plan status says it is done. The Target assigned column lists every server with a target, so a server that has moved further is counted there as well.</p>
  <p>Readiness and open items come from the migration tracker in the inventory database. Data age is how far behind its source the oldest log-shipped database is; databases synced from the nightly full backup (SIMPLE recovery) are shown on a second line, as they are up to a day behind by design. Waiting is the number of log backups on the share not yet applied.</p>
  <p>Storage sizes come from the inventory: allocated file sizes from the last collection, and space used from the last run of Update-InventorySpaceUsed.ps1. A database counts when it is in scope and its plan is not Exclude or Owner decision.</p>
  <p>The deviations log is dbo.MigrationDeviations in the inventory database. Only rows with Category Deviation are shown. A finding counts as open when its status is Open or Test pending.</p>
</footer>
</div>

"@)
    if ($BodyOnly) { return $sb.ToString() }

    # Static page: head, the content, and the page script run once.
    $genIso = $now.ToString('yyyy-MM-ddTHH:mm:ss')
    return (Get-DashboardHead) + "<body>`n" + $sb.ToString() + @"
<script>
$(Get-DashboardScript)
migWire(new Date("$genIso"), 180, 'This page was generated {age} ago. The scheduled refresh may have stopped.');
migOpenTarget();
window.addEventListener('hashchange', migOpenTarget);
</script>
</body>
</html>
"@
}

# ---------------------------------------------------------------------------
# Page script, shared by the static page and the live shell
# ---------------------------------------------------------------------------
function Get-DashboardScript {
    # Plain ES5, so it runs in any current browser opened from a file share.
    return @'
function migAge(mins){
  mins = Math.max(0, Math.floor(mins));
  if (mins < 1) return 'less than a minute';
  if (mins < 60) return mins + (mins === 1 ? ' minute' : ' minutes');
  var h = Math.floor(mins / 60); return h + (h === 1 ? ' hour' : ' hours');
}
function migStale(gen, staleMin, msg){
  var mins = (new Date() - gen) / 6e4, old = document.getElementById('old');
  if (!old) return false;
  if (mins > staleMin) { old.textContent = msg.replace('{age}', migAge(mins)); old.style.display = 'block'; return true; }
  old.style.display = ''; return false;
}
document.documentElement.className = document.documentElement.className.replace(/\bnojs\b/, 'js');
function migDevView(mode){
  // The switch itself is radio buttons and CSS; the script only restores and saves the choice.
  if (mode !== 'test' && mode !== 'all') mode = 'open';
  var r = document.getElementById('dvm-' + mode); if (r) r.checked = true;
  Array.prototype.forEach.call(document.querySelectorAll('input.dvr'), function(i){
    i.onchange = function(){ if (i.checked) { try { window.localStorage.setItem('migDevView', i.value); } catch (e) {} } };
  });
}
function migWire(gen, staleMin, msg){
  migStale(gen, staleMin, msg);
  var dvm = 'open'; try { dvm = window.localStorage.getItem('migDevView') || 'open'; } catch (e) {}
  migDevView(dvm);
  var all = Array.prototype.slice.call(document.querySelectorAll('details.srv')), q = document.getElementById('q');
  function filter(){
    var t = q.value.toLowerCase().trim();
    all.forEach(function(d){ d.style.display = (!t || d.getAttribute('data-s').indexOf(t) >= 0) ? '' : 'none'; });
  }
  document.getElementById('open').onclick = function(){ all.forEach(function(d){ if (d.style.display !== 'none') d.open = true; }); };
  document.getElementById('shut').onclick = function(){ all.forEach(function(d){ d.open = false; }); };
  q.oninput = filter;
  if (q.value) filter();
  // A jump label landed on a server: open it as well (scrolling is done by the browser).
  Array.prototype.forEach.call(document.querySelectorAll('input.jump'), function(r){
    r.onclick = function(){ var d = r.nextElementSibling; if (d && d.tagName === 'DETAILS') { d.style.display = ''; d.open = true; d.scrollIntoView(); } };
  });
}
function migOpenTarget(){
  var el = location.hash ? document.getElementById(location.hash.slice(1)) : null;
  if (!el) return;
  for (var n = el; n; n = n.parentElement) { if (n.tagName === 'DETAILS') { n.style.display = ''; n.open = true; } }
  if (el.tagName === 'TR') {
    var m = el.querySelector('details.more'); if (m) m.open = true;
    el.className = (el.className ? el.className + ' ' : '') + 'hit';
    el.scrollIntoView();
  }
}
'@
}

function ConvertTo-JsString {
    # A double-quoted JavaScript string literal. Everything outside printable ASCII is
    # written as \uXXXX, so the file reads the same whatever encoding the browser assumes.
    param([string]$Text)
    if ($null -eq $Text) { return 'null' }
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        switch ($m.Value) { '"' { return '\"' } '\' { return '\\' } "`n" { return '\n' } }
        return '\u{0:x4}' -f [int][char]$m.Value
    }
    return '"' + [regex]::Replace($Text, '[\\"\u0000-\u001f\u007f-\uffff]', $evaluator) + '"'
}

function ConvertTo-StatusJs {
    # status.js for Live mode: the rendered dashboard body, assigned to window.migStatus.
    param($Data, [string]$ShellName)
    $now = [datetime]$Data.GeneratedAt
    $ms = [long](($now.ToUniversalTime() - (New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc))).TotalMilliseconds)
    $body = ConvertTo-DashboardHtml -Data $Data -BodyOnly -Live
    return "/* Written by Publish-MigrationDashboard.ps1 at $(Format-When $now). Read by $ShellName. Do not edit. */`n" +
           "window.migStatus = {`"v`":1,`"generatedMs`":$ms,`"generated`":$(ConvertTo-JsString (Format-When $now)),`"html`":$(ConvertTo-JsString $body)};`n"
}

function ConvertTo-LiveShellHtml {
    # The page to bookmark in Live mode. It holds no data: each load or refresh reads
    # status.js with a <script> tag (allowed from file:// and UNC paths, unlike fetch).
    param([string]$StatusJsName)
    $label = if ($AutoRefreshSeconds % 60 -eq 0) { Get-Plural ($AutoRefreshSeconds / 60) 'minute' 'minutes' } else { "$AutoRefreshSeconds seconds" }
    $label = $label -replace '^1 minute$', 'minute'
    return (Get-DashboardHead) + @"
<body>
<div id="dash">
<div class="hull"><div class="in">
  <h1>$(Format-Html $Title)</h1>
  <div class="live" id="live" aria-live="polite">Loading status...</div>
</div></div>
<noscript><div class="wrap"><div class="notice">This page needs JavaScript to load its data from $(Format-Html $StatusJsName).</div></div></noscript>
</div>
<script>
$(Get-DashboardScript)
(function(){
  var SRC = $(ConvertTo-JsString $StatusJsName), STALE = $LiveStaleMinutes, EVERY = $AutoRefreshSeconds, EVERY_LABEL = $(ConvertTo-JsString $label);
  var STALE_MSG = 'The status file was written {age} ago. The refresh job may have stopped.';
  var root = document.getElementById('dash'), last = null, busy = false, first = true, failMsg = '', timer = null, auto = false;
  try { auto = window.localStorage.getItem('migAutoRefresh') === '1'; } catch (e) {}

  function two(n){ return (n < 10 ? '0' : '') + n; }
  function clock(d){ return two(d.getHours()) + ':' + two(d.getMinutes()) + ':' + two(d.getSeconds()); }

  // Refresh controls in the hull: built after each render, ages updated by tick().
  function controls(){
    var el = document.getElementById('live'); if (!el) return;
    el.innerHTML = '<span id="liveage"></span><span id="livefail"></span>' +
      '<button type="button" id="liverefresh">Refresh now</button>' +
      '<label><input type="checkbox" id="liveauto"> Refresh every ' + EVERY_LABEL + '</label>';
    var b = document.getElementById('liverefresh'), c = document.getElementById('liveauto');
    b.onclick = load; b.disabled = busy;
    c.checked = auto;
    c.onchange = function(){ auto = c.checked; try { window.localStorage.setItem('migAutoRefresh', auto ? '1' : '0'); } catch (e) {} schedule(); };
    tick();
  }
  function tick(){
    var el = document.getElementById('live'), a = document.getElementById('liveage'), f = document.getElementById('livefail');
    if (!el || !a) return;
    var late = false;
    if (last) {
      var gen = new Date(last.generatedMs), mins = (new Date() - gen) / 6e4;
      late = mins > STALE;
      a.innerHTML = 'Data written <b></b>, checked ';
      a.firstElementChild.textContent = migAge(mins) + ' ago';
      a.appendChild(document.createTextNode(clock(lastCheck)));
      migStale(gen, STALE, STALE_MSG);
    } else { a.textContent = ''; }
    f.innerHTML = failMsg ? '<b></b>' : '';
    if (failMsg) f.firstChild.textContent = failMsg;
    el.className = 'live' + ((late || failMsg) ? ' late' : '');
  }
  var lastCheck = new Date();

  function render(p){
    var openIds = [], qEl = document.getElementById('q'), qv = qEl ? qEl.value : '', qFocus = !!qEl && document.activeElement === qEl;
    Array.prototype.forEach.call(root.querySelectorAll('details[open][id]'), function(d){ openIds.push(d.id); });
    var y = window.pageYOffset;
    root.innerHTML = p.html;
    last = p;
    openIds.forEach(function(id){ var d = document.getElementById(id); if (d && d.tagName === 'DETAILS') d.open = true; });
    qEl = document.getElementById('q');
    if (qEl) { qEl.value = qv; if (qFocus) qEl.focus(); }
    migWire(new Date(p.generatedMs), STALE, STALE_MSG);
    controls();
    if (first) { first = false; migOpenTarget(); } else { window.scrollTo(0, y); }
  }
  function fail(msg){ failMsg = msg; controls(); }
  function finish(s){ busy = false; lastCheck = new Date(); if (s.parentNode) s.parentNode.removeChild(s); }

  function load(){
    if (busy) return;
    busy = true;
    var b = document.getElementById('liverefresh'); if (b) b.disabled = true;
    window.migStatus = null;
    var s = document.createElement('script');
    s.src = SRC + '?t=' + new Date().getTime();   // a new address each time, so no cached copy is used
    s.onload = function(){
      finish(s);
      var p = window.migStatus;
      if (p && typeof p.html === 'string') { failMsg = ''; render(p); }
      else { fail('The status file was read but held no data. It may have been mid-write; refresh again.'); }
    };
    s.onerror = function(){
      finish(s);
      fail('Could not read ' + SRC + (last ? '. Showing the last data loaded.' : '. The refresh job may not have run yet, or this account cannot read the folder.'));
    };
    document.head.appendChild(s);
  }
  function schedule(){
    if (timer) { clearInterval(timer); timer = null; }
    if (auto) timer = setInterval(function(){ if (!document.hidden) load(); }, EVERY * 1000);
  }
  document.addEventListener('visibilitychange', function(){ if (auto && !document.hidden) load(); });
  window.addEventListener('hashchange', migOpenTarget);
  setInterval(tick, 30000);
  schedule();
  load();
})();
</script>
</body>
</html>
"@
}

function Write-FileAtomic {
    # Writes to <path>.tmp, then swaps it in, so readers never see a half-written file.
    # Move-Item -Force does not overwrite an existing file on every Windows/SMB combination
    # ("Cannot create a file when that file already exists"), so an existing file is replaced
    # with File.Replace, falling back to an overwrite copy where the share refuses Replace
    # (seen on some file servers: access denied). Retries briefly in case a browser or
    # Excel has the file open.
    param([string]$Path, [string]$Text)
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
    for ($try = 1; ; $try++) {
        try {
            if (-not [System.IO.File]::Exists($Path)) { [System.IO.File]::Move($tmp, $Path); return }
            try { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value); return }
            catch {
                # Some shares refuse Replace (it needs delete and attribute rights on the old
                # file): "Access to the path is denied". Overwrite in place instead; the live
                # page copes with a file caught mid-write by keeping its last data.
                Write-Verbose "File.Replace refused for ${Path}: $($_.Exception.GetBaseException().Message.TrimEnd(".")). Overwriting in place."
                [System.IO.File]::Copy($tmp, $Path, $true)
                try { [System.IO.File]::Delete($tmp) } catch { Write-Verbose "Could not delete $tmp; it is overwritten next run." }
                return
            }
        }
        catch {
            if ($try -ge 5) { throw "Could not write $Path (is it open in another program?): $($_.Exception.GetBaseException().Message)" }
            Start-Sleep -Milliseconds 400
        }
    }
}

# ---------------------------------------------------------------------------
# Main (skipped when the file is dot-sourced, so the functions can be tested)
# ---------------------------------------------------------------------------
if ($MyInvocation.InvocationName -ne '.') {
  try {
        if (-not $OutputPath) { throw '-OutputPath is required.' }
        if (-not $InventoryInstance -and -not $ServerListPath) { throw 'Give -InventoryInstance, -ServerListPath, or both.' }

        $data = Get-DashboardData
        $full = [System.IO.Path]::GetFullPath($OutputPath)
        if ([System.IO.Directory]::Exists($full)) {
            throw "-OutputPath '$OutputPath' is a folder. Give the page's file name, e.g. '$(Join-Path $OutputPath 'SQLMigrationStatus.html')'."
        }
        # Open the folder rather than ask Directory.Exists, which answers False for any failure
        # and hides the reason. Retry: in a new logon session (a scheduled task, runas) the
        # first touch of a share can fail while the SMB session is set up.
        $outDir = [System.IO.Path]::GetDirectoryName($full)
        for ($try = 1; ; $try++) {
            try { [void][System.IO.Directory]::GetFiles($outDir, '*.html'); break }
            catch {
                if ($try -ge 4) {
                    throw "Cannot open folder '$outDir' as $([Environment]::UserDomainName)\$([Environment]::UserName): $($_.Exception.GetBaseException().GetType().Name): $($_.Exception.GetBaseException().Message)"
                }
                Write-Verbose "Folder '$outDir' not readable yet (try $try): $($_.Exception.GetBaseException().Message)"
                Start-Sleep -Seconds 3
            }
        }

        if ($Mode -eq 'Live') {
            if (-not $StatusJsPath) { $StatusJsPath = [System.IO.Path]::ChangeExtension($full, $null).TrimEnd('.') + '-status.js' }
            $jsFull = [System.IO.Path]::GetFullPath($StatusJsPath)
            if ([System.IO.Path]::GetDirectoryName($jsFull) -ne [System.IO.Path]::GetDirectoryName($full)) {
                throw "-StatusJsPath must be in the same folder as -OutputPath: the page loads it by file name."
            }
            $jsName = [System.IO.Path]::GetFileName($jsFull)
            Write-FileAtomic -Path $jsFull -Text (ConvertTo-StatusJs -Data $data -ShellName ([System.IO.Path]::GetFileName($full)))
            Write-Verbose "Wrote $jsFull"

            # The shell changes only when the script or its parameters do; leave it alone otherwise.
            $shell = ConvertTo-LiveShellHtml -StatusJsName $jsName
            $current = $null
            if (Test-Path -LiteralPath $full) { $current = [System.IO.File]::ReadAllText($full) }
            if ($current -cne $shell) { Write-FileAtomic -Path $full -Text $shell; Write-Verbose "Wrote $full (page shell)" }
            else { Write-Verbose "$full is current" }
        }
        else {
            Write-FileAtomic -Path $full -Text (ConvertTo-DashboardHtml -Data $data)
            Write-Verbose "Wrote $full"
        }

        # The storage table as a CSV beside the page, for the server team.
        if (@($script:StorageRows).Count -gt 0) {
            if (-not $StorageCsvPath) { $StorageCsvPath = [System.IO.Path]::ChangeExtension($full, $null).TrimEnd('.') + '-storage.csv' }
            $csvFull = [System.IO.Path]::GetFullPath($StorageCsvPath)
            $csvText = (@($script:StorageRows | ConvertTo-Csv -NoTypeInformation) -join "`r`n") + "`r`n"
            Write-FileAtomic -Path $csvFull -Text $csvText
            Write-Verbose "Wrote $csvFull"
        }
  }
  catch {
    if ($LogPath) {
        try {
            $msg = "{0} {1}\{2} ERROR: {3}`r`n    at {4}`r`n" -f (Get-Date -Format 's'), $env:USERDOMAIN, $env:USERNAME,
                   $_.Exception.GetBaseException().Message, $_.InvocationInfo.PositionMessage.Split("`n")[0].Trim()
            if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) { Remove-Item -LiteralPath $LogPath -Force }
            [System.IO.File]::AppendAllText($LogPath, $msg)
        } catch { }
    }
    throw
  }
}
