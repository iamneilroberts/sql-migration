<#
  Export-ServerObjects.ps1
  Server: any SOURCE server (e.g. OLDSQL01) | Environment: PRODUCTION | READ-ONLY on the source
  What it does: runs Export-ServerObjects.sql with sqlcmd and writes the output to
    <OutputRoot>\<ServerName>\<ServerName> - ServerObjects.sql
  creating the subfolder if needed and overwriting any earlier output file.
  The output holds password hashes: keep OutputRoot on a share with restricted access.

  Example:
    .\Export-ServerObjects.ps1 -ServerInstance OLDSQL01
    .\Export-ServerObjects.ps1 -ServerInstance OLDSQL01 -OutputRoot H:\sql\migration\ServerObjects
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ServerInstance,
    [string] $OutputRoot = (Get-Location).Path,
    [string] $ScriptPath = (Join-Path $PSScriptRoot 'Export-ServerObjects.sql')
)

if (-not (Test-Path -LiteralPath $ScriptPath)) { throw "Cannot find $ScriptPath" }

# Folder name: server name with any \instance part turned into '_' (\ is not allowed in a folder name)
$safeName = $ServerInstance -replace '[\\/:*?"<>|]', '_'
$folder   = Join-Path $OutputRoot $safeName
New-Item -ItemType Directory -Path $folder -Force | Out-Null
$outFile  = Join-Path $folder "$safeName - ServerObjects.sql"

# sqlcmd -o replaces an existing file; remove it first anyway so a failed run never leaves stale output
if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force }

& sqlcmd -S $ServerInstance -E -d master -i $ScriptPath -o $outFile -y 0 -b
if ($LASTEXITCODE -ne 0) { throw "sqlcmd failed (exit $LASTEXITCODE). See $outFile for the error." }

Write-Host "Wrote $outFile"

<# Verify: the file exists, is non-empty and has no 'Msg ' error lines:
     Select-String -LiteralPath $outFile -Pattern '^Msg \d+' | Measure-Object   # Count should be 0
   Rollback: none needed (read-only on the source). Delete the output folder if not wanted. #>
