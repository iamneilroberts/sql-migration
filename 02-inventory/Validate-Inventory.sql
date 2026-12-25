/* =====================================================================
   Inventory validation queries - SQLMigrationInventory
   Run section by section. Sections 1-3 check that collection worked;
   sections 4-9 review the collected data for migration issues.
   ===================================================================== */
USE SQLMigrationInventory;
GO

/* ---------------------------------------------------------------------
   1. Recent inventory runs
   --------------------------------------------------------------------- */
SELECT TOP (20)
       ExecutionID, ExecutionName, StartedBy, StartedDate, EndedDate,
       DATEDIFF(SECOND, StartedDate, EndedDate) AS DurationSec,
       Status
FROM dbo.InventoryExecution
ORDER BY ExecutionID DESC;

/* ---------------------------------------------------------------------
   2. Per-server collection status
   --------------------------------------------------------------------- */
SELECT ServerName, MajorVersion, ProductVersion, Edition, IsNamedInstance,
       CollectionStatus, LastInventoryDate, ExecutionID, LastInventoryError
FROM dbo.Instances
ORDER BY CollectionStatus, ServerName;

/* ---------------------------------------------------------------------
   3. Row counts per server, and rows NOT seen in that server's last
      successful run (StaleRows > 0 = object removed from the source,
      or a section failed to refresh)
   --------------------------------------------------------------------- */
SELECT i.ServerName, x.ObjectType, x.TotalRows, x.StaleRows
FROM dbo.Instances i
CROSS APPLY (
    SELECT 'Databases', COUNT(*), SUM(q.Stale)
    FROM (SELECT CASE WHEN d.ExecutionID <> i.ExecutionID THEN 1 ELSE 0 END AS Stale
          FROM dbo.Databases d WHERE d.InstanceID = i.InstanceID) AS q
    UNION ALL
    SELECT 'DatabaseFeatures', COUNT(*), SUM(q.Stale)
    FROM (SELECT CASE WHEN f.ExecutionID <> i.ExecutionID THEN 1 ELSE 0 END AS Stale
          FROM dbo.DatabaseFeatures f JOIN dbo.Databases d ON f.DatabaseID = d.DatabaseID WHERE d.InstanceID = i.InstanceID) AS q
    UNION ALL
    SELECT 'Logins', COUNT(*), SUM(q.Stale)
    FROM (SELECT CASE WHEN l.ExecutionID <> i.ExecutionID THEN 1 ELSE 0 END AS Stale
          FROM dbo.Logins l WHERE l.InstanceID = i.InstanceID) AS q
    UNION ALL
    SELECT 'InstanceConfigurations', COUNT(*), SUM(q.Stale)
    FROM (SELECT CASE WHEN c.ExecutionID <> i.ExecutionID THEN 1 ELSE 0 END AS Stale
          FROM dbo.InstanceConfigurations c WHERE c.InstanceID = i.InstanceID) AS q
    UNION ALL
    SELECT 'LinkedServers', COUNT(*), SUM(q.Stale)
    FROM (SELECT CASE WHEN ls.ExecutionID <> i.ExecutionID THEN 1 ELSE 0 END AS Stale
          FROM dbo.LinkedServers ls WHERE ls.InstanceID = i.InstanceID) AS q
    UNION ALL
    SELECT 'AgentJobs', COUNT(*), SUM(q.Stale)
    FROM (SELECT CASE WHEN j.ExecutionID <> i.ExecutionID THEN 1 ELSE 0 END AS Stale
          FROM dbo.AgentJobs j WHERE j.InstanceID = i.InstanceID) AS q
    UNION ALL
    SELECT 'AgentJobSteps', COUNT(*), NULL     -- steps are fully replaced each run
    FROM dbo.AgentJobSteps s JOIN dbo.AgentJobs j ON s.JobID = j.JobID
    WHERE j.InstanceID = i.InstanceID
) x (ObjectType, TotalRows, StaleRows)
WHERE i.CollectionStatus = 'Collected'
ORDER BY i.ServerName, x.ObjectType;

-- 3a. Completeness checks (each should return no rows)
-- Databases with no feature row
SELECT i.ServerName, d.DatabaseName
FROM dbo.Databases d
JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.DatabaseFeatures f ON f.DatabaseID = d.DatabaseID
WHERE f.DatabaseID IS NULL;

-- Online databases where the per-database feature check failed (NULLs)
SELECT i.ServerName, d.DatabaseName, d.StateDesc
FROM dbo.DatabaseFeatures f
JOIN dbo.Databases d ON f.DatabaseID = d.DatabaseID
JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
WHERE d.StateDesc = 'ONLINE'
  AND (f.HasClrObjects IS NULL OR f.UsesPartitioning IS NULL);

-- Jobs with no steps (possible step-insert failure)
SELECT i.ServerName, j.JobName
FROM dbo.AgentJobs j
JOIN dbo.Instances i ON j.InstanceID = i.InstanceID
WHERE NOT EXISTS (SELECT 1 FROM dbo.AgentJobSteps s WHERE s.JobID = j.JobID);

-- Duplicate keys (should be none; unique indexes prevent new ones)
SELECT 'Logins' AS Tbl, InstanceID, LoginName AS KeyValue, COUNT(*) AS Cnt
FROM dbo.Logins GROUP BY InstanceID, LoginName HAVING COUNT(*) > 1
UNION ALL
SELECT 'InstanceConfigurations', InstanceID, ConfigName, COUNT(*)
FROM dbo.InstanceConfigurations GROUP BY InstanceID, ConfigName HAVING COUNT(*) > 1
UNION ALL
SELECT 'DatabaseFeatures', NULL, CAST(DatabaseID AS nvarchar(128)), COUNT(*)
FROM dbo.DatabaseFeatures GROUP BY DatabaseID HAVING COUNT(*) > 1;

/* ---------------------------------------------------------------------
   4. Databases: compatibility level and features
   --------------------------------------------------------------------- */
SELECT i.ServerName, d.DatabaseName, d.StateDesc, d.RecoveryModel, d.CompatibilityLevel,
       CASE WHEN d.CompatibilityLevel < 90  THEN 'BLOCKER: raise to >= 90 before migrating'
            WHEN d.CompatibilityLevel < 100 THEN 'Will become 100 on 2022'
            ELSE '' END AS CompatNote,
       d.OwnerName,
       f.IsPublished, f.IsMergePublished, f.IsSubscribed, f.IsDistributor,
       f.IsCDCEnabled, f.IsChangeTrackingEnabled, f.IsBrokerEnabled,
       f.IsEncrypted, f.IsTrustworthyOn, f.HasClrObjects, f.HasFileStream,
       f.UsesPartitioning, f.UsesCompression,
       f.SnapshotIsolationState, f.IsReadCommittedSnapshotOn
FROM dbo.Databases d
JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.DatabaseFeatures f ON f.DatabaseID = d.DatabaseID
WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb')
ORDER BY i.ServerName, d.DatabaseName;

-- 4a. Feature counts per server (user databases)
SELECT i.ServerName,
       COUNT(*)                                                         AS UserDbs,
       SUM(CASE WHEN d.CompatibilityLevel < 90  THEN 1 ELSE 0 END)      AS CompatBelow90,
       SUM(CASE WHEN d.CompatibilityLevel < 100 THEN 1 ELSE 0 END)      AS CompatBelow100,
       SUM(CASE WHEN 1 IN (f.IsPublished, f.IsMergePublished, f.IsSubscribed, f.IsDistributor) THEN 1 ELSE 0 END) AS [Replication],
       SUM(CAST(f.IsCDCEnabled AS int))            AS CDC,
       SUM(CAST(f.IsChangeTrackingEnabled AS int)) AS ChangeTracking,
       SUM(CAST(f.IsBrokerEnabled AS int))         AS Broker,
       SUM(CAST(f.IsEncrypted AS int))             AS TDE,
       SUM(CAST(f.IsTrustworthyOn AS int))         AS Trustworthy,
       SUM(CAST(f.HasClrObjects AS int))           AS CLR,
       SUM(CAST(f.HasFileStream AS int))           AS FileStream,
       SUM(CAST(f.UsesPartitioning AS int))        AS Partitioning,
       SUM(CAST(f.UsesCompression AS int))         AS Compression
FROM dbo.Databases d
JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.DatabaseFeatures f ON f.DatabaseID = d.DatabaseID
WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb')
GROUP BY i.ServerName
ORDER BY i.ServerName;

-- 4b. Database owners whose login no longer resolves (NULL owner)
SELECT i.ServerName, d.DatabaseName
FROM dbo.Databases d
JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
WHERE d.OwnerName IS NULL;

/* ---------------------------------------------------------------------
   5. Logins
   --------------------------------------------------------------------- */
-- 5a. Summary per server
SELECT i.ServerName, l.LoginType,
       COUNT(*)                                         AS Logins,
       SUM(CAST(l.IsDisabled AS int))                   AS Disabled,
       SUM(CAST(l.IsSysAdmin AS int))                   AS SysAdmins
FROM dbo.Logins l
JOIN dbo.Instances i ON l.InstanceID = i.InstanceID
GROUP BY i.ServerName, l.LoginType
ORDER BY i.ServerName, l.LoginType;

-- 5b. Sysadmin members (review before granting the same on new servers)
SELECT i.ServerName, l.LoginName, l.LoginType, l.IsDisabled
FROM dbo.Logins l
JOIN dbo.Instances i ON l.InstanceID = i.InstanceID
WHERE l.IsSysAdmin = 1
ORDER BY i.ServerName, l.LoginName;

-- 5c. Default database missing or not online (login fails at connect)
SELECT i.ServerName, l.LoginName, l.DefaultDatabase, d.StateDesc
FROM dbo.Logins l
JOIN dbo.Instances i ON l.InstanceID = i.InstanceID
LEFT JOIN dbo.Databases d ON d.InstanceID = l.InstanceID AND d.DatabaseName = l.DefaultDatabase
WHERE d.DatabaseID IS NULL OR d.StateDesc <> 'ONLINE';

-- 5d. SQL logins without password policy / expiration
SELECT i.ServerName, l.LoginName, l.IsPolicyChecked, l.IsExpirationChecked
FROM dbo.Logins l
JOIN dbo.Instances i ON l.InstanceID = i.InstanceID
WHERE l.LoginType = 'SQL_LOGIN'
  AND (l.IsPolicyChecked = 0 OR l.IsExpirationChecked = 0);

-- 5e. Same SQL login name with different SIDs across servers
--     (matters if databases move between servers or are consolidated)
SELECT l.LoginName, COUNT(DISTINCT l.LoginSid) AS DistinctSids,
       STRING_AGG(i.ServerName, ', ') AS Servers
FROM dbo.Logins l
JOIN dbo.Instances i ON l.InstanceID = i.InstanceID
WHERE l.LoginType = 'SQL_LOGIN'
GROUP BY l.LoginName
HAVING COUNT(DISTINCT l.LoginSid) > 1;   -- STRING_AGG needs SQL 2017+ on the central server

/* ---------------------------------------------------------------------
   6. Instance configuration
   --------------------------------------------------------------------- */
-- 6a. Risk settings that are on
SELECT i.ServerName, c.ConfigName, c.ConfigValueInUse
FROM dbo.InstanceConfigurations c
JOIN dbo.Instances i ON c.InstanceID = i.InstanceID
WHERE c.ConfigName IN ('xp_cmdshell', 'Ad Hoc Distributed Queries', 'clr enabled',
                       'Database Mail XPs', 'Ole Automation Procedures')
  AND CAST(c.ConfigValueInUse AS int) = 1
ORDER BY i.ServerName, c.ConfigName;

-- 6b. Settings changed but not yet applied (configured <> running)
SELECT i.ServerName, c.ConfigName, c.ConfigValue, c.ConfigValueInUse
FROM dbo.InstanceConfigurations c
JOIN dbo.Instances i ON c.InstanceID = i.InstanceID
WHERE CAST(c.ConfigValue AS bigint) <> CAST(c.ConfigValueInUse AS bigint);

-- 6c. Key settings side by side (copy to the new build)
SELECT i.ServerName, c.ConfigName, c.ConfigValueInUse
FROM dbo.InstanceConfigurations c
JOIN dbo.Instances i ON c.InstanceID = i.InstanceID
WHERE c.ConfigName IN ('max server memory (MB)', 'min server memory (MB)',
                       'max degree of parallelism', 'cost threshold for parallelism',
                       'optimize for ad hoc workloads', 'backup compression default',
                       'remote admin connections', 'remote access')
ORDER BY c.ConfigName, i.ServerName;

/* ---------------------------------------------------------------------
   7. Linked servers
   --------------------------------------------------------------------- */
-- 7a. Providers per server (SQLNCLI* must be rebuilt as MSOLEDBSQL on 2022)
SELECT i.ServerName, ls.ProviderName, COUNT(*) AS LinkedServers,
       CASE WHEN ls.ProviderName LIKE 'SQLNCLI%' THEN 'Rebuild with MSOLEDBSQL'
            WHEN ls.ProviderName LIKE 'OraOLEDB%' THEN 'Needs 64-bit Oracle client'
            WHEN ls.ProviderName LIKE 'Microsoft.ACE%' THEN 'Needs Access Database Engine'
            WHEN ls.ProviderName = 'SQLOLEDB' THEN 'Legacy provider - review'
            ELSE '' END AS Action
FROM dbo.LinkedServers ls
JOIN dbo.Instances i ON ls.InstanceID = i.InstanceID
GROUP BY i.ServerName, ls.ProviderName
ORDER BY i.ServerName, ls.ProviderName;

-- 7b. Dependency map: which inventoried servers are targets of linked servers
SELECT src.ServerName AS SourceServer, ls.LinkedServerName, ls.DataSource,
       tgt.ServerName AS TargetInventoryServer
FROM dbo.LinkedServers ls
JOIN dbo.Instances src ON ls.InstanceID = src.InstanceID
LEFT JOIN dbo.Instances tgt
       ON tgt.ServerName = ls.DataSource OR tgt.ServerName = ls.LinkedServerName
ORDER BY TargetInventoryServer, SourceServer;

/* ---------------------------------------------------------------------
   8. Agent jobs
   --------------------------------------------------------------------- */
-- 8a. Jobs whose owner login is missing or not in the login inventory
SELECT i.ServerName, j.JobName, j.OwnerLogin, j.Enabled
FROM dbo.AgentJobs j
JOIN dbo.Instances i ON j.InstanceID = i.InstanceID
LEFT JOIN dbo.Logins l ON l.InstanceID = j.InstanceID AND l.LoginName = j.OwnerLogin
WHERE j.OwnerLogin IS NULL OR (l.LoginID IS NULL AND j.OwnerLogin <> 'sa');

-- 8b. Step subsystems per server (SSIS / CmdExec / PowerShell need extra work)
SELECT i.ServerName, s.Subsystem, COUNT(*) AS Steps
FROM dbo.AgentJobSteps s
JOIN dbo.AgentJobs j ON s.JobID = j.JobID
JOIN dbo.Instances i ON j.InstanceID = i.InstanceID
GROUP BY i.ServerName, s.Subsystem
ORDER BY i.ServerName, Steps DESC;

/* ---------------------------------------------------------------------
   9. Job step content checks
   --------------------------------------------------------------------- */
-- 9a. xp_cmdshell, old-style RAISERROR, OLE Automation, ad hoc remote queries
SELECT i.ServerName, j.JobName, s.StepNumber, s.StepName,
       CASE
         WHEN s.CommandText LIKE '%xp_cmdshell%' THEN 'xp_cmdshell'
         WHEN REPLACE(REPLACE(REPLACE(REPLACE(s.CommandText, ' ', ''), CHAR(9), ''), CHAR(13), ''), CHAR(10), '')
              LIKE '%RAISERROR[^(]%' THEN 'Possible old-style RAISERROR'
         WHEN s.CommandText LIKE '%sp_OACreate%' THEN 'OLE Automation'
         WHEN s.CommandText LIKE '%OPENROWSET%' OR s.CommandText LIKE '%OPENDATASOURCE%' THEN 'Ad hoc remote query'
       END AS Finding
FROM dbo.AgentJobSteps s
JOIN dbo.AgentJobs j ON s.JobID = j.JobID
JOIN dbo.Instances i ON j.InstanceID = i.InstanceID
WHERE s.CommandText LIKE '%xp_cmdshell%'
   OR REPLACE(REPLACE(REPLACE(REPLACE(s.CommandText, ' ', ''), CHAR(9), ''), CHAR(13), ''), CHAR(10), '')
      LIKE '%RAISERROR[^(]%'
   OR s.CommandText LIKE '%sp_OACreate%'
   OR s.CommandText LIKE '%OPENROWSET%'
   OR s.CommandText LIKE '%OPENDATASOURCE%'
ORDER BY i.ServerName, j.JobName, s.StepNumber;

-- 9b. Job steps that name another inventoried server (cross-server dependency)
SELECT src.ServerName AS JobServer, j.JobName, s.StepNumber, s.StepName,
       ref.ServerName AS ReferencedServer
FROM dbo.AgentJobSteps s
JOIN dbo.AgentJobs j ON s.JobID = j.JobID
JOIN dbo.Instances src ON j.InstanceID = src.InstanceID
JOIN dbo.Instances ref ON ref.InstanceID <> src.InstanceID
                      AND s.CommandText LIKE '%' + ref.ServerName + '%'
ORDER BY ReferencedServer, JobServer, j.JobName;

-- 9c. Hard-coded UNC paths and drive letters in CmdExec / SSIS / PowerShell steps
SELECT i.ServerName, j.JobName, s.StepNumber, s.Subsystem,
       LEFT(s.CommandText, 300) AS CommandPreview
FROM dbo.AgentJobSteps s
JOIN dbo.AgentJobs j ON s.JobID = j.JobID
JOIN dbo.Instances i ON j.InstanceID = i.InstanceID
WHERE s.Subsystem IN ('CmdExec', 'SSIS', 'PowerShell', 'ActiveScripting')
   OR s.CommandText LIKE '%\\%\%'
ORDER BY i.ServerName, j.JobName, s.StepNumber;
