/* =====================================================================
   Get-DatabaseSpaceUsed.sql            SOURCE (OLD) SERVER - PRODUCTION
   ---------------------------------------------------------------------
   *** READ-ONLY. Makes no change to any database or setting. ***
   Uses a temporary table in tempdb and reads metadata only.

   Runs on SQL Server 2005 and later. Needs VIEW SERVER STATE (for
   DBCC SQLPERF) and access to each database (to read space used).

   Returns one row per user database:
     DataAllocatedGB  size of the data files (ROWS) as allocated on disk
     DataUsedGB       pages actually in use in those files (FILEPROPERTY SpaceUsed)
     LogAllocatedGB   size of the log files as allocated on disk
     LogUsedGB        log in use right now (DBCC SQLPERF(LOGSPACE)). This is a
                      point-in-time value: it falls after each log backup.
     Note             why a value is missing (offline, restoring, no access)

   Run by Update-InventorySpaceUsed.ps1, or on its own in SSMS.
   Verify: the DataAllocatedGB total should match the size of the .mdf/.ndf
   files in Windows Explorer. Rollback: nothing to roll back.
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @db sysname, @sql nvarchar(4000);

CREATE TABLE #space (DatabaseName sysname COLLATE DATABASE_DEFAULT, DataUsedPages bigint NULL, Note nvarchar(400) COLLATE DATABASE_DEFAULT NULL);
CREATE TABLE #log (DatabaseName sysname COLLATE DATABASE_DEFAULT, LogSizeMB float, LogUsedPct float, Status int);

INSERT #log EXEC ('DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS');

DECLARE dbs CURSOR LOCAL FAST_FORWARD FOR
    SELECT name FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL   -- user databases, no snapshots
      AND state_desc = 'ONLINE' AND user_access_desc = 'MULTI_USER';
OPEN dbs;
FETCH NEXT FROM dbs INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'USE ' + QUOTENAME(@db) + N'; SELECT DB_NAME(), SUM(CAST(FILEPROPERTY(name, ''SpaceUsed'') AS bigint)), NULL '
             + N'FROM sys.database_files WHERE type = 0;';
    BEGIN TRY
        INSERT #space (DatabaseName, DataUsedPages, Note) EXEC (@sql);
    END TRY
    BEGIN CATCH
        INSERT #space (DatabaseName, DataUsedPages, Note) VALUES (@db, NULL, N'Space used not read: ' + ERROR_MESSAGE());
    END CATCH
    FETCH NEXT FROM dbs INTO @db;
END
CLOSE dbs; DEALLOCATE dbs;

SELECT d.name COLLATE DATABASE_DEFAULT AS DatabaseName,
       CAST(SUM(CASE WHEN mf.type = 0 THEN CAST(mf.size AS bigint) ELSE 0 END) * 8 / 1048576.0 AS decimal(18,2)) AS DataAllocatedGB,
       CAST(MAX(s.DataUsedPages) * 8 / 1048576.0 AS decimal(18,2))                                                 AS DataUsedGB,
       CAST(SUM(CASE WHEN mf.type = 1 THEN CAST(mf.size AS bigint) ELSE 0 END) * 8 / 1048576.0 AS decimal(18,2)) AS LogAllocatedGB,
       CAST(MAX(l.LogSizeMB * l.LogUsedPct / 100.0) / 1024.0 AS decimal(18,2))                                     AS LogUsedGB,
       COALESCE(MAX(s.Note),
                CASE WHEN d.state_desc <> 'ONLINE' THEN N'Database is ' + d.state_desc COLLATE DATABASE_DEFAULT + N': space used not read.'
                     WHEN d.user_access_desc <> 'MULTI_USER' THEN N'Database is ' + d.user_access_desc COLLATE DATABASE_DEFAULT + N': space used not read.' END) AS Note
FROM sys.databases AS d
JOIN sys.master_files AS mf ON mf.database_id = d.database_id
LEFT JOIN #space AS s ON s.DatabaseName = d.name COLLATE DATABASE_DEFAULT
LEFT JOIN #log   AS l ON l.DatabaseName = d.name COLLATE DATABASE_DEFAULT
WHERE d.database_id > 4 AND d.source_database_id IS NULL
GROUP BY d.name, d.state_desc, d.user_access_desc
ORDER BY d.name;

DROP TABLE #space;
DROP TABLE #log;
