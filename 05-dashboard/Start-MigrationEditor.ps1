<#
.SYNOPSIS
    Opens a private, editable copy of the migration dashboard, so tracker items, deviations,
    servers and database plans can be changed without writing SQL.

    Server:      run it on an admin workstation or jump box as the account that has SQL access.
    Environment: PRODUCTION inventory database (SQLMigrationInventory). Not a migration source.
    Read-only:   NO. It changes rows in SQLMigrationInventory when you press Save.
                 With -DryRun every save is checked and then rolled back.
                 It never changes a source or destination SQL Server. Building the page reads
                 LogShipStatusCurrent on the destinations, exactly as the dashboard does.

.DESCRIPTION
    WHAT IT DOES
      1. Runs Publish-MigrationDashboard.ps1 (from the same folder) into a temporary file.
      2. Serves that page at http://localhost:<Port>/ with Edit and Close buttons added.
         Only this computer can connect to it, and only a browser holding the key made at
         start-up gets in, so other people signed in to the jump box cannot use it.
      3. Writes each save to SQLMigrationInventory with Windows authentication, in one
         transaction together with a row in dbo.AuditHistory (old values, new values, who).
         "Recent changes" lists those rows and can undo each one.

    The shared page and the SharePoint page are not touched. They stay read-only and pick up
    a change on their next scheduled run.

    WHAT CAN BE CHANGED
      Tracker item   Status, reason or answer, owner, due date, notes. Hand-made items also:
                     text, type, phase, blocking. (The refresh procedure rewrites those four
                     on Auto items.) Items can be added.
      Deviation      Status, category, owner, databases, finding, evidence, action. Can be added.
      Server         New server, target version, wave, planned cutover, cutover approach,
                     description. A new target is copied to the server's Auto database plans.
      Database       In scope, assessment waived, UAT signed off, ready, plan status.
    Everything else is refused: the script holds a fixed list of columns.

    RULES IT APPLIES
      - Closing sets ClosedDate, DecidedBy and DecisionDate. Reopening clears them.
      - Waived needs a reason. So does taking a database out of scope, or waiving its assessment.
      - 'Resolved' is not offered: usp_RefreshReadinessActions sets it, and reopens it if the
        condition is still there. It leaves Done and Waived alone.
      - If a value changed after you opened the form, the save is refused and nothing is written.

    Written for Windows PowerShell 5.1 and PowerShell 7. No modules and nothing to install.
    TESTED: PowerShell 7.4 on Linux and SQL Server 2025 with made-up rows. It has been opened on
    Windows, but saving there is not confirmed: use -DryRun first. If Windows answers
    "Access is denied" at start-up, run it elevated.
    Stop it with Ctrl+C or by closing the window. It also stops after -IdleHours without use.

.EXAMPLE
    # First run: try it with nothing saved
    .\Start-MigrationEditor.ps1 -InventoryInstance INVENTORY01 -DryRun

.EXAMPLE
    .\Start-MigrationEditor.ps1 -InventoryInstance INVENTORY01

.NOTES
    VERIFY (read-only, on the inventory server). Each save adds one row with ResultStatus OK:
      SELECT TOP (20) AuditID, ExecutionTime, ActionType, TargetObject, ResultStatus, MessageText
      FROM dbo.AuditHistory WHERE ScriptName = N'Start-MigrationEditor.ps1' ORDER BY AuditID DESC;

    ROLLBACK
      One change: "Recent changes", then Undo. It is refused if the row was changed again since.
      "Recalculate" cannot be undone: it runs the two refresh procedures.
      The tool itself: stop it and delete this file. It creates no database objects.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InventoryInstance,  # server that hosts SQLMigrationInventory
    [string]$InventoryDatabase = 'SQLMigrationInventory',
    [string]$DashboardScript = $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'Publish-MigrationDashboard.ps1' } else { '.\Publish-MigrationDashboard.ps1' }),
    [ValidateRange(1024, 65535)][int]$Port = 8765,
    [string]$DecidedBy = $env:USERNAME,                # written to ReadinessActions.DecidedBy when an item is closed
    [string]$TargetVersionDefault = 'SQL Server 2025', # passed to usp_RefreshMigrationPlans by Recalculate
    [ValidateRange(1, 24)][int]$IdleHours = 4,
    [switch]$DryRun,                                  # check and run every save, then roll it back
    [switch]$NoBrowser                                # print the address instead of opening it
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$script:ScriptTag = 'Start-MigrationEditor.ps1'
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture

# ---------------------------------------------------------------------------
# What can be edited. Anything not listed here is refused.
# T = table, Type = select | text | area | date | datetime | bit
# ---------------------------------------------------------------------------
$OpenItem = @('Open', 'In progress')
$OpenDev  = @('Open', 'Test pending')
function New-Field {
    param([string]$T, [string]$Col, [string]$Label, [string]$Type, [int]$Max = 0, $Options = $null,
          [string]$Help = '', [switch]$Required, [switch]$ManualOnly)
    return [pscustomobject]@{ Name = "$T.$Col"; T = $T; Col = $Col; Label = $Label; Type = $Type; Max = $Max
                              Options = $Options; Help = $Help; Required = [bool]$Required; ManualOnly = [bool]$ManualOnly }
}
$RA = 'ReadinessActions'; $MD = 'MigrationDeviations'; $IN = 'Instances'; $DB = 'Databases'; $MP = 'MigrationPlans'
$ItemTypes = @('Task', 'Question', 'Decision', 'Risk', 'Check', 'Build', 'Change', 'UAT')
$Phases    = @('', 'Pre-migration', 'Build', 'Cutover')
$DevCats   = @('Deviation', 'Decision', 'Rehearsal result', 'Script behaviour', 'Tooling to-do')
$DevStats  = @('Open', 'Test pending', 'Handled in scripts', 'Proven on UAT', 'Decided', 'Info only')
$DevAreas  = @('Source settings', 'Logins', 'Dependencies', 'Target and process')

$script:Kinds = @{
    action = @{
        Tables = [ordered]@{ ReadinessActions = 'ActionID' }
        Fields = @(
            (New-Field $RA 'Status' 'Status' 'select' -Options @('Open', 'In progress', 'Done', 'Waived') -Required),
            (New-Field $RA 'Answer' 'Reason or answer' 'area' -Help 'Needed for Waived.'),
            (New-Field $RA 'Owner' 'Owner' 'text' 200),
            (New-Field $RA 'DueDate' 'Due' 'date'),
            (New-Field $RA 'Notes' 'Notes' 'area'),
            (New-Field $RA 'Description' 'Item text' 'area' 500 -Required -ManualOnly),
            (New-Field $RA 'Category' 'Type' 'select' -Options $ItemTypes -Required -ManualOnly),
            (New-Field $RA 'Phase' 'Phase' 'select' -Options $Phases -ManualOnly),
            (New-Field $RA 'Blocking' 'Blocks the migration' 'bit' -ManualOnly)
        )
    }
    deviation = @{
        Tables = [ordered]@{ MigrationDeviations = 'DeviationID' }
        Fields = @(
            (New-Field $MD 'Status' 'Status' 'select' -Options $DevStats -Required -Help 'Open and Test pending count as open.'),
            (New-Field $MD 'PlanAction' 'Action for the real plan' 'area' 2000),
            (New-Field $MD 'Owner' 'Owner' 'text' 200),
            (New-Field $MD 'Category' 'Category' 'select' -Options $DevCats -Required -Help 'Only Deviation rows show on the dashboard.'),
            (New-Field $MD 'DatabaseNames' 'Databases' 'text' 400),
            (New-Field $MD 'Finding' 'Finding' 'area' 1000 -Required),
            (New-Field $MD 'Evidence' 'Evidence' 'area' 1000)
        )
    }
    server = @{
        Tables = [ordered]@{ Instances = 'InstanceID' }
        Fields = @(
            (New-Field $IN 'TargetBuildName' 'New server' 'text' 128 -Help 'Also copied to this server''s Auto database plans.'),
            (New-Field $IN 'TargetVersion' 'Target version' 'text' 50),
            (New-Field $IN 'MigrationWave' 'Wave' 'select' -Options @('', '0', '1', '2', '3', '4', '5') -Help 'If you leave it empty, Recalculate suggests one.'),
            (New-Field $IN 'PlannedCutover' 'Planned cutover' 'datetime' -Help 'Recalculate then gives open items with no due date one 14 days earlier.'),
            (New-Field $IN 'CutoverApproach' 'Cutover approach' 'text' 30 -Required),
            (New-Field $IN 'Description' 'Description' 'text' 400 -Help 'Text typed here is not overwritten by the registered servers import.')
        )
    }
    database = @{
        Tables = [ordered]@{ Databases = 'DatabaseID'; MigrationPlans = 'DatabaseID' }
        Fields = @(
            (New-Field $MP 'UATCompleted' 'UAT signed off' 'bit'),
            (New-Field $MP 'ReadyForMigration' 'Ready for migration' 'bit'),
            (New-Field $MP 'CurrentStatus' 'Plan status' 'select' -Options @('Planned', 'In progress', 'Migrated') -Required -Help 'Recalculate can change Planned. It leaves In progress and Migrated alone. Migrated on every moving database puts the server at Cut over.'),
            (New-Field $DB 'InScope' 'In scope' 'bit'),
            (New-Field $DB 'ScopeNote' 'Scope reason' 'area' 500 -Help 'Needed when the database is out of scope.'),
            (New-Field $DB 'AssessmentWaived' 'Assessment waived' 'bit'),
            (New-Field $DB 'AssessmentWaiverNote' 'Waiver reason' 'area' 500 -Help 'Needed when the assessment is waived.')
        )
    }
}
# Forms for new rows. 'x.Server' is not a column: it is turned into InstanceID.
$script:NewKinds = @{
    action = @(
        (New-Field 'x' 'Server' 'Server' 'select' -Required),
        (New-Field $RA 'Description' 'Item text' 'area' 500 -Required),
        (New-Field $RA 'Category' 'Type' 'select' -Options $ItemTypes -Required -Help 'Project-wide items show on the dashboard only when they are a Question, a Decision, or blocking.'),
        (New-Field $RA 'Blocking' 'Blocks the migration' 'bit'),
        (New-Field $RA 'Phase' 'Phase' 'select' -Options $Phases),
        (New-Field $RA 'Owner' 'Owner' 'text' 200),
        (New-Field $RA 'DueDate' 'Due' 'date'),
        (New-Field $RA 'Notes' 'Notes' 'area')
    )
    deviation = @(
        (New-Field 'x' 'Server' 'Server' 'select' -Required),
        (New-Field $MD 'Finding' 'Finding' 'area' 1000 -Required -Help 'A problem found on a real server that changes what someone must do before or at cutover.'),
        (New-Field $MD 'PlanAction' 'Action for the real plan' 'area' 2000),
        (New-Field $MD 'Area' 'Area' 'select' -Options $DevAreas -Required),
        (New-Field $MD 'Status' 'Status' 'select' -Options $DevStats -Required),
        (New-Field $MD 'DatabaseNames' 'Databases' 'text' 400),
        (New-Field $MD 'Evidence' 'Evidence' 'area' 1000),
        (New-Field $MD 'Owner' 'Owner' 'text' 200)
    )
}
$script:ProjectWide = '(project-wide)'

# ---------------------------------------------------------------------------
# Data access. Values travel as text: dates yyyy-MM-dd, date-times yyyy-MM-ddTHH:mm:ss,
# bits 0/1, and nothing for NULL or an empty string.
# ---------------------------------------------------------------------------
function Open-Inventory {
    $conn = New-Object System.Data.SqlClient.SqlConnection ("Server=$InventoryInstance;Database=$InventoryDatabase;Integrated Security=SSPI;" +
        "TrustServerCertificate=True;Connect Timeout=10;Application Name=MigrationEditor")
    $conn.Open()
    return $conn
}

function ConvertTo-Canon {
    param($Value, [string]$SqlType = '')
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return $null }
    if ($Value -is [bool]) { if ($Value) { return '1' } return '0' }
    if ($Value -is [datetime]) {
        if ($SqlType -eq 'date') { return $Value.ToString('yyyy-MM-dd', $script:Inv) }
        return $Value.ToString('yyyy-MM-ddTHH:mm:ss.FFFFFFF', $script:Inv)
    }
    $s = [System.Convert]::ToString($Value, $script:Inv)
    if ($s -eq '') { return $null }
    return $s
}

function Invoke-Db {
    # Runs one statement. Emits one ordered dictionary of canonical text values per row.
    # -NonQuery returns the number of rows affected.
    param($Conn, $Tx, [string]$Sql, $Params = @{}, [switch]$NonQuery, [int]$Timeout = 60)
    $cmd = $Conn.CreateCommand()
    try {
        if ($Tx) { $cmd.Transaction = $Tx }
        $cmd.CommandText = $Sql; $cmd.CommandTimeout = $Timeout
        foreach ($k in $Params.Keys) {
            $p = $cmd.Parameters.Add("@$k", [System.Data.SqlDbType]::NVarChar, -1)
            if ($null -eq $Params[$k]) { $p.Value = [System.DBNull]::Value } else { $p.Value = [string]$Params[$k] }
        }
        if ($NonQuery) { return $cmd.ExecuteNonQuery() }
        $rd = $cmd.ExecuteReader()
        $rows = New-Object System.Collections.Generic.List[object]
        try {
            while ($rd.Read()) {
                $o = [ordered]@{}
                for ($i = 0; $i -lt $rd.FieldCount; $i++) { $o[$rd.GetName($i)] = ConvertTo-Canon $rd.GetValue($i) $rd.GetDataTypeName($i) }
                $rows.Add($o)
            }
            # Read any later result sets too: an error raised by a procedure surfaces only then.
            while ($rd.NextResult()) { while ($rd.Read()) { } }
        } finally { $rd.Dispose() }
        foreach ($r in $rows) { $r }       # a dictionary goes down the pipeline whole
    } finally { $cmd.Dispose() }
}

function Deny     { param([string]$Message) throw (New-Object System.ArgumentException $Message) }                       # HTTP 400
function Conflict { param([string]$Message) throw (New-Object System.Data.DBConcurrencyException $Message) }            # HTTP 409

function Get-Member2 {
    # Safe read of a property on parsed JSON.
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    # PowerShell 7 turns ISO date-times in JSON into DateTime; put them back.
    if ($p.Value -is [datetime]) { return (ConvertTo-Canon $p.Value) }
    return $p.Value
}

function Get-Record {
    # Current values as 'Table.Column' -> text. -Lock holds the rows until the transaction ends.
    param($Conn, $Tx, [string]$Kind, [int]$Id, [switch]$Lock)
    $hint = ''; if ($Lock) { $hint = ' WITH (UPDLOCK, HOLDLOCK)' }
    $rec = [ordered]@{}; $first = $true
    $tables = $script:Kinds[$Kind].Tables
    foreach ($t in $tables.Keys) {
        $row = @(Invoke-Db $Conn $Tx "SELECT * FROM dbo.$t$hint WHERE $($tables[$t]) = CAST(@id AS int)" @{ id = $Id })
        if ($row.Count -eq 0) { if ($first) { Deny "That $Kind no longer exists (id $Id)." } continue }
        foreach ($c in $row[0].Keys) { $rec["$t.$c"] = $row[0][$c] }
        $first = $false
    }
    return $rec
}

function Get-ServerNameById {
    param($Conn, $Tx, $InstanceId)
    if (-not $InstanceId) { return $script:ProjectWide }
    $r = @(Invoke-Db $Conn $Tx 'SELECT ServerName FROM dbo.Instances WHERE InstanceID = CAST(@i AS int)' @{ i = $InstanceId })
    if ($r.Count) { return $r[0]['ServerName'] }
    return "instance $InstanceId"
}

function Get-RecordTitle {
    param($Conn, $Tx, [string]$Kind, $Rec)
    switch ($Kind) {
        'action' {
            $t = "#$($Rec['ReadinessActions.ActionID']) $(Get-ServerNameById $Conn $Tx $Rec['ReadinessActions.InstanceID'])"
            if ($Rec['ReadinessActions.DatabaseID']) {
                $d = @(Invoke-Db $Conn $Tx 'SELECT DatabaseName FROM dbo.Databases WHERE DatabaseID = CAST(@i AS int)' @{ i = $Rec['ReadinessActions.DatabaseID'] })
                if ($d.Count) { $t += ", $($d[0]['DatabaseName'])" }
            }
            return $t
        }
        'deviation' { return "$($Rec['MigrationDeviations.DeviationKey']) $(Get-ServerNameById $Conn $Tx $Rec['MigrationDeviations.InstanceID'])" }
        'server'    { return [string]$Rec['Instances.ServerName'] }
        'database'  { return "$($Rec['Databases.DatabaseName']) on $(Get-ServerNameById $Conn $Tx $Rec['Databases.InstanceID'])" }
    }
}

function Test-Editable {
    param($Field, $Rec)
    if (-not $Rec.Contains($Field.Name)) { return $false }     # column not in this database, or no plan row yet
    if ($Field.ManualOnly -and $Rec['ReadinessActions.Source'] -ne 'Manual') { return $false }
    return $true
}

function ConvertTo-FieldJson {
    param($Field, $Value, $Options = $null)
    if ($null -eq $Options) { $Options = $Field.Options }
    if ($Field.Type -eq 'select') {
        $Options = @($Options)
        # Keep a value that is not in the list (for example Resolved) selectable, so opening the form does not change it.
        $have = ''; if ($null -ne $Value) { $have = $Value }
        if ($null -ne $Value -and $Options -cnotcontains $have) { $Options = @($have) + $Options }
        elseif ($null -eq $Value -and $Options -cnotcontains '') { $Options = @('') + $Options }
    }
    return [pscustomobject]@{ name = $Field.Name; label = $Field.Label; type = $Field.Type; max = $Field.Max
                              options = $Options; help = $Field.Help; required = $Field.Required; value = $Value }
}

function ConvertTo-Clean {
    # Checks one submitted value and returns it in canonical form.
    param($Field, $Value, $Current = $null, $Options = $null)
    $v = $Value
    if ($v -is [bool]) { $v = ConvertTo-Canon $v }
    if ($null -ne $v) { $v = [string]$v; if ($v.Trim() -eq '') { $v = $null } }
    if ($null -eq $v) {
        if ($Field.Type -eq 'bit') { return '0' }
        if ($Field.Required) { Deny "$($Field.Label) can't be empty." }
        return $null
    }
    switch ($Field.Type) {
        'bit'    { if ($v -notin '0', '1') { Deny "$($Field.Label) must be yes or no." }; return $v }
        'select' {
            if ($null -eq $Options) { $Options = $Field.Options }
            if ($v -cne $Current -and @($Options) -cnotcontains $v) { Deny "'$v' is not a choice for $($Field.Label)." }
            return $v
        }
        { $_ -in 'date', 'datetime' } {
            $d = [datetime]::MinValue
            $formats = [string[]]@('yyyy-MM-dd', 'yyyy-MM-ddTHH:mm', 'yyyy-MM-ddTHH:mm:ss')
            if (-not [datetime]::TryParseExact($v, $formats, $script:Inv, [System.Globalization.DateTimeStyles]::None, [ref]$d)) { Deny "$($Field.Label) is not a date." }
            if ($d.Year -lt 2000 -or $d.Year -gt 2100) { Deny "$($Field.Label) has an unlikely year ($($d.Year))." }
            if ($Field.Type -eq 'date') { return $d.ToString('yyyy-MM-dd', $script:Inv) }
            return $d.ToString('yyyy-MM-ddTHH:mm:ss', $script:Inv)
        }
        default {
            $v = $v.Trim() -replace "`r?`n", "`r`n"
            if ($Field.Max -gt 0 -and $v.Length -gt $Field.Max) { Deny "$($Field.Label) is $($v.Length) characters. The limit is $($Field.Max)." }
            return $v
        }
    }
}

function Set-Columns {
    # UPDATE for the 'Table.Column' values in $Set. Every name comes from this script or its own audit rows.
    param($Conn, $Tx, [string]$Kind, [int]$Id, $Set)
    $tables = $script:Kinds[$Kind].Tables
    foreach ($t in $tables.Keys) {
        $cols = @($Set.Keys | Where-Object { $_.StartsWith("$t.") })
        if ($cols.Count -eq 0) { continue }
        $p = @{ id = $Id }; $parts = @(); $n = 0
        foreach ($c in $cols) {
            $name = $c.Substring($t.Length + 1)
            if ($name -notmatch '^[A-Za-z]+$') { Deny "Unexpected column $c." }
            $n++; $parts += "[$name] = @p$n"; $p["p$n"] = $Set[$c]
        }
        if ($t -eq 'MigrationDeviations') { $parts += 'ModifiedDate = SYSDATETIME()' }
        $done = Invoke-Db $Conn $Tx "UPDATE dbo.$t SET $($parts -join ', ') WHERE $($tables[$t]) = CAST(@id AS int)" $p -NonQuery
        if ($done -ne 1) { throw "Expected to change 1 row in dbo.$t, but $done matched. Nothing was saved." }
    }
}

function Sync-Plans {
    # The database plans follow the server's target, as usp_RefreshMigrationPlans does (Auto rows only).
    param($Conn, $Tx, [int]$InstanceId)
    return Invoke-Db $Conn $Tx @'
UPDATE mp SET TargetServer = i.TargetBuildName, TargetVersion = COALESCE(i.TargetVersion, mp.TargetVersion)
FROM dbo.MigrationPlans AS mp
JOIN dbo.Databases AS d ON d.DatabaseID = mp.DatabaseID
JOIN dbo.Instances AS i ON i.InstanceID = d.InstanceID
WHERE i.InstanceID = CAST(@i AS int) AND mp.PlanSource = 'Auto'
'@ @{ i = $InstanceId } -NonQuery
}

function Add-Audit {
    param($Conn, $Tx, [string]$Type, [string]$Target, [string]$Title, $Before, $After)
    $msg = [ordered]@{ title = $Title; by = "$([Environment]::UserDomainName)\$([Environment]::UserName)"; before = $Before; after = $After }
    $n = Invoke-Db $Conn $Tx 'INSERT dbo.AuditHistory (ScriptName, ActionType, TargetObject, ResultStatus, MessageText) VALUES (@s, @a, @t, ''OK'', @m)' @{
        s = $script:ScriptTag; a = $Type; t = $Target; m = (ConvertTo-Json $msg -Depth 6 -Compress) } -NonQuery
    if ($n -ne 1) { throw 'The audit row could not be written. Nothing was saved.' }
}

function Invoke-InTransaction {
    # Commits when the block succeeds, rolls back on any error, and always rolls back in a dry run.
    param([scriptblock]$Body)
    $conn = Open-Inventory
    try {
        $tx = $conn.BeginTransaction()
        try {
            $out = & $Body $conn $tx
            if ($DryRun) { $tx.Rollback() } else { $tx.Commit() }
            return $out
        }
        catch { try { $tx.Rollback() } catch { Write-Verbose 'Already rolled back by the server.' }; throw }
        finally { $tx.Dispose() }
    } finally { $conn.Dispose() }
}

# ---------------------------------------------------------------------------
# Operations behind the page
# ---------------------------------------------------------------------------
function Get-EditForm {
    param([string]$Kind, [int]$Id)
    $conn = Open-Inventory
    try {
        $rec = Get-Record $conn $null $Kind $Id
        $fields = @($script:Kinds[$Kind].Fields | Where-Object { Test-Editable $_ $rec } | ForEach-Object { ConvertTo-FieldJson $_ $rec[$_.Name] })
        $info = @(); $isAuto = $false
        if ($Kind -eq 'action') {
            $isAuto = $rec['ReadinessActions.Source'] -ne 'Manual'
            if ($isAuto) {
                $info += [string]$rec['ReadinessActions.Description']
                $info += 'The inventory found this item. To close it for good, choose Waived or Done; it then stays closed even if the condition is still there. If you fix the cause instead, Recalculate closes it for you.'
            }
            if ($rec['ReadinessActions.ObjectRef']) { $info += "Affects: $($rec['ReadinessActions.ObjectRef'])" }
        }
        if ($Kind -eq 'database' -and -not $rec.Contains('MigrationPlans.CurrentStatus')) { $info += 'This database has no plan row yet. Recalculate creates it.' }
        return [pscustomobject]@{ kind = $Kind; id = $Id; title = (Get-RecordTitle $conn $null $Kind $rec); info = $info; auto = $isAuto; fields = $fields }
    } finally { $conn.Dispose() }
}

function Save-Edit {
    param([string]$Kind, [int]$Id, $Changes, $Base)
    return Invoke-InTransaction {
        param($conn, $tx)
        $rec = Get-Record $conn $tx $Kind $Id -Lock
        $title = Get-RecordTitle $conn $tx $Kind $rec
        $set = [ordered]@{}
        foreach ($p in @($Changes.PSObject.Properties)) {
            $f = @($script:Kinds[$Kind].Fields | Where-Object { $_.Name -ceq $p.Name })
            if ($f.Count -ne 1 -or -not (Test-Editable $f[0] $rec)) { Deny "$($p.Name) can't be edited here." }
            $f = $f[0]; $now = $rec[$f.Name]
            $was = Get-Member2 $Base $f.Name; if ($was -eq '') { $was = $null }
            if ($was -cne $now) { Conflict "$($f.Label) was changed by someone else after you opened this form. It is now: $(if ($null -eq $now) { '(empty)' } else { $now }). Nothing was saved. Close the form and open it again." }
            $new = ConvertTo-Clean $f (Get-Member2 $Changes $f.Name) $now
            if ($new -cne $now) { $set[$f.Name] = $new }
        }
        if ($set.Count -eq 0) { Deny 'Nothing was changed.' }
        $val = { param($n) if ($set.Contains($n)) { $set[$n] } else { $rec[$n] } }   # value after this save
        $clock = @(Invoke-Db $conn $tx 'SELECT CAST(SYSUTCDATETIME() AS datetime2(0)) AS Utc, CAST(GETDATE() AS date) AS Today')[0]
        $note = ''

        if ($Kind -eq 'action') {
            $st = & $val 'ReadinessActions.Status'
            if ($st -eq 'Waived' -and -not (& $val 'ReadinessActions.Answer')) { Deny 'Waived needs a reason.' }
            if ($set.Contains('ReadinessActions.Status')) {
                if ($st -in 'Done', 'Waived') {
                    $set['ReadinessActions.ClosedDate'] = $clock['Utc']
                    $set['ReadinessActions.DecidedBy'] = $DecidedBy
                    $set['ReadinessActions.DecisionDate'] = $clock['Today']
                } elseif ($st -in $OpenItem) {
                    foreach ($c in 'ClosedDate', 'DecidedBy', 'DecisionDate') { $set["ReadinessActions.$c"] = $null }
                }
            }
        }
        elseif ($Kind -eq 'deviation' -and $set.Contains('MigrationDeviations.Status')) {
            $isOpen = (& $val 'MigrationDeviations.Status') -in $OpenDev
            if ($isOpen) { $set['MigrationDeviations.ClosedDate'] = $null }
            elseif (-not $rec['MigrationDeviations.ClosedDate']) { $set['MigrationDeviations.ClosedDate'] = $clock['Today'] }
        }
        elseif ($Kind -eq 'server' -and $set.Contains('Instances.Description') -and $rec.Contains('Instances.DescriptionSource')) {
            $set['Instances.DescriptionSource'] = $null       # empty source = typed by hand
        }
        elseif ($Kind -eq 'database') {
            if ((& $val 'Databases.InScope') -eq '0' -and -not (& $val 'Databases.ScopeNote')) { Deny 'Give a reason for taking the database out of scope.' }
            if ((& $val 'Databases.AssessmentWaived') -eq '1' -and -not (& $val 'Databases.AssessmentWaiverNote')) { Deny 'Give a reason for waiving the assessment.' }
            if ($set.Contains('Databases.InScope') -or $set.Contains('Databases.AssessmentWaived')) { $note = 'Press Recalculate to update this database''s plan and open items.' }
        }

        Set-Columns $conn $tx $Kind $Id $set
        if ($Kind -eq 'server' -and ($set.Contains('Instances.TargetBuildName') -or $set.Contains('Instances.TargetVersion'))) {
            $n = Sync-Plans $conn $tx $Id
            $note = "$n database plan$(if ($n -ne 1) { 's' }) now follow this target."
        }
        $re = Get-Record $conn $tx $Kind $Id                  # read back what SQL Server stored
        $before = [ordered]@{}; $after = [ordered]@{}
        foreach ($k in $set.Keys) { $before[$k] = $rec[$k]; $after[$k] = $re[$k] }
        Add-Audit $conn $tx 'EDIT' "${Kind}:$Id" $title $before $after

        $closed = $false; $status = $null
        if ($Kind -eq 'action')    { $status = $re['ReadinessActions.Status'];    $closed = $status -notin $OpenItem }
        if ($Kind -eq 'deviation') { $status = $re['MigrationDeviations.Status']; $closed = $status -notin $OpenDev }
        return [pscustomobject]@{ kind = $Kind; id = $Id; title = $title; status = $status; closed = $closed; note = $note; dryRun = [bool]$DryRun }
    }
}

function Get-ServerChoices {
    param($Conn, $Tx)
    # The dashboard identifies a server by name, so a name used by several instances is not offered.
    return @($script:ProjectWide) + @(Invoke-Db $Conn $Tx 'SELECT ServerName FROM dbo.Instances WHERE InScope = 1 GROUP BY ServerName HAVING COUNT(*) = 1 ORDER BY ServerName' | ForEach-Object { $_['ServerName'] })
}

function Get-NewForm {
    param([string]$Kind, [string]$Server)
    $conn = Open-Inventory
    try {
        $servers = Get-ServerChoices $conn $null
        if ($Server -and $servers -notcontains $Server) { $Server = '' }
        $fields = @($script:NewKinds[$Kind] | ForEach-Object {
            $v = $null; $opt = $null
            if ($_.Name -eq 'x.Server') { $opt = $servers; if ($Server) { $v = $Server } }
            elseif ($_.Type -eq 'select' -and $_.Required) { $v = $_.Options[0] }
            elseif ($_.Type -eq 'bit') { $v = '0' }
            ConvertTo-FieldJson $_ $v $opt })
        $title = 'Add a tracker item'; if ($Kind -eq 'deviation') { $title = 'Add a deviation' }
        return [pscustomobject]@{ kind = $Kind; id = 0; title = $title; info = @(); auto = $false; fields = $fields }
    } finally { $conn.Dispose() }
}

function Add-New {
    param([string]$Kind, $Values)
    return Invoke-InTransaction {
        param($conn, $tx)
        $set = [ordered]@{}; $server = $null
        foreach ($p in @($Values.PSObject.Properties)) {
            if (@($script:NewKinds[$Kind] | Where-Object { $_.Name -ceq $p.Name }).Count -ne 1) { Deny "$($p.Name) can't be set here." }
        }
        foreach ($f in $script:NewKinds[$Kind]) {
            if ($f.Name -eq 'x.Server') { $server = ConvertTo-Clean $f (Get-Member2 $Values $f.Name) $null (Get-ServerChoices $conn $tx); continue }
            $set[$f.Name] = ConvertTo-Clean $f (Get-Member2 $Values $f.Name)
        }
        $table = @($script:Kinds[$Kind].Tables.Keys)[0]; $key = $script:Kinds[$Kind].Tables[$table]
        $set["$table.InstanceID"] = $null
        if ($server -ne $script:ProjectWide) {
            $set["$table.InstanceID"] = @(Invoke-Db $conn $tx 'SELECT InstanceID FROM dbo.Instances WHERE ServerName = @s AND InScope = 1' @{ s = $server })[0]['InstanceID']
        }
        $clock = @(Invoke-Db $conn $tx 'SELECT CAST(SYSUTCDATETIME() AS datetime2(0)) AS Utc, CAST(GETDATE() AS date) AS Today, FORMAT(SYSUTCDATETIME(), ''yyyyMMdd_HHmmssfff'') AS Stamp')[0]
        if ($Kind -eq 'action') {
            $set["$table.ActionKey"] = "M_UI_$($clock['Stamp'])"
            $set["$table.Status"] = 'Open'; $set["$table.Source"] = 'Manual'; $set["$table.LastSeenDate"] = $clock['Utc']
        } else {
            $max = @(Invoke-Db $conn $tx "SELECT ISNULL(MAX(TRY_CAST(SUBSTRING(DeviationKey, 2, 9) AS int)), 0) AS N FROM dbo.MigrationDeviations WITH (UPDLOCK, HOLDLOCK) WHERE DeviationKey LIKE 'D%'")[0]['N']
            $set["$table.DeviationKey"] = 'D{0:00}' -f ([int]$max + 1)
            $set["$table.FoundDate"] = $clock['Today']
            if ($set["$table.Status"] -notin $OpenDev) { $set["$table.ClosedDate"] = $clock['Today'] }
        }
        $cols = @(); $marks = @(); $p = @{}; $n = 0
        foreach ($k in $set.Keys) { $n++; $cols += '[' + $k.Substring($table.Length + 1) + ']'; $marks += "@p$n"; $p["p$n"] = $set[$k] }
        $id = [int]@(Invoke-Db $conn $tx "INSERT dbo.$table ($($cols -join ', ')) VALUES ($($marks -join ', ')); SELECT CAST(SCOPE_IDENTITY() AS int) AS Id" $p)[0]['Id']
        $re = Get-Record $conn $tx $Kind $id
        $title = Get-RecordTitle $conn $tx $Kind $re
        $after = [ordered]@{}; foreach ($k in $set.Keys) { $after[$k] = $re[$k] }
        Add-Audit $conn $tx 'ADD' "${Kind}:$id" $title $null $after
        return [pscustomobject]@{ kind = $Kind; id = $id; title = $title; status = $re["$table.Status"]; closed = $false; note = 'It appears when you refresh the page.'; dryRun = [bool]$DryRun }
    }
}

function Get-History {
    $conn = Open-Inventory
    try {
        $rows = @(Invoke-Db $conn $null "SELECT TOP (60) AuditID, ExecutionTime, ActionType, TargetObject, ResultStatus, MessageText FROM dbo.AuditHistory WHERE ScriptName = @s ORDER BY AuditID DESC" @{ s = $script:ScriptTag })
        $labels = @{}; foreach ($k in $script:Kinds.Keys) { foreach ($f in $script:Kinds[$k].Fields) { $labels[$f.Name] = $f } }
        $items = foreach ($r in $rows) {
            $m = ConvertFrom-Json $r['MessageText']
            $lines = @()
            $after = Get-Member2 $m 'after'; $before = Get-Member2 $m 'before'
            if ($after) {
                foreach ($p in $after.PSObject.Properties) {
                    if (-not $labels.ContainsKey($p.Name)) { continue }    # derived columns are left out of the list
                    $f = $labels[$p.Name]; $from = Get-Member2 $before $p.Name; $to = Get-Member2 $after $p.Name
                    if ($r['ActionType'] -eq 'ADD' -and ($null -eq $to -or $to -eq '0')) { continue }
                    if ($f.Type -eq 'bit') { $from = $(if ($from -eq '1') { 'Yes' } else { 'No' }); $to = $(if ($to -eq '1') { 'Yes' } else { 'No' }) }
                    if ($f.Type -eq 'datetime') { if ($from) { $from = $from.Substring(0, 16).Replace('T', ' ') }; if ($to) { $to = $to.Substring(0, 16).Replace('T', ' ') } }
                    $lines += [pscustomobject]@{ label = $f.Label; from = $from; to = $to }
                }
            }
            [pscustomobject]@{ id = [long]$r['AuditID']; utc = $r['ExecutionTime'].Substring(0, 19) + 'Z'; type = $r['ActionType']; title = (Get-Member2 $m 'title')
                               by = (Get-Member2 $m 'by'); lines = $lines; undone = ($r['ResultStatus'] -eq 'UNDONE')
                               canUndo = ($r['ActionType'] -in 'EDIT', 'ADD' -and $r['ResultStatus'] -eq 'OK') }
        }
        return [pscustomobject]@{ items = @($items) }
    } finally { $conn.Dispose() }
}

function Undo-Change {
    param([long]$AuditId)
    return Invoke-InTransaction {
        param($conn, $tx)
        $row = @(Invoke-Db $conn $tx "SELECT ActionType, TargetObject, ResultStatus, MessageText FROM dbo.AuditHistory WITH (UPDLOCK, HOLDLOCK) WHERE AuditID = CAST(@a AS bigint) AND ScriptName = @s" @{ a = $AuditId; s = $script:ScriptTag })
        if ($row.Count -eq 0) { Deny 'That change is not in the history.' }
        $row = $row[0]
        if ($row['ResultStatus'] -ne 'OK' -or $row['ActionType'] -notin 'EDIT', 'ADD') { Deny 'That change can''t be undone, or it already was.' }
        $kind, $id = $row['TargetObject'].Split(':'); $id = [int]$id
        if (-not $script:Kinds.ContainsKey($kind)) { Deny 'Unknown kind of change.' }
        $m = ConvertFrom-Json $row['MessageText']; $after = Get-Member2 $m 'after'; $before = Get-Member2 $m 'before'
        $rec = Get-Record $conn $tx $kind $id -Lock
        $set = [ordered]@{}; $now = [ordered]@{}
        foreach ($p in $after.PSObject.Properties) {
            if ((Get-Member2 $after $p.Name) -cne $rec[$p.Name]) { Conflict "$($p.Name.Split('.')[1]) was changed again after this edit, so undoing it would lose the later change. Nothing was changed. Edit the item instead." }
            $set[$p.Name] = Get-Member2 $before $p.Name; $now[$p.Name] = $rec[$p.Name]
        }
        if ($row['ActionType'] -eq 'ADD') {
            $table = @($script:Kinds[$kind].Tables.Keys)[0]
            $n = Invoke-Db $conn $tx "DELETE dbo.$table WHERE $($script:Kinds[$kind].Tables[$table]) = CAST(@id AS int)" @{ id = $id } -NonQuery
            if ($n -ne 1) { throw "Expected to remove 1 row, but $n matched. Nothing was changed." }
        } else {
            Set-Columns $conn $tx $kind $id $set
            if ($kind -eq 'server' -and ($set.Contains('Instances.TargetBuildName') -or $set.Contains('Instances.TargetVersion'))) { [void](Sync-Plans $conn $tx $id) }
        }
        [void](Invoke-Db $conn $tx "UPDATE dbo.AuditHistory SET ResultStatus = 'UNDONE' WHERE AuditID = CAST(@a AS bigint)" @{ a = $AuditId } -NonQuery)
        Add-Audit $conn $tx 'UNDO' "${kind}:$id" (Get-Member2 $m 'title') $now $set
        return [pscustomobject]@{ title = (Get-Member2 $m 'title'); dryRun = [bool]$DryRun }
    }
}

function Find-Items {
    param([string]$Text)
    $like = '%' + ($Text.Trim().TrimStart('#') -replace '([\[%_])', '[$1]') + '%'
    $conn = Open-Inventory
    try {
        $rows = @(Invoke-Db $conn $null @'
SELECT TOP (100) 'action' AS Kind, ActionID AS Id, CONCAT('#', ActionID) AS Tag, ServerName, DatabaseName, Status, Category, Description AS Text
FROM dbo.vw_MigrationTracker
WHERE CAST(ActionID AS varchar(12)) = @t OR CONCAT_WS(' ', ServerName, DatabaseName, Description, Owner, Notes, Answer, ActionKey, Status) LIKE @q
ORDER BY CASE WHEN CAST(ActionID AS varchar(12)) = @t THEN 0 WHEN Status IN ('Open', 'In progress') THEN 1 ELSE 2 END, ActionID DESC
'@ @{ q = $like; t = $Text.Trim().TrimStart('#') })
        if ($script:HasDeviations) {
            $rows += @(Invoke-Db $conn $null @'
SELECT TOP (100) 'deviation' AS Kind, DeviationID AS Id, DeviationKey AS Tag, ServerName, DatabaseNames AS DatabaseName, Status, Category, Finding AS Text
FROM dbo.vw_MigrationDeviations
WHERE CONCAT_WS(' ', DeviationKey, ServerName, DatabaseNames, Finding, PlanAction, Owner, Status) LIKE @q
ORDER BY CASE WHEN DeviationKey = @t THEN 0 ELSE 1 END, IsOpen DESC, DeviationKey
'@ @{ q = $like; t = $Text.Trim() })
        }
        $items = foreach ($r in $rows) { [pscustomobject]@{ kind = $r['Kind']; id = [int]$r['Id']; tag = $r['Tag']; server = $r['ServerName']; database = $r['DatabaseName']; status = $r['Status']; category = $r['Category']; text = $r['Text'] } }
        return [pscustomobject]@{ items = @($items) }
    } finally { $conn.Dispose() }
}

function Resolve-Target {
    # The page knows servers, databases and deviations by name: turn that into an id.
    param([string]$Kind, [string]$Server, [string]$Name)
    $conn = Open-Inventory
    try {
        switch ($Kind) {
            'deviation' { $r = @(Invoke-Db $conn $null 'SELECT DeviationID AS Id FROM dbo.MigrationDeviations WHERE DeviationKey = @n' @{ n = $Name }) }
            'server'    { $r = @(Invoke-Db $conn $null 'SELECT InstanceID AS Id FROM dbo.Instances WHERE ServerName = @s AND InScope = 1' @{ s = $Server }) }
            'database'  { $r = @(Invoke-Db $conn $null 'SELECT d.DatabaseID AS Id FROM dbo.Databases AS d JOIN dbo.Instances AS i ON i.InstanceID = d.InstanceID WHERE i.ServerName = @s AND i.InScope = 1 AND d.DatabaseName = @n' @{ s = $Server; n = $Name }) }
            default     { Deny 'Unknown kind.' }
        }
        if ($r.Count -eq 0) { Deny "$Name$(if ($Name -and $Server) { ' on ' })$Server is not in the inventory." }
        if ($r.Count -gt 1) { Deny "$Server has more than one instance in the inventory, so the page can't tell which one to change." }
        return [int]$r[0]['Id']
    } finally { $conn.Dispose() }
}

function Invoke-Recalculate {
    return Invoke-InTransaction {
        param($conn, $tx)
        $q = "SELECT COUNT(*) AS N FROM dbo.ReadinessActions WHERE Status IN ('Open', 'In progress')"
        $was = @(Invoke-Db $conn $tx $q)[0]['N']
        [void]@(Invoke-Db $conn $tx 'EXEC dbo.usp_RefreshMigrationPlans @DefaultTargetVersion = @v' @{ v = $TargetVersionDefault } -Timeout 300)
        [void]@(Invoke-Db $conn $tx 'EXEC dbo.usp_RefreshReadinessActions' -Timeout 300)
        $is = @(Invoke-Db $conn $tx $q)[0]['N']
        Add-Audit $conn $tx 'RECALCULATE' 'project' "Recalculate: open items $was to $is" $null $null
        return [pscustomobject]@{ before = [int]$was; after = [int]$is; dryRun = [bool]$DryRun }
    }
}

# ---------------------------------------------------------------------------
# The page: the dashboard's own HTML plus the edit controls
# ---------------------------------------------------------------------------
$script:EditorCss = @'
<style>
body{padding-top:52px}
/* Use the window: the shared page stops at 1240px. Buttons stay in view if a table still scrolls. */
.wrap,.hull .in{max-width:1800px}
.body{padding-left:16px}
td.edc{position:sticky;right:0;background:var(--deck)}
td .eb.indb{display:block;margin-top:5px}
.srv,.goto,#deviations,tr[id]{scroll-margin-top:64px}
#edbar{position:fixed;z-index:20;top:0;left:0;right:0;min-height:52px;display:flex;flex-wrap:wrap;align-items:center;gap:6px 8px;padding:7px 24px;background:#fff;border-bottom:4px solid var(--keel);font-size:14px}
#edbar .who{margin-right:auto;color:var(--steel)} #edbar .who b{color:var(--hull);font-stretch:87%}
#edbar .dry{background:var(--caution);color:#201a00;font-weight:700;padding:3px 9px}
.eb{font:inherit;font-weight:600;font-stretch:87%;padding:5px 11px;border:2px solid var(--hull);border-radius:0;background:var(--deck);color:var(--hull);cursor:pointer}
.eb:hover{background:var(--hull);color:#fff} .eb[disabled]{opacity:.5;cursor:default}
.eb.go{background:var(--hull);color:#fff} .eb.go:hover{background:var(--keel);border-color:var(--keel)}
.eb.sm{font-size:13px;padding:2px 8px;border-width:1px}
td.edc,th.edc{white-space:nowrap;text-align:right} td.edc .eb+.eb{margin-left:5px}
tr.ed-closed>td:not(.edc){text-decoration:line-through;opacity:.55} .edtag{font-size:13px;font-weight:700;color:var(--go);margin-right:8px}
.edtools{display:flex;gap:8px;margin:14px 0 0}
#edpanel{position:fixed;z-index:30;top:0;right:0;bottom:0;width:min(560px,100vw);background:var(--deck);border-left:8px solid var(--hull);box-shadow:0 0 0 100vmax rgba(20,48,77,.35);display:none;flex-direction:column}
#edpanel.on{display:flex}
#edpanel header{display:flex;align-items:flex-start;gap:12px;padding:18px 20px 12px;border-bottom:1px solid var(--rule)}
#edpanel h2{margin:0;flex:1;font-size:26px;line-height:1.1;font-stretch:75%;color:var(--hull);overflow-wrap:anywhere}
#edbody{flex:1;overflow:auto;padding:14px 20px} #edbody p.info{margin:0 0 10px;font-size:14px;color:var(--steel);white-space:pre-wrap;overflow-wrap:anywhere}
#edpanel footer{margin:0;max-width:none;display:flex;align-items:center;gap:10px;padding:12px 20px;border-top:1px solid var(--rule)}
#edmsg{flex:1;font-size:14px;font-weight:600;color:var(--stop);overflow-wrap:anywhere} #edmsg.ok{color:var(--go)}
.ef{display:block;margin:0 0 14px} .ef>span{display:block;font-weight:600;color:var(--hull);margin:0 0 3px} .ef small{display:block;font-size:13px;color:var(--steel);margin-top:3px}
.ef input:not([type=checkbox]),.ef select,.ef textarea,#edq{width:100%;font:inherit;padding:7px 9px;border:2px solid var(--idle);border-radius:0;background:#fff;color:var(--ink)}
.ef textarea{min-height:84px;resize:vertical} .ef input:focus,.ef select:focus,.ef textarea:focus,#edq:focus{border-color:var(--hull);outline:none}
.ef.bit{display:grid;grid-template-columns:22px 1fr;align-items:center;column-gap:8px} .ef.bit>span{margin:0} .ef.bit input{width:18px;height:18px;margin:0;accent-color:var(--hull)} .ef.bit small{grid-column:2}
.eh{padding:10px 0;border-bottom:1px solid var(--rule);font-size:14px;display:grid;grid-template-columns:1fr auto;gap:4px 12px} .eh b{color:var(--hull)} .eh div{overflow-wrap:anywhere} .eh .sub s{opacity:.8}
.eh>.eb{align-self:start}
.eh.undone{opacity:.55}
@media print{#edbar,#edpanel,.edc,.edtools{display:none!important} body{padding-top:0}}
</style>
'@

$script:EditorJs = @'
<script>
(function(){
'use strict';
var C = window.migEditor, dirty = 0, form = null, cur = null, opener = null, seq = 0;
function el(tag, cls, text){ var e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined && text !== null) e.textContent = text; return e; }
function btn(text, cls, fn){ var b = el('button', 'eb ' + (cls || ''), text); b.type = 'button'; b.onclick = fn; return b; }
function $(id){ return document.getElementById(id); }
/* Windows PowerShell 5.1 can write an array as {value:[...],Count:n} */
function plain(k, v){ return v && typeof v === 'object' && Array.isArray(v.value) && typeof v.Count === 'number' ? v.value : v; }
function api(path, body){
  var o = { headers: { 'X-Migration-Editor': C.token }, credentials: 'same-origin', cache: 'no-store' };
  if (body !== undefined) { o.method = 'POST'; o.headers['Content-Type'] = 'application/json'; o.body = JSON.stringify(body); }
  return fetch('/api/' + path, o).then(
    function(r){ return r.text().then(function(t){ return JSON.parse(t, plain); }).catch(function(){ throw new Error('The editor answered with something unreadable (HTTP ' + r.status + ').'); }).then(function(j){ if (!r.ok) throw new Error(j.error || ('HTTP ' + r.status)); return j; }); },
    function(){ throw new Error('The editor is not answering. Check that its PowerShell window is still open.'); });
}
function q(o){ return Object.keys(o).map(function(k){ return k + '=' + encodeURIComponent(o[k]); }).join('&'); }

/* ---- top bar ---- */
var bar = el('div'); bar.id = 'edbar';
var who = el('div', 'who'); who.appendChild(document.createTextNode('Editing ')); who.appendChild(el('b', '', C.database)); who.appendChild(document.createTextNode(' on ' + C.instance)); bar.appendChild(who);
if (C.dryRun) bar.appendChild(el('span', 'dry', 'Dry run: nothing is saved'));
bar.appendChild(btn('Find any item', '', showFind));
bar.appendChild(btn('Add item', '', function(){ openNew('action', ''); }));
if (C.hasDeviations) bar.appendChild(btn('Add deviation', '', function(){ openNew('deviation', ''); }));
bar.appendChild(btn('Recent changes', '', showHistory));
bar.appendChild(btn('Recalculate', '', showRecalc));
var bRef = btn('Refresh page', '', refresh); bar.appendChild(bRef);
document.body.appendChild(bar);

/* ---- side panel ---- */
var panel = el('aside'); panel.id = 'edpanel'; panel.setAttribute('role', 'dialog'); panel.setAttribute('aria-modal', 'true'); panel.setAttribute('aria-labelledby', 'edtitle');
var head = el('header'), h2 = el('h2'), body = el('div'), foot = el('footer'), msg = el('div'); h2.id = 'edtitle'; body.id = 'edbody'; msg.id = 'edmsg'; msg.setAttribute('role', 'status');
head.appendChild(h2); head.appendChild(btn('Cancel', 'sm', hide)); panel.appendChild(head); panel.appendChild(body); foot.appendChild(msg); panel.appendChild(foot); document.body.appendChild(panel);
function say(t, ok){ msg.textContent = t || ''; msg.className = ok ? 'ok' : ''; }
function show(title){ if (!panel.classList.contains('on')) opener = document.activeElement; seq++; h2.textContent = title; body.textContent = ''; while (foot.childNodes.length > 1) foot.removeChild(foot.lastChild); say(''); form = null; cur = null; panel.classList.add('on'); return seq; }
function changed(){ return form && Object.keys(collect()).length > 0; }
var asked = false;
function hide(){ if (changed() && !asked) { asked = true; say('You have unsaved changes. Press Cancel again to drop them.'); return; } asked = false; seq++; panel.classList.remove('on'); form = null; if (opener && opener.focus) opener.focus(); }
document.addEventListener('keydown', function(e){ if (e.key === 'Escape' && panel.classList.contains('on')) hide(); });
window.addEventListener('beforeunload', function(e){ if (panel.classList.contains('on') && changed()) { e.preventDefault(); e.returnValue = ''; } });

function norm(v){ return (v === null || v === undefined) ? '' : String(v).replace(/\r\n/g, '\n'); }
function shown(f){ var v = norm(f.value); if (f.type === 'datetime') return v.slice(0, 16); if (f.type === 'date') return v.slice(0, 10); return v; }
function input(f){
  var lab = el('label', 'ef' + (f.type === 'bit' ? ' bit' : '')), t = el('span', '', f.label), i;
  if (f.type === 'area') i = el('textarea');
  else if (f.type === 'select') { i = el('select'); f.options.forEach(function(o){ var x = el('option', '', o === '' ? '(none)' : o); x.value = o; i.appendChild(x); }); }
  else { i = el('input'); i.type = { bit: 'checkbox', date: 'date', datetime: 'datetime-local' }[f.type] || 'text'; }
  if (f.max) i.maxLength = f.max;
  if (f.type === 'bit') i.checked = f.value === '1'; else i.value = shown(f);
  i.name = f.name; f.input = i; i.addEventListener('input', function(){ asked = false; });
  if (f.type === 'bit') { lab.appendChild(i); lab.appendChild(t); } else { lab.appendChild(t); lab.appendChild(i); }
  if (f.help) lab.appendChild(el('small', '', f.help));
  return lab;
}
function read(f){ return f.type === 'bit' ? (f.input.checked ? '1' : '0') : f.input.value; }
function collect(){ var c = {}; form.fields.forEach(function(f){ var v = read(f); if (v !== (f.type === 'bit' ? (f.value === '1' ? '1' : '0') : f.start)) c[f.name] = v; }); return c; }
function draw(d, preset){
  form = d; asked = false; h2.textContent = d.title; body.textContent = '';
  d.info.forEach(function(t){ body.appendChild(el('p', 'info', t)); });
  var fm = el('form'); d.fields.forEach(function(f){ fm.appendChild(input(f)); f.start = f.type === 'bit' ? null : f.input.value; }); fm.onsubmit = function(e){ e.preventDefault(); save(); };
  body.appendChild(fm);
  if (preset) d.fields.forEach(function(f){ if (preset[f.name] !== undefined) f.input.value = preset[f.name]; });
  foot.appendChild(btn(d.id ? 'Save' : 'Add', 'go', save)).id = 'edsave';
  var first = d.fields[preset ? 1 : 0]; if (first) first.input.focus();
}
function save(){
  if (!form) return;
  var d = form, b = $('edsave'), ch = d.id ? collect() : {}, base = {}, s = seq;
  if (d.id) { if (!Object.keys(ch).length) { say('Nothing was changed.'); return; } d.fields.forEach(function(f){ if (ch[f.name] !== undefined) base[f.name] = f.value; }); }
  else d.fields.forEach(function(f){ ch[f.name] = read(f); });
  b.disabled = true; say('Saving...', true);
  api(d.id ? 'save' : 'add', { kind: d.kind, id: d.id, changes: ch, base: base }).then(function(r){
    mark(r, d.id === 0); toast((r.dryRun ? 'Dry run, not saved: ' : 'Saved: ') + r.title + (r.note ? '. ' + r.note : ''));
    if (s === seq) { form = null; hide(); }
  }, function(e){ if (s === seq) { b.disabled = false; say(e.message); } });
}
function toast(t){ who.textContent = t; dirty++; bRef.classList.add('go'); bRef.textContent = 'Refresh page (' + dirty + ')'; }

/* ---- edit and add ---- */
function openEdit(kind, id, preset){
  var s = show('Loading...');
  api('form?' + q({ kind: kind, id: id })).then(function(d){ if (s === seq) draw(d, typeof preset === 'function' ? preset(d) : preset); }, function(e){ if (s === seq) { h2.textContent = 'Could not open it'; say(e.message); } });
}
function openNamed(kind, server, name, preset){
  var s = show('Loading...');
  api('resolve?' + q({ kind: kind, server: server, name: name })).then(function(r){ if (s === seq) openEdit(kind, r.id, preset); }, function(e){ if (s === seq) { h2.textContent = 'Could not open it'; say(e.message); } });
}
function openNew(kind, server){
  var s = show('Loading...');
  api('new?' + q({ kind: kind, server: server })).then(function(d){ if (s === seq) draw(d); }, function(e){ if (s === seq) { h2.textContent = 'Could not open it'; say(e.message); } });
}
function closing(d){ return { 'ReadinessActions.Status': d.auto ? 'Waived' : 'Done' }; }

/* ---- history, find, recalculate ---- */
function showHistory(){
  var s = show('Recent changes');
  api('history').then(function(r){
    if (s !== seq) return;
    if (!r.items.length) { body.appendChild(el('p', 'info', 'No changes have been made with this editor yet.')); return; }
    r.items.forEach(function(h){
      var d = el('div', 'eh' + (h.undone ? ' undone' : '')), t = el('div');
      t.appendChild(el('b', '', { EDIT: '', ADD: 'Added ', UNDO: 'Undid a change to ', RECALCULATE: '' }[h.type] + h.title));
      t.appendChild(el('span', 'sub', new Date(h.utc).toLocaleString() + ', ' + h.by + (h.undone ? ', undone since' : '')));
      h.lines.forEach(function(l){ t.appendChild(el('span', 'sub', l.label + ': ' + (h.type === 'ADD' ? '' : cut(l.from) + ' \u2192 ') + cut(l.to))); });
      d.appendChild(t);
      if (h.canUndo) d.appendChild(btn('Undo', 'sm', function(){
        var b = this; b.disabled = true; say('Undoing...', true);
        api('undo', { id: h.id }).then(function(x){ toast((x.dryRun ? 'Dry run, not undone: ' : 'Undone: ') + x.title); showHistory(); }, function(e){ b.disabled = false; say(e.message); });
      }));
      body.appendChild(d);
    });
  }, function(e){ if (s === seq) say(e.message); });
}
function cut(v){ v = norm(v); if (!v) return '(empty)'; return v.length > 140 ? v.slice(0, 140) + '...' : v; }
function showFind(){
  var s = show('Find any item'), i = el('input'), out = el('div'), timer, n = 0; i.id = 'edq'; i.type = 'search'; i.placeholder = 'Number, server, database, owner or words'; i.setAttribute('aria-label', i.placeholder);
  body.appendChild(el('p', 'info', 'Searches the whole tracker and deviations log, including closed items, so you can reopen one.')); body.appendChild(i); body.appendChild(out); i.focus();
  i.oninput = function(){ clearTimeout(timer); timer = setTimeout(function(){
    var mine = ++n; if (!i.value.trim()) { out.textContent = ''; return; }
    api('find?' + q({ q: i.value })).then(function(r){
      if (mine !== n || s !== seq) return; out.textContent = ''; say('');
      if (!r.items.length) out.appendChild(el('p', 'info', 'Nothing matches.'));
      r.items.forEach(function(x){ var d = el('div', 'eh'), t = el('div'); t.appendChild(el('b', '', x.tag + ' ' + x.server + (x.database ? ', ' + x.database : ''))); t.appendChild(el('span', 'sub', x.status + ', ' + x.category)); t.appendChild(el('div', '', cut(x.text))); d.appendChild(t); d.appendChild(btn('Edit', 'sm', function(){ openEdit(x.kind, x.id); })); out.appendChild(d); });
    }, function(e){ if (s === seq) say(e.message); });
  }, 250); };
}
function showRecalc(){
  var s = show('Recalculate plans and open items');
  body.appendChild(el('p', 'info', 'Runs usp_RefreshMigrationPlans and usp_RefreshReadinessActions, the same two procedures the inventory import uses.\n\nIt closes Auto items whose cause is gone, adds new ones, reopens Resolved items whose cause is back, and updates Auto database plans. Done and Waived items stay closed.\n\nThis can\u2019t be undone from Recent changes.'));
  foot.appendChild(btn('Recalculate', 'go', function(){
    var b = this; b.disabled = true; say('Running...', true);
    api('recalculate', {}).then(function(r){ var t = (r.dryRun ? 'Dry run, not saved. ' : 'Recalculated. ') + 'Open items: ' + r.before + ' before, ' + r.after + ' after.'; toast(t); if (s === seq) say(t, true); }, function(e){ if (s === seq) { b.disabled = false; say(e.message); } });
  }));
}
function refresh(){
  bRef.disabled = true; bRef.textContent = 'Refreshing...';
  var openNames = []; document.querySelectorAll('details.srv[open] .name').forEach(function(n){ openNames.push(n.textContent); });
  api('refresh', {}).then(function(){ try { sessionStorage.setItem('migEd', JSON.stringify({ open: openNames, y: window.scrollY })); } catch (e) {} location.reload(); },
    function(e){ bRef.disabled = false; bRef.textContent = 'Refresh page'; who.textContent = e.message; });
}

/* ---- buttons on the dashboard's own rows ---- */
function mark(r, isNew){
  if (isNew || r.dryRun) return;
  document.querySelectorAll('[data-ed="' + r.kind + ':' + (r.kind === 'action' ? r.id : r.title.split(' ')[0]) + '"]').forEach(function(c){
    var tr = c.parentNode, t = c.querySelector('.edtag'); if (!t) { t = el('span', 'edtag'); c.insertBefore(t, c.firstChild); }
    t.textContent = r.status; tr.classList.toggle('ed-closed', r.closed); var b = c.querySelector('.edclose'); if (b) b.style.display = r.closed ? 'none' : '';
  });
}
function addColumn(table, make){
  var h = table.tHead.rows[0]; h.appendChild(el('th', 'edc'));
  Array.prototype.forEach.call(table.tBodies[0].rows, function(tr){ var td = el('td', 'edc'); make(tr, td); tr.appendChild(td); });
}
document.querySelectorAll('table').forEach(function(t){
  if (!t.tHead || !t.tBodies.length) return;
  var srv = t.closest('details.srv'), server = srv ? srv.querySelector('.name').textContent : '', h0 = t.tHead.rows[0].cells[0].textContent;
  if (t.querySelector('tr[id^="item-"]')) addColumn(t, function(tr, td){
    if (tr.id.indexOf('item-') !== 0) return; var id = +tr.id.slice(5); td.setAttribute('data-ed', 'action:' + id);
    td.appendChild(btn('Edit', 'sm', function(){ openEdit('action', id); })); td.appendChild(btn('Close item', 'sm edclose', function(){ openEdit('action', id, closing); }));
  });
  else if (t.querySelector('td.devkey')) addColumn(t, function(tr, td){
    var k = tr.querySelector('td.devkey').textContent; td.setAttribute('data-ed', 'deviation:' + k);
    td.appendChild(btn('Edit', 'sm', function(){ openNamed('deviation', '', k); }));
  });
  else if (srv && h0 === 'Database') Array.prototype.forEach.call(t.tBodies[0].rows, function(tr){
    /* Under the name, not in a column of its own: this table is already the widest. */
    if (tr.cells[1].textContent === '') return; /* shipped, but not in the inventory */
    var n = tr.cells[0].textContent; tr.cells[0].appendChild(btn('Edit', 'sm indb', function(){ openNamed('database', server, n); }));
  });
});
document.querySelectorAll('details.srv').forEach(function(d){
  var n = d.querySelector('.name').textContent, t = el('div', 'edtools'), b = d.querySelector('.body');
  t.appendChild(btn('Edit server', 'sm', function(){ openNamed('server', n, ''); })); t.appendChild(btn('Add item for this server', 'sm', function(){ openNew('action', n); }));
  if (C.hasDeviations) t.appendChild(btn('Add deviation for this server', 'sm', function(){ openNew('deviation', n); }));
  b.insertBefore(t, b.firstChild);
});
try {
  var st = JSON.parse(sessionStorage.getItem('migEd') || 'null'); sessionStorage.removeItem('migEd');
  if (st) { document.querySelectorAll('details.srv').forEach(function(d){ if (st.open.indexOf(d.querySelector('.name').textContent) >= 0) d.open = true; }); window.scrollTo({ top: st.y, behavior: 'instant' }); }
} catch (e) {}
})();
</script>
'@

function Update-Page {
    # Builds the dashboard and adds the edit controls. Takes as long as the dashboard script does.
    & $DashboardScript -InventoryInstance $InventoryInstance -InventoryDatabase $InventoryDatabase -Mode Static `
        -OutputPath (Join-Path $script:TempDir 'page.html') -LogPath (Join-Path $script:TempDir 'publish.log') | Out-Null
    $html = [System.IO.File]::ReadAllText((Join-Path $script:TempDir 'page.html'))
    $cfg = ConvertTo-Json ([ordered]@{ token = $script:Token; instance = $InventoryInstance; database = $InventoryDatabase
                                       dryRun = [bool]$DryRun; hasDeviations = $script:HasDeviations }) -Compress
    $cfg = $cfg.Replace('<', '\u003c')
    $at = $html.LastIndexOf('</body>')
    if ($at -lt 0) { throw 'The dashboard page has no </body> tag, so the edit controls could not be added.' }
    $script:Page = $html.Substring(0, $at) + $script:EditorCss + "<script>window.migEditor = $cfg;</script>`n" + $script:EditorJs + $html.Substring($at)
    $script:PageAt = Get-Date
}

# ---------------------------------------------------------------------------
# Web side
# ---------------------------------------------------------------------------
function Send-Text {
    param($Response, [int]$Status, [string]$Type, [string]$Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $Response.StatusCode = $Status; $Response.ContentType = "$Type; charset=utf-8"
    $Response.Headers['Cache-Control'] = 'no-store'
    $Response.Headers['X-Frame-Options'] = 'DENY'
    $Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Response.Headers['Referrer-Policy'] = 'no-referrer'
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}
function Send-Json { param($Response, [int]$Status, $Object) Send-Text $Response $Status 'application/json' (ConvertTo-Json $Object -Depth 8 -Compress) }

function New-Secret {
    $b = New-Object byte[] 32; $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    return ([System.BitConverter]::ToString($b) -replace '-', '').ToLowerInvariant()
}

function Get-Kind { param($Value, $Set) if ($Value -and $Set.ContainsKey([string]$Value)) { return ([string]$Value).ToLowerInvariant() } Deny 'Unknown kind.' }

function Invoke-Request {
    param($Context)
    $req = $Context.Request; $res = $Context.Response; $path = $req.Url.AbsolutePath
    if (-not $req.IsLocal -or $req.UserHostName -ne "localhost:$Port") { Send-Text $res 403 'text/plain' 'This editor answers only to this computer.'; return }

    if ($path -eq '/' -and $req.HttpMethod -eq 'GET' -and $req.QueryString['key'] -ceq $script:Key) {
        # Swap the key in the address for a cookie that page scripts and other sites cannot use.
        $res.Headers['Set-Cookie'] = "$($script:CookieName)=$($script:Key); Path=/; HttpOnly; SameSite=Strict"
        $res.RedirectLocation = '/'; $res.Headers['Cache-Control'] = 'no-store'; $res.StatusCode = 303
        return
    }
    $c = $req.Cookies[$script:CookieName]
    if ($null -eq $c -or $c.Value -cne $script:Key) { Send-Text $res 403 'text/plain' 'Open the editor with the full address shown in its PowerShell window.'; return }

    if ($path -eq '/' -and $req.HttpMethod -eq 'GET') {
        if (((Get-Date) - $script:PageAt).TotalMinutes -gt 10) { Update-Page }
        Send-Text $res 200 'text/html' $script:Page
        return
    }
    if (-not $path.StartsWith('/api/')) { Send-Text $res 404 'text/plain' 'Not found.'; return }
    if ($req.Headers['X-Migration-Editor'] -cne $script:Token) { Send-Json $res 403 @{ error = 'This page is from an earlier run of the editor. Reload it.' }; return }
    $qs = $req.QueryString; $op = "$($req.HttpMethod) $($path.Substring(5))"; $in = $null
    if ($req.HttpMethod -eq 'POST') {
        if ($req.ContentLength64 -gt 1MB) { Deny 'That is too much text.' }
        $sr = New-Object System.IO.StreamReader ($req.InputStream, [System.Text.Encoding]::UTF8)
        try { $in = ConvertFrom-Json $sr.ReadToEnd() } finally { $sr.Dispose() }
    }
    $out = switch ($op) {
        'GET form'         { Get-EditForm (Get-Kind $qs['kind'] $script:Kinds) ([int]$qs['id']); break }
        'GET new'          { Get-NewForm (Get-Kind $qs['kind'] $script:NewKinds) ([string]$qs['server']); break }
        'GET resolve'      { [pscustomobject]@{ id = (Resolve-Target (Get-Kind $qs['kind'] $script:Kinds) ([string]$qs['server']) ([string]$qs['name'])) }; break }
        'GET history'      { Get-History; break }
        'GET find'         { Find-Items ([string]$qs['q']); break }
        'POST save'        { Save-Edit (Get-Kind (Get-Member2 $in 'kind') $script:Kinds) ([int](Get-Member2 $in 'id')) (Get-Member2 $in 'changes') (Get-Member2 $in 'base'); break }
        'POST add'         { Add-New (Get-Kind (Get-Member2 $in 'kind') $script:NewKinds) (Get-Member2 $in 'changes'); break }
        'POST undo'        { Undo-Change ([long](Get-Member2 $in 'id')); break }
        'POST recalculate' { Invoke-Recalculate; break }
        'POST refresh'     { Update-Page; [pscustomobject]@{ ok = $true }; break }
        default            { $null }
    }
    if ($null -eq $out) { Send-Json $res 404 @{ error = 'Not found.' }; return }
    Send-Json $res 200 $out
    if ($req.HttpMethod -eq 'POST' -and $op -ne 'POST refresh') {
        $what = Get-Member2 $out 'title'; if (-not $what) { $what = 'plans and open items' }
        Write-Host ("{0:HH:mm:ss}  {1}{2}  {3}" -f (Get-Date), $path.Substring(5), $(if ($DryRun) { ' (dry run)' } else { '' }), $what)
    }
}

# ---------------------------------------------------------------------------
# Main (skipped when the file is dot-sourced, so the functions can be tested)
# ---------------------------------------------------------------------------
if ($MyInvocation.InvocationName -ne '.') {
    if (-not (Test-Path -LiteralPath $DashboardScript)) { throw "Publish-MigrationDashboard.ps1 was not found at '$DashboardScript'. Put both scripts in one folder, or give -DashboardScript." }

    # An older copy lacks parameters and row markers the editor needs: say so before doing anything.
    $DashboardScript = (Resolve-Path -LiteralPath $DashboardScript).ProviderPath
    $have = (Get-Command -Name $DashboardScript).Parameters
    $lack = @('InventoryInstance', 'InventoryDatabase', 'Mode', 'OutputPath', 'LogPath' | Where-Object { -not $have.ContainsKey($_) })
    if ($lack.Count -gt 0 -or -not (Select-String -LiteralPath $DashboardScript -SimpleMatch 'item-$(' -Quiet)) {
        throw "'$DashboardScript' is an older version that the editor can't use. Replace it with the current Publish-MigrationDashboard.ps1, or point to a current copy with -DashboardScript."
    }

    Write-Host "Checking $InventoryDatabase on $InventoryInstance..."
    $conn = Open-Inventory
    try {
        $script:HasDeviations = $null -ne @(Invoke-Db $conn $null "SELECT OBJECT_ID(N'dbo.vw_MigrationDeviations') AS Id")[0]['Id']
        $need = [ordered]@{ ReadinessActions = 'UPDATE'; Instances = 'UPDATE'; Databases = 'UPDATE'; MigrationPlans = 'UPDATE'; AuditHistory = 'INSERT' }
        if ($script:HasDeviations) { $need['MigrationDeviations'] = 'UPDATE' }
        else { Write-Warning 'dbo.vw_MigrationDeviations is not there, so deviations cannot be edited. Install-InventoryDatabase.sql creates it.' }
        foreach ($t in $need.Keys) {
            $ok = @(Invoke-Db $conn $null 'SELECT HAS_PERMS_BY_NAME(@t, ''OBJECT'', @p) AS Ok' @{ t = "dbo.$t"; p = $need[$t] })[0]['Ok']
            if ($ok -ne '1') { throw "$([Environment]::UserDomainName)\$([Environment]::UserName) can't $($need[$t]) dbo.$t in $InventoryDatabase (or it does not exist). Start PowerShell as the account with SQL access." }
        }
    } finally { $conn.Dispose() }

    $script:Key = New-Secret; $script:Token = New-Secret; $script:CookieName = "migEditor$Port"
    $script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) "MigrationEditor-$PID"
    [void][System.IO.Directory]::CreateDirectory($script:TempDir)
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$Port/")
    try {
        try { $listener.Start() }
        catch { throw "Could not listen on port $Port. The editor may already be running in another window; otherwise give another -Port. ($($_.Exception.GetBaseException().Message))" }
        Write-Host 'Building the page...'
        Update-Page
        $url = "http://localhost:$Port/?key=$($script:Key)"
        Write-Host ''
        if ($DryRun) { Write-Host 'DRY RUN: every save is checked and then rolled back.' -ForegroundColor Yellow }
        Write-Host "Editor ready: $url"
        Write-Host "Don't share that address. Press Ctrl+C or close this window to stop."
        if (-not $NoBrowser) { try { Start-Process $url } catch { Write-Warning 'Could not open a browser. Open the address above yourself.' } }

        $last = Get-Date; $wait = $null
        while ($listener.IsListening) {
            if ($null -eq $wait) { $wait = $listener.GetContextAsync() }
            if (-not $wait.Wait(500)) {     # short waits, so Ctrl+C works
                if (((Get-Date) - $last).TotalHours -ge $IdleHours) { Write-Host "Not used for $IdleHours hours. Stopped."; break }
                continue
            }
            $ctx = $wait.Result; $wait = $null; $last = Get-Date
            try { Invoke-Request $ctx }
            catch {
                $e = $_.Exception.GetBaseException(); $code = 500
                if ($e -is [System.Data.DBConcurrencyException]) { $code = 409 } elseif ($e -is [System.ArgumentException]) { $code = 400 }
                if ($code -eq 500) { Write-Warning "$($ctx.Request.HttpMethod) $($ctx.Request.Url.AbsolutePath): $($e.Message)"; Write-Verbose $_.ScriptStackTrace }
                try {
                    if ($ctx.Request.Url.AbsolutePath -eq '/') { Send-Text $ctx.Response $code 'text/plain' "The dashboard could not be built: $($e.Message)" }
                    else { Send-Json $ctx.Response $code @{ error = $e.Message } }
                } catch { Write-Verbose 'The browser had gone away.' }
            }
            finally { try { $ctx.Response.Close() } catch { Write-Verbose 'The browser had gone away.' } }
        }
    }
    finally {
        $listener.Close()
        Remove-Item -LiteralPath $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host 'Editor stopped.'
    }
}
