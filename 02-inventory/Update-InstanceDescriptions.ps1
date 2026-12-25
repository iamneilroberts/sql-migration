<#
.SYNOPSIS
    Copies server descriptions from an SSMS Registered Servers group (default "Production")
    into SQLMigrationInventory.dbo.Instances.Description, so the dashboard can show what
    each server is for beside its name.

.DESCRIPTION
    READS: your local SSMS registered servers (or a Central Management Server with
    -CmsInstance) through dbatools Get-DbaRegServer. It does not connect to any of the
    registered servers.
    CHANGES: dbo.Instances.Description and DescriptionSource on the inventory server, and
    only with -Execute. Without it (the default) the script shows what it would write.

    Where the description comes from (-DescriptionFrom):
      Auto        (default) the registered server's Description field if it has one,
                  otherwise the display name with the server name taken out, e.g.
                  "OLDSQL01 - Sales and HR" gives "Sales and HR".
      Description only the Description field (SSMS: Properties > Server description).
      Name        only the display name, as above.

    Matching: the registered server name is reduced to HOST or HOST\INSTANCE (port, tcp:
    and domain suffix removed, case ignored) and matched to dbo.Instances ServerName plus
    InstanceName. Unmatched servers on either side are listed, not guessed at.

    A description typed by hand (Description set, DescriptionSource NULL) is left alone
    unless -Overwrite is given.

    Needs dbatools (already used by Invoke-MigrationInventory.ps1) and the inventory
    database from 01-setup. Windows PowerShell 5.1 or PowerShell 7.

.EXAMPLE
    # Preview from the local SSMS "Production" group
    .\Update-InstanceDescriptions.ps1 -InventoryInstance INVENTORY01

.EXAMPLE
    # Write them
    .\Update-InstanceDescriptions.ps1 -InventoryInstance INVENTORY01 -Execute

.EXAMPLE
    # From a Central Management Server, subgroup, description field only
    .\Update-InstanceDescriptions.ps1 -InventoryInstance INVENTORY01 -CmsInstance CMS01 -Group 'Production\Finance' -DescriptionFrom Description

.NOTES
    Verify:   SELECT ServerName, InstanceName, Description, DescriptionSource FROM dbo.Instances ORDER BY ServerName;
    Rollback: UPDATE dbo.Instances SET Description = NULL, DescriptionSource = NULL
              WHERE DescriptionSource LIKE N'SSMS:%' OR DescriptionSource LIKE N'CMS %';
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InventoryInstance,
    [string]$InventoryDatabase = 'SQLMigrationInventory',
    [string]$Group = 'Production',                 # registered server group; subgroups are included
    [string]$CmsInstance,                          # read a Central Management Server instead of local SSMS
    [ValidateSet('Auto', 'Description', 'Name')][string]$DescriptionFrom = 'Auto',
    [switch]$Overwrite,                            # also replace descriptions typed by hand
    [switch]$Execute
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module dbatools -ErrorAction Stop

function Get-Key {
    # HOST or HOST\INSTANCE, upper case: no tcp:, port, or domain suffix.
    param([string]$Server, [string]$Instance)
    if (-not $Server) { return $null }
    $s = $Server.Trim() -replace '^(?i)tcp:', ''
    $s = ($s -split ',')[0]
    $parts = $s -split '\\', 2
    $hostPart = $parts[0]
    if ($hostPart -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $hostPart = ($hostPart -split '\.')[0] }
    if ($hostPart -eq '.' -or $hostPart -ieq '(local)') { $hostPart = $env:COMPUTERNAME }
    $inst = $null
    if ($parts.Count -gt 1) { $inst = $parts[1] } elseif ($Instance) { $inst = $Instance }
    if ($inst -and $inst -ine 'MSSQLSERVER') { return ("$hostPart\$inst").ToUpperInvariant() }
    return $hostPart.ToUpperInvariant()
}

function Get-DescriptionFromName {
    # Display name minus the server name and the separators around it.
    param([string]$DisplayName, [string]$ServerName)
    if (-not $DisplayName) { return $null }
    $d = $DisplayName
    $hostOnly = (($ServerName -replace '^(?i)tcp:', '') -split '[,\\]')[0]
    $shortHost = ($hostOnly -split '\.')[0]
    foreach ($token in @($ServerName, $hostOnly, $shortHost) | Where-Object { $_ } | Sort-Object Length -Descending) {
        $d = [regex]::Replace($d, [regex]::Escape($token), '', 'IgnoreCase')
    }
    $d = $d -replace '^[\s\-:|/(\[]+', '' -replace '[\s\-:|/)\]]+$', '' -replace '\(\s*\)|\[\s*\]', ''
    $d = $d.Trim()
    if ($d) { return $d } else { return $null }
}

# ---- registered servers in the group ------------------------------------
if ($CmsInstance) {
    $reg = @(Get-DbaRegServer -SqlInstance $CmsInstance -EnableException)
    $sourceLabel = "CMS $CmsInstance`: $Group"
} else {
    $reg = @(Get-DbaRegServer -EnableException | Where-Object { $_.Source -eq 'Local Server Groups' })
    $sourceLabel = "SSMS: $Group"
}
$inGroup = @($reg | Where-Object { $_.Group -and ($_.Group -ieq $Group -or $_.Group -like "$Group\*") })
if ($inGroup.Count -eq 0) {
    $groups = ($reg | ForEach-Object { $_.Group } | Where-Object { $_ } | Sort-Object -Unique) -join ', '
    throw "No registered servers in group '$Group'. Groups found: $groups"
}

$wanted = @{}      # key -> description
$regKeys = @{}     # every registered key, with or without a description
$conflict = @{}
$regReport = New-Object System.Collections.Generic.List[object]
foreach ($r in $inGroup) {
    $fromField = $null; if ($r.Description) { $fromField = ([string]$r.Description).Trim() }
    $fromName  = Get-DescriptionFromName -DisplayName $r.Name -ServerName $r.ServerName
    switch ($DescriptionFrom) {
        'Description' { $desc = $fromField }
        'Name'        { $desc = $fromName }
        default       { if ($fromField) { $desc = $fromField } else { $desc = $fromName } }
    }
    $key = Get-Key $r.ServerName
    $regReport.Add([pscustomobject]@{ Key = $key; DisplayName = $r.Name; ServerName = $r.ServerName; Group = $r.Group; Description = $desc })
    if ($key) { $regKeys[$key] = $true }
    if (-not $desc -or -not $key) { continue }
    if ($wanted.ContainsKey($key) -and $wanted[$key] -ne $desc) { $conflict[$key] = $true }
    $wanted[$key] = $desc
}

# ---- inventory -----------------------------------------------------------
$cs = "Server=$InventoryInstance;Database=$InventoryDatabase;Integrated Security=SSPI;TrustServerCertificate=True;Application Name=InstanceDescriptions"
$conn = New-Object System.Data.SqlClient.SqlConnection $cs
$conn.Open()
try {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Instances') AND name IN (N'Description', N'DescriptionSource')"
    if ([int]$cmd.ExecuteScalar() -lt 2) { throw 'dbo.Instances has no Description/DescriptionSource columns yet. Run 01-setup\Install-InventoryDatabase.sql first.' }

    $cmd.CommandText = 'SELECT InstanceID, ServerName, InstanceName, InScope, Description, DescriptionSource FROM dbo.Instances'
    $t = New-Object System.Data.DataTable
    [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($t)

    $report = New-Object System.Collections.Generic.List[object]
    $matched = @{}
    foreach ($row in $t.Rows) {
        $name = [string]$row.ServerName
        $inst = $null; if ($row.InstanceName -isnot [DBNull]) { $inst = [string]$row.InstanceName }
        $old  = $null; if ($row.Description -isnot [DBNull]) { $old = [string]$row.Description }
        $src  = $null; if ($row.DescriptionSource -isnot [DBNull]) { $src = [string]$row.DescriptionSource }
        $key = Get-Key $name $inst
        if ($regKeys.ContainsKey($key)) { $matched[$key] = $true }
        if (-not $wanted.ContainsKey($key)) {
            if ($row.InScope -eq $true -and -not $regKeys.ContainsKey($key)) { $report.Add([pscustomobject]@{ ServerName = $name; Result = 'NOT IN GROUP'; Old = $old; New = $null }) }
            continue
        }
        $matched[$key] = $true
        $new = $wanted[$key]
        $result = 'WOULD UPDATE'
        if ($conflict.ContainsKey($key))                    { $result = 'SKIPPED: registered twice with different descriptions' }
        elseif ($old -ceq $new)                             { $result = 'UNCHANGED' }
        elseif ($old -and -not $src -and -not $Overwrite)   { $result = 'KEPT: typed by hand (use -Overwrite)' }
        elseif ($Execute) {
            $u = $conn.CreateCommand()
            $u.CommandText = 'UPDATE dbo.Instances SET Description = @d, DescriptionSource = @s WHERE InstanceID = @id'
            [void]$u.Parameters.AddWithValue('@d', $new)
            [void]$u.Parameters.AddWithValue('@s', $sourceLabel)
            [void]$u.Parameters.AddWithValue('@id', $row.InstanceID)
            [void]$u.ExecuteNonQuery()
            $result = 'UPDATED'
        }
        $report.Add([pscustomobject]@{ ServerName = $name; Result = $result; Old = $old; New = $new })
    }
    foreach ($r in $regReport) {
        if (-not $r.Description) {
            $report.Add([pscustomobject]@{ ServerName = $r.ServerName; Result = 'NO DESCRIPTION FOUND'; Old = $null; New = "(display name: $($r.DisplayName))" })
        }
        elseif ($r.Key -and -not $matched.ContainsKey($r.Key)) {
            $report.Add([pscustomobject]@{ ServerName = $r.ServerName; Result = 'NOT IN INVENTORY'; Old = $null; New = $r.Description })
        }
    }
}
finally { $conn.Dispose() }

$report | Sort-Object Result, ServerName
if (-not $Execute) { Write-Host 'Preview only: nothing was written. Run again with -Execute to write the WOULD UPDATE rows.' }
