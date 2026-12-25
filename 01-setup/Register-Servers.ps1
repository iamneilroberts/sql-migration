<#
.SYNOPSIS
    Registers the SQL Servers to inventory, from a CSV file.

.DESCRIPTION
    Server:     writes to the inventory server only. It does not connect to the listed servers.
    Read-only:  yes by default (dry run). NO with -Execute.

    Reads a CSV with the columns ServerName, Environment, InScope, Description and
    adds or updates one row per server in dbo.Instances. Nothing is ever deleted.
      ServerName   the name you connect with: HOST, or HOST\INSTANCE
      Environment  PROD, UAT, DEV, ...
      InScope      1 = will be migrated, 0 = inventory only
      Description  optional, shown on the dashboard

    For a server that is already registered, Environment and InScope are updated and
    Description is updated when the CSV has one.

.EXAMPLE
    .\Register-Servers.ps1 -InventoryInstance INVENTORY01 -CsvPath .\servers.csv
    .\Register-Servers.ps1 -InventoryInstance INVENTORY01 -CsvPath .\servers.csv -Execute

.NOTES
    Verify:   run it again without -Execute. Every row should say "No change".
    Rollback: DELETE dbo.Instances WHERE ServerName = N'...';  (before the first inventory run)
#>
param(
    [Parameter(Mandatory)][string]$InventoryInstance,
    [Parameter(Mandatory)][string]$CsvPath,
    [string]$Database = 'SQLMigrationInventory',
    [switch]$Execute
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$rows = @(Import-Csv -LiteralPath $CsvPath)
if ($rows.Count -eq 0) { throw "No rows in $CsvPath." }
foreach ($column in 'ServerName', 'Environment', 'InScope', 'Description') {
    if ($rows[0].PSObject.Properties.Name -notcontains $column) { throw "The CSV has no '$column' column." }
}

# Check the whole file before anything is written.
$seen = @{}
$line = 1
foreach ($r in $rows) {
    $line++
    $r.ServerName  = "$($r.ServerName)".Trim()
    $r.Environment = "$($r.Environment)".Trim()
    $r.InScope     = "$($r.InScope)".Trim()
    $r.Description = "$($r.Description)".Trim()
    if (-not $r.ServerName)                 { throw "Line ${line}: ServerName is empty." }
    if ($r.ServerName.Length -gt 128)       { throw "Line ${line}: ServerName is longer than 128 characters." }
    if ($r.Environment.Length -gt 20)       { throw "Line ${line}: Environment is longer than 20 characters." }
    if ($r.Description.Length -gt 400)      { throw "Line ${line}: Description is longer than 400 characters." }
    if ($r.InScope -notin '0', '1')         { throw "Line ${line}: InScope must be 0 or 1, not '$($r.InScope)'." }
    if ($seen.ContainsKey($r.ServerName))   { throw "Line ${line}: $($r.ServerName) is in the file twice." }
    $seen[$r.ServerName] = $true
}

$sql = @'
SET NOCOUNT ON;
DECLARE @id int, @result varchar(20);
SELECT @id = MIN(InstanceID) FROM dbo.Instances WHERE ServerName = @ServerName;

IF @id IS NULL
    SET @result = 'Add';
ELSE IF EXISTS (SELECT 1 FROM dbo.Instances
                WHERE InstanceID = @id
                  AND InScope = @InScope
                  AND ISNULL(Environment, '') = @Environment
                  AND (@Description = N'' OR ISNULL(Description, N'') = @Description))
    SET @result = 'No change';
ELSE
    SET @result = 'Update';

IF @Execute = 1 AND @result = 'Add'
    INSERT dbo.Instances (ServerName, Environment, InScope, Description)
    VALUES (@ServerName, NULLIF(@Environment, ''), @InScope, NULLIF(@Description, N''));

IF @Execute = 1 AND @result = 'Update'
    UPDATE dbo.Instances
    SET Environment = NULLIF(@Environment, ''),
        InScope     = @InScope,
        Description = CASE WHEN @Description = N'' THEN Description ELSE @Description END
    WHERE InstanceID = @id;

SELECT @result;
'@

$connection = New-Object System.Data.SqlClient.SqlConnection "Server=$InventoryInstance;Database=$Database;Integrated Security=SSPI;TrustServerCertificate=True;Application Name=Register-Servers"
$connection.Open()
$transaction = $null
try {
    $transaction = $connection.BeginTransaction()
    $report = foreach ($r in $rows) {
        $command = $connection.CreateCommand()
        $command.Transaction = $transaction
        $command.CommandText = $sql
        [void]$command.Parameters.AddWithValue('@ServerName', $r.ServerName)
        [void]$command.Parameters.AddWithValue('@Environment', $r.Environment)
        [void]$command.Parameters.AddWithValue('@InScope', [int]$r.InScope)
        [void]$command.Parameters.AddWithValue('@Description', $r.Description)
        [void]$command.Parameters.AddWithValue('@Execute', [int][bool]$Execute)
        [pscustomobject]@{
            ServerName  = $r.ServerName
            Environment = $r.Environment
            InScope     = $r.InScope
            Result      = [string]$command.ExecuteScalar()
        }
    }
    $transaction.Commit()
}
catch {
    if ($transaction -and $transaction.Connection) { $transaction.Rollback() }
    throw
}
finally { $connection.Dispose() }

$report | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
if ($Execute) { Write-Host 'Done. The changes above were saved.' }
else          { Write-Host 'Dry run. Nothing was changed. Add -Execute to save.' }
