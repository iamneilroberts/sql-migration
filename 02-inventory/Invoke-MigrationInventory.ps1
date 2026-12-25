param
(
    [Parameter(Mandatory)]
    [string]$CentralServer,            # hosts SQLMigrationInventory
    [string]$CentralDatabase = "SQLMigrationInventory",
    [string]$ServerName,
    [switch]$OnlyUncollected,          # resume: skip servers already collected
    [int]$QueryTimeout   = 120,        # seconds a single query may run
    [int]$ConnectTimeout = 30,         # seconds to wait for a login
    [int]$BackupHistoryDays = 60,      # msdb backup history window for last-backup dates
    [string]$LogFolder   = (Join-Path $PSScriptRoot "Logs")
)

# SOURCE SERVERS: read-only (catalog views and msdb). Works on SQL Server 2005 and later.
# INVENTORY SERVER: rows are written to SQLMigrationInventory.
# Requires 01-setup\Install-InventoryDatabase.sql, and at least one server in
# dbo.Instances (01-setup\Register-Servers.ps1).
#
# Design: each source query returns ONE result set that is bulk-loaded into
# a stg table, then one procedure call applies everything for the server in
# a single transaction. ~15 central round trips per server instead of
# one per row.

Import-Module dbatools -ErrorAction Stop

#----------------------------------------------------------
# Logging
#----------------------------------------------------------
if (-not (Test-Path $LogFolder)) { New-Item -ItemType Directory -Path $LogFolder -Force | Out-Null }
$LogFile = Join-Path $LogFolder ("Inventory_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $LogFile | Out-Null

#----------------------------------------------------------
# Session settings
#----------------------------------------------------------
$ErrorActionPreference = 'Stop'

# dbatools does NOT throw by default (it warns and returns nothing), so
# try/catch would never fire. Make the commands we use throw.
$PSDefaultParameterValues['Invoke-DbaQuery:EnableException']      = $true
$PSDefaultParameterValues['Invoke-DbaQuery:QueryTimeout']         = $QueryTimeout
$PSDefaultParameterValues['Write-DbaDbTableData:EnableException'] = $true
$PSDefaultParameterValues['Connect-DbaInstance:EnableException']  = $true

# dbatools 2.x encrypts connections by default; SQL 2005/2008-era servers
# usually have no trusted certificate. Session-only settings (not persisted).
# Remove these two lines if you already registered these settings.
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true
Set-DbatoolsConfig -FullName sql.connection.encrypt   -Value $false

#----------------------------------------------------------
# Helpers
#----------------------------------------------------------

# Invoke-DbaQuery -As DataTable can come back as a DataTable, a DataRow,
# an array of DataRows, or nothing. Normalize to DataTable or $null.
function ConvertTo-DataTable
{
    param($Data)
    if ($null -eq $Data)                        { return $null }
    if ($Data -is [System.Data.DataTable])      { return ,$Data }
    if ($Data -is [System.Data.DataRow])        { return ,$Data.Table }
    if ($Data -is [array] -and $Data.Count -gt 0 -and $Data[0] -is [System.Data.DataRow]) { return ,$Data[0].Table }
    return $null
}

# Bulk-load a DataTable into stg.<Table>; returns rows loaded.
function Write-Stage
{
    param([string]$Table, $Data)
    $Data = ConvertTo-DataTable $Data
    if ($null -eq $Data -or $Data.Rows.Count -eq 0) { return 0 }
    Write-DbaDbTableData -SqlInstance $CentralConn -Database $CentralDatabase `
                         -Schema stg -Table $Table -InputObject $Data | Out-Null
    return $Data.Rows.Count
}

#----------------------------------------------------------
# Central connection (reused for the whole run)
#----------------------------------------------------------
$CentralConn = Connect-DbaInstance -SqlInstance $CentralServer -Database $CentralDatabase -ConnectTimeout $ConnectTimeout

$Central = @{
    SqlInstance = $CentralConn
    Database    = $CentralDatabase
}

#----------------------------------------------------------
# Clean up runs/servers left behind by a crashed run
# (assumes only one inventory run at a time)
#----------------------------------------------------------
Invoke-DbaQuery @Central -Query @"
UPDATE dbo.InventoryExecution
SET Status = 'Abandoned', EndedDate = SYSUTCDATETIME()
WHERE Status = 'Running';

UPDATE dbo.Instances
SET CollectionStatus = 'Interrupted'
WHERE CollectionStatus = 'Collecting';
"@

#----------------------------------------------------------
# Create Inventory Execution
#----------------------------------------------------------
$ExecutionID = Invoke-DbaQuery @Central -Query @"
INSERT dbo.InventoryExecution (ExecutionName, ExecutionType, StartedBy, StartedDate, Status)
VALUES ('Enterprise Inventory Collection', 'Discovery', SUSER_SNAME(), SYSUTCDATETIME(), 'Running');

SELECT CAST(SCOPE_IDENTITY() AS bigint) AS ExecutionID;
"@ | Select-Object -ExpandProperty ExecutionID

Write-Host "ExecutionID = $ExecutionID   Log = $LogFile"

$FailedServers = 0
$RunError      = $null

try
{
    #------------------------------------------------------
    # Get Target Servers
    #------------------------------------------------------
    if ($ServerName)
    {
        $Targets = Invoke-DbaQuery @Central -SqlParameter @{ ServerName = $ServerName } -Query @"
SELECT ServerName FROM dbo.Instances WHERE ServerName = @ServerName;
"@
        if (-not $Targets) { throw "Server '$ServerName' is not registered in dbo.Instances." }
    }
    else
    {
        $Targets = Invoke-DbaQuery @Central -SqlParameter @{ OnlyUncollected = [bool]$OnlyUncollected } -Query @"
SELECT ServerName
FROM dbo.Instances
WHERE @OnlyUncollected = 0
   OR CollectionStatus IS NULL
   OR CollectionStatus <> 'Collected'
ORDER BY ServerName;
"@
    }

    #------------------------------------------------------
    # Collect Inventory
    #------------------------------------------------------
    foreach ($Target in $Targets)
    {
        $CurrentServer = $Target.ServerName
        $ServerStart   = Get-Date
        $Section       = 'Start'
        $Src           = $null

        Write-Host ""
        Write-Host "Collecting $CurrentServer..."

        try
        {
            $Section = 'Register'; Write-Host "  [$Section]"

            Invoke-DbaQuery @Central -SqlParameter @{ ServerName = $CurrentServer } -Query @"
UPDATE dbo.Instances
SET CollectionStatus = 'Collecting', LastInventoryError = NULL
WHERE ServerName = @ServerName;
"@

            $InstanceID = Invoke-DbaQuery @Central -SqlParameter @{ ServerName = $CurrentServer } -Query @"
SELECT InstanceID FROM dbo.Instances WHERE ServerName = @ServerName;
"@ | Select-Object -ExpandProperty InstanceID

            if (-not $InstanceID) { throw "InstanceID not found for $CurrentServer." }

            # Clear any staging rows left by an interrupted run for this server
            Invoke-DbaQuery @Central -SqlParameter @{ InstanceID = $InstanceID } -Query @"
DELETE stg.Databases              WHERE InstanceID = @InstanceID;
DELETE stg.DatabaseSizes          WHERE InstanceID = @InstanceID;
DELETE stg.DatabaseFeatures       WHERE InstanceID = @InstanceID;
DELETE stg.DatabaseFeatureDetail  WHERE InstanceID = @InstanceID;
DELETE stg.Logins                 WHERE InstanceID = @InstanceID;
DELETE stg.InstanceConfigurations WHERE InstanceID = @InstanceID;
DELETE stg.LinkedServers          WHERE InstanceID = @InstanceID;
DELETE stg.LinkedServerLogins     WHERE InstanceID = @InstanceID;
DELETE stg.Credentials            WHERE InstanceID = @InstanceID;
DELETE stg.Proxies                WHERE InstanceID = @InstanceID;
DELETE stg.ExtendedProcedures     WHERE InstanceID = @InstanceID;
DELETE stg.AgentJobs              WHERE InstanceID = @InstanceID;
DELETE stg.AgentJobSteps          WHERE InstanceID = @InstanceID;
"@

            #--------------------------------------------------
            # Source connection (reused for every query on this server)
            #--------------------------------------------------
            $Section = 'Connect'; Write-Host "  [$Section]"
            $Src = Connect-DbaInstance -SqlInstance $CurrentServer -ConnectTimeout $ConnectTimeout

            $SrcParam = @{ InstanceID = [int]$InstanceID }

            #--------------------------------------------------
            # INSTANCE INFO (SQL 2005+ safe)
            #--------------------------------------------------
            $Section = 'InstanceInfo'; Write-Host "  [$Section]"

            $InstanceInfo = Invoke-DbaQuery -SqlInstance $Src -Query @"
SELECT
    @@SERVERNAME                                          AS SqlInstanceName,
    CAST(SERVERPROPERTY('MachineName')    AS sysname)      AS ServerName,
    CAST(SERVERPROPERTY('InstanceName')   AS sysname)      AS InstanceName,
    @@VERSION                                             AS SqlVersion,
    CAST(SERVERPROPERTY('ProductVersion') AS varchar(50))  AS ProductVersion,
    CAST(SERVERPROPERTY('Edition')        AS varchar(200)) AS Edition,
    CAST(SERVERPROPERTY('Collation')      AS sysname)      AS ServerCollation;
"@

            if (-not $InstanceInfo) { throw "Instance inventory query returned no rows." }

            $MajorVersion    = [int]($InstanceInfo.ProductVersion.Split('.')[0])
            $IsNamedInstance = -not [string]::IsNullOrEmpty([string]$InstanceInfo.InstanceName)
            $Is2008Plus      = $MajorVersion -ge 10

            Invoke-DbaQuery @Central -SqlParameter @{
                InstanceID      = $InstanceID
                SqlInstanceName = $InstanceInfo.SqlInstanceName
                InstanceName    = $InstanceInfo.InstanceName
                SqlVersion      = $InstanceInfo.SqlVersion
                ProductVersion  = $InstanceInfo.ProductVersion
                Edition         = $InstanceInfo.Edition
                Collation       = $InstanceInfo.ServerCollation
                MajorVersion    = $MajorVersion
                IsNamedInstance = $IsNamedInstance
                ExecutionID     = $ExecutionID
            } -Query @"
UPDATE dbo.Instances
SET SqlInstanceName = @SqlInstanceName,
    InstanceName    = @InstanceName,
    SqlVersion      = @SqlVersion,
    ProductVersion  = @ProductVersion,
    Edition         = @Edition,
    ServerCollation = @Collation,
    MajorVersion    = @MajorVersion,
    IsNamedInstance = @IsNamedInstance,
    ExecutionID     = @ExecutionID
WHERE InstanceID = @InstanceID;
"@

            #--------------------------------------------------
            # DATABASES -> stg.Databases
            #--------------------------------------------------
            $Section = 'Databases'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)          AS InstanceID,
       name                              AS DatabaseName,
       CAST(compatibility_level AS int)  AS CompatibilityLevel,
       recovery_model_desc               AS RecoveryModel,
       state_desc                        AS StateDesc,
       SUSER_SNAME(owner_sid)            AS OwnerName
FROM sys.databases;
"@
            $null = Write-Stage -Table 'Databases' -Data $Data

            #--------------------------------------------------
            # DATABASE SIZES + LAST BACKUPS -> stg.DatabaseSizes
            # Sizes: sys.master_files (8 KB pages; data = type 0, log = type 1).
            # Backups: msdb history, copy-only excluded, last $BackupHistoryDays
            # days only (NULL = none in that window). Times are source-server local.
            #--------------------------------------------------
            $Section = 'DatabaseSizes'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter @{
                        InstanceID = [int]$InstanceID
                        HistDays   = $BackupHistoryDays
                    } -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)                                       AS InstanceID,
       d.name                                                         AS DatabaseName,
       CAST(ISNULL(f.DataPages, 0) * 8.0 / 1048576 AS decimal(18,2))  AS DataSizeGB,
       CAST(ISNULL(f.LogPages,  0) * 8.0 / 1048576 AS decimal(18,2))  AS LogSizeGB,
       b.LastFullBackup,
       b.LastDiffBackup,
       b.LastLogBackup
FROM sys.databases d
LEFT JOIN (
    SELECT database_id,
           SUM(CASE WHEN type = 0 THEN CAST(size AS bigint) ELSE 0 END) AS DataPages,
           SUM(CASE WHEN type = 1 THEN CAST(size AS bigint) ELSE 0 END) AS LogPages
    FROM sys.master_files
    GROUP BY database_id
) f ON f.database_id = d.database_id
LEFT JOIN (
    SELECT database_name,
           MAX(CASE WHEN type = 'D' THEN backup_finish_date END) AS LastFullBackup,
           MAX(CASE WHEN type = 'I' THEN backup_finish_date END) AS LastDiffBackup,
           MAX(CASE WHEN type = 'L' THEN backup_finish_date END) AS LastLogBackup
    FROM msdb.dbo.backupset
    WHERE is_copy_only = 0
      AND server_name = @@SERVERNAME          -- skip history rows from backups restored here from other servers
      AND backup_finish_date >= DATEADD(DAY, -@HistDays, GETDATE())
    GROUP BY database_name
) b ON b.database_name COLLATE DATABASE_DEFAULT = d.name COLLATE DATABASE_DEFAULT;
"@
            $null = Write-Stage -Table 'DatabaseSizes' -Data $Data

            #--------------------------------------------------
            # DATABASE FEATURES -> stg.DatabaseFeatures
            # CDC, TDE and change tracking do not exist on SQL 2005 (0 there).
            #--------------------------------------------------
            $Section = 'DatabaseFeatures'; Write-Host "  [$Section]"

            $CdcCol = if ($Is2008Plus) { 'd.is_cdc_enabled' } else { 'CAST(0 AS bit)' }
            $EncCol = if ($Is2008Plus) { 'd.is_encrypted' }   else { 'CAST(0 AS bit)' }
            $CtCol  = if ($Is2008Plus) { 'CAST(CASE WHEN ct.database_id IS NULL THEN 0 ELSE 1 END AS bit)' } else { 'CAST(0 AS bit)' }
            $CtJoin = if ($Is2008Plus) { 'LEFT JOIN sys.change_tracking_databases ct ON ct.database_id = d.database_id' } else { '' }

            $FeatureData = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)          AS InstanceID,
       d.name                            AS DatabaseName,
       d.state_desc                      AS StateDesc,
       $CdcCol                           AS IsCdcEnabled,
       d.is_broker_enabled               AS IsBrokerEnabled,
       $CtCol                            AS IsChangeTrackingEnabled,
       d.is_published                    AS IsPublished,
       d.is_merge_published              AS IsMergePublished,
       d.is_subscribed                   AS IsSubscribed,
       d.is_distributor                  AS IsDistributor,
       $EncCol                           AS IsEncrypted,
       d.snapshot_isolation_state_desc   AS SnapshotIsolationState,
       d.is_read_committed_snapshot_on   AS IsReadCommittedSnapshotOn,
       d.is_trustworthy_on               AS IsTrustworthyOn
FROM sys.databases d
$CtJoin;
"@
            $FeatureData = ConvertTo-DataTable $FeatureData
            $null = Write-Stage -Table 'DatabaseFeatures' -Data $FeatureData

            #--------------------------------------------------
            # PER-DATABASE CHECKS -> stg.DatabaseFeatureDetail
            # One small query per ONLINE database, accumulated and
            # bulk-loaded once. On 2005, sys.assemblies has no
            # is_user_defined column; any row is treated as user CLR.
            #--------------------------------------------------
            $Section = 'DatabaseFeatureDetail'; Write-Host "  [$Section]"

            $ClrExpr  = if ($Is2008Plus) { 'EXISTS (SELECT 1 FROM sys.assemblies WHERE is_user_defined = 1)' }
                        else             { 'EXISTS (SELECT 1 FROM sys.assemblies)' }
            $FsExpr   = if ($Is2008Plus) { 'EXISTS (SELECT 1 FROM sys.database_files WHERE type = 2)' } else { '1 = 0' }
            $CompExpr = if ($Is2008Plus) { 'EXISTS (SELECT 1 FROM sys.partitions WHERE data_compression > 0)' } else { '1 = 0' }

            $PerDbQuery = @"
SELECT CAST(@InstanceID AS int) AS InstanceID,
       DB_NAME()                AS DatabaseName,
       CAST(CASE WHEN $ClrExpr  THEN 1 ELSE 0 END AS bit) AS HasClrObjects,
       CAST(CASE WHEN $FsExpr   THEN 1 ELSE 0 END AS bit) AS HasFileStream,
       CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.partition_schemes) THEN 1 ELSE 0 END AS bit) AS UsesPartitioning,
       CAST(CASE WHEN $CompExpr THEN 1 ELSE 0 END AS bit) AS UsesCompression;
"@

            $Detail = $null
            if ($FeatureData)
            {
                foreach ($Row in $FeatureData.Rows)
                {
                    if ($Row.StateDesc -ne 'ONLINE') { continue }

                    Write-Host "    $($Row.DatabaseName)"
                    try
                    {
                        $R = ConvertTo-DataTable (Invoke-DbaQuery -SqlInstance $Src -Database $Row.DatabaseName `
                                                    -SqlParameter $SrcParam -As DataTable -Query $PerDbQuery)
                        if ($R)
                        {
                            if ($null -eq $Detail) { $Detail = $R } else { $Detail.Merge($R) }
                        }
                    }
                    catch
                    {
                        # e.g. single-user / restricted access; the feature row
                        # is still written, these four columns stay NULL
                        Write-Warning "    $($Row.DatabaseName): per-database check failed: $($_.Exception.Message)"
                    }
                }
            }
            $null = Write-Stage -Table 'DatabaseFeatureDetail' -Data $Detail

            #--------------------------------------------------
            # LOGINS -> stg.Logins  (password hashes are NOT collected)
            #--------------------------------------------------
            $Section = 'Logins'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)   AS InstanceID,
       p.name                     AS LoginName,
       p.type_desc                AS LoginType,
       p.sid                      AS LoginSid,
       p.is_disabled              AS IsDisabled,
       p.default_database_name    AS DefaultDatabase,
       sl.is_policy_checked       AS IsPolicyChecked,
       sl.is_expiration_checked   AS IsExpirationChecked,
       CAST(CASE WHEN EXISTS (
                SELECT 1
                FROM sys.server_role_members rm
                JOIN sys.server_principals r ON rm.role_principal_id = r.principal_id
                WHERE r.name = 'sysadmin' AND rm.member_principal_id = p.principal_id)
            THEN 1 ELSE 0 END AS bit) AS IsSysAdmin
FROM sys.server_principals p
LEFT JOIN sys.sql_logins sl ON p.principal_id = sl.principal_id
WHERE p.type IN ('S', 'U', 'G')
  AND p.name NOT LIKE '##%';
"@
            $null = Write-Stage -Table 'Logins' -Data $Data

            #--------------------------------------------------
            # INSTANCE CONFIGURATIONS -> stg.InstanceConfigurations
            #--------------------------------------------------
            $Section = 'Configurations'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)       AS InstanceID,
       name                           AS ConfigName,
       CAST(value        AS bigint)   AS ConfigValue,
       CAST(value_in_use AS bigint)   AS ConfigValueInUse
FROM sys.configurations;
"@
            $null = Write-Stage -Table 'InstanceConfigurations' -Data $Data

            #--------------------------------------------------
            # LINKED SERVERS -> stg.LinkedServers
            #--------------------------------------------------
            $Section = 'LinkedServers'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)  AS InstanceID,
       name                      AS LinkedServerName,
       product                   AS ProductName,
       provider                  AS ProviderName,
       data_source               AS DataSource,
       provider_string           AS ProviderString,
       is_rpc_out_enabled        AS IsRpcOutEnabled,
       is_data_access_enabled    AS IsDataAccessEnabled
FROM sys.servers
WHERE server_id > 0;
"@
            $null = Write-Stage -Table 'LinkedServers' -Data $Data

            #--------------------------------------------------
            # LINKED SERVER LOGIN MAPPINGS -> stg.LinkedServerLogins
            # local_principal_id = 0 is the mapping for all logins.
            # Remote passwords are never collected.
            #--------------------------------------------------
            $Section = 'LinkedServerLogins'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)  AS InstanceID,
       s.name                    AS LinkedServerName,
       CAST(CASE WHEN l.local_principal_id = 0 THEN N'(default)'
                 ELSE ISNULL(p.name, N'(unknown principal ' + CAST(l.local_principal_id AS nvarchar(20)) + N')')
            END AS nvarchar(256)) AS LocalLogin,
       l.uses_self_credential    AS UsesSelfCredential,
       l.remote_name             AS RemoteLogin
FROM sys.servers s
JOIN sys.linked_logins l ON l.server_id = s.server_id
LEFT JOIN sys.server_principals p ON p.principal_id = l.local_principal_id
WHERE s.server_id > 0;
"@
            $null = Write-Stage -Table 'LinkedServerLogins' -Data $Data

            #--------------------------------------------------
            # CREDENTIALS -> stg.Credentials (secrets are never readable)
            #--------------------------------------------------
            $Section = 'Credentials'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int) AS InstanceID,
       name                     AS CredentialName,
       credential_identity      AS IdentityName
FROM sys.credentials;
"@
            $null = Write-Stage -Table 'Credentials' -Data $Data

            #--------------------------------------------------
            # AGENT PROXIES -> stg.Proxies
            #--------------------------------------------------
            $Section = 'Proxies'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -Database msdb -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int) AS InstanceID,
       p.name                   AS ProxyName,
       c.name                   AS CredentialName
FROM msdb.dbo.sysproxies p
LEFT JOIN sys.credentials c ON c.credential_id = p.credential_id;
"@
            $null = Write-Stage -Table 'Proxies' -Data $Data

            #--------------------------------------------------
            # EXTENDED PROCEDURES -> stg.ExtendedProcedures (all, from master;
            # custom DLLs are picked out in the report queries)
            #--------------------------------------------------
            $Section = 'ExtendedProcedures'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -Database master -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int) AS InstanceID,
       name                     AS ProcName,
       dll_name                 AS DllName
FROM sys.extended_procedures;
"@
            $null = Write-Stage -Table 'ExtendedProcedures' -Data $Data

            #--------------------------------------------------
            # AGENT JOBS -> stg.AgentJobs
            #--------------------------------------------------
            $Section = 'AgentJobs'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -Database msdb -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)     AS InstanceID,
       j.name                       AS JobName,
       SUSER_SNAME(j.owner_sid)     AS OwnerLogin,
       CAST(j.enabled AS bit)       AS Enabled,
       c.name                       AS CategoryName
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.syscategories c ON j.category_id = c.category_id;
"@
            $null = Write-Stage -Table 'AgentJobs' -Data $Data

            #--------------------------------------------------
            # AGENT JOB STEPS -> stg.AgentJobSteps
            #--------------------------------------------------
            $Section = 'AgentJobSteps'; Write-Host "  [$Section]"

            $Data = Invoke-DbaQuery -SqlInstance $Src -Database msdb -SqlParameter $SrcParam -As DataTable -Query @"
SELECT CAST(@InstanceID AS int)   AS InstanceID,
       j.name                     AS JobName,
       js.step_id                 AS StepNumber,
       js.step_name               AS StepName,
       js.subsystem               AS Subsystem,
       js.command                 AS CommandText
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.sysjobsteps js ON j.job_id = js.job_id;
"@
            $null = Write-Stage -Table 'AgentJobSteps' -Data $Data

            #--------------------------------------------------
            # APPLY: one transaction for all sections
            #--------------------------------------------------
            $Section = 'Apply'; Write-Host "  [$Section]"

            $Counts = Invoke-DbaQuery @Central -SqlParameter @{
                InstanceID  = $InstanceID
                ExecutionID = $ExecutionID
            } -Query "EXEC dbo.usp_ApplyInventoryStage @InstanceID = @InstanceID, @ExecutionID = @ExecutionID;"

            Write-Host ("  Databases={0} Sizes={1} DbChecks={2} Logins={3} Configs={4} LinkedServers={5} LinkedLogins={6}" -f `
                $Counts.Databases, $Counts.DatabaseSizes, $Counts.DbDetailChecks, $Counts.Logins,
                $Counts.Configurations, $Counts.LinkedServers, $Counts.LinkedServerLogins)
            Write-Host ("  Credentials={0} Proxies={1} XPs={2} Jobs={3} Steps={4}" -f `
                $Counts.Credentials, $Counts.Proxies, $Counts.ExtendedProcedures,
                $Counts.AgentJobs, $Counts.AgentJobSteps)

            #--------------------------------------------------
            # Mark collected only after ALL sections succeed
            #--------------------------------------------------
            Invoke-DbaQuery @Central -SqlParameter @{ InstanceID = $InstanceID } -Query @"
UPDATE dbo.Instances
SET CollectionStatus = 'Collected', LastInventoryDate = SYSUTCDATETIME(), LastInventoryError = NULL
WHERE InstanceID = @InstanceID;
"@

            $Duration = [math]::Round(((Get-Date) - $ServerStart).TotalSeconds, 1)
            Write-Host "SUCCESS: $CurrentServer ($Duration sec)"
        }
        catch
        {
            $FailedServers++
            $ErrorText = "[$Section] $($_.Exception.Message)"
            $Duration  = [math]::Round(((Get-Date) - $ServerStart).TotalSeconds, 1)
            Write-Warning "$CurrentServer FAILED after $Duration sec: $ErrorText"

            try
            {
                Invoke-DbaQuery @Central -SqlParameter @{
                    ServerName = $CurrentServer
                    ErrorText  = $ErrorText
                } -Query @"
UPDATE dbo.Instances
SET CollectionStatus = 'Failed', LastInventoryError = @ErrorText
WHERE ServerName = @ServerName;
"@
            }
            catch
            {
                Write-Warning "Could not record failure for $CurrentServer : $($_.Exception.Message)"
            }
        }
        finally
        {
            if ($Src) { try { $Src.ConnectionContext.Disconnect() } catch { } }
        }
    }
}
catch
{
    $RunError = $_.Exception.Message
    Write-Warning "Inventory run failed: $RunError"
}
finally
{
    #------------------------------------------------------
    # Complete Inventory Execution (always runs unless the process dies)
    #------------------------------------------------------
    $FinalStatus =
        if ($RunError)                { 'Failed' }
        elseif ($FailedServers -gt 0) { 'CompletedWithErrors' }
        else                          { 'Completed' }

    try
    {
        Invoke-DbaQuery @Central -SqlParameter @{
            ExecutionID = $ExecutionID
            Status      = $FinalStatus
        } -Query @"
UPDATE dbo.InventoryExecution
SET EndedDate = SYSUTCDATETIME(), Status = @Status
WHERE ExecutionID = @ExecutionID;
"@
    }
    catch
    {
        Write-Warning "Could not record final status: $($_.Exception.Message)"
    }

    Write-Host ""
    Write-Host "Inventory Collection $FinalStatus. Failed servers: $FailedServers"

    Stop-Transcript | Out-Null
}
