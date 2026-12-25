/* =====================================================================
   Databases that may not need migrating
   Part A runs on the central inventory (SQLMigrationInventory).
   Part B runs ON EACH SOURCE SERVER (SQL 2005+), e.g. as a Registered
   Servers / CMS multi-server query, or via Invoke-DbaQuery to all servers.
   Nothing here is conclusive - it ranks databases to ask owners about.
   ===================================================================== */

/* =====================================================================
   PART A - central heuristics (SQLMigrationInventory)
   Score weights:
     3  not ONLINE
     2  name looks one-off / obsolete (old, bak, copy, restore, test, date suffix...)
     2  no full backup in the collector's history window
     2  full backups essentially identical in size over time (static data)
     1  same database name also exists on another server
     1  tiny (< 50 MB data)
     1  owner login no longer resolves
   ===================================================================== */
USE SQLMigrationInventory;
GO

-- Check what dbo.Backups actually covers before trusting the "static" signal
SELECT BackupType, COUNT(*) AS Backups, MIN(BackupFinishDate) AS Earliest, MAX(BackupFinishDate) AS Latest
FROM dbo.Backups
GROUP BY BackupType;

;WITH fullb AS (
    -- Adjust the BackupType filter to the values shown by the query above
    SELECT b.DatabaseID,
           COUNT(*)               AS FullBackups,
           MIN(b.BackupSizeGB)    AS MinFullGB,
           MAX(b.BackupSizeGB)    AS MaxFullGB,
           MAX(b.BackupFinishDate) AS LastFullInHistory
    FROM dbo.Backups b
    WHERE b.BackupType = 'D' OR b.BackupType LIKE 'Full%' OR b.BackupType LIKE 'Database%'
    GROUP BY b.DatabaseID
), dup AS (
    SELECT DatabaseName, COUNT(DISTINCT InstanceID) AS ServerCount
    FROM dbo.Databases
    GROUP BY DatabaseName
), jobref AS (
    -- Weak signal: job steps whose command text mentions the database name
    SELECT d.DatabaseID, COUNT(*) AS JobStepRefs
    FROM dbo.Databases d
    JOIN dbo.AgentJobs j     ON j.InstanceID = d.InstanceID
    JOIN dbo.AgentJobSteps s ON s.JobID = j.JobID
    WHERE s.CommandText LIKE '%' + REPLACE(REPLACE(d.DatabaseName, '[', '[[]'), '_', '[_]') + '%'
    GROUP BY d.DatabaseID
), sig AS (
    SELECT i.ServerName, d.DatabaseID, d.DatabaseName, d.StateDesc, d.RecoveryModel,
           d.CompatibilityLevel, d.DataSizeGB, d.LastFullBackup, d.OwnerName,
           fb.FullBackups, fb.MinFullGB, fb.MaxFullGB,
           dup.ServerCount, ISNULL(jr.JobStepRefs, 0) AS JobStepRefs,

           CASE WHEN d.StateDesc <> 'ONLINE' THEN 1 ELSE 0 END AS sOffline,

           CASE WHEN d.DatabaseName LIKE '%[_-]old%'     OR d.DatabaseName LIKE 'old[_-]%'
                  OR d.DatabaseName LIKE '%[_-]bak%'     OR d.DatabaseName LIKE '%backup%'
                  OR d.DatabaseName LIKE '%[_-]bk'       OR d.DatabaseName LIKE '%[_-]bk[_0-9]%'
                  OR d.DatabaseName LIKE '%copy%'        OR d.DatabaseName LIKE '%restore%'
                  OR d.DatabaseName LIKE '%[_-]temp%'    OR d.DatabaseName LIKE '%tmp%'
                  OR d.DatabaseName LIKE '%test%'        OR d.DatabaseName LIKE '%demo%'
                  OR d.DatabaseName LIKE '%sample%'      OR d.DatabaseName LIKE '%train%'
                  OR d.DatabaseName LIKE '%sandbox%'     OR d.DatabaseName LIKE '%delete%'
                  OR d.DatabaseName LIKE '%[_-]x'        OR d.DatabaseName LIKE '%archive%'
                  OR d.DatabaseName LIKE '%[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]%'   -- yyyymmdd / mmddyyyy
                  OR d.DatabaseName LIKE '%[_-]20[0-3][0-9]%'                         -- year suffix
                  OR d.DatabaseName LIKE '%FY[0-9][0-9]%'                             -- fiscal year
                  OR d.DatabaseName LIKE '%[_-]jan%' OR d.DatabaseName LIKE '%[_-]feb%'
                  OR d.DatabaseName LIKE '%[_-]mar%' OR d.DatabaseName LIKE '%[_-]apr%'
                  OR d.DatabaseName LIKE '%[_-]may%' OR d.DatabaseName LIKE '%[_-]jun%'
                  OR d.DatabaseName LIKE '%[_-]jul%' OR d.DatabaseName LIKE '%[_-]aug%'
                  OR d.DatabaseName LIKE '%[_-]sep%' OR d.DatabaseName LIKE '%[_-]oct%'
                  OR d.DatabaseName LIKE '%[_-]nov%' OR d.DatabaseName LIKE '%[_-]dec%'
                THEN 1 ELSE 0 END AS sName,

           CASE WHEN d.StateDesc = 'ONLINE' AND d.LastFullBackup IS NULL THEN 1 ELSE 0 END AS sNoBackup,

           CASE WHEN fb.FullBackups >= 4 AND fb.MaxFullGB > 0
                 AND (fb.MaxFullGB - fb.MinFullGB) / fb.MaxFullGB < 0.005    -- < 0.5% change
                THEN 1 ELSE 0 END AS sStatic,

           CASE WHEN dup.ServerCount > 1 THEN 1 ELSE 0 END AS sDuplicate,
           CASE WHEN d.DataSizeGB < 0.05 THEN 1 ELSE 0 END AS sTiny,
           CASE WHEN d.OwnerName IS NULL THEN 1 ELSE 0 END AS sNoOwner
    FROM dbo.Databases d
    JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
    LEFT JOIN fullb fb  ON fb.DatabaseID = d.DatabaseID
    LEFT JOIN dup       ON dup.DatabaseName = d.DatabaseName
    LEFT JOIN jobref jr ON jr.DatabaseID = d.DatabaseID
    WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb', 'DBA')
)
SELECT ServerName, DatabaseName, StateDesc, RecoveryModel, CompatibilityLevel, DataSizeGB,
       sOffline * 3 + sName * 2 + sNoBackup * 2 + sStatic * 2 + sDuplicate + sTiny + sNoOwner AS Score,
       CONCAT(CASE WHEN sOffline   = 1 THEN 'Offline; ' END,
              CASE WHEN sName      = 1 THEN 'Name pattern; ' END,
              CASE WHEN sNoBackup  = 1 THEN 'No recent full backup; ' END,
              CASE WHEN sStatic    = 1 THEN 'Static backup size (' + CAST(FullBackups AS varchar(10)) + ' fulls); ' END,
              CASE WHEN sDuplicate = 1 THEN 'Name on ' + CAST(ServerCount AS varchar(10)) + ' servers; ' END,
              CASE WHEN sTiny      = 1 THEN 'Tiny; ' END,
              CASE WHEN sNoOwner   = 1 THEN 'Owner missing; ' END) AS Reasons,
       JobStepRefs, LastFullBackup, MinFullGB, MaxFullGB
FROM sig
WHERE sOffline + sName + sNoBackup + sStatic + sDuplicate + sTiny + sNoOwner > 0
ORDER BY Score DESC, ServerName, DatabaseName;

-- Same database name on several servers (one copy is often the obsolete one)
SELECT d.DatabaseName,
       COUNT(DISTINCT d.InstanceID) AS Servers,
       MIN(i.ServerName) AS FirstServer, MAX(i.ServerName) AS LastServer,
       MIN(d.DataSizeGB) AS MinDataGB, MAX(d.DataSizeGB) AS MaxDataGB
FROM dbo.Databases d
JOIN dbo.Instances i ON d.InstanceID = i.InstanceID
WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb', 'DBA')
GROUP BY d.DatabaseName
HAVING COUNT(DISTINCT d.InstanceID) > 1
ORDER BY Servers DESC, d.DatabaseName;
GO

/* =====================================================================
   PART B - live usage, run ON EACH SOURCE SERVER (SQL 2005+)
   Strongest evidence: no reads or writes since the service started.
   Index usage stats reset at every restart, so check SqlStartTime -
   a server restarted yesterday tells you very little.
   ===================================================================== */
SELECT @@SERVERNAME                                AS ServerName,
       d.name                                      AS DatabaseName,
       d.state_desc                                AS StateDesc,
       d.is_read_only                              AS IsReadOnly,
       d.user_access_desc                          AS UserAccess,
       (SELECT create_date FROM sys.databases WHERE name = 'tempdb') AS SqlStartTime,
       u.LastSeek, u.LastScan, u.LastLookup,
       CASE WHEN u.LastSeek >= ISNULL(u.LastScan, '19000101') AND u.LastSeek >= ISNULL(u.LastLookup, '19000101') THEN u.LastSeek
            WHEN u.LastScan >= ISNULL(u.LastLookup, '19000101') THEN u.LastScan
            ELSE u.LastLookup END                  AS LastRead,
       u.LastWrite,
       ISNULL(s.Sessions, 0)                       AS CurrentSessions,
       CASE WHEN u.LastSeek IS NULL AND u.LastScan IS NULL AND u.LastLookup IS NULL AND u.LastWrite IS NULL
            THEN 'No user reads or writes since start' ELSE '' END AS Note
FROM sys.databases d
LEFT JOIN (
    SELECT database_id,
           MAX(last_user_seek)   AS LastSeek,
           MAX(last_user_scan)   AS LastScan,
           MAX(last_user_lookup) AS LastLookup,
           MAX(last_user_update) AS LastWrite
    FROM sys.dm_db_index_usage_stats
    GROUP BY database_id
) u ON u.database_id = d.database_id
LEFT JOIN (
    SELECT dbid, COUNT(*) AS Sessions
    FROM master.dbo.sysprocesses          -- works on 2005+; sys.dm_exec_sessions.database_id is 2012+
    WHERE spid > 50
    GROUP BY dbid
) s ON s.dbid = d.database_id
WHERE d.database_id > 4
ORDER BY CASE WHEN u.LastSeek IS NULL AND u.LastScan IS NULL AND u.LastLookup IS NULL AND u.LastWrite IS NULL
              THEN 0 ELSE 1 END,
         d.name;
