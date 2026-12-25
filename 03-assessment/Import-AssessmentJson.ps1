param(
    [Parameter(Mandatory)]
    [string]$SqlInstance,                                         # hosts SQLMigrationInventory
    [string]$Database           = "SQLMigrationInventory",
    [Parameter(Mandatory)]
    [string]$SearchRoot,                                          # folder holding the saved .json reports, one subfolder per server
    [int]   $ModifiedWithinDays = 365,
    [string]$DefaultServerName,                                   # last-resort fallback only
    [switch]$SkipReadinessRefresh,                                # don't run usp_RefreshReadinessActions afterwards
    [int]   $LeadDays           = 14                              # passed to usp_RefreshReadinessActions
)

# Loads SSMS migration assessment JSON files into dbo.AssessmentImports,
# parses them with dbo.usp_ParseAssessmentImports, then (unless
# -SkipReadinessRefresh) runs dbo.usp_RefreshReadinessActions so readiness
# reflects the new results. Older imports are kept as history: every
# readiness view reads dbo.vw_AssessmentFindingsCurrent, which uses only the
# newest assessment per server and database.
# Requires 01-setup\Install-InventoryDatabase.sql, and the server registered in
# dbo.Instances (01-setup\Register-Servers.ps1).

Import-Module dbatools -ErrorAction Stop

# dbatools warns instead of throwing unless told otherwise
$PSDefaultParameterValues['Invoke-DbaQuery:EnableException'] = $true

$ScriptName = $MyInvocation.MyCommand.Name
$Loaded = 0; $Skipped = 0; $Failed = 0; $Mismatches = 0

function Write-Audit {
    param([string]$Target, [string]$Action, [string]$Status, [string]$Message)
    try {
        Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query @"
INSERT dbo.AuditHistory (ScriptName, ActionType, TargetObject, ResultStatus, MessageText)
VALUES (@ScriptName, @ActionType, @TargetObject, @ResultStatus, @MessageText);
"@ -SqlParameter @{
            ScriptName   = $ScriptName
            ActionType   = $Action
            TargetObject = $Target
            ResultStatus = $Status
            MessageText  = $Message
        }
    }
    catch {
        Write-Warning "Could not write to dbo.AuditHistory: $($_.Exception.Message)"
    }
}

# Server name: JSON first, then folder, then file name, then default, then prompt
function Get-AssessmentServerName {
    param($JsonObject, [System.IO.FileInfo]$File)

    $Name = $null
    if ($JsonObject.ServerInstances -and $JsonObject.ServerInstances.Count -gt 0) {
        $Name = $JsonObject.ServerInstances[0].ServerName
    }
    if (-not $Name -and $JsonObject.Databases -and $JsonObject.Databases.Count -gt 0) {
        $Name = $JsonObject.Databases[0].ServerName
    }
    if (-not $Name) {
        $Parent = Split-Path $File.DirectoryName -Leaf
        if ($KnownServers -contains $Parent) { $Name = $Parent }
    }
    if (-not $Name) {
        # longest match first, so SQL01 is not taken for SQL011
        $Name = $KnownServers | Sort-Object { $_.Length } -Descending |
                Where-Object { $File.BaseName -match "(?i)(?<![A-Z0-9])$([regex]::Escape($_))(?![A-Z0-9])" } |
                Select-Object -First 1
    }
    if (-not $Name) { $Name = $DefaultServerName }
    if (-not $Name) { $Name = Read-Host "Enter ServerName for $($File.FullName)" }
    return $Name
}

# Registered servers: used to recognise a server name in a folder or file name
$KnownServers = @(Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query 'SELECT ServerName FROM dbo.Instances;' |
                  ForEach-Object { [string]$_.ServerName })

$Cutoff = (Get-Date).AddDays(-$ModifiedWithinDays)

$Files = Get-ChildItem -Path $SearchRoot -Recurse -File -Filter *.json -ErrorAction SilentlyContinue |
         Where-Object { $_.LastWriteTime -ge $Cutoff } |
         Sort-Object LastWriteTime

Write-Host "Found $($Files.Count) JSON file(s) under $SearchRoot." -ForegroundColor Cyan

foreach ($File in $Files)
{
    $ServerName = $null
    try
    {
        $Json = Get-Content -LiteralPath $File.FullName -Raw -Encoding UTF8 -ErrorAction Stop

        try {
            $Obj = $Json | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            $Failed++
            Write-Audit -Target $File.FullName -Action "JSON Validation" -Status "Failed" -Message $_.Exception.Message
            Write-Warning "Invalid JSON, skipped: $($File.FullName)"
            continue
        }

        if (-not ($Obj.PSObject.Properties.Name -contains 'Databases' -or
                  $Obj.PSObject.Properties.Name -contains 'ServerInstances')) {
            $Skipped++
            Write-Host "Not an assessment report, skipped: $($File.Name)" -ForegroundColor DarkGray
            continue
        }

        # Whole-second file time to match datetime2(0)
        $WriteTime = $File.LastWriteTime.AddTicks(-($File.LastWriteTime.Ticks % [TimeSpan]::TicksPerSecond))

        $Existing = Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query @"
SELECT 1 AS AlreadyLoaded
FROM dbo.AssessmentImports
WHERE AssessmentFileName = @FileName
  AND ABS(DATEDIFF(SECOND, FileWriteTime, CAST(@FileWriteTime AS datetime2(0)))) <= 1;
"@ -SqlParameter @{
            FileName      = $File.FullName
            FileWriteTime = $WriteTime
        }

        if ($Existing) {
            $Skipped++
            Write-Host "Already loaded: $($File.Name)" -ForegroundColor Yellow
            continue
        }

        $ServerName = Get-AssessmentServerName -JsonObject $Obj -File $File

        # Folder = server convention; a mismatch usually means SSMS assessed the wrong server
        $FolderName = Split-Path $File.DirectoryName -Leaf
        if ($KnownServers -contains $FolderName -and $ServerName -ne $FolderName) {
            $Mismatches++
            $Msg = "Folder '$FolderName' but JSON says '$ServerName'"
            Write-Warning "MISMATCH - $Msg : $($File.FullName)"
            Write-Audit -Target $File.FullName -Action "Server Name Check" -Status "Warning" -Message $Msg
        }

        $InstanceID = Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query @"
SELECT InstanceID FROM dbo.Instances WHERE ServerName = @ServerName;
"@ -SqlParameter @{ ServerName = $ServerName } | Select-Object -ExpandProperty InstanceID

        if (-not $InstanceID) {
            throw "Server '$ServerName' is not registered in dbo.Instances."
        }

        Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query @"
INSERT dbo.AssessmentImports (InstanceID, AssessmentFileName, AssessmentTool, RawJson,
                              FileWriteTime, ServerNameInFile)
VALUES (@InstanceID, @FileName, 'SSMS migration component', @RawJson,
        CAST(@FileWriteTime AS datetime2(0)), @ServerName);
"@ -SqlParameter @{
            InstanceID    = $InstanceID
            FileName      = $File.FullName
            RawJson       = $Json
            FileWriteTime = $WriteTime
            ServerName    = $ServerName
        }

        $Loaded++
        Write-Audit -Target $File.FullName -Action "Load Assessment" -Status "Success" -Message $ServerName
        Write-Host "Loaded: $ServerName - $($File.Name)" -ForegroundColor Green
    }
    catch
    {
        $Failed++
        Write-Audit -Target $File.FullName -Action "Load Assessment" -Status "Failed" `
                    -Message "$ServerName : $($_.Exception.Message)"
        Write-Warning "FAILED: $($File.FullName): $($_.Exception.Message)"
    }
}

# Parse whatever was loaded
$ParseOk = $false
if ($Loaded -gt 0) {
    try {
        $Parsed = Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query "EXEC dbo.usp_ParseAssessmentImports;"
        Write-Host "Parsed: $($Parsed.DatabasesParsed) database row(s), $($Parsed.FindingsParsed) finding row(s)." -ForegroundColor Cyan
        $ParseOk = $true
    }
    catch {
        Write-Warning "Parse failed: $($_.Exception.Message)"
        Write-Audit -Target "dbo.usp_ParseAssessmentImports" -Action "Parse" -Status "Failed" -Message $_.Exception.Message
    }
}

# Turn the new findings into readiness actions. Only after a successful parse:
# refreshing on half-parsed data would resolve actions that still apply.
if ($ParseOk -and -not $SkipReadinessRefresh) {
    try {
        $Summary = Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -SqlParameter @{ LeadDays = $LeadDays } `
                   -Query "EXEC dbo.usp_RefreshReadinessActions @LeadDays = @LeadDays;"
        Write-Host "Readiness actions refreshed:" -ForegroundColor Cyan
        $Summary | Format-Table Status, Category, Actions -AutoSize | Out-Host
        Write-Audit -Target "dbo.usp_RefreshReadinessActions" -Action "Refresh" -Status "Success" -Message "After loading $Loaded file(s)"
    }
    catch {
        Write-Warning "Readiness refresh failed: $($_.Exception.Message)"
        Write-Audit -Target "dbo.usp_RefreshReadinessActions" -Action "Refresh" -Status "Failed" -Message $_.Exception.Message
    }
}
elseif ($SkipReadinessRefresh -and $Loaded -gt 0) {
    Write-Host "Readiness refresh skipped (-SkipReadinessRefresh). Run EXEC dbo.usp_RefreshReadinessActions; when ready." -ForegroundColor Yellow
}
elseif ($Loaded -gt 0) {
    Write-Warning "Readiness refresh not run because the parse failed."
}

Write-Host ""
Write-Host "Done. Loaded=$Loaded  Skipped=$Skipped  Failed=$Failed  FolderMismatches=$Mismatches" -ForegroundColor Cyan
if ($Mismatches -gt 0) {
    Write-Warning "Re-run the SSMS assessment for the mismatched folders - those servers may not have been assessed at all."
}
