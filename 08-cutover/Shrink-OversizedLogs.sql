/* =====================================================================
   Shrink oversized transaction log files - run ON EACH SOURCE SERVER
   Compatible with SQL Server 2005+ (no DECLARE-with-init, no CONCAT).

   1. Run with @Execute = 0 (default): prints the plan and the commands.
   2. Review the plan, then set @Execute = 1 and run again.

   Target size per log file = the largest of:
     - @MinTargetMB
     - @TargetPctOfData % of the database's data size
     - 125% of the log space currently in use
   Files already within 10% of target, or smaller than @MinLogMB, are skipped.

   FULL / BULK_LOGGED databases: a log can only shrink past the point of
   the last log backup. Run this right AFTER a scheduled log backup.
   Do NOT take ad-hoc log backups to make it shrink - an out-of-band log
   backup breaks the log chain your backup product relies on.

   Only log files are touched. Data files are never shrunk.
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @Execute          bit;  SET @Execute          = 0;     -- 0 = plan only, 1 = run
DECLARE @TargetPctOfData  int;  SET @TargetPctOfData  = 25;    -- target log size as % of data size
DECLARE @MinTargetMB      int;  SET @MinTargetMB      = 1024;  -- never shrink below this
DECLARE @MinLogMB         int;  SET @MinLogMB         = 2048;  -- ignore logs smaller than this
DECLARE @FixPercentGrowth bit;  SET @FixPercentGrowth = 1;     -- switch %-growth logs to fixed MB growth
DECLARE @LogGrowthMB      int;  SET @LogGrowthMB      = 512;   -- fixed growth increment to set

/* ---------- current log usage ---------- */
IF OBJECT_ID('tempdb..#logspace') IS NOT NULL DROP TABLE #logspace;
CREATE TABLE #logspace (DatabaseName sysname, LogSizeMB float, LogUsedPct float, Status int);
INSERT #logspace EXEC ('DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS');

/* ---------- build the plan ---------- */
IF OBJECT_ID('tempdb..#plan') IS NOT NULL DROP TABLE #plan;

SELECT d.name                                   AS DatabaseName,
       d.recovery_model_desc                    AS RecoveryModel,
       d.log_reuse_wait_desc                    AS LogReuseWait,
       lf.file_id                               AS LogFileID,
       lf.name                                  AS LogLogicalName,
       lf.size / 128                            AS LogMB,
       lf.is_percent_growth                     AS IsPercentGrowth,
       CASE WHEN lf.is_percent_growth = 1
            THEN CAST(lf.growth AS varchar(10)) + '%'
            ELSE CAST(lf.growth / 128 AS varchar(10)) + ' MB' END AS CurrentGrowth,
       df.DataMB,
       CAST(ISNULL(ls.LogSizeMB * ls.LogUsedPct / 100.0, 0) AS int) AS LogUsedMB,
       CAST(NULL AS int)           AS TargetMB,
       CAST(NULL AS varchar(200))  AS Action,
       CAST(NULL AS int)           AS LogMBAfter
INTO #plan
FROM sys.databases d
JOIN sys.master_files lf
  ON lf.database_id = d.database_id AND lf.type = 1
JOIN (SELECT database_id, SUM(size) / 128 AS DataMB
      FROM sys.master_files WHERE type = 0
      GROUP BY database_id) df
  ON df.database_id = d.database_id
LEFT JOIN #logspace ls
  ON ls.DatabaseName COLLATE DATABASE_DEFAULT = d.name COLLATE DATABASE_DEFAULT
WHERE d.database_id > 4                 -- skip system databases
  AND d.state_desc = 'ONLINE'
  AND d.is_read_only = 0
  AND d.source_database_id IS NULL;     -- skip database snapshots

-- Target = max(@MinTargetMB, data * pct, used * 1.25)
UPDATE #plan
SET TargetMB = CASE WHEN DataMB * @TargetPctOfData / 100 > @MinTargetMB
                    THEN DataMB * @TargetPctOfData / 100 ELSE @MinTargetMB END;

UPDATE #plan
SET TargetMB = LogUsedMB * 5 / 4
WHERE LogUsedMB * 5 / 4 > TargetMB;

UPDATE #plan
SET Action = CASE
    WHEN LogMB < @MinLogMB                    THEN 'SKIP: log below minimum size'
    WHEN LogMB <= TargetMB * 1.1              THEN 'SKIP: already at or near target'
    WHEN LogReuseWait IN ('ACTIVE_TRANSACTION', 'REPLICATION', 'DATABASE_MIRRORING',
                          'ACTIVE_BACKUP_OR_RESTORE', 'AVAILABILITY_REPLICA',
                          'DATABASE_SNAPSHOT_CREATION', 'LOG_SCAN')
                                              THEN 'SKIP: log in use (' + LogReuseWait + ')'
    WHEN RecoveryModel <> 'SIMPLE' AND LogReuseWait = 'LOG_BACKUP'
                                              THEN 'SHRINK (limited until after next scheduled log backup)'
    ELSE 'SHRINK' END;

/* ---------- execute ---------- */
IF OBJECT_ID('tempdb..#shrinkout') IS NOT NULL DROP TABLE #shrinkout;
CREATE TABLE #shrinkout (DbId int, FileId int, CurrentSize int, MinimumSize int, UsedPages int, EstimatedPages int);

DECLARE @db sysname, @rm nvarchar(60), @fileid int, @lname sysname,
        @target int, @pct bit, @sql nvarchar(4000), @growsql nvarchar(4000);

DECLARE c CURSOR LOCAL FAST_FORWARD FOR
    SELECT DatabaseName, RecoveryModel, LogFileID, LogLogicalName, TargetMB, IsPercentGrowth
    FROM #plan
    WHERE Action LIKE 'SHRINK%'
    ORDER BY DatabaseName, LogFileID;

OPEN c;
FETCH NEXT FROM c INTO @db, @rm, @fileid, @lname, @target, @pct;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'USE ' + QUOTENAME(@db) + N'; '
             + CASE WHEN @rm = N'SIMPLE' THEN N'CHECKPOINT; ' ELSE N'' END
             + N'DBCC SHRINKFILE (' + CAST(@fileid AS nvarchar(10)) + N', '
             + CAST(@target AS nvarchar(20)) + N') WITH NO_INFOMSGS;';

    SET @growsql = NULL;
    IF @FixPercentGrowth = 1 AND @pct = 1
        SET @growsql = N'ALTER DATABASE ' + QUOTENAME(@db) + N' MODIFY FILE (NAME = N'''
                     + REPLACE(@lname, N'''', N'''''') + N''', FILEGROWTH = '
                     + CAST(@LogGrowthMB AS nvarchar(10)) + N'MB);';

    PRINT @sql;
    IF @growsql IS NOT NULL PRINT @growsql;

    IF @Execute = 1
    BEGIN
        BEGIN TRY
            EXEC (@sql);  -- not INSERT...EXEC: that wraps DBCC SHRINKFILE in a transaction (error 3023 style failure)
            IF @growsql IS NOT NULL EXEC (@growsql);
        END TRY
        BEGIN CATCH
            UPDATE #plan SET Action = 'ERROR: ' + LEFT(ERROR_MESSAGE(), 180)
            WHERE DatabaseName = @db AND LogFileID = @fileid;
            PRINT '  ERROR: ' + ERROR_MESSAGE();
        END CATCH
    END

    FETCH NEXT FROM c INTO @db, @rm, @fileid, @lname, @target, @pct;
END
CLOSE c;
DEALLOCATE c;

/* ---------- results ---------- */
UPDATE p
SET LogMBAfter = mf.size / 128
FROM #plan p
JOIN sys.master_files mf
  ON mf.database_id = DB_ID(p.DatabaseName) AND mf.file_id = p.LogFileID;

SELECT @@SERVERNAME AS ServerName,
       DatabaseName, RecoveryModel, LogReuseWait, LogLogicalName,
       DataMB, LogMB, LogUsedMB, TargetMB,
       CASE WHEN @Execute = 1 THEN LogMBAfter END AS LogMBAfter,
       CurrentGrowth, Action
FROM #plan
ORDER BY CASE WHEN Action LIKE 'SHRINK%' OR Action LIKE 'ERROR%' THEN 0 ELSE 1 END,
         LogMB DESC;
