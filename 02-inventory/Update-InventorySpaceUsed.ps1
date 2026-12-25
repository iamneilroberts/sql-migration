<#
.SYNOPSIS
    Reads the space actually used in each database on the in-scope source servers and
    records it in SQLMigrationInventory.dbo.Databases (DataUsedGB, LogUsedGB).

.DESCRIPTION
    SOURCE SERVERS (PRODUCTION): READ-ONLY. Runs Get-DatabaseSpaceUsed.sql, which only
    reads metadata (sys.master_files, FILEPROPERTY, DBCC SQLPERF(LOGSPACE)).

    INVENTORY DATABASE: CHANGED only with -Execute. Without it (the default) the script
    shows what it would record and changes nothing anywhere.

    Needs the inventory database from 01-setup.
    Only rows that already exist in dbo.Databases are updated; no rows are added.
    Servers come from dbo.Instances where InScope = 1 (or -ServerName).

    Works in Windows PowerShell 5.1 and PowerShell 7. Windows authentication by default.

.EXAMPLE
    # Preview: read every in-scope source, change nothing
    .\Update-InventorySpaceUsed.ps1 -InventoryInstance INVENTORY01

.EXAMPLE
    # Record the values
    .\Update-InventorySpaceUsed.ps1 -InventoryInstance INVENTORY01 -Execute

.NOTES
    Verify:   SELECT i.ServerName, d.DatabaseName, d.DataSizeGB, d.DataUsedGB, d.LogSizeGB, d.LogUsedGB,
                     d.SpaceUsedCollectedAt
              FROM dbo.Databases d JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
              WHERE i.InScope = 1 ORDER BY i.ServerName, d.DatabaseName;
    Rollback: UPDATE dbo.Databases SET DataUsedGB = NULL, LogUsedGB = NULL, SpaceUsedCollectedAt = NULL;
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InventoryInstance,
    [string]$InventoryDatabase = 'SQLMigrationInventory',
    [string[]]$ServerName,                       # limit to these dbo.Instances.ServerName values
    [string]$SqlPath = (Join-Path $PSScriptRoot 'Get-DatabaseSpaceUsed.sql'),
    [pscredential]$SqlCredential,                # SQL login instead of Windows authentication
    [int]$ConnectTimeoutSeconds = 10,
    [int]$QueryTimeoutSeconds = 300,
    [switch]$Execute
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function New-SqlConnection {
    param([string]$Instance, [string]$Database = 'master')
    $cs = "Server=$Instance;Database=$Database;TrustServerCertificate=True;Connect Timeout=$ConnectTimeoutSeconds;Application Name=InventorySpaceUsed;"
    if ($SqlCredential) {
        $cs += "User ID=$($SqlCredential.UserName);Password=$($SqlCredential.GetNetworkCredential().Password);"
    } else { $cs += 'Integrated Security=SSPI;' }
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    $conn.Open()
    return $conn
}

function Invoke-Query {
    param($Connection, [string]$Query, [hashtable]$Parameters = @{})
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $Query
    $cmd.CommandTimeout = $QueryTimeoutSeconds
    foreach ($k in $Parameters.Keys) {
        $v = $Parameters[$k]; if ($null -eq $v) { $v = [DBNull]::Value }
        [void]$cmd.Parameters.AddWithValue($k, $v)
    }
    $table = New-Object System.Data.DataTable
    [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($table)
    foreach ($row in $table.Rows) {
        $o = [ordered]@{}
        foreach ($c in $table.Columns) { $v = $row[$c]; if ($v -is [DBNull]) { $v = $null }; $o[$c.ColumnName] = $v }
        [pscustomobject]$o
    }
}

$spaceSql = [System.IO.File]::ReadAllText($SqlPath)
$inv = New-SqlConnection -Instance $InventoryInstance -Database $InventoryDatabase
try {
    $cols = @(Invoke-Query $inv "SELECT name FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Databases') AND name IN (N'DataUsedGB', N'LogUsedGB', N'SpaceUsedCollectedAt')")
    if ($cols.Count -lt 3) { throw 'dbo.Databases does not have the DataUsedGB, LogUsedGB and SpaceUsedCollectedAt columns yet. Run Install-InventoryDatabase.sql first.' }

    $instances = @(Invoke-Query $inv @'
SELECT InstanceID, ServerName, InstanceName
FROM dbo.Instances
WHERE InScope = 1
ORDER BY ServerName
'@)
    if ($ServerName) { $instances = @($instances | Where-Object { $ServerName -contains $_.ServerName }) }
    if ($instances.Count -eq 0) { throw 'No in-scope servers matched.' }

    $report = New-Object System.Collections.Generic.List[object]
    foreach ($i in $instances) {
        $target = [string]$i.ServerName
        if ($i.InstanceName -and $i.InstanceName -ne 'MSSQLSERVER' -and $target -notmatch '\\') { $target = "$target\$($i.InstanceName)" }
        Write-Verbose "Reading $target"
        try {
            $src = New-SqlConnection -Instance $target
            try { $rows = @(Invoke-Query $src $spaceSql) } finally { $src.Dispose() }
        }
        catch {
            $report.Add([pscustomobject]@{ ServerName = $i.ServerName; DatabaseName = $null; DataAllocatedGB = $null; DataUsedGB = $null
                                           LogAllocatedGB = $null; LogUsedGB = $null; Result = 'SERVER NOT READ'; Note = $_.Exception.GetBaseException().Message })
            continue
        }
        $known = @{}
        foreach ($k in @(Invoke-Query $inv 'SELECT DatabaseName FROM dbo.Databases WHERE InstanceID = @id' @{ '@id' = $i.InstanceID })) { $known[[string]$k.DatabaseName] = $true }

        foreach ($r in $rows) {
            $result = 'WOULD RECORD'
            if (-not $known.ContainsKey([string]$r.DatabaseName)) { $result = 'NOT IN INVENTORY' }
            elseif ($null -eq $r.DataUsedGB) { $result = 'NO VALUE' }
            elseif ($Execute) {
                [void]@(Invoke-Query $inv @'
UPDATE dbo.Databases
SET DataUsedGB = @data, LogUsedGB = @log, SpaceUsedCollectedAt = SYSUTCDATETIME()
WHERE InstanceID = @id AND DatabaseName = @db;
'@ @{ '@data' = $r.DataUsedGB; '@log' = $r.LogUsedGB; '@id' = $i.InstanceID; '@db' = $r.DatabaseName })
                $result = 'RECORDED'
            }
            $report.Add([pscustomobject]@{ ServerName = $i.ServerName; DatabaseName = $r.DatabaseName
                                           DataAllocatedGB = $r.DataAllocatedGB; DataUsedGB = $r.DataUsedGB
                                           LogAllocatedGB = $r.LogAllocatedGB; LogUsedGB = $r.LogUsedGB
                                           Result = $result; Note = $r.Note })
        }
    }
}
finally { $inv.Dispose() }

$report
if (-not $Execute) { Write-Host 'Preview only: nothing was recorded. Run again with -Execute to record these values.' }
