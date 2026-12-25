<#
.SYNOPSIS
    SQL Server "Copy Databases" GUI tool
.DESCRIPTION
    Builds a UAT copy of a production SQL Server by restoring the latest FULL
    backup of each selected database onto a destination server.

    Source candidates come from an SSMS Registered Servers group. The database
    list comes from the Ola Hallengren backup folders, so production is not
    queried for it. Production is only contacted if "Copy logins" is ticked.

    Backup folder structure expected:
      \\BackupRoot\ServerName\DatabaseName\FULL\ServerName_DatabaseName_FULL_yyyyMMdd_HHmmss.bak

.NOTES
    Requires: dbatools module, sysadmin on the destination server.
              The destination SQL Server service account must be able to read
              the backup share.
    Air-gapped install: Save-Module dbatools -Path C:\Temp on connected machine,
                        copy to $env:PSModulePath on target

    Version: 1.0
#>

#Requires -Version 5.1

# ============================================================================
# CONFIGURATION - Edit these to match your environment
# ============================================================================
$Config = @{
    # UNC path or local path root where Ola backups are stored
    BackupRoot          = "\\BACKUP01\backup"

    # SSMS Registered Server group(s) offered as the SOURCE.
    # Every server in these groups is also treated as production and is
    # refused as a destination.
    SourceGroups        = @("Production")

    # SSMS Registered Server group(s) offered as the DESTINATION.
    # The destination box is also editable, so a server that is not
    # registered yet can simply be typed in.
    DestinationGroups   = @("UAT", "Dev", "Test")

    # Never listed. System databases, plus DBA because the server build
    # already restores its own copy.
    ExcludeDatabases    = @("master", "model", "msdb", "tempdb", "DBA")

    # Flag databases whose latest FULL backup is older than this many days.
    MaxBackupAgeDays    = 8

    # Optional exceptions where a restored database user should map to a
    # differently named destination login. Prefer a database-specific key.
    # Examples:
    #   "SalesDB|app_user"       = "CONTOSO\svc_app_test"
    #   "SomeUser"               = "CONTOSO\Some.Login"
    DatabaseUserLoginMap = @{}
}

# ============================================================================
# ASSEMBLIES
# ============================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ============================================================================
# MODULE CHECK
# ============================================================================
if (-not (Get-Module -ListAvailable -Name dbatools)) {
    [System.Windows.Forms.MessageBox]::Show(
        "dbatools module not found.`n`nInstall on a connected machine:`n  Save-Module dbatools -Path C:\Temp`n`nThen copy to:`n  $($env:PSModulePath.Split(';')[0])",
        "Missing Module", "OK", "Error"
    ) | Out-Null
    return
}
Import-Module dbatools -ErrorAction Stop

# Trust self-signed certificates. Needed for the SQL Server 2025 builds, which
# only have their self-signed certificate.
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true -Register
# Suppress the SQLPS warning
Set-DbatoolsConfig -FullName Import.SqlpsCheck -Value $false -Register

# ============================================================================
# HELPER FUNCTIONS
# ============================================================================

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logLine = "[$timestamp] [$Level] $Message"

    if ($script:txtLog) {
        $script:txtLog.AppendText("$logLine`r`n")
        $script:txtLog.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }
    Write-Host $logLine
}

function Get-SsmsRegistrationsFromXml {
    <# Read-only parser for SSMS SFC RegSrvr.xml (groups and servers are separate documents). #>
    param([Parameter(Mandatory)][string]$Path)

    [xml]$xml = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    $documents = @($xml.SelectNodes("//*[local-name()='instances']/*[local-name()='document']"))
    if ($documents.Count -eq 0) {
        throw "No SSMS registration records found in '$Path'."
    }

    $groupByUri = @{}
    $serverRecords = New-Object System.Collections.Generic.List[object]

    foreach ($doc in $documents) {
        $aliasNode = $doc.SelectSingleNode("./*[local-name()='docinfo']/*[local-name()='aliases']/*[local-name()='alias']")
        $item = $doc.SelectSingleNode("./*[local-name()='data']/*[local-name()='ServerGroup' or local-name()='RegisteredServer']")
        if (-not $aliasNode -or -not $item) { continue }
        $alias = $aliasNode.InnerText.Trim()
        $nameNode = $item.SelectSingleNode("./*[local-name()='Name']")
        $parentNode = $item.SelectSingleNode("./*[local-name()='Parent']//*[local-name()='Uri']")
        $name = if ($nameNode) { $nameNode.InnerText.Trim() } else { '' }
        $parentUri = if ($parentNode) { $parentNode.InnerText.Trim() } else { '' }

        if ($item.LocalName -eq 'ServerGroup') {
            $groupByUri[$alias] = [PSCustomObject]@{
                Name = $name
                ParentUri = $parentUri
            }
        } else {
            $serverNode = $item.SelectSingleNode("./*[local-name()='ServerName']")
            $sqlName = if ($serverNode) { $serverNode.InnerText.Trim() } else { '' }
            if ($sqlName) {
                $serverRecords.Add([PSCustomObject]@{
                    Name = $name
                    ServerName = $sqlName
                    ParentUri = $parentUri
                })
            }
        }
    }

    $results = New-Object System.Collections.Generic.List[object]
    foreach ($srv in $serverRecords) {
        $parts = New-Object System.Collections.Generic.List[string]
        $uri = $srv.ParentUri
        $visited = @{}
        $withinDatabaseEngine = $false
        # Follow references, not XML nesting: SFC stores each group as its own document.
        while ($uri -and $groupByUri.ContainsKey($uri) -and -not $visited.ContainsKey($uri)) {
            $visited[$uri] = $true
            $group = $groupByUri[$uri]
            if ($group.Name -eq 'DatabaseEngineServerGroup') {
                $withinDatabaseEngine = $true
                break
            }
            if ($group.Name -eq 'CentralManagementServerGroup') { break }
            if ($group.Name) { $parts.Insert(0, $group.Name) }
            $uri = $group.ParentUri
        }
        # Only database engine registrations belong in this tool.
        if (-not $withinDatabaseEngine) { continue }
        $results.Add([PSCustomObject]@{
            Name = $srv.Name
            ServerName = $srv.ServerName
            Group = ($parts -join '\')
        })
    }
    return $results.ToArray()
}

function Get-RegisteredServersByGroup {
    <#
    .SYNOPSIS
        Read SSMS registrations from the known working legacy file; use dbatools as fallback.
        Returns Display and ServerName for the GUI combo boxes.
    #>
    param([string[]]$GroupNames)

    $registrations = @()
    $registrationFile = Join-Path $env:APPDATA 'Microsoft\SQL Server Management Studio\RegSrvr.xml'

    if (Test-Path -LiteralPath $registrationFile -PathType Leaf) {
        try {
            $registrations = @(Get-SsmsRegistrationsFromXml -Path $registrationFile)
        } catch {
            Write-Log "Could not read legacy registrations: $($_.Exception.Message)" 'WARN'
        }
    }

    if ($registrations.Count -eq 0) {
        try {
            $registrations = @(Get-DbaRegServer -EnableException -ErrorAction Stop)
        } catch {
            Write-Log "dbatools registration lookup failed: $($_.Exception.Message)" 'WARN'
        }
    }

    if ($registrations.Count -eq 0) {
        Write-Log 'No SQL Server registrations found in the legacy SSMS file or through dbatools.' 'WARN'
        return @()
    }

    $selected = @(
        foreach ($server in $registrations) {
            $groupPath = [string]$server.Group
            $include = -not $GroupNames -or $GroupNames.Count -eq 0
            foreach ($requested in @($GroupNames)) {
                if ([string]::IsNullOrWhiteSpace($requested)) { continue }
                $requested = $requested.Trim().TrimEnd('\')
                if ($groupPath -ieq $requested -or
                    $groupPath.StartsWith($requested + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $include = $true
                    break
                }
            }
            if ($include -and $server.ServerName) { $server }
        }
    )

    $selected |
        Sort-Object ServerName -Unique |
        ForEach-Object {
            $friendly = if ($_.Name -and $_.Name -ne $_.ServerName) {
                "$($_.Name) ($($_.ServerName))"
            } else { $_.ServerName }
            [PSCustomObject]@{
                Display = $friendly
                ServerName = $_.ServerName
            }
        }
}

function Get-ShortServerName {
    <# "host.domain.com,1433\INST" -> "host\INST". IP addresses are left alone. #>
    param([string]$ServerName)

    $name = ([string]$ServerName).Trim()
    if ($name -match '^(tcp:|np:|lpc:)') { $name = $name.Substring($name.IndexOf(':') + 1) }

    $instance = ''
    $slash = $name.IndexOf('\')
    if ($slash -ge 0) {
        $instance = $name.Substring($slash)
        $name = $name.Substring(0, $slash)
    }

    $comma = $name.IndexOf(',')
    if ($comma -ge 0) { $name = $name.Substring(0, $comma) }

    # Named instance given as "host\INST,1433"
    $comma = $instance.IndexOf(',')
    if ($comma -ge 0) { $instance = $instance.Substring(0, $comma) }

    if ($name -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        $dot = $name.IndexOf('.')
        if ($dot -gt 0) { $name = $name.Substring(0, $dot) }
    }

    return ($name + $instance)
}

function Resolve-OlaServerFolder {
    <#
    .SYNOPSIS
        Finds the backup folder for a server. Ola uses the server name with $
        replacing \ for named instances. Tries the registered name first, then
        the short host name (no domain suffix, no port).
    #>
    param([string]$ServerName, [string]$BackupRoot)

    $candidates = @(
        ($ServerName -replace '\\', '$'),
        ((Get-ShortServerName $ServerName) -replace '\\', '$')
    ) | Select-Object -Unique

    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        $path = Join-Path -Path $BackupRoot -ChildPath $candidate
        if (Test-Path -LiteralPath $path -PathType Container) { return $path }
    }
    return $null
}

function Get-OlaLatestFullBackups {
    <#
    .SYNOPSIS
        For every database folder under a server's backup folder, returns the
        latest FULL backup. A striped backup (several files with the same
        timestamp) is returned as one set.
    #>
    param(
        [string]$ServerFolder,
        [string[]]$Exclude = @(),
        [int]$MaxAgeDays = 0
    )

    $dbFolders = @(Get-ChildItem -LiteralPath $ServerFolder -Directory -ErrorAction SilentlyContinue | Sort-Object Name)

    foreach ($dbFolder in $dbFolders) {
        if ($Exclude -contains $dbFolder.Name) { continue }

        $fullFolder = Join-Path -Path $dbFolder.FullName -ChildPath 'FULL'
        if (-not (Test-Path -LiteralPath $fullFolder -PathType Container)) { continue }

        $files = @(Get-ChildItem -LiteralPath $fullFolder -Filter '*.bak' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
        if ($files.Count -eq 0) { continue }

        $latest = $files[0]
        $set = @($latest)

        # Striped set: every file sharing the latest file's yyyyMMdd_HHmmss stamp.
        if ($latest.Name -match '_(\d{8}_\d{6})') {
            $stamp = $Matches[1]
            $set = @($files | Where-Object { $_.Name -like "*_$stamp*" } | Sort-Object Name)
        }

        $sizeMB = [math]::Round((($set | Measure-Object -Property Length -Sum).Sum) / 1MB, 1)
        $isOld = ($MaxAgeDays -gt 0 -and $latest.LastWriteTime -lt (Get-Date).AddDays(-$MaxAgeDays))

        $display = "{0,-38} {1:yyyy-MM-dd HH:mm} {2,12:N1} MB" -f $dbFolder.Name, $latest.LastWriteTime, $sizeMB
        if ($set.Count -gt 1) { $display += "  ($($set.Count) files)" }
        if ($isOld) { $display += "  ** older than $MaxAgeDays days" }

        [PSCustomObject]@{
            Name          = $dbFolder.Name
            Files         = @($set | ForEach-Object { $_.FullName })
            LastWriteTime = $latest.LastWriteTime
            SizeMB        = $sizeMB
            IsOld         = $isOld
            Display       = $display
        }
    }
}

function ConvertTo-SqlIdentifier {
    <# Safely delimits a SQL Server identifier, including names containing ]. #>
    param([Parameter(Mandatory)][string]$Name)

    '[' + $Name.Replace(']', ']]') + ']'
}

function Get-FullExceptionMessage {
    <# Returns the useful message chain hidden by some SMO wrapper exceptions. #>
    param([Parameter(Mandatory)][System.Exception]$Exception)

    $messages = New-Object 'System.Collections.Generic.List[string]'
    $current = $Exception
    while ($current) {
        if ($current.Message -and -not $messages.Contains($current.Message)) {
            $messages.Add($current.Message)
        }
        $current = $current.InnerException
    }
    $messages -join ' --> '
}

function Repair-RestoredDatabaseUserMappings {
    <#
    .SYNOPSIS
        Reconciles restored database users to existing destination logins.
    .DESCRIPTION
        A full database restore already brings across database users, role
        memberships, schemas, and explicit GRANT/DENY permissions. This function
        changes only the user-to-login mapping. Each user is handled separately
        so one failure cannot stop the remaining users or be reported as success.

        Users backed by certificates/asymmetric keys, users WITHOUT LOGIN, and
        contained database users are intentionally excluded.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SqlInstance,
        [Parameter(Mandatory)][string]$Database,
        [hashtable]$UserLoginMap = @{}
    )

    $summary = [ordered]@{
        CandidateCount = 0
        RepairedCount  = 0
        MissingCount   = 0
        FailedCount    = 0
        RemainingCount = 0
        MissingUsers   = (New-Object 'System.Collections.Generic.List[string]')
        FailedUsers    = (New-Object 'System.Collections.Generic.List[string]')
    }

    $orphanQuery = @"
SELECT
    dp.name AS UserName,
    dp.type_desc AS UserType,
    dp.authentication_type_desc AS AuthenticationType
FROM sys.database_principals AS dp
LEFT JOIN sys.server_principals AS sp
    ON sp.sid = dp.sid
WHERE dp.principal_id > 4
  AND dp.type IN (N'S', N'U', N'G')
  AND dp.authentication_type <> 2 -- exclude contained database users
  AND sp.sid IS NULL
ORDER BY dp.name;
"@

    $loginQuery = @"
SELECT name AS LoginName, is_disabled AS IsDisabled
FROM sys.server_principals
WHERE principal_id > 1
  AND type IN (N'S', N'U', N'G');
"@

    try {
        $orphanedUsers = @(Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database `
            -Query $orphanQuery -EnableException)

        $loginRows = @(Invoke-DbaQuery -SqlInstance $SqlInstance -Database master `
            -Query $loginQuery -EnableException)
    } catch {
        $detail = Get-FullExceptionMessage -Exception $_.Exception
        Write-Log "  Unable to inventory user/login mappings for '$Database': $detail" "WARN"
        $summary.FailedCount = 1
        $summary.FailedUsers.Add("<inventory>: $detail")
        return [PSCustomObject]$summary
    }

    $summary.CandidateCount = $orphanedUsers.Count
    if ($orphanedUsers.Count -eq 0) {
        Write-Log "  No orphaned users"
        return [PSCustomObject]$summary
    }

    # PowerShell hashtables are case-insensitive by default, matching the usual
    # SQL Server/Windows login-name behavior.
    $destinationLogins = @{}
    foreach ($loginRow in $loginRows) {
        $destinationLogins[[string]$loginRow.LoginName] = $loginRow
    }

    foreach ($orphan in $orphanedUsers) {
        $userName = [string]$orphan.UserName
        $databaseSpecificKey = "$Database|$userName"

        if ($UserLoginMap.ContainsKey($databaseSpecificKey)) {
            $loginName = [string]$UserLoginMap[$databaseSpecificKey]
        } elseif ($UserLoginMap.ContainsKey($userName)) {
            $loginName = [string]$UserLoginMap[$userName]
        } else {
            $loginName = $userName
        }

        if (-not $destinationLogins.ContainsKey($loginName)) {
            $summary.MissingCount++
            $summary.MissingUsers.Add($userName)
            Write-Log "  MISSING LOGIN: database user '$userName' expected destination login '$loginName'" "WARN"
            continue
        }

        $alterUser = "ALTER USER $(ConvertTo-SqlIdentifier $userName) WITH LOGIN = $(ConvertTo-SqlIdentifier $loginName);"
        try {
            Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query $alterUser `
                -EnableException | Out-Null
            $summary.RepairedCount++

            if ([bool]$destinationLogins[$loginName].IsDisabled) {
                Write-Log "  MAPPED: '$userName' -> '$loginName' (login is disabled)" "WARN"
            } else {
                Write-Log "  MAPPED: '$userName' -> '$loginName'"
            }
        } catch {
            $detail = Get-FullExceptionMessage -Exception $_.Exception
            $summary.FailedCount++
            $summary.FailedUsers.Add($userName)
            Write-Log "  FAILED: '$userName' -> '$loginName': $detail" "WARN"
        }
    }

    # Verify from the catalogs instead of trusting command output.
    try {
        $remaining = @(Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database `
            -Query $orphanQuery -EnableException)
        $summary.RemainingCount = $remaining.Count
    } catch {
        $detail = Get-FullExceptionMessage -Exception $_.Exception
        $summary.FailedCount++
        $summary.FailedUsers.Add("<verification>: $detail")
        Write-Log "  Unable to verify final mappings: $detail" "WARN"
    }

    Write-Log "  User mapping: repaired=$($summary.RepairedCount), missing login=$($summary.MissingCount), failed=$($summary.FailedCount), remaining=$($summary.RemainingCount)"
    [PSCustomObject]$summary
}

function Get-PostRestoreSql {
    <# T-SQL for the optional post-restore steps. Used by the worker and by script generation. #>
    param(
        [string]$Database,
        [ValidateSet('Owner', 'Simple', 'MultiUser', 'SingleUser')]
        [string]$Step
    )

    $id = ConvertTo-SqlIdentifier $Database
    switch ($Step) {
        'Owner' {
            # sid 0x01 is the sa login, whatever it has been renamed to.
            $idLiteral = $id.Replace("'", "''")
            "DECLARE @sql nvarchar(max) = N'ALTER AUTHORIZATION ON DATABASE::$idLiteral TO ' + QUOTENAME(SUSER_SNAME(0x01)) + N';'; EXEC sys.sp_executesql @sql;"
        }
        'Simple'     { "ALTER DATABASE $id SET RECOVERY SIMPLE;" }
        'MultiUser'  { "ALTER DATABASE $id SET MULTI_USER;" }
        'SingleUser' { "ALTER DATABASE $id SET SINGLE_USER WITH ROLLBACK IMMEDIATE;" }
    }
}

# ============================================================================
# BACKGROUND WORKER
# Runs in its own runspace so the window stays responsive. Talks to the UI
# only through the synchronized $Sync hashtable.
# ============================================================================
$WorkerScript = {
    param($Sync, $Jobs, $Options, $FunctionDefs)

    function Write-Log {
        param([string]$Message, [string]$Level = 'INFO')
        $Sync.Log.Enqueue("$Level|$Message")
    }

    try {
        Import-Module dbatools -ErrorAction Stop
        Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true

        foreach ($functionName in $FunctionDefs.Keys) {
            Set-Item -Path "function:$functionName" -Value ([scriptblock]::Create($FunctionDefs[$functionName]))
        }

        $dst   = $Options.Destination
        $total = @($Jobs).Count

        # ---- Logins first, so the user mapping step has something to map to ----
        if ($Options.CopyLogins) {
            Write-Log "Copying logins from $($Options.Source) to $dst (existing logins are left alone)..."
            try {
                $loginWarnings = $null
                $copied = @(Copy-DbaLogin -Source $Options.Source -Destination $dst -ExcludeSystemLogins `
                    -WarningAction SilentlyContinue -WarningVariable loginWarnings)

                foreach ($group in ($copied | Group-Object -Property Status)) {
                    Write-Log "  Logins $($group.Name): $($group.Count)"
                }
                foreach ($failed in ($copied | Where-Object { "$($_.Status)" -eq 'Failed' })) {
                    Write-Log "  LOGIN FAILED: $($failed.Name) - $($failed.Notes)" 'WARN'
                }
                foreach ($warning in @($loginWarnings)) {
                    Write-Log "  $warning" 'WARN'
                }
                if ($copied.Count -eq 0 -and @($loginWarnings).Count -eq 0) {
                    Write-Log "  No logins needed copying."
                }
            } catch {
                Write-Log "Login copy failed: $(Get-FullExceptionMessage -Exception $_.Exception)" 'WARN'
                $Sync.LoginCopyFailed = $true
            }
        }

        # ---- Databases, one at a time ----
        $index = 0
        foreach ($job in $Jobs) {
            $index++
            $name = [string]$job.Name

            if ($Sync.Cancel) {
                [void]$Sync.Results.Add([PSCustomObject]@{ Database = $name; Status = 'Cancelled'; Seconds = 0; Note = '' })
                continue
            }

            $Sync.Index     = $index
            $Sync.CurrentDb = $name
            $start    = Get-Date
            $status   = 'Failed'
            $note     = ''
            $existing = $null

            Write-Log "[$index/$total] $name"

            try {
                $existing = Get-DbaDatabase -SqlInstance $dst -Database $name -EnableException

                if ($existing -and -not $Options.Overwrite) {
                    $status = 'Skipped'
                    $note   = 'already exists'
                    Write-Log "  Skipped: already exists on $dst"
                }
                else {
                    if ($existing -and $Options.Disconnect) {
                        Write-Log "  Disconnecting users (SINGLE_USER)..."
                        Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                            -Query (Get-PostRestoreSql -Database $name -Step SingleUser) | Out-Null
                    }

                    Write-Log "  Restoring $(@($job.Files).Count) file(s), $($job.SizeMB) MB, backup taken $($job.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))..."

                    $restoreParams = @{
                        SqlInstance     = $dst
                        Path            = @($job.Files)
                        DatabaseName    = $name
                        WithReplace     = [bool]$existing
                        EnableException = $true
                    }
                    $null = Restore-DbaDatabase @restoreParams

                    # Do not trust a quiet return as success.
                    $restored = Get-DbaDatabase -SqlInstance $dst -Database $name -EnableException
                    if (-not $restored) {
                        throw "Restore returned without an error, but [$name] does not exist on $dst."
                    }
                    if ("$($restored.Status)" -notmatch 'Normal') {
                        throw "Database [$name] is in state '$($restored.Status)' after the restore."
                    }

                    $status = 'Restored'
                    $warnings = New-Object 'System.Collections.Generic.List[string]'

                    if ($Options.SetOwner) {
                        try {
                            Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                                -Query (Get-PostRestoreSql -Database $name -Step Owner) | Out-Null
                            Write-Log "  Owner set to the sa login"
                        } catch {
                            $warnings.Add('owner')
                            Write-Log "  Could not set owner: $(Get-FullExceptionMessage -Exception $_.Exception)" 'WARN'
                        }
                    }

                    if ($Options.SetSimple) {
                        try {
                            Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                                -Query (Get-PostRestoreSql -Database $name -Step Simple) | Out-Null
                            Write-Log "  Recovery model set to SIMPLE"
                        } catch {
                            $warnings.Add('recovery model')
                            Write-Log "  Could not set SIMPLE recovery: $(Get-FullExceptionMessage -Exception $_.Exception)" 'WARN'
                        }
                    }

                    if ($Options.RaiseCompat) {
                        try {
                            $level = [int](Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                                -Query "SELECT compatibility_level AS Lvl FROM sys.databases WHERE name = N'master';").Lvl
                            Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                                -Query "ALTER DATABASE $(ConvertTo-SqlIdentifier $name) SET COMPATIBILITY_LEVEL = $level;" | Out-Null
                            Write-Log "  Compatibility level set to $level"
                        } catch {
                            $warnings.Add('compatibility level')
                            Write-Log "  Could not set compatibility level: $(Get-FullExceptionMessage -Exception $_.Exception)" 'WARN'
                        }
                    }

                    if ($Options.FixOrphans) {
                        $mapping = Repair-RestoredDatabaseUserMappings -SqlInstance $dst -Database $name `
                            -UserLoginMap $Options.UserLoginMap
                        if ($mapping.MissingCount -gt 0 -or $mapping.FailedCount -gt 0 -or $mapping.RemainingCount -gt 0) {
                            $warnings.Add("users without a login: $($mapping.RemainingCount)")
                        }
                    }

                    # Make sure nothing is left in SINGLE_USER.
                    $check = Get-DbaDatabase -SqlInstance $dst -Database $name -EnableException
                    if ("$($check.UserAccess)" -ne 'Multiple') {
                        Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                            -Query (Get-PostRestoreSql -Database $name -Step MultiUser) | Out-Null
                        Write-Log "  Set back to MULTI_USER"
                    }

                    if ($warnings.Count -gt 0) {
                        $status = 'Restored with warnings'
                        $note   = $warnings -join '; '
                    }
                }
            }
            catch {
                $status = 'Failed'
                $note   = Get-FullExceptionMessage -Exception $_.Exception
                Write-Log "  FAILED: $note" 'ERROR'

                # If we put an existing database into SINGLE_USER, try to undo it.
                if ($existing -and $Options.Disconnect) {
                    try {
                        Invoke-DbaQuery -SqlInstance $dst -Database master -EnableException `
                            -Query (Get-PostRestoreSql -Database $name -Step MultiUser) | Out-Null
                    } catch { }
                }
            }

            $seconds = [int]((Get-Date) - $start).TotalSeconds
            if ($status -ne 'Skipped') {
                Write-Log "  $status in $([TimeSpan]::FromSeconds($seconds).ToString())"
            }
            [void]$Sync.Results.Add([PSCustomObject]@{ Database = $name; Status = $status; Seconds = $seconds; Note = $note })
        }
    }
    catch {
        $Sync.Log.Enqueue("ERROR|Worker stopped: $($_.Exception.Message)")
    }
    finally {
        $Sync.CurrentDb = ''
        $Sync.Done = $true
    }
}

# ============================================================================
# BUILD THE FORM
# ============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "SQL Server Copy Databases Tool"
$form.Size = New-Object System.Drawing.Size(900, 900)
$form.MinimumSize = New-Object System.Drawing.Size(760, 780)
$form.StartPosition = "CenterScreen"
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)

$pad    = 15
$lblW   = 120
$ctlX   = $pad + $lblW + 5
$fullW  = $form.ClientSize.Width - $pad * 2
$sectionFont  = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$sectionColor = [System.Drawing.Color]::FromArgb(0, 100, 180)

function New-SectionLabel {
    param([string]$Text, [int]$Top)
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Location = New-Object System.Drawing.Point($pad, $Top)
    $label.AutoSize = $true
    $label.Font = $sectionFont
    $label.ForeColor = $sectionColor
    $form.Controls.Add($label)
}

function New-OptionCheckBox {
    param([string]$Text, [int]$Top, [bool]$Checked)
    $box = New-Object System.Windows.Forms.CheckBox
    $box.Text = $Text
    $box.Location = New-Object System.Drawing.Point($pad, $Top)
    $box.Size = New-Object System.Drawing.Size($fullW, 22)
    $box.Anchor = "Top, Left, Right"
    $box.Checked = $Checked
    $form.Controls.Add($box)
    return $box
}

$y = 12

# --- SOURCE ---
New-SectionLabel -Text "SOURCE (production)" -Top $y
$y += 24

$lblSrcServer = New-Object System.Windows.Forms.Label
$lblSrcServer.Text = "Source Server:"
$lblSrcServer.Location = New-Object System.Drawing.Point($pad, $y)
$lblSrcServer.Size = New-Object System.Drawing.Size($lblW, 23)
$form.Controls.Add($lblSrcServer)

$cmbSrcServer = New-Object System.Windows.Forms.ComboBox
$cmbSrcServer.Location = New-Object System.Drawing.Point($ctlX, $y)
$cmbSrcServer.Size = New-Object System.Drawing.Size(($form.ClientSize.Width - $ctlX - $pad), 23)
$cmbSrcServer.Anchor = "Top, Left, Right"
$cmbSrcServer.DropDownStyle = "DropDownList"
$form.Controls.Add($cmbSrcServer)
$y += 29

$lblRoot = New-Object System.Windows.Forms.Label
$lblRoot.Text = "Backup Root:"
$lblRoot.Location = New-Object System.Drawing.Point($pad, $y)
$lblRoot.Size = New-Object System.Drawing.Size($lblW, 23)
$form.Controls.Add($lblRoot)

$btnBrowseRoot = New-Object System.Windows.Forms.Button
$btnBrowseRoot.Text = "..."
$btnBrowseRoot.Size = New-Object System.Drawing.Size(30, 23)
$btnBrowseRoot.Location = New-Object System.Drawing.Point(($form.ClientSize.Width - $pad - 30), $y)
$btnBrowseRoot.Anchor = "Top, Right"
$form.Controls.Add($btnBrowseRoot)

$txtBackupRoot = New-Object System.Windows.Forms.TextBox
$txtBackupRoot.Text = $Config.BackupRoot
$txtBackupRoot.Location = New-Object System.Drawing.Point($ctlX, $y)
$txtBackupRoot.Size = New-Object System.Drawing.Size(($form.ClientSize.Width - $ctlX - $pad - 35), 23)
$txtBackupRoot.Anchor = "Top, Left, Right"
$form.Controls.Add($txtBackupRoot)
$y += 33

# --- DATABASES ---
New-SectionLabel -Text "DATABASES (latest FULL backup of each)" -Top $y

$lblSelected = New-Object System.Windows.Forms.Label
$lblSelected.Text = ""
$lblSelected.Location = New-Object System.Drawing.Point(($form.ClientSize.Width - $pad - 260), $y)
$lblSelected.Size = New-Object System.Drawing.Size(260, 18)
$lblSelected.Anchor = "Top, Right"
$lblSelected.TextAlign = "MiddleRight"
$form.Controls.Add($lblSelected)
$y += 22

$clbDb = New-Object System.Windows.Forms.CheckedListBox
$clbDb.Location = New-Object System.Drawing.Point($pad, $y)
$clbDb.Size = New-Object System.Drawing.Size($fullW, 190)
$clbDb.Anchor = "Top, Left, Right"
$clbDb.CheckOnClick = $true
$clbDb.IntegralHeight = $false
$clbDb.Font = New-Object System.Drawing.Font("Consolas", 9)
$form.Controls.Add($clbDb)
$y += 195

$btnAll = New-Object System.Windows.Forms.Button
$btnAll.Text = "Select All"
$btnAll.Location = New-Object System.Drawing.Point($pad, $y)
$btnAll.Size = New-Object System.Drawing.Size(90, 25)
$form.Controls.Add($btnAll)

$btnNone = New-Object System.Windows.Forms.Button
$btnNone.Text = "Select None"
$btnNone.Location = New-Object System.Drawing.Point(($pad + 96), $y)
$btnNone.Size = New-Object System.Drawing.Size(90, 25)
$form.Controls.Add($btnNone)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = "Rescan"
$btnRefresh.Location = New-Object System.Drawing.Point(($pad + 192), $y)
$btnRefresh.Size = New-Object System.Drawing.Size(90, 25)
$form.Controls.Add($btnRefresh)
$y += 34

# --- DESTINATION ---
New-SectionLabel -Text "DESTINATION (UAT)" -Top $y
$y += 24

$lblDstServer = New-Object System.Windows.Forms.Label
$lblDstServer.Text = "Dest Server:"
$lblDstServer.Location = New-Object System.Drawing.Point($pad, $y)
$lblDstServer.Size = New-Object System.Drawing.Size($lblW, 23)
$form.Controls.Add($lblDstServer)

# Editable: pick a registered server or type a name.
$cmbDstServer = New-Object System.Windows.Forms.ComboBox
$cmbDstServer.Location = New-Object System.Drawing.Point($ctlX, $y)
$cmbDstServer.Size = New-Object System.Drawing.Size(($form.ClientSize.Width - $ctlX - $pad), 23)
$cmbDstServer.Anchor = "Top, Left, Right"
$cmbDstServer.DropDownStyle = "DropDown"
$form.Controls.Add($cmbDstServer)
$y += 33

# --- OPTIONS ---
New-SectionLabel -Text "OPTIONS" -Top $y
$y += 22

$chkOverwrite  = New-OptionCheckBox -Top $y -Checked $true  -Text "Overwrite databases that already exist on the destination (unticked = skip them)"
$y += 23
$chkDisconnect = New-OptionCheckBox -Top $y -Checked $true  -Text "Disconnect users from an existing database before overwriting it"
$y += 23
$chkCopyLogins = New-OptionCheckBox -Top $y -Checked $true  -Text "Copy logins from the source server first (connects to production; existing logins are left alone)"
$y += 23
$chkFixOrphans = New-OptionCheckBox -Top $y -Checked $true  -Text "Reconcile restored database users to destination logins"
$y += 23
$chkSetOwner   = New-OptionCheckBox -Top $y -Checked $true  -Text "Set database owner to the sa login"
$y += 23
$chkSetSimple  = New-OptionCheckBox -Top $y -Checked $true  -Text "Set recovery model to SIMPLE after restore"
$y += 23
$chkRaiseCompat = New-OptionCheckBox -Top $y -Checked $false -Text "Raise compatibility level to the destination server's level (unticked = keep the source level)"
$y += 31

# --- BUTTONS ---
$btnCopy = New-Object System.Windows.Forms.Button
$btnCopy.Text = "Copy Databases"
$btnCopy.Location = New-Object System.Drawing.Point($pad, $y)
$btnCopy.Size = New-Object System.Drawing.Size(150, 35)
$btnCopy.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 215)
$btnCopy.ForeColor = [System.Drawing.Color]::White
$btnCopy.FlatStyle = "Flat"
$btnCopy.Font = $sectionFont
$form.Controls.Add($btnCopy)

$btnGenScript = New-Object System.Windows.Forms.Button
$btnGenScript.Text = "Generate Script Only"
$btnGenScript.Location = New-Object System.Drawing.Point(($pad + 160), $y)
$btnGenScript.Size = New-Object System.Drawing.Size(150, 35)
$btnGenScript.FlatStyle = "Flat"
$form.Controls.Add($btnGenScript)

$btnCancel = New-Object System.Windows.Forms.Button
$btnCancel.Text = "Stop After Current"
$btnCancel.Location = New-Object System.Drawing.Point(($pad + 320), $y)
$btnCancel.Size = New-Object System.Drawing.Size(150, 35)
$btnCancel.FlatStyle = "Flat"
$btnCancel.Enabled = $false
$form.Controls.Add($btnCancel)
$y += 42

# --- PROGRESS ---
$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Location = New-Object System.Drawing.Point($pad, $y)
$progressBar.Size = New-Object System.Drawing.Size(($fullW - 330), 22)
$progressBar.Anchor = "Top, Left, Right"
$progressBar.Minimum = 0
$progressBar.Maximum = 1000
$progressBar.Style = "Continuous"
$progressBar.Visible = $false
$form.Controls.Add($progressBar)

$lblProgress = New-Object System.Windows.Forms.Label
$lblProgress.Location = New-Object System.Drawing.Point(($form.ClientSize.Width - $pad - 320), $y)
$lblProgress.Size = New-Object System.Drawing.Size(320, 22)
$lblProgress.Anchor = "Top, Right"
$lblProgress.TextAlign = "MiddleLeft"
$lblProgress.Font = New-Object System.Drawing.Font("Consolas", 9)
$lblProgress.Visible = $false
$form.Controls.Add($lblProgress)
$y += 28

# --- LOG (fills remaining space) ---
New-SectionLabel -Text "Output Log:" -Top $y
$y += 20

$script:txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point($pad, $y)
$txtLog.Size = New-Object System.Drawing.Size($fullW, ($form.ClientSize.Height - $y - $pad))
$txtLog.Anchor = "Top, Bottom, Left, Right"
$txtLog.Multiline = $true
$txtLog.ScrollBars = "Vertical"
$txtLog.ReadOnly = $true
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 8.5)
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
$txtLog.ForeColor = [System.Drawing.Color]::FromArgb(200, 220, 200)
$form.Controls.Add($txtLog)

# ============================================================================
# STATE
# ============================================================================
$script:dbItems          = @()      # objects behind the checked list, same order
$script:srcBackupFolder  = $null
$script:productionShort  = @()      # short names of every server in SourceGroups
$script:sync             = $null
$script:worker           = $null
$script:workerHandle     = $null
$script:runStart         = $null
$script:runDestination   = $null

# ============================================================================
# UI HELPERS
# ============================================================================

function Get-SelectedServerName {
    <# Resolves a combo box entry (picked or typed) to the actual SQL Server name. #>
    param([System.Windows.Forms.ComboBox]$ComboBox)

    $text = ([string]$ComboBox.Text).Trim()
    if (-not $text) { return $null }

    if ($ComboBox.Tag -and $ComboBox.Tag.ContainsKey($text)) {
        return $ComboBox.Tag[$text]
    }
    return $text
}

function Update-SelectedLabel {
    param([int]$Adjust = 0)
    $count = $clbDb.CheckedItems.Count + $Adjust
    $lblSelected.Text = "$count of $($clbDb.Items.Count) selected"
}

function Set-AllChecked {
    param([bool]$Checked)
    for ($i = 0; $i -lt $clbDb.Items.Count; $i++) {
        $clbDb.SetItemChecked($i, $Checked)
    }
    Update-SelectedLabel
}

function Update-DatabaseList {
    $clbDb.Items.Clear()
    $script:dbItems = @()
    $script:srcBackupFolder = $null
    Update-SelectedLabel

    $server = Get-SelectedServerName $cmbSrcServer
    $root = $txtBackupRoot.Text.Trim()
    if (-not $server -or -not $root) { return }

    $folder = Resolve-OlaServerFolder -ServerName $server -BackupRoot $root
    if (-not $folder) {
        Write-Log "No backup folder found for $server under $root" "WARN"
        return
    }

    $script:srcBackupFolder = $folder
    Write-Log "Scanning $folder ..."
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        $items = @(Get-OlaLatestFullBackups -ServerFolder $folder `
            -Exclude $Config.ExcludeDatabases -MaxAgeDays $Config.MaxBackupAgeDays)
    } finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }

    if ($items.Count -eq 0) {
        Write-Log "No databases with FULL backups found in $folder" "WARN"
        return
    }

    $script:dbItems = $items
    $clbDb.BeginUpdate()
    foreach ($item in $items) {
        [void]$clbDb.Items.Add($item.Display, $true)   # all user databases ticked by default
    }
    $clbDb.EndUpdate()
    Update-SelectedLabel

    $totalMB = ($items | Measure-Object -Property SizeMB -Sum).Sum
    $oldCount = @($items | Where-Object { $_.IsOld }).Count
    Write-Log ("Found {0} databases, {1:N1} GB of backups" -f $items.Count, ($totalMB / 1024))
    if ($oldCount -gt 0) {
        Write-Log "$oldCount database(s) have a latest FULL older than $($Config.MaxBackupAgeDays) days (marked **)" "WARN"
    }
}

function Get-SelectedJobs {
    $jobs = @()
    foreach ($index in $clbDb.CheckedIndices) {
        $jobs += $script:dbItems[$index]
    }
    return $jobs
}

function Set-UiBusy {
    param([bool]$Busy)
    $btnCopy.Enabled       = -not $Busy
    $btnGenScript.Enabled  = -not $Busy
    $btnCancel.Enabled     = $Busy
    $cmbSrcServer.Enabled  = -not $Busy
    $cmbDstServer.Enabled  = -not $Busy
    $txtBackupRoot.Enabled = -not $Busy
    $btnBrowseRoot.Enabled = -not $Busy
    $clbDb.Enabled         = -not $Busy
    $btnAll.Enabled        = -not $Busy
    $btnNone.Enabled       = -not $Busy
    $btnRefresh.Enabled    = -not $Busy
    foreach ($box in @($chkOverwrite, $chkDisconnect, $chkCopyLogins, $chkFixOrphans, $chkSetOwner, $chkSetSimple, $chkRaiseCompat)) {
        $box.Enabled = -not $Busy
    }
    $progressBar.Visible = $Busy
    $lblProgress.Visible = $Busy
}

function Get-RunPlan {
    <#
    .SYNOPSIS
        Validates the form, checks the destination, and asks for confirmation.
        Returns $null if the run should not go ahead.
    #>
    param([switch]$ScriptOnly)

    $srcServer = Get-SelectedServerName $cmbSrcServer
    $dstServer = Get-SelectedServerName $cmbDstServer
    $jobs = @(Get-SelectedJobs)

    if (-not $srcServer -or -not $dstServer) {
        [System.Windows.Forms.MessageBox]::Show("Choose a source server and a destination server.", "Validation", "OK", "Warning") | Out-Null
        return $null
    }
    if ($jobs.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("Tick at least one database.", "Validation", "OK", "Warning") | Out-Null
        return $null
    }

    # Never restore onto production.
    $dstShort = (Get-ShortServerName $dstServer)
    if ($dstShort -ieq (Get-ShortServerName $srcServer) -or ($script:productionShort -contains $dstShort)) {
        [System.Windows.Forms.MessageBox]::Show(
            "$dstServer is in the source (production) group.`n`nThis tool will not restore onto a production server.",
            "Destination refused", "OK", "Error") | Out-Null
        Write-Log "Refused: destination $dstServer is a production server." "ERROR"
        return $null
    }

    # Connect to the destination: proves access and tells us what already exists.
    Write-Log "Checking destination $dstServer..."
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        $existingNames = @(Get-DbaDatabase -SqlInstance $dstServer -EnableException | ForEach-Object { $_.Name })
        $canSeeBackups = [bool](Test-DbaPath -SqlInstance $dstServer -Path $script:srcBackupFolder -EnableException)
    } catch {
        $detail = Get-FullExceptionMessage -Exception $_.Exception
        Write-Log "Cannot use destination ${dstServer}: $detail" "ERROR"
        [System.Windows.Forms.MessageBox]::Show("Cannot connect to $dstServer.`n`n$detail", "Destination", "OK", "Error") | Out-Null
        return $null
    } finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }

    if (-not $canSeeBackups) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "The SQL Server service account on $dstServer cannot see:`n$($script:srcBackupFolder)`n`nRestores will fail until it has read access to the backup share.`n`nContinue anyway?",
            "Backup share not reachable", "YesNo", "Warning")
        if ($answer -ne "Yes") {
            Write-Log "Cancelled: destination cannot read the backup share." "WARN"
            return $null
        }
    }

    $existing = @($jobs | Where-Object { $existingNames -contains $_.Name })
    $totalGB  = ($jobs | Measure-Object -Property SizeMB -Sum).Sum / 1024
    $oldJobs  = @($jobs | Where-Object { $_.IsOld })

    if ($existing.Count -eq 0) {
        $existingLine = "None of them exist on the destination yet."
    } elseif ($chkOverwrite.Checked) {
        $names = ($existing | Select-Object -First 12 | ForEach-Object { $_.Name }) -join ', '
        if ($existing.Count -gt 12) { $names += ", ... (+$($existing.Count - 12) more)" }
        $existingLine = "$($existing.Count) ALREADY EXIST and WILL BE OVERWRITTEN:`n  $names"
    } else {
        $existingLine = "$($existing.Count) already exist and will be skipped."
    }

    $oldLine = ''
    if ($oldJobs.Count -gt 0) {
        $oldLine = "`n$($oldJobs.Count) of the backups are older than $($Config.MaxBackupAgeDays) days."
    }

    $actionLine = if ($ScriptOnly) {
        "This will GENERATE A SCRIPT only (no changes)."
    } else {
        "This will RESTORE onto $dstServer."
    }

    $confirmMsg = @"
COPY DATABASES
==============
From:       $srcServer
Backups:    $($script:srcBackupFolder)
To:         $dstServer
Databases:  $($jobs.Count)  ($('{0:N1}' -f $totalGB) GB of backup files)

$existingLine$oldLine

Options:
  Overwrite existing:     $($chkOverwrite.Checked)
  Disconnect users:       $($chkDisconnect.Checked)
  Copy logins:            $($chkCopyLogins.Checked)
  Reconcile users/logins: $($chkFixOrphans.Checked)
  Owner to sa login:      $($chkSetOwner.Checked)
  SIMPLE recovery:        $($chkSetSimple.Checked)
  Raise compat level:     $($chkRaiseCompat.Checked)

$actionLine

Continue?
"@

    $icon = if ($ScriptOnly) { "Question" } else { "Warning" }
    $answer = [System.Windows.Forms.MessageBox]::Show($confirmMsg, "Confirm Copy", "YesNo", $icon)
    if ($answer -ne "Yes") {
        Write-Log "Operation cancelled by user."
        return $null
    }

    [PSCustomObject]@{
        Source        = $srcServer
        Destination   = $dstServer
        Jobs          = $jobs
        ExistingNames = $existingNames
    }
}

# ============================================================================
# EVENT HANDLERS
# ============================================================================

$btnBrowseRoot.Add_Click({
    $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
    $fbd.Description = "Select backup root folder"
    $fbd.SelectedPath = $txtBackupRoot.Text
    if ($fbd.ShowDialog() -eq "OK") {
        $txtBackupRoot.Text = $fbd.SelectedPath
        Update-DatabaseList
    }
})

$cmbSrcServer.Add_SelectedIndexChanged({ Update-DatabaseList })
$btnRefresh.Add_Click({ Update-DatabaseList })
$btnAll.Add_Click({ Set-AllChecked $true })
$btnNone.Add_Click({ Set-AllChecked $false })

# ItemCheck fires before the tick changes, so adjust the count by hand.
$clbDb.Add_ItemCheck({
    param($sender, $e)
    if ($e.NewValue -eq $e.CurrentValue) { return }
    if ($e.NewValue -eq [System.Windows.Forms.CheckState]::Checked) {
        Update-SelectedLabel -Adjust 1
    } else {
        Update-SelectedLabel -Adjust -1
    }
})

$btnCancel.Add_Click({
    if ($script:sync -and -not $script:sync.Done) {
        $script:sync.Cancel = $true
        $btnCancel.Enabled = $false
        Write-Log "Stop requested. The current database will finish, the rest will be skipped." "WARN"
    }
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($script:sync -and -not $script:sync.Done) {
        [System.Windows.Forms.MessageBox]::Show(
            "A copy is still running. Closing now would leave a database half restored.`n`nUse 'Stop After Current' and wait for it to finish.",
            "Copy in progress", "OK", "Warning") | Out-Null
        $e.Cancel = $true
    }
})

# ============================================================================
# PROGRESS TIMER
# ============================================================================
$progressTimer = New-Object System.Windows.Forms.Timer
$progressTimer.Interval = 2000

$progressTimer.Add_Tick({
    if (-not $script:sync) { return }

    # Drain worker log lines ("LEVEL|message")
    $line = $null
    while ($script:sync.Log.TryDequeue([ref]$line)) {
        $parts = $line -split '\|', 2
        if ($parts.Count -eq 2) { Write-Log $parts[1] $parts[0] } else { Write-Log $line }
    }

    $total = [int]$script:sync.Total

    if ($script:sync.Done -and $script:sync.Log.IsEmpty) {
        $progressTimer.Stop()

        try {
            $script:worker.EndInvoke($script:workerHandle) | Out-Null
            foreach ($err in $script:worker.Streams.Error) {
                Write-Log "Worker error: $($err.Exception.Message)" "ERROR"
            }
        } catch {
            Write-Log "Error collecting worker result: $($_.Exception.Message)" "ERROR"
        } finally {
            $script:worker.Dispose()
            $script:worker = $null
            $script:workerHandle = $null
        }

        $results   = @($script:sync.Results.ToArray())
        $restored  = @($results | Where-Object { $_.Status -eq 'Restored' }).Count
        $warned    = @($results | Where-Object { $_.Status -eq 'Restored with warnings' }).Count
        $skipped   = @($results | Where-Object { $_.Status -eq 'Skipped' }).Count
        $failed    = @($results | Where-Object { $_.Status -eq 'Failed' })
        $cancelled = @($results | Where-Object { $_.Status -eq 'Cancelled' }).Count
        $elapsed   = (Get-Date) - $script:runStart

        Write-Log "========================================="
        Write-Log "COPY FINISHED: $($script:runDestination)"
        Write-Log "  Restored:               $restored"
        Write-Log "  Restored with warnings: $warned"
        Write-Log "  Skipped (existed):      $skipped"
        Write-Log "  Failed:                 $($failed.Count)"
        if ($cancelled -gt 0) { Write-Log "  Not started (stopped):  $cancelled" }
        foreach ($item in ($results | Where-Object { $_.Status -in @('Failed', 'Restored with warnings') })) {
            Write-Log "  $($item.Status): $($item.Database) - $($item.Note)" "WARN"
        }
        Write-Log "  Total time: $($elapsed.ToString('hh\:mm\:ss'))"
        Write-Log "========================================="

        $loginNote = ''
        if ($script:sync.LoginCopyFailed) { $loginNote = "`n`nThe login copy failed. See the log." }

        $summary = "Restored: $restored`nRestored with warnings: $warned`nSkipped: $skipped`nFailed: $($failed.Count)"
        if ($cancelled -gt 0) { $summary += "`nNot started: $cancelled" }

        $script:sync = $null
        Set-UiBusy $false

        if ($failed.Count -gt 0 -or $warned -gt 0 -or $loginNote) {
            [System.Windows.Forms.MessageBox]::Show("$summary$loginNote`n`nReview the log for details.", "Copy finished with issues", "OK", "Warning") | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show($summary, "Copy finished", "OK", "Information") | Out-Null
        }
        return
    }

    # Progress of the restore that is running now
    $index = [int]$script:sync.Index
    $current = [string]$script:sync.CurrentDb
    $pct = 0.0

    if ($current) {
        try {
            $prog = Invoke-DbaQuery -SqlInstance $script:runDestination -Database master -ErrorAction SilentlyContinue -Query @"
SELECT TOP (1) percent_complete
FROM sys.dm_exec_requests
WHERE command LIKE 'RESTORE DATABASE%'
ORDER BY start_time DESC;
"@
            if ($prog) { $pct = [double]$prog.percent_complete }
        } catch {
            # Polling errors are not interesting: the restore may be between steps.
        }
    }

    if ($total -gt 0 -and $index -gt 0) {
        $overall = (($index - 1) + ($pct / 100.0)) / $total
        $progressBar.Value = [math]::Max(0, [math]::Min(1000, [int]($overall * 1000)))
        $lblProgress.Text = "{0}/{1} {2} {3:N0}%" -f $index, $total, $current, $pct
    } else {
        $lblProgress.Text = "Starting..."
    }
})

# ============================================================================
# RUN: COPY
# ============================================================================
function Start-DatabaseCopy {
    $plan = Get-RunPlan
    if (-not $plan) { return }

    $script:sync = [hashtable]::Synchronized(@{
        Log             = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]')
        Results         = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        Total           = $plan.Jobs.Count
        Index           = 0
        CurrentDb       = ''
        Cancel          = $false
        Done            = $false
        LoginCopyFailed = $false
    })

    $options = @{
        Source       = $plan.Source
        Destination  = $plan.Destination
        Overwrite    = $chkOverwrite.Checked
        Disconnect   = $chkDisconnect.Checked
        CopyLogins   = $chkCopyLogins.Checked
        FixOrphans   = $chkFixOrphans.Checked
        SetOwner     = $chkSetOwner.Checked
        SetSimple    = $chkSetSimple.Checked
        RaiseCompat  = $chkRaiseCompat.Checked
        UserLoginMap = $Config.DatabaseUserLoginMap
    }

    # The worker runspace starts empty, so hand it the helper functions it needs.
    $functionDefs = @{}
    foreach ($functionName in @('ConvertTo-SqlIdentifier', 'Get-FullExceptionMessage', 'Get-PostRestoreSql', 'Repair-RestoredDatabaseUserMappings')) {
        $functionDefs[$functionName] = (Get-Item -Path "function:$functionName").Definition
    }

    $script:runStart = Get-Date
    $script:runDestination = $plan.Destination

    Write-Log "========================================="
    Write-Log "Copying $($plan.Jobs.Count) database(s): $($plan.Source) -> $($plan.Destination)"

    Set-UiBusy $true
    $progressBar.Value = 0
    $lblProgress.Text = "Starting..."

    $script:worker = [PowerShell]::Create()
    [void]$script:worker.AddScript($WorkerScript.ToString())
    [void]$script:worker.AddArgument($script:sync)
    [void]$script:worker.AddArgument($plan.Jobs)
    [void]$script:worker.AddArgument($options)
    [void]$script:worker.AddArgument($functionDefs)

    $script:workerHandle = $script:worker.BeginInvoke()
    $progressTimer.Start()
}

# ============================================================================
# RUN: SCRIPT ONLY
# ============================================================================
function New-CopyScript {
    $plan = Get-RunPlan -ScriptOnly
    if (-not $plan) { return }

    $dst = $plan.Destination
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add("-- =============================================")
    $lines.Add("-- Copy Databases Script")
    $lines.Add("-- Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $lines.Add("-- From: $($plan.Source)")
    $lines.Add("-- To:   $dst")
    $lines.Add("-- Databases: $($plan.Jobs.Count)")
    $lines.Add("-- Not included: login copy and user/login reconciliation (PowerShell steps).")
    $lines.Add("-- =============================================")
    $lines.Add("")

    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $generated = 0
    try {
        foreach ($job in $plan.Jobs) {
            $name = [string]$job.Name
            $exists = $plan.ExistingNames -contains $name
            $nameLiteral = $name.Replace("'", "''")

            if ($exists -and -not $chkOverwrite.Checked) {
                $lines.Add("-- $name : skipped, already exists on $dst")
                $lines.Add("")
                continue
            }

            Write-Log "Generating restore script for $name..."
            try {
                $restoreParams = @{
                    SqlInstance      = $dst
                    Path             = @($job.Files)
                    DatabaseName     = $name
                    WithReplace      = [bool]$exists
                    OutputScriptOnly = $true
                    EnableException  = $true
                }
                $restoreText = (Restore-DbaDatabase @restoreParams | Out-String).Trim()

                if ($restoreText -notmatch '(?i)\bRESTORE\s+DATABASE\b') {
                    throw "dbatools did not return a RESTORE DATABASE command."
                }

                $lines.Add("-- ---------------------------------------------")
                $lines.Add("-- $name  (backup taken $($job.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))")
                $lines.Add("-- ---------------------------------------------")

                if ($exists -and $chkDisconnect.Checked) {
                    $lines.Add("IF DB_ID(N'$nameLiteral') IS NOT NULL")
                    $lines.Add("    $(Get-PostRestoreSql -Database $name -Step SingleUser)")
                    $lines.Add("GO")
                }

                $lines.Add($restoreText)
                $lines.Add("GO")

                if ($chkSetOwner.Checked) {
                    $lines.Add((Get-PostRestoreSql -Database $name -Step Owner))
                    $lines.Add("GO")
                }
                if ($chkSetSimple.Checked) {
                    $lines.Add((Get-PostRestoreSql -Database $name -Step Simple))
                    $lines.Add("GO")
                }
                if ($chkRaiseCompat.Checked) {
                    $idLiteral = (ConvertTo-SqlIdentifier $name).Replace("'", "''")
                    $lines.Add("DECLARE @sql nvarchar(max) = N'ALTER DATABASE $idLiteral SET COMPATIBILITY_LEVEL = ' + (SELECT CONVERT(nvarchar(10), compatibility_level) FROM sys.databases WHERE name = N'master') + N';'; EXEC sys.sp_executesql @sql;")
                    $lines.Add("GO")
                }

                $lines.Add((Get-PostRestoreSql -Database $name -Step MultiUser))
                $lines.Add("GO")
                $lines.Add("")
                $generated++
            } catch {
                $detail = Get-FullExceptionMessage -Exception $_.Exception
                Write-Log "  Could not script ${name}: $detail" "ERROR"
                $lines.Add("-- $name : SCRIPT GENERATION FAILED: $detail")
                $lines.Add("")
            }
        }
    } finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }

    $scriptText = $lines -join "`r`n"
    $fileName = "CopyDatabases_{0}_{1:yyyyMMdd_HHmmss}.sql" -f ((Get-ShortServerName $dst) -replace '[\\/:*?"<>|]', '_'), (Get-Date)
    $filePath = Join-Path -Path $env:TEMP -ChildPath $fileName

    try {
        Set-Content -LiteralPath $filePath -Value $scriptText -Encoding UTF8
        Write-Log "Script for $generated database(s) saved to $filePath"
    } catch {
        Write-Log "Could not save the script file: $($_.Exception.Message)" "WARN"
    }

    try {
        [System.Windows.Forms.Clipboard]::SetText($scriptText)
        Write-Log "Script copied to the clipboard."
    } catch {
        Write-Log "Could not copy to the clipboard: $($_.Exception.Message)" "WARN"
    }
}

$btnCopy.Add_Click({ Start-DatabaseCopy })
$btnGenScript.Add_Click({ New-CopyScript })

# ============================================================================
# SHOW THE FORM
# ============================================================================
$form.Add_Shown({
    Write-Log "Loading registered servers from SSMS..."

    $srcServers = @(Get-RegisteredServersByGroup -GroupNames $Config.SourceGroups)
    $dstServers = @(Get-RegisteredServersByGroup -GroupNames $Config.DestinationGroups)

    # Everything in the source group is production and is refused as a destination.
    $script:productionShort = @($srcServers | ForEach-Object { Get-ShortServerName $_.ServerName })

    if ($srcServers.Count -gt 0) {
        $cmbSrcServer.Tag = @{}
        foreach ($server in $srcServers) {
            [void]$cmbSrcServer.Items.Add($server.Display)
            $cmbSrcServer.Tag[$server.Display] = $server.ServerName
        }
        Write-Log "Source servers loaded: $($srcServers.Count) from group(s): $($Config.SourceGroups -join ', ')"
    } else {
        Write-Log "No source servers found in group(s): $($Config.SourceGroups -join ', ')" "WARN"
        Write-Log "Check your SSMS Registered Servers group names in `$Config.SourceGroups" "WARN"
    }

    $cmbDstServer.Tag = @{}
    foreach ($server in $dstServers) {
        if ($script:productionShort -contains (Get-ShortServerName $server.ServerName)) { continue }
        [void]$cmbDstServer.Items.Add($server.Display)
        $cmbDstServer.Tag[$server.Display] = $server.ServerName
    }
    if ($cmbDstServer.Items.Count -gt 0) {
        Write-Log "Destination servers loaded: $($cmbDstServer.Items.Count) from group(s): $($Config.DestinationGroups -join ', ')"
    } else {
        Write-Log "No registered destination servers found. Type the UAT server name in the Dest Server box."
    }

    Write-Log "Backup root: $($Config.BackupRoot)"
    Write-Log "Ready. Select a source server to list its databases."
})

[void]$form.ShowDialog()
$progressTimer.Dispose()
$form.Dispose()