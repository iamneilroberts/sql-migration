<#
.SYNOPSIS
    Exports the developer remediation report (dbo.vw_RemediationItems).

.DESCRIPTION
    With the ImportExcel module installed: one .xlsx with a Summary sheet, a "Must do" sheet and a
    "Nice to have" sheet per server (filters and frozen header on).
    Without it: one CSV per server per priority, plus a summary CSV.

.EXAMPLE
    .\Export-RemediationReport.ps1 -CentralServer INVENTORY01 -Servers OLDSQL01, OLDSQL02 -OutputFolder C:\Temp\Remediation
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]] $Servers,
    [Parameter(Mandatory)][string]   $CentralServer,
    [string]   $CentralDatabase = 'SQLMigrationInventory',
    [string]   $OutputFolder   = (Join-Path (Get-Location) 'Remediation')
)

Import-Module dbatools -ErrorAction Stop
if (-not (Test-Path $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder | Out-Null }
$stamp = Get-Date -Format 'yyyyMMdd'
$inList = ($Servers | ForEach-Object { "N'" + ($_ -replace "'", "''") + "'" }) -join ','

$detailSql = @"
SELECT ServerName, DatabaseName, ObjectType, ObjectName, Priority, Reason, AssignedTo, Source,
       RuleId, Title, ImpactDetail, Recommendation, MoreInfo
FROM dbo.vw_RemediationItems
WHERE ServerName IN ($inList)
ORDER BY ServerName, CASE Priority WHEN 'Must do' THEN 0 ELSE 1 END, DatabaseName, ObjectType, ObjectName, Title;
"@
$summarySql = @"
SELECT ServerName, DatabaseName, ObjectType, Priority, COUNT(*) AS Items, COUNT(DISTINCT ObjectName) AS Objects
FROM dbo.vw_RemediationItems
WHERE ServerName IN ($inList)
GROUP BY ServerName, DatabaseName, ObjectType, Priority
ORDER BY ServerName, CASE Priority WHEN 'Must do' THEN 0 ELSE 1 END, DatabaseName, ObjectType;
"@

$detail  = @(Invoke-DbaQuery -SqlInstance $CentralServer -Database $CentralDatabase -Query $detailSql  -EnableException -QueryTimeout 300)
$summary = @(Invoke-DbaQuery -SqlInstance $CentralServer -Database $CentralDatabase -Query $summarySql -EnableException -QueryTimeout 300)
$cols = 'ServerName','DatabaseName','ObjectType','ObjectName','Priority','Reason','AssignedTo','Source','RuleId','Title','ImpactDetail','Recommendation','MoreInfo'

foreach ($s in $Servers) {
    if (-not ($detail | Where-Object ServerName -eq $s)) {
        Write-Warning "$s : no rows. The server is not in the inventory, or has no assessment loaded."
    }
}

if (Get-Module -ListAvailable ImportExcel) {
    Import-Module ImportExcel
    $xlsx = Join-Path $OutputFolder "Remediation_$stamp.xlsx"
    if (Test-Path $xlsx) { Remove-Item $xlsx }
    $summary | Select-Object ServerName, DatabaseName, ObjectType, Priority, Items, Objects |
        Export-Excel -Path $xlsx -WorksheetName 'Summary' -AutoFilter -FreezeTopRow -AutoSize -BoldTopRow
    foreach ($s in $Servers) {
        $short = $s
        foreach ($p in 'Must do', 'Nice to have') {
            $rows = $detail | Where-Object { $_.ServerName -eq $s -and $_.Priority -eq $p }
            if (-not $rows) { continue }
            $sheet = "$short - $p"
            $rows | Select-Object $cols |
                Export-Excel -Path $xlsx -WorksheetName $sheet -AutoFilter -FreezeTopRow -BoldTopRow
        }
    }
    Write-Host "Written: $xlsx"
} else {
    Write-Warning 'ImportExcel module not found (Install-Module ImportExcel -Scope CurrentUser); writing CSV files instead.'
    $summary | Export-Csv (Join-Path $OutputFolder "Remediation_Summary_$stamp.csv") -NoTypeInformation
    foreach ($s in $Servers) {
        foreach ($p in 'Must do', 'Nice to have') {
            $rows = $detail | Where-Object { $_.ServerName -eq $s -and $_.Priority -eq $p }
            if (-not $rows) { continue }
            $f = Join-Path $OutputFolder ("Remediation_{0}_{1}_{2}.csv" -f $s, ($p -replace ' ','_'), $stamp)
            $rows | Select-Object $cols | Export-Csv $f -NoTypeInformation
        }
    }
    Write-Host "Written CSV files to $OutputFolder"
}

$summary | Group-Object ServerName | ForEach-Object {
    $must = ($_.Group | Where-Object Priority -eq 'Must do'      | Measure-Object Items -Sum).Sum
    $nice = ($_.Group | Where-Object Priority -eq 'Nice to have' | Measure-Object Items -Sum).Sum
    [pscustomobject]@{ Server = $_.Name; MustDo = [int]$must; NiceToHave = [int]$nice }
} | Format-Table -AutoSize
