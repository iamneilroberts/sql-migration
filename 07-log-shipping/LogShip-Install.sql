/* =====================================================================
   LogShip-Install.sql                                  DESTINATION ONLY
   ---------------------------------------------------------------------
   Run on the NEW (destination) server, in the DBA database.
   It never connects to, or changes, the source server. It only reads
   the source's Ola Hallengren backup files from the backup share.

   Safe to re-run: tables are created or upgraded in place, procedures
   use CREATE OR ALTER, and the Agent job is created only if missing.

   Requires: SQL Server 2022 or 2025, a DBA database, and the Engine
   service account able to read the backup share.

   Behaviour found in the OLDSQL01 rehearsal and handled here:
     - Source files can sit anywhere (OLDSQL01 keeps them in the drive roots),
       so every restore MOVEs each file to the instance default data and
       log paths.
     - A restored database is owned by the login that restored it, and
       TRUSTWORTHY is off. LogShipCutover sets the owner (sa by default)
       and reports TRUSTWORTHY, so it can be turned on where the source had it.
     - Empty log backups (FirstLSN = LastLSN) are common. They are skipped
       and logged once as SKIPPED, which is not a fault.

   After installing, everything is done through one procedure.

     -- FIRST RUN on a server: name the source once. With no database list
     -- this SYNCs every user database the source takes log backups of.
     EXEC DBA.dbo.LogShipConfigure @SourceServer = N'OLDSQL01',
          @BackupRoot = N'\\BACKUP01\backup', @Execute = 0;   -- preview
     EXEC DBA.dbo.LogShipConfigure @SourceServer = N'OLDSQL01',
          @BackupRoot = N'\\BACKUP01\backup';

     -- AFTER THAT, no parameters: picks up any database not yet configured
     EXEC DBA.dbo.LogShipConfigure;

     -- log-shipped databases only (leave SIMPLE ones out of this sync)
     EXEC DBA.dbo.LogShipConfigure @IncludeSimple = 0;

     -- force how a named database is kept in step
     EXEC DBA.dbo.LogShipConfigure @Databases = N'StagingDB', @Method = 'FULL';

     -- cutover (see dbo.LogShipCutover below): check, then recover
     EXEC DBA.dbo.LogShipCutover @Databases = N'SalesDB,HRDB', @TailAfter = '2027-02-14 18:00';

     -- sync everything except some (remembered for later syncs)
     EXEC DBA.dbo.LogShipConfigure @Exclude = N'DatabaseA,DatabaseB';

     -- status only
     EXEC DBA.dbo.LogShipConfigure @Action = 'STATUS';

     -- add named databases only
     EXEC DBA.dbo.LogShipConfigure @Databases = N'SalesDB,HRDB';

     -- stop shipping one database (leaves it in RESTORING, and excludes it
     -- from later syncs until it is added again by name)
     EXEC DBA.dbo.LogShipConfigure @Action = 'REMOVE', @Databases = N'HRDB';

     -- stop shipping and drop the restoring copy
     EXEC DBA.dbo.LogShipConfigure @Action = 'REMOVE', @Databases = N'HRDB',
          @DropDatabase = 1;

     -- pause / resume
     EXEC DBA.dbo.LogShipConfigure @Action = 'DISABLE', @Databases = N'SalesDB';
     EXEC DBA.dbo.LogShipConfigure @Action = 'ENABLE',  @Databases = N'SalesDB';

   A SYNC finds databases by listing the source's folders on the share.
   Each database is kept in step one of two ways (sync_method):
     LOG  - its LOG folder holds a backup from the last @RecentDays days:
            log backups are restored as they appear (log shipping).
     FULL - no recent log backups (SIMPLE recovery) but a recent FULL:
            each newer FULL is restored WITH NORECOVERY, REPLACE over the
            restoring copy, then the newest DIFF built on it, if any.
   Retired databases (nothing recent in either folder) are skipped. Pass
   @IncludeSimple = 0 to ship LOG databases only, or @Method to force one.
   System databases and DBA are never shipped. An existing online database
   is never overwritten, and REPLACE is only ever used on a RESTORING copy.

   Assumptions (see the notes delivered with this script):
     - backup files are named ..._yyyymmdd_hhmmss.bak / .trn, one file per
       backup (Ola Hallengren defaults, not striped)
     - folders are <BackupRoot>\<SourceServer>\<Database>\FULL, \DIFF and \LOG
     - source and destination clocks are in the same time zone
   ===================================================================== */
IF DB_ID(N'DBA') IS NULL
BEGIN
    RAISERROR('There is no DBA database on this server. Create it first (CREATE DATABASE DBA;). Nothing was changed.', 16, 1);
    SET NOEXEC ON;     -- skip everything below
END
GO
USE DBA;
GO
SET NOCOUNT ON;
GO

/* ---------------------------------------------------------------------
   Tables
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.LogShipConfig', N'U') IS NULL
    CREATE TABLE dbo.LogShipConfig (
        database_name sysname       NOT NULL CONSTRAINT PK_LogShipConfig PRIMARY KEY,
        source_server sysname       NOT NULL,
        log_dir       nvarchar(400) NOT NULL,
        is_enabled    bit           NOT NULL CONSTRAINT DF_LogShipConfig_enabled DEFAULT (1));
GO
IF COL_LENGTH(N'dbo.LogShipConfig', N'full_dir') IS NULL
    ALTER TABLE dbo.LogShipConfig ADD full_dir nvarchar(400) NULL;
IF COL_LENGTH(N'dbo.LogShipConfig', N'seeded_at') IS NULL
    ALTER TABLE dbo.LogShipConfig ADD seeded_at datetime2(0) NULL;
IF COL_LENGTH(N'dbo.LogShipConfig', N'added_at') IS NULL
    ALTER TABLE dbo.LogShipConfig ADD added_at datetime2(0) NOT NULL
        CONSTRAINT DF_LogShipConfig_added DEFAULT (SYSDATETIME());
IF COL_LENGTH(N'dbo.LogShipConfig', N'sync_method') IS NULL
    ALTER TABLE dbo.LogShipConfig ADD sync_method varchar(4) NOT NULL
        CONSTRAINT DF_LogShipConfig_method DEFAULT ('LOG')
        CONSTRAINT CK_LogShipConfig_method CHECK (sync_method IN ('LOG', 'FULL'));
IF COL_LENGTH(N'dbo.LogShipConfig', N'diff_dir') IS NULL
    ALTER TABLE dbo.LogShipConfig ADD diff_dir nvarchar(400) NULL;
GO
/* Backfill rows created by an earlier version of these objects */
UPDATE dbo.LogShipConfig
SET full_dir = LEFT(log_dir, LEN(log_dir) - 3) + N'FULL'
WHERE full_dir IS NULL AND log_dir LIKE N'%\LOG';

UPDATE dbo.LogShipConfig
SET diff_dir = LEFT(log_dir, LEN(log_dir) - 3) + N'DIFF'
WHERE diff_dir IS NULL AND log_dir LIKE N'%\LOG';

UPDATE c
SET seeded_at = ISNULL((SELECT MAX(rh.restore_date)
                        FROM msdb.dbo.restorehistory rh
                        WHERE rh.destination_database_name COLLATE DATABASE_DEFAULT = c.database_name
                          AND rh.restore_type = 'D'), SYSDATETIME())
FROM dbo.LogShipConfig c
WHERE c.seeded_at IS NULL;
GO

IF OBJECT_ID(N'dbo.LogShipLog', N'U') IS NULL
    CREATE TABLE dbo.LogShipLog (
        log_id             bigint IDENTITY CONSTRAINT PK_LogShipLog PRIMARY KEY,
        run_time           datetime2(0)   NOT NULL CONSTRAINT DF_LogShipLog_run DEFAULT (SYSDATETIME()),
        database_name      sysname        NOT NULL,
        file_name          nvarchar(512)  NULL,
        action             varchar(10)    NOT NULL,  -- RESTORED, SKIPPED, GAP, ERROR, CLEARED
        first_lsn          numeric(25,0)  NULL,
        last_lsn           numeric(25,0)  NULL,
        backup_finish_date datetime       NULL,
        duration_ms        int            NULL,
        message            nvarchar(2000) NULL);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID(N'dbo.LogShipLog') AND name = N'IX_LogShipLog_db')
    CREATE INDEX IX_LogShipLog_db ON dbo.LogShipLog (database_name, log_id)
        INCLUDE (action, file_name, backup_finish_date, run_time);
GO

/* Snapshot of the last status calculation. The restore job refreshes it on
   every run, so a dashboard needs only SELECT on this one table. It holds no
   history, so it is simply rebuilt on install. */
DROP TABLE IF EXISTS dbo.LogShipStatusCurrent;
CREATE TABLE dbo.LogShipStatusCurrent (
    captured_at           datetime2(0)   NOT NULL,
    database_name         sysname        NOT NULL CONSTRAINT PK_LogShipStatusCurrent PRIMARY KEY,
    sync_method           varchar(4)     NULL,       -- LOG = log shipping, FULL = nightly full (+ diff)
    is_enabled            bit            NOT NULL,
    source_server         sysname        NOT NULL,
    db_state              nvarchar(60)   NULL,
    health                varchar(20)    NOT NULL,
    health_detail         nvarchar(400)  NULL,
    seeded_at             datetime2(0)   NULL,
    last_applied_backup   datetime       NULL,   -- finish time of the newest source backup reflected here
    data_age_min          int            NULL,   -- now minus last_applied_backup
    newest_source_backup  datetime       NULL,   -- newest backup file on the share (log, or full/diff for FULL)
    pending_files         int            NULL,   -- backup files on the share not yet applied
    oldest_pending_backup datetime       NULL,
    last_restored_file    nvarchar(512)  NULL,
    last_run_time         datetime2(0)   NULL,
    last_action           varchar(10)    NULL,
    last_message          nvarchar(2000) NULL,
    job_enabled           bit            NULL,
    job_last_outcome      varchar(20)    NULL,
    job_last_run          datetime       NULL);
GO

/* The source this server ships from. Stored on the first SYNC or ADD so later
   calls need no parameters. */
IF OBJECT_ID(N'dbo.LogShipSettings', N'U') IS NULL
    CREATE TABLE dbo.LogShipSettings (
        id            tinyint       NOT NULL CONSTRAINT PK_LogShipSettings PRIMARY KEY
                                    CONSTRAINT CK_LogShipSettings_one CHECK (id = 1),
        source_server sysname       NOT NULL,
        backup_root   nvarchar(260) NOT NULL,
        updated_at    datetime2(0)  NOT NULL CONSTRAINT DF_LogShipSettings_upd DEFAULT (SYSDATETIME()));

/* Databases a SYNC must leave alone: removed ones, and any passed in @Exclude. */
IF OBJECT_ID(N'dbo.LogShipExclude', N'U') IS NULL
    CREATE TABLE dbo.LogShipExclude (
        database_name sysname       NOT NULL CONSTRAINT PK_LogShipExclude PRIMARY KEY,
        reason        nvarchar(200) NULL,
        excluded_at   datetime2(0)  NOT NULL CONSTRAINT DF_LogShipExclude_at DEFAULT (SYSDATETIME()));
GO

/* ---------------------------------------------------------------------
   dbo.LogShipStatus : one row per configured database
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.LogShipStatus
    @Database           sysname     = NULL,
    @LateMinutes        int         = 120,   -- a file has sat unapplied on the share this long
    @SourceStaleMinutes int         = 420,   -- the source has produced no log backup for this long
    @FullStaleMinutes   int         = 1560,  -- FULL method: no new full or diff for this long (26 h)
    @Persist            bit         = 0,     -- 1 = also refresh dbo.LogShipStatusCurrent
    @Quiet              bit         = 0,     -- 1 = return no result set
    @Label              varchar(20) = NULL   -- shown in the first column (BEFORE / AFTER ...)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @pat nvarchar(200) =
        N'%[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].trn';
    DECLARE @patBak nvarchar(200) =
        N'%[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].bak';
    DECLARE @now datetime = GETDATE();
    DECLARE @db sysname, @dir nvarchar(400), @lastTs char(15),
            @method varchar(4), @fullDir nvarchar(400), @diffDir nvarchar(400), @fullTs char(15);
    DECLARE @jobEnabled bit, @jobOutcome varchar(20), @jobRun datetime;

    CREATE TABLE #s (
        database_name         sysname COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,
        sync_method           varchar(4) NOT NULL,
        is_enabled            bit NOT NULL,
        source_server         sysname COLLATE DATABASE_DEFAULT NOT NULL,
        log_dir               nvarchar(400) NOT NULL,
        full_dir              nvarchar(400) NULL,
        diff_dir              nvarchar(400) NULL,
        seeded_at             datetime2(0) NULL,
        db_state              nvarchar(60) NULL,
        last_applied_backup   datetime NULL,
        last_ts               char(15) NULL,
        last_restored_file    nvarchar(512) NULL,
        dir_ok                bit NOT NULL DEFAULT (0),
        newest_source_backup  datetime NULL,
        pending_files         int NULL,
        oldest_pending_backup datetime NULL,
        last_run_time         datetime2(0) NULL,
        last_action           varchar(10) NULL,
        last_message          nvarchar(2000) NULL,
        health                varchar(20) NULL,
        health_detail         nvarchar(400) NULL);
    CREATE TABLE #sdir (subdirectory nvarchar(512), depth int, isfile int);
    CREATE TABLE #sbak (kind char(4), ts char(15), dt datetime);

    INSERT #s (database_name, sync_method, is_enabled, source_server, log_dir, full_dir, diff_dir,
               seeded_at, db_state)
    SELECT c.database_name, c.sync_method, c.is_enabled, c.source_server, c.log_dir, c.full_dir, c.diff_dir,
           c.seeded_at, d.state_desc
    FROM dbo.LogShipConfig c
    LEFT JOIN sys.databases d ON d.name COLLATE DATABASE_DEFAULT = c.database_name
    WHERE @Database IS NULL OR c.database_name = @Database;

    /* Position according to this procedure's own log (includes skipped empty backups) */
    UPDATE s
    SET last_applied_backup = x.fin, last_ts = x.ts
    FROM #s s
    CROSS APPLY (SELECT MAX(l.backup_finish_date) AS fin,
                        MAX(LEFT(RIGHT(l.file_name, 19), 15)) AS ts
                 FROM dbo.LogShipLog l
                 WHERE l.database_name = s.database_name
                   AND l.action IN ('RESTORED', 'SKIPPED')
                   AND l.run_time >= ISNULL(s.seeded_at, '19000101')) x;

    /* Position according to msdb (the last backup actually restored) */
    UPDATE s
    SET last_restored_file  = m.physical_device_name,
        last_applied_backup = CASE WHEN s.last_applied_backup IS NULL
                                     OR m.backup_finish_date > s.last_applied_backup
                                   THEN m.backup_finish_date ELSE s.last_applied_backup END,
        last_ts = ISNULL(s.last_ts,
                         CONVERT(char(8), m.backup_start_date, 112) + '_'
                         + REPLACE(CONVERT(char(8), m.backup_start_date, 108), ':', ''))
    FROM #s s
    CROSS APPLY (SELECT TOP (1) bmf.physical_device_name, bs.backup_start_date, bs.backup_finish_date
                 FROM msdb.dbo.restorehistory rh
                 JOIN msdb.dbo.backupset bs ON bs.backup_set_id = rh.backup_set_id
                 JOIN msdb.dbo.backupmediafamily bmf ON bmf.media_set_id = bs.media_set_id
                 WHERE rh.destination_database_name COLLATE DATABASE_DEFAULT = s.database_name
                 ORDER BY rh.restore_history_id DESC) m;

    /* What is waiting on the share */
    DECLARE sc CURSOR LOCAL STATIC FOR
        SELECT database_name, log_dir, last_ts, sync_method, full_dir, diff_dir FROM #s;
    OPEN sc;
    FETCH NEXT FROM sc INTO @db, @dir, @lastTs, @method, @fullDir, @diffDir;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @method = 'FULL'
        BEGIN
            /* Waiting = fulls newer than what is restored, plus diffs newer than both
               that and the newest full (an older diff cannot apply to a newer full). */
            TRUNCATE TABLE #sbak;
            TRUNCATE TABLE #sdir;
            INSERT #sdir EXEC master.sys.xp_dirtree @fullDir, 1, 1;
            INSERT #sbak (kind, ts) SELECT 'FULL', LEFT(RIGHT(subdirectory, 19), 15)
            FROM #sdir WHERE isfile = 1 AND subdirectory LIKE @patBak;
            IF @diffDir IS NOT NULL
            BEGIN
                TRUNCATE TABLE #sdir;
                INSERT #sdir EXEC master.sys.xp_dirtree @diffDir, 1, 1;
                INSERT #sbak (kind, ts) SELECT 'DIFF', LEFT(RIGHT(subdirectory, 19), 15)
                FROM #sdir WHERE isfile = 1 AND subdirectory LIKE @patBak;
            END
            UPDATE #sbak SET dt = TRY_CONVERT(datetime, LEFT(ts, 8) + ' ' + SUBSTRING(ts, 10, 2) + ':'
                                                       + SUBSTRING(ts, 12, 2) + ':' + SUBSTRING(ts, 14, 2));
            SELECT @fullTs = MAX(ts) FROM #sbak WHERE kind = 'FULL';

            UPDATE s
            SET dir_ok = CASE WHEN @fullTs IS NOT NULL THEN 1 ELSE 0 END,
                newest_source_backup  = f.newest,
                pending_files         = ISNULL(f.pending, 0),
                oldest_pending_backup = f.oldest_pending
            FROM #s s
            CROSS APPLY (
                SELECT MAX(b.dt) AS newest,
                       SUM(CASE WHEN b.pend = 1 THEN 1 ELSE 0 END) AS pending,
                       MIN(CASE WHEN b.pend = 1 THEN b.dt END) AS oldest_pending
                FROM (SELECT dt,
                             CASE WHEN kind = 'FULL' AND ts > ISNULL(@lastTs, '') THEN 1
                                  WHEN kind = 'DIFF' AND ts > ISNULL(@lastTs, '')
                                                     AND ts > ISNULL(@fullTs, '') THEN 1
                                  ELSE 0 END AS pend
                      FROM #sbak) b) f
            WHERE s.database_name = @db;
        END
        ELSE
        BEGIN
        TRUNCATE TABLE #sdir;
        INSERT #sdir EXEC master.sys.xp_dirtree @dir, 1, 1;

        UPDATE s
        SET dir_ok = CASE WHEN EXISTS (SELECT 1 FROM #sdir) THEN 1 ELSE 0 END,
            newest_source_backup  = f.newest,
            pending_files         = ISNULL(f.pending, 0),
            oldest_pending_backup = f.oldest_pending
        FROM #s s
        CROSS APPLY (
            SELECT MAX(t.dt) AS newest,
                   SUM(CASE WHEN t.ts > ISNULL(@lastTs, '') THEN 1 ELSE 0 END) AS pending,
                   MIN(CASE WHEN t.ts > ISNULL(@lastTs, '') THEN t.dt END) AS oldest_pending
            FROM (SELECT LEFT(RIGHT(subdirectory, 19), 15) AS ts,
                         TRY_CONVERT(datetime,
                             LEFT(RIGHT(subdirectory, 19), 8) + ' '
                             + SUBSTRING(RIGHT(subdirectory, 19), 10, 2) + ':'
                             + SUBSTRING(RIGHT(subdirectory, 19), 12, 2) + ':'
                             + SUBSTRING(RIGHT(subdirectory, 19), 14, 2)) AS dt
                  FROM #sdir
                  WHERE isfile = 1 AND subdirectory LIKE @pat) t) f
        WHERE s.database_name = @db;
        END

        FETCH NEXT FROM sc INTO @db, @dir, @lastTs, @method, @fullDir, @diffDir;
    END
    CLOSE sc; DEALLOCATE sc;

    /* Latest log entry */
    UPDATE s
    SET last_run_time = l.run_time, last_action = l.action, last_message = l.message
    FROM #s s
    CROSS APPLY (SELECT TOP (1) l.run_time, l.action, l.message
                 FROM dbo.LogShipLog l
                 WHERE l.database_name = s.database_name
                   AND l.run_time >= ISNULL(s.seeded_at, '19000101')
                 ORDER BY l.log_id DESC) l;

    /* Health, worst condition first */
    UPDATE #s
    SET health = CASE
            WHEN db_state IS NULL            THEN 'MISSING'
            WHEN db_state = N'ONLINE'        THEN 'RECOVERED'
            WHEN db_state <> N'RESTORING'    THEN 'NOT RESTORING'
            WHEN is_enabled = 0              THEN 'DISABLED'
            WHEN last_action = 'GAP'         THEN 'BROKEN'
            WHEN last_action = 'ERROR'       THEN 'ERROR'
            WHEN dir_ok = 0                  THEN 'NO ACCESS'
            WHEN oldest_pending_backup < DATEADD(MINUTE, -@LateMinutes, @now)       THEN 'LATE'
            WHEN newest_source_backup  < DATEADD(MINUTE, -CASE sync_method WHEN 'FULL' THEN @FullStaleMinutes
                                                                ELSE @SourceStaleMinutes END, @now) THEN 'SOURCE STALE'
            ELSE 'OK' END,
        health_detail = CASE
            WHEN db_state IS NULL            THEN N'Database does not exist on this server.'
            WHEN db_state = N'ONLINE'        THEN N'Database is online here. It has been recovered and no longer accepts logs.'
            WHEN db_state <> N'RESTORING'    THEN N'Database state is ' + db_state + N'.'
            WHEN is_enabled = 0              THEN N'Log shipping is paused for this database.'
            WHEN last_action = 'GAP'         THEN N'Log chain gap. The database must be reseeded.'
            WHEN last_action = 'ERROR'       THEN LEFT(ISNULL(last_message, N'Last run failed.'), 400)
            WHEN dir_ok = 0                  THEN CASE sync_method WHEN 'FULL'
                                                  THEN N'FULL folder has no backups or the Engine account cannot read it.'
                                                  ELSE N'Log folder is empty or the Engine account cannot read it.' END
            WHEN oldest_pending_backup < DATEADD(MINUTE, -@LateMinutes, @now)
                 THEN CONCAT(pending_files, CASE sync_method WHEN 'FULL' THEN N' full/diff backup(s)'
                                                 ELSE N' log file(s)' END,
                             N' waiting, the oldest from ', CONVERT(varchar(16), oldest_pending_backup, 120), N'.')
            WHEN newest_source_backup < DATEADD(MINUTE, -CASE sync_method WHEN 'FULL' THEN @FullStaleMinutes
                                                              ELSE @SourceStaleMinutes END, @now)
                 THEN CONCAT(CASE sync_method WHEN 'FULL' THEN N'No new full or differential backup on the share since '
                                  ELSE N'No new log backup on the share since ' END,
                             CONVERT(varchar(16), newest_source_backup, 120), N'.')
            ELSE NULL END;

    SELECT @jobEnabled = j.enabled,
           @jobOutcome = CASE js.last_run_outcome WHEN 0 THEN 'Failed' WHEN 1 THEN 'Succeeded'
                              WHEN 3 THEN 'Canceled' ELSE 'Unknown' END,
           @jobRun = CASE WHEN js.last_run_date > 0
                          THEN msdb.dbo.agent_datetime(js.last_run_date, js.last_run_time) END
    FROM msdb.dbo.sysjobs j
    LEFT JOIN msdb.dbo.sysjobservers js ON js.job_id = j.job_id
    WHERE j.name = N'DBA - LogShip Restore';

    IF @Persist = 1
    BEGIN
        DELETE dbo.LogShipStatusCurrent
        WHERE @Database IS NULL OR database_name = @Database
           OR database_name NOT IN (SELECT database_name FROM dbo.LogShipConfig);

        INSERT dbo.LogShipStatusCurrent
               (captured_at, database_name, sync_method, is_enabled, source_server, db_state, health, health_detail,
                seeded_at, last_applied_backup, data_age_min, newest_source_backup, pending_files,
                oldest_pending_backup, last_restored_file, last_run_time, last_action, last_message,
                job_enabled, job_last_outcome, job_last_run)
        SELECT SYSDATETIME(), database_name, sync_method, is_enabled, source_server, db_state, health, health_detail,
               seeded_at, last_applied_backup, DATEDIFF(MINUTE, last_applied_backup, @now),
               newest_source_backup, pending_files, oldest_pending_backup, last_restored_file,
               last_run_time, last_action, last_message, @jobEnabled, @jobOutcome, @jobRun
        FROM #s;
    END

    IF @Quiet = 0
        SELECT ISNULL(@Label, 'CURRENT') AS snapshot,
               database_name, sync_method, health, health_detail, db_state, is_enabled, source_server,
               last_applied_backup,
               DATEDIFF(MINUTE, last_applied_backup, @now) AS data_age_min,
               newest_source_backup, pending_files, oldest_pending_backup,
               last_run_time, last_action, last_message, last_restored_file, seeded_at, log_dir,
               @jobEnabled AS job_enabled, @jobOutcome AS job_last_outcome, @jobRun AS job_last_run
        FROM #s
        ORDER BY database_name;
END
GO

/* ---------------------------------------------------------------------
   dbo.LogShipRestore : brings every enabled database up to date, WITH NORECOVERY
     LOG  method: applies waiting log backups in LSN order.
     FULL method: restores a newer FULL (REPLACE over the RESTORING copy),
                  then the newest DIFF whose base is that full, if there is one.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.LogShipRestore
    @Database sysname = NULL,   -- NULL = every enabled database
    @MaxFiles int     = 500,
    @Execute  bit     = 1       -- 0 = read headers and return the plan; restores and logs nothing
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @pat nvarchar(200) =
        N'%[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].trn';
    DECLARE @patBak nvarchar(200) =
        N'%[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].bak';
    DECLARE @method varchar(4), @fullDir nvarchar(400), @diffDir nvarchar(400),
            @baseCkpt numeric(25,0), @baseStart datetime, @baseTs char(15),
            @ckpt numeric(25,0), @dbBackupLsn numeric(25,0), @moves nvarchar(max), @kind varchar(4),
            @newestId int;
    DECLARE @dataPath nvarchar(260) = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(260)),
            @logPath  nvarchar(260) = CAST(SERVERPROPERTY('InstanceDefaultLogPath')  AS nvarchar(260));
    DECLARE @db sysname, @dir nvarchar(400), @seeded datetime2(0),
            @startTs char(15), @posDate datetime, @cur numeric(25,0),
            @file nvarchar(512), @path nvarchar(1000), @sql nvarchar(max),
            @first numeric(25,0), @last numeric(25,0), @fin datetime,
            @btype smallint, @hdrDb nvarchar(128), @t0 datetime2(3),
            @id int, @maxId int, @hdrOk bit, @hdrErr nvarchar(2000),
            @gap bit, @problems int = 0, @msg nvarchar(2000);

    DECLARE @plan TABLE (seq int IDENTITY PRIMARY KEY, database_name sysname, file_name nvarchar(512) NULL,
                         action varchar(10), first_lsn numeric(25,0) NULL, last_lsn numeric(25,0) NULL,
                         backup_finish_date datetime NULL, message nvarchar(2000) NULL);

    CREATE TABLE #dir  (subdirectory nvarchar(512), depth int, isfile int);
    CREATE TABLE #cand (id int IDENTITY PRIMARY KEY, name nvarchar(512), ts char(15));
    CREATE TABLE #rfl (
        LogicalName nvarchar(128), PhysicalName nvarchar(260), Type char(1),
        FileGroupName nvarchar(128), Size numeric(20,0), MaxSize numeric(20,0),
        FileId bigint, CreateLSN numeric(25,0), DropLSN numeric(25,0),
        UniqueId uniqueidentifier, ReadOnlyLSN numeric(25,0), ReadWriteLSN numeric(25,0),
        BackupSizeInBytes bigint, SourceBlockSize int, FileGroupId int,
        LogGroupGUID uniqueidentifier, DifferentialBaseLSN numeric(25,0),
        DifferentialBaseGUID uniqueidentifier, IsReadOnly bit, IsPresent bit,
        TDEThumbprint varbinary(32), SnapshotUrl nvarchar(360));

    /* RESTORE HEADERONLY result. Only the columns used here are strongly typed;
       the rest are nvarchar so the insert does not depend on exact types.
       56 columns through SQL Server 2019, 59 from SQL Server 2022. */
    CREATE TABLE #hdr (
        BackupName nvarchar(4000), BackupDescription nvarchar(4000), BackupType smallint,
        ExpirationDate nvarchar(4000), Compressed nvarchar(4000), Position nvarchar(4000),
        DeviceType nvarchar(4000), UserName nvarchar(4000), ServerName nvarchar(4000),
        DatabaseName nvarchar(128), DatabaseVersion nvarchar(4000),
        DatabaseCreationDate nvarchar(4000), BackupSize nvarchar(4000),
        FirstLSN numeric(25,0), LastLSN numeric(25,0), CheckpointLSN numeric(25,0),
        DatabaseBackupLSN numeric(25,0), BackupStartDate datetime, BackupFinishDate datetime,
        SortOrder nvarchar(4000), CodePage nvarchar(4000), UnicodeLocaleId nvarchar(4000),
        UnicodeComparisonStyle nvarchar(4000), CompatibilityLevel nvarchar(4000),
        SoftwareVendorId nvarchar(4000), SoftwareVersionMajor nvarchar(4000),
        SoftwareVersionMinor nvarchar(4000), SoftwareVersionBuild nvarchar(4000),
        MachineName nvarchar(4000), Flags nvarchar(4000), BindingID nvarchar(4000),
        RecoveryForkID nvarchar(4000), Collation nvarchar(4000), FamilyGUID nvarchar(4000),
        HasBulkLoggedData nvarchar(4000), IsSnapshot nvarchar(4000), IsReadOnly nvarchar(4000),
        IsSingleUser nvarchar(4000), HasBackupChecksums nvarchar(4000), IsDamaged nvarchar(4000),
        BeginsLogChain nvarchar(4000), HasIncompleteMetaData nvarchar(4000),
        IsForceOffline nvarchar(4000), IsCopyOnly nvarchar(4000),
        FirstRecoveryForkID nvarchar(4000), ForkPointLSN nvarchar(4000),
        RecoveryModel nvarchar(4000), DifferentialBaseLSN nvarchar(4000),
        DifferentialBaseGUID nvarchar(4000), BackupTypeDescription nvarchar(4000),
        BackupSetGUID nvarchar(4000), CompressedBackupSize nvarchar(4000),
        Containment nvarchar(4000), KeyAlgorithm nvarchar(4000),
        EncryptorThumbprint nvarchar(4000), EncryptorType nvarchar(4000));
    IF CAST(SERVERPROPERTY('ProductMajorVersion') AS int) >= 16
        ALTER TABLE #hdr ADD LastValidRestoreTime nvarchar(4000), TimeZone nvarchar(4000),
                             CompressionAlgorithm nvarchar(4000);

    DECLARE c CURSOR LOCAL STATIC FOR
        SELECT database_name, log_dir, seeded_at, sync_method, full_dir, diff_dir
        FROM dbo.LogShipConfig
        WHERE is_enabled = 1 AND (@Database IS NULL OR database_name = @Database)
        ORDER BY database_name;
    OPEN c;
    FETCH NEXT FROM c INTO @db, @dir, @seeded, @method, @fullDir, @diffDir;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @file = NULL; SET @gap = 0;
        BEGIN TRY
            IF NOT EXISTS (SELECT 1 FROM sys.databases
                           WHERE name = @db AND state_desc = N'RESTORING')
                RAISERROR('Database is missing or not in RESTORING state.', 16, 1);

            /* LSN position = the last backup restored into this database (msdb) */
            SELECT @cur = NULL, @posDate = NULL;
            SELECT TOP (1) @cur = bs.last_lsn, @posDate = bs.backup_start_date
            FROM msdb.dbo.restorehistory rh
            JOIN msdb.dbo.backupset bs ON bs.backup_set_id = rh.backup_set_id
            WHERE rh.destination_database_name = @db
            ORDER BY rh.restore_history_id DESC;

            IF @cur IS NULL
                RAISERROR('No restore history in msdb for this database.', 16, 1);

            /* File position = the newest file already handled since seeding. With none
               yet, look back one day and let the header LSNs decide what is covered. */
            SET @startTs = NULL;
            SELECT @startTs = MAX(LEFT(RIGHT(l.file_name, 19), 15))
            FROM dbo.LogShipLog l
            WHERE l.database_name = @db
              AND l.action IN ('RESTORED', 'SKIPPED')
              AND l.run_time >= ISNULL(@seeded, '19000101');

            IF @method = 'FULL'
            BEGIN
                /* ---------------- FULL method (SIMPLE recovery sources) ---------------- */
                /* The full the current copy is built on */
                SELECT @baseCkpt = NULL, @baseStart = NULL;
                SELECT TOP (1) @baseCkpt = bs.checkpoint_lsn, @baseStart = bs.backup_start_date
                FROM msdb.dbo.restorehistory rh
                JOIN msdb.dbo.backupset bs ON bs.backup_set_id = rh.backup_set_id
                WHERE rh.destination_database_name = @db AND rh.restore_type = 'D'
                ORDER BY rh.restore_history_id DESC;
                IF @baseCkpt IS NULL
                    RAISERROR('No full restore in msdb for this database.', 16, 1);

                SET @baseTs = CONVERT(char(8), @baseStart, 112) + '_'
                            + REPLACE(CONVERT(char(8), @baseStart, 108), ':', '');
                IF @startTs IS NULL OR @startTs < @baseTs SET @startTs = @baseTs;
                IF @fullDir IS NULL RAISERROR('No FULL folder is configured for this database.', 16, 1);

                /* 1. A newer full: newest first, the first one that reads and qualifies wins */
                TRUNCATE TABLE #dir;
                TRUNCATE TABLE #cand;
                INSERT #dir EXEC master.sys.xp_dirtree @fullDir, 1, 1;
                IF NOT EXISTS (SELECT 1 FROM #dir)
                    RAISERROR('FULL folder is empty or not accessible.', 16, 1);

                INSERT #cand (name, ts)
                SELECT subdirectory, LEFT(RIGHT(subdirectory, 19), 15)
                FROM #dir
                WHERE isfile = 1 AND subdirectory LIKE @patBak
                  AND LEFT(RIGHT(subdirectory, 19), 15) > @startTs
                ORDER BY LEFT(RIGHT(subdirectory, 19), 15) DESC, subdirectory DESC;

                SELECT @newestId = MIN(id) FROM #cand;
                SET @id = 0;
                WHILE 1 = 1
                BEGIN
                    SELECT TOP (1) @id = id, @file = name FROM #cand WHERE id > @id ORDER BY id;
                    IF @@ROWCOUNT = 0 BREAK;

                    SET @path = @fullDir + N'\' + @file;
                    SET @hdrOk = 1;
                    BEGIN TRY
                        TRUNCATE TABLE #hdr;
                        SET @sql = N'RESTORE HEADERONLY FROM DISK = N''' + REPLACE(@path, N'''', N'''''') + N'''';
                        INSERT #hdr EXEC (@sql);
                    END TRY
                    BEGIN CATCH
                        SET @hdrOk = 0;
                        SET @hdrErr = CONCAT(N'Cannot read backup header. Error ', ERROR_NUMBER(), N': ', ERROR_MESSAGE());
                    END CATCH

                    IF @hdrOk = 0
                    BEGIN
                        /* The newest full may still be being written: try the one before it now,
                           and this one on the next run. */
                        IF @Execute = 0
                            INSERT @plan (database_name, file_name, action, message)
                            VALUES (@db, @file, 'WAIT', @hdrErr);
                        IF @id = @newestId CONTINUE;
                        RAISERROR('%s', 16, 1, @hdrErr);
                    END

                    SELECT TOP (1) @btype = BackupType, @hdrDb = DatabaseName, @first = FirstLSN,
                           @last = LastLSN, @fin = BackupFinishDate, @ckpt = CheckpointLSN
                    FROM #hdr;

                    IF @btype <> 1 OR @hdrDb <> @db
                        RAISERROR('File in the FULL folder is not a full backup of this database.', 16, 1);

                    IF @ckpt <= @baseCkpt
                    BEGIN
                        /* Not newer than what is already here: older fulls are not either */
                        IF @Execute = 1
                            INSERT dbo.LogShipLog (database_name, file_name, action, first_lsn, last_lsn,
                                                   backup_finish_date, message)
                            VALUES (@db, @file, 'SKIPPED', @first, @last, @fin,
                                    N'Full backup is not newer than the one already restored.');
                        BREAK;
                    END

                    /* Restore over the RESTORING copy, keeping its current file locations. A file
                       the copy does not have yet goes to the default data or log folder. */
                    TRUNCATE TABLE #rfl;
                    SET @sql = N'RESTORE FILELISTONLY FROM DISK = N''' + REPLACE(@path, N'''', N'''''') + N'''';
                    INSERT #rfl EXEC (@sql);
                    SELECT @moves = STRING_AGG(CAST(
                               N'MOVE N''' + REPLACE(f.LogicalName, N'''', N'''''') + N''' TO N'''
                               + REPLACE(COALESCE(mf.physical_name,
                                     CASE WHEN f.Type = 'L' THEN @logPath ELSE @dataPath END
                                     + CASE WHEN f.Type IN ('D', 'L')
                                            THEN RIGHT(f.PhysicalName, CHARINDEX(N'\', REVERSE(f.PhysicalName)) - 1)
                                            ELSE f.LogicalName END),
                                 N'''', N'''''')
                               + N'''' AS nvarchar(max)), N', ')
                    FROM #rfl f
                    LEFT JOIN sys.master_files mf
                           ON mf.database_id = DB_ID(@db)
                          AND mf.name COLLATE DATABASE_DEFAULT = f.LogicalName COLLATE DATABASE_DEFAULT;

                    IF @Execute = 1
                    BEGIN
                        /* Guard: REPLACE is only ever used on a RESTORING copy */
                        IF NOT EXISTS (SELECT 1 FROM sys.databases WHERE name = @db AND state_desc = N'RESTORING')
                            RAISERROR('Database is no longer in RESTORING state. Full restore refused.', 16, 1);
                        SET @sql = N'RESTORE DATABASE ' + QUOTENAME(@db) + N' FROM DISK = N'''
                                 + REPLACE(@path, N'''', N'''''') + N''' WITH NORECOVERY, REPLACE, STATS = 10, ' + @moves;
                        SET @t0 = SYSDATETIME();
                        EXEC (@sql);
                        INSERT dbo.LogShipLog (database_name, file_name, action, first_lsn, last_lsn,
                                               backup_finish_date, duration_ms, message)
                        VALUES (@db, @file, 'RESTORED', @first, @last, @fin,
                                DATEDIFF(MILLISECOND, @t0, SYSDATETIME()), N'Full backup, WITH NORECOVERY, REPLACE.');
                    END
                    ELSE
                        INSERT @plan (database_name, file_name, action, first_lsn, last_lsn, backup_finish_date, message)
                        VALUES (@db, @file, 'RESTORE', @first, @last, @fin, N'Full backup, WITH NORECOVERY, REPLACE.');

                    SET @baseCkpt = @ckpt; SET @cur = @last; SET @startTs = LEFT(RIGHT(@file, 19), 15);
                    BREAK;
                END

                /* 2. The newest differential built on that full, if one is newer than the copy */
                IF @diffDir IS NOT NULL
                BEGIN
                    TRUNCATE TABLE #dir;
                    TRUNCATE TABLE #cand;
                    INSERT #dir EXEC master.sys.xp_dirtree @diffDir, 1, 1;   -- an empty or missing folder is normal
                    INSERT #cand (name, ts)
                    SELECT subdirectory, LEFT(RIGHT(subdirectory, 19), 15)
                    FROM #dir
                    WHERE isfile = 1 AND subdirectory LIKE @patBak
                      AND LEFT(RIGHT(subdirectory, 19), 15) > @startTs
                    ORDER BY LEFT(RIGHT(subdirectory, 19), 15) DESC, subdirectory DESC;

                    SELECT @newestId = MIN(id) FROM #cand;
                    SET @id = 0;
                    WHILE 1 = 1
                    BEGIN
                        SELECT TOP (1) @id = id, @file = name FROM #cand WHERE id > @id ORDER BY id;
                        IF @@ROWCOUNT = 0 BREAK;

                        SET @path = @diffDir + N'\' + @file;
                        SET @hdrOk = 1;
                        BEGIN TRY
                            TRUNCATE TABLE #hdr;
                            SET @sql = N'RESTORE HEADERONLY FROM DISK = N''' + REPLACE(@path, N'''', N'''''') + N'''';
                            INSERT #hdr EXEC (@sql);
                        END TRY
                        BEGIN CATCH
                            SET @hdrOk = 0;
                            SET @hdrErr = CONCAT(N'Cannot read backup header. Error ', ERROR_NUMBER(), N': ', ERROR_MESSAGE());
                        END CATCH
                        IF @hdrOk = 0
                        BEGIN
                            IF @Execute = 0
                                INSERT @plan (database_name, file_name, action, message) VALUES (@db, @file, 'WAIT', @hdrErr);
                            IF @id = @newestId CONTINUE;
                            RAISERROR('%s', 16, 1, @hdrErr);
                        END

                        SELECT TOP (1) @btype = BackupType, @hdrDb = DatabaseName, @first = FirstLSN,
                               @last = LastLSN, @fin = BackupFinishDate, @dbBackupLsn = DatabaseBackupLSN
                        FROM #hdr;

                        IF @btype <> 5 OR @hdrDb <> @db
                            RAISERROR('File in the DIFF folder is not a differential backup of this database.', 16, 1);

                        /* A differential's DatabaseBackupLSN is the CheckpointLSN of its base full */
                        IF @dbBackupLsn <> @baseCkpt
                        BEGIN
                            IF @Execute = 0
                                INSERT @plan (database_name, file_name, action, first_lsn, last_lsn, backup_finish_date, message)
                                VALUES (@db, @file, 'SKIP', @first, @last, @fin,
                                        N'Built on a different full backup. It applies after that full is restored.');
                            CONTINUE;
                        END

                        IF @last <= @cur BREAK;   -- the copy already includes it

                        IF @Execute = 1
                        BEGIN
                            SET @sql = N'RESTORE DATABASE ' + QUOTENAME(@db) + N' FROM DISK = N'''
                                     + REPLACE(@path, N'''', N'''''') + N''' WITH NORECOVERY, STATS = 10';
                            SET @t0 = SYSDATETIME();
                            EXEC (@sql);
                            INSERT dbo.LogShipLog (database_name, file_name, action, first_lsn, last_lsn,
                                                   backup_finish_date, duration_ms, message)
                            VALUES (@db, @file, 'RESTORED', @first, @last, @fin,
                                    DATEDIFF(MILLISECOND, @t0, SYSDATETIME()), N'Differential backup, WITH NORECOVERY.');
                        END
                        ELSE
                            INSERT @plan (database_name, file_name, action, first_lsn, last_lsn, backup_finish_date, message)
                            VALUES (@db, @file, 'RESTORE', @first, @last, @fin, N'Differential backup, WITH NORECOVERY.');
                        SET @cur = @last;
                        BREAK;   -- only the newest applicable differential is needed
                    END
                END
            END
            ELSE
            BEGIN
            /* ---------------- LOG method ---------------- */

            IF @startTs IS NULL
                SET @startTs = CONVERT(char(8), DATEADD(DAY, -1, @posDate), 112) + '_'
                             + REPLACE(CONVERT(char(8), DATEADD(DAY, -1, @posDate), 108), ':', '');

            TRUNCATE TABLE #dir;
            TRUNCATE TABLE #cand;
            INSERT #dir EXEC master.sys.xp_dirtree @dir, 1, 1;
            IF NOT EXISTS (SELECT 1 FROM #dir)
                RAISERROR('Log folder is empty or not accessible.', 16, 1);

            INSERT #cand (name, ts)
            SELECT TOP (@MaxFiles) subdirectory, LEFT(RIGHT(subdirectory, 19), 15)
            FROM #dir
            WHERE isfile = 1
              AND subdirectory LIKE @pat
              AND LEFT(RIGHT(subdirectory, 19), 15) > @startTs
            ORDER BY LEFT(RIGHT(subdirectory, 19), 15), subdirectory;

            SELECT @maxId = MAX(id) FROM #cand;
            SET @id = 0;

            WHILE 1 = 1
            BEGIN
                SELECT TOP (1) @id = id, @file = name FROM #cand WHERE id > @id ORDER BY id;
                IF @@ROWCOUNT = 0 BREAK;

                SET @path = @dir + N'\' + @file;
                SET @hdrOk = 1;
                BEGIN TRY
                    TRUNCATE TABLE #hdr;
                    SET @sql = N'RESTORE HEADERONLY FROM DISK = N'''
                             + REPLACE(@path, N'''', N'''''') + N'''';
                    INSERT #hdr EXEC (@sql);
                END TRY
                BEGIN CATCH
                    SET @hdrOk = 0;
                    SET @hdrErr = CONCAT(N'Cannot read backup header. Error ', ERROR_NUMBER(),
                                         N': ', ERROR_MESSAGE());
                END CATCH

                IF @hdrOk = 0
                BEGIN
                    /* The newest file may still be being written. Leave it for the next
                       run. An unreadable file with newer files behind it is a real error. */
                    IF @id = @maxId
                    BEGIN
                        IF @Execute = 0
                            INSERT @plan (database_name, file_name, action, message)
                            VALUES (@db, @file, 'WAIT', @hdrErr);
                        BREAK;
                    END
                    RAISERROR('%s', 16, 1, @hdrErr);
                END

                SELECT TOP (1) @btype = BackupType, @hdrDb = DatabaseName,
                       @first = FirstLSN, @last = LastLSN, @fin = BackupFinishDate
                FROM #hdr;

                IF @btype <> 2 OR @hdrDb <> @db
                    RAISERROR('File is not a log backup of this database.', 16, 1);

                IF @last <= @cur
                BEGIN
                    IF @Execute = 1
                        INSERT dbo.LogShipLog (database_name, file_name, action, first_lsn,
                                               last_lsn, backup_finish_date, message)
                        VALUES (@db, @file, 'SKIPPED', @first, @last, @fin,
                                N'Ends at or before the current restore position.');
                    ELSE
                        INSERT @plan (database_name, file_name, action, first_lsn, last_lsn,
                                      backup_finish_date, message)
                        VALUES (@db, @file, 'SKIP', @first, @last, @fin,
                                N'Ends at or before the current restore position.');
                END
                ELSE IF @first > @cur
                BEGIN
                    SET @msg = CONCAT(N'Chain gap. Database is at LSN ', @cur,
                                      N' but this file starts later.');
                    IF @Execute = 1
                        INSERT dbo.LogShipLog (database_name, file_name, action, first_lsn,
                                               last_lsn, backup_finish_date, message)
                        VALUES (@db, @file, 'GAP', @first, @last, @fin, @msg);
                    ELSE
                        INSERT @plan (database_name, file_name, action, first_lsn, last_lsn,
                                      backup_finish_date, message)
                        VALUES (@db, @file, 'GAP', @first, @last, @fin, @msg);
                    SET @gap = 1;
                    SET @problems += 1;
                    BREAK;
                END
                ELSE
                BEGIN
                    IF @Execute = 1
                    BEGIN
                        /* Checksums are verified by default when the backup has them. */
                        SET @sql = N'RESTORE LOG ' + QUOTENAME(@db) + N' FROM DISK = N'''
                                 + REPLACE(@path, N'''', N'''''') + N''' WITH NORECOVERY';
                        SET @t0 = SYSDATETIME();
                        EXEC (@sql);
                        INSERT dbo.LogShipLog (database_name, file_name, action, first_lsn,
                                               last_lsn, backup_finish_date, duration_ms)
                        VALUES (@db, @file, 'RESTORED', @first, @last, @fin,
                                DATEDIFF(MILLISECOND, @t0, SYSDATETIME()));
                    END
                    ELSE
                        INSERT @plan (database_name, file_name, action, first_lsn, last_lsn,
                                      backup_finish_date)
                        VALUES (@db, @file, 'RESTORE', @first, @last, @fin);
                    SET @cur = @last;
                END
            END
            END   -- LOG method

            /* A clean pass clears an earlier ERROR or GAP that is still the latest entry */
            IF @Execute = 1 AND @gap = 0
               AND (SELECT TOP (1) l.action FROM dbo.LogShipLog l
                    WHERE l.database_name = @db ORDER BY l.log_id DESC) IN ('ERROR', 'GAP')
                INSERT dbo.LogShipLog (database_name, action, message)
                VALUES (@db, 'CLEARED', N'Run completed with no problem.');
        END TRY
        BEGIN CATCH
            SET @msg = CONCAT(N'Error ', ERROR_NUMBER(), N': ', ERROR_MESSAGE());
            IF @Execute = 1
                INSERT dbo.LogShipLog (database_name, file_name, action, message)
                VALUES (@db, @file, 'ERROR', @msg);
            ELSE
                INSERT @plan (database_name, file_name, action, message)
                VALUES (@db, @file, 'ERROR', @msg);
            SET @problems += 1;
        END CATCH

        FETCH NEXT FROM c INTO @db, @dir, @seeded, @method, @fullDir, @diffDir;
    END
    CLOSE c; DEALLOCATE c;

    IF @Execute = 0
    BEGIN
        SELECT database_name, file_name, action AS planned_action, first_lsn, last_lsn,
               backup_finish_date, message
        FROM @plan ORDER BY seq;
        RETURN;
    END

    DELETE dbo.LogShipLog WHERE run_time < DATEADD(DAY, -90, SYSDATETIME());

    BEGIN TRY
        EXEC dbo.LogShipStatus @Persist = 1, @Quiet = 1;
    END TRY
    BEGIN CATCH
        SET @msg = CONCAT(N'Status refresh failed. Error ', ERROR_NUMBER(), N': ', ERROR_MESSAGE());
        RAISERROR('%s', 10, 1, @msg) WITH NOWAIT;
    END CATCH

    IF @problems > 0
        RAISERROR('LogShipRestore: %d database(s) reported a problem. See DBA.dbo.LogShipLog.',
                  16, 1, @problems);
END
GO

/* ---------------------------------------------------------------------
   dbo.LogShipConfigure : sync / add / remove / pause databases, with a
   BEFORE and AFTER status so every run shows what it changed.

   With no parameters it SYNCs: every user database the source is taking
   log backups of is seeded and shipped, unless it is already configured
   or has been excluded.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.LogShipConfigure
    @Action       varchar(10)   = 'SYNC',    -- SYNC | STATUS | ADD | REMOVE | ENABLE | DISABLE
    @Databases    nvarchar(max) = NULL,      -- comma-separated list (giving one with SYNC means ADD)
    @SourceServer sysname       = NULL,      -- folder name under the backup root (SERVER or SERVER$INSTANCE)
    @BackupRoot   nvarchar(260) = NULL,      -- e.g. \\BACKUP01\backup
    @Exclude      nvarchar(max) = NULL,      -- SYNC: comma-separated databases to leave out, remembered
    @RecentDays   int           = 3,         -- SYNC: a database needs a backup this recent to qualify
    @IncludeSimple bit          = 1,         -- SYNC: also take databases with recent FULLs but no log backups
    @Method       varchar(4)    = 'AUTO',    -- ADD: AUTO (LOG if recent log backups, else FULL) | LOG | FULL
    @Seed         bit           = 1,         -- ADD: restore the newest FULL if the database is not here
    @DropDatabase bit           = 0,         -- REMOVE: also drop the copy, only if it is in RESTORING
    @HeadroomMB   bigint        = 2048,      -- free space that must remain after seeding
    @Execute      bit           = 1          -- 0 = report what would happen, change nothing
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @patFull nvarchar(200) =
        N'%[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].bak';
    DECLARE @patLog nvarchar(200) =
        N'%[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].trn';
    DECLARE @db sysname, @folder nvarchar(400), @state nvarchar(60),
            @srcDir nvarchar(400), @logDir nvarchar(400), @fullDir nvarchar(400),
            @file nvarchar(512), @path nvarchar(1000), @sql nvarchar(max), @moves nvarchar(max),
            @cmd nvarchar(max), @needData bigint, @needLog bigint, @freeData bigint, @freeLog bigint,
            @pendData bigint = 0, @pendLog bigint = 0, @err nvarchar(2000),
            @doneData bigint = 0, @doneLog bigint = 0, @unmetData bigint = 0, @unmetLog bigint = 0,
            @sizeData bigint, @sizeLog bigint, @volData nvarchar(512), @volLog nvarchar(512),
            @hdrName nvarchar(128), @btype smallint, @newestTs char(15), @cutTs char(15),
            @isSync bit = 0, @already int = 0,
            @diffDir nvarchar(400), @dbMethod varchar(4), @newestFullTs char(15);
    DECLARE @dataPath nvarchar(260) = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(260)),
            @logPath  nvarchar(260) = CAST(SERVERPROPERTY('InstanceDefaultLogPath')  AS nvarchar(260));
    DECLARE @list TABLE (name sysname PRIMARY KEY, folder nvarchar(400) NOT NULL, method varchar(4) NULL);
    DECLARE @folders TABLE (folder nvarchar(400) PRIMARY KEY);
    DECLARE @excl TABLE (name sysname PRIMARY KEY);
    DECLARE @result TABLE (seq int IDENTITY PRIMARY KEY, database_name sysname NULL,
                           result varchar(20), detail nvarchar(max));

    SET @Action = UPPER(LTRIM(RTRIM(ISNULL(@Action, 'SYNC'))));
    SET @Method = UPPER(LTRIM(RTRIM(ISNULL(@Method, 'AUTO'))));
    IF @Method NOT IN ('AUTO', 'LOG', 'FULL')
    BEGIN
        RAISERROR('@Method must be AUTO, LOG or FULL.', 16, 1);
        RETURN;
    END
    IF @Action NOT IN ('SYNC', 'STATUS', 'ADD', 'REMOVE', 'ENABLE', 'DISABLE')
    BEGIN
        RAISERROR('@Action must be SYNC, STATUS, ADD, REMOVE, ENABLE or DISABLE.', 16, 1);
        RETURN;
    END

    IF @Action = 'STATUS'
    BEGIN
        EXEC dbo.LogShipStatus @Label = 'CURRENT';
        RETURN;
    END

    /* A list of names with the default action means "add these" */
    IF @Action = 'SYNC' AND NULLIF(LTRIM(RTRIM(@Databases)), N'') IS NOT NULL SET @Action = 'ADD';

    IF @Action <> 'SYNC'
    BEGIN
        INSERT @list (name, folder)
        SELECT DISTINCT LTRIM(RTRIM(value)), LTRIM(RTRIM(value))
        FROM STRING_SPLIT(ISNULL(@Databases, N''), N',')
        WHERE LTRIM(RTRIM(value)) <> N'';

        IF NOT EXISTS (SELECT 1 FROM @list)
        BEGIN
            RAISERROR('@Databases is required for this action.', 16, 1);
            RETURN;
        END
    END

    IF @Action IN ('SYNC', 'ADD')
    BEGIN
        /* Source and root: parameters, else what this server has stored, else what
           its existing configuration implies */
        IF @SourceServer IS NULL SELECT @SourceServer = source_server FROM dbo.LogShipSettings;
        IF @BackupRoot   IS NULL SELECT @BackupRoot   = backup_root   FROM dbo.LogShipSettings;
        IF @SourceServer IS NULL
            SELECT TOP (1) @SourceServer = source_server FROM dbo.LogShipConfig ORDER BY added_at;
        IF @BackupRoot IS NULL
            SELECT TOP (1) @BackupRoot =
                   LEFT(log_dir, LEN(log_dir) - LEN(N'\' + source_server + N'\' + database_name + N'\LOG'))
            FROM dbo.LogShipConfig
            WHERE log_dir LIKE N'%\' + source_server + N'\' + database_name + N'\LOG'
            ORDER BY added_at;

        IF @SourceServer IS NULL OR @BackupRoot IS NULL
        BEGIN
            RAISERROR('This server has no source stored yet. Run once with @SourceServer and @BackupRoot.', 16, 1);
            RETURN;
        END
        IF RIGHT(@BackupRoot, 1) = N'\' SET @BackupRoot = LEFT(@BackupRoot, LEN(@BackupRoot) - 1);
        SET @srcDir = @BackupRoot + N'\' + @SourceServer;

        IF @Execute = 1
        BEGIN
            UPDATE dbo.LogShipSettings
            SET source_server = @SourceServer, backup_root = @BackupRoot, updated_at = SYSDATETIME();
            IF @@ROWCOUNT = 0
                INSERT dbo.LogShipSettings (id, source_server, backup_root) VALUES (1, @SourceServer, @BackupRoot);
        END
    END

    /* Exclusions: the stored ones plus any passed now (remembered unless this is a dry run) */
    INSERT @excl (name) SELECT database_name FROM dbo.LogShipExclude;
    INSERT @excl (name)
    SELECT DISTINCT LTRIM(RTRIM(value))
    FROM STRING_SPLIT(ISNULL(@Exclude, N''), N',')
    WHERE LTRIM(RTRIM(value)) <> N''
      AND LTRIM(RTRIM(value)) NOT IN (SELECT name FROM @excl);
    IF @Execute = 1
        INSERT dbo.LogShipExclude (database_name, reason)
        SELECT e.name, N'Excluded by request'
        FROM @excl e
        WHERE NOT EXISTS (SELECT 1 FROM dbo.LogShipExclude x WHERE x.database_name = e.name);

    EXEC dbo.LogShipStatus @Label = 'BEFORE';

    CREATE TABLE #cdir (subdirectory nvarchar(512), depth int, isfile int);
    CREATE TABLE #cfl (
        LogicalName nvarchar(128), PhysicalName nvarchar(260), Type char(1),
        FileGroupName nvarchar(128), Size numeric(20,0), MaxSize numeric(20,0),
        FileId bigint, CreateLSN numeric(25,0), DropLSN numeric(25,0),
        UniqueId uniqueidentifier, ReadOnlyLSN numeric(25,0), ReadWriteLSN numeric(25,0),
        BackupSizeInBytes bigint, SourceBlockSize int, FileGroupId int,
        LogGroupGUID uniqueidentifier, DifferentialBaseLSN numeric(25,0),
        DifferentialBaseGUID uniqueidentifier, IsReadOnly bit, IsPresent bit,
        TDEThumbprint varbinary(32), SnapshotUrl nvarchar(360));
    /* RESTORE HEADERONLY: 56 columns through SQL Server 2019, 59 from 2022 */
    CREATE TABLE #chdr (
        c01 nvarchar(4000), c02 nvarchar(4000), BackupType smallint, c04 nvarchar(4000), c05 nvarchar(4000),
        c06 nvarchar(4000), c07 nvarchar(4000), c08 nvarchar(4000), c09 nvarchar(4000),
        DatabaseName nvarchar(128), c11 nvarchar(4000), c12 nvarchar(4000), c13 nvarchar(4000),
        c14 nvarchar(4000), c15 nvarchar(4000), c16 nvarchar(4000), c17 nvarchar(4000), c18 nvarchar(4000),
        c19 nvarchar(4000), c20 nvarchar(4000), c21 nvarchar(4000), c22 nvarchar(4000), c23 nvarchar(4000),
        c24 nvarchar(4000), c25 nvarchar(4000), c26 nvarchar(4000), c27 nvarchar(4000), c28 nvarchar(4000),
        c29 nvarchar(4000), c30 nvarchar(4000), c31 nvarchar(4000), c32 nvarchar(4000), c33 nvarchar(4000),
        c34 nvarchar(4000), c35 nvarchar(4000), c36 nvarchar(4000), c37 nvarchar(4000), c38 nvarchar(4000),
        c39 nvarchar(4000), c40 nvarchar(4000), c41 nvarchar(4000), c42 nvarchar(4000), c43 nvarchar(4000),
        c44 nvarchar(4000), c45 nvarchar(4000), c46 nvarchar(4000), c47 nvarchar(4000), c48 nvarchar(4000),
        c49 nvarchar(4000), c50 nvarchar(4000), c51 nvarchar(4000), c52 nvarchar(4000), c53 nvarchar(4000),
        c54 nvarchar(4000), c55 nvarchar(4000), c56 nvarchar(4000));
    IF CAST(SERVERPROPERTY('ProductMajorVersion') AS int) >= 16
        ALTER TABLE #chdr ADD c57 nvarchar(4000), c58 nvarchar(4000), c59 nvarchar(4000);

    /* ------------------------------------------------------------------
       SYNC: work out the list from the source's folders on the share.
       A database qualifies when it has a LOG folder with a recent backup.
       ------------------------------------------------------------------ */
    IF @Action = 'SYNC'
    BEGIN
        SET @isSync = 1;
        SET @cutTs = CONVERT(char(8), DATEADD(DAY, -@RecentDays, GETDATE()), 112) + '_'
                   + REPLACE(CONVERT(char(8), DATEADD(DAY, -@RecentDays, GETDATE()), 108), ':', '');

        INSERT #cdir EXEC master.sys.xp_dirtree @srcDir, 1, 1;
        INSERT @folders (folder) SELECT DISTINCT subdirectory FROM #cdir WHERE isfile = 0;

        IF NOT EXISTS (SELECT 1 FROM @folders)
            INSERT @result VALUES (NULL, 'FAILED', N'No database folders found under ' + @srcDir
                                   + N'. Check the path and that the Engine account can read it.');

        DECLARE fc CURSOR LOCAL STATIC FOR SELECT folder FROM @folders ORDER BY folder;
        OPEN fc;
        FETCH NEXT FROM fc INTO @folder;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @logDir = @srcDir + N'\' + @folder + N'\LOG';

            IF @folder IN (N'master', N'model', N'msdb', N'tempdb') OR @folder = DB_NAME()
                SET @already = @already;   -- system and DBA databases are never shipped: nothing to do
            ELSE IF EXISTS (SELECT 1 FROM dbo.LogShipConfig WHERE log_dir = @logDir)
                SET @already += 1;
            ELSE IF EXISTS (SELECT 1 FROM @excl WHERE name = @folder)
                INSERT @result VALUES (@folder, 'EXCLUDED', N'On the exclusion list. ADD it by name to bring it back.');
            ELSE
            BEGIN
                TRUNCATE TABLE #cdir;
                INSERT #cdir EXEC master.sys.xp_dirtree @logDir, 1, 1;
                SELECT @newestTs = MAX(LEFT(RIGHT(subdirectory, 19), 15))
                FROM #cdir WHERE isfile = 1 AND subdirectory LIKE @patLog;

                IF @newestTs >= @cutTs AND @Method IN ('AUTO', 'LOG')
                    INSERT @list (name, folder, method) VALUES (@folder, @folder, 'LOG');
                ELSE IF @IncludeSimple = 1 AND @Method IN ('AUTO', 'FULL')
                BEGIN
                    /* No recent log backups: SIMPLE recovery. Ship it by restoring each new full. */
                    TRUNCATE TABLE #cdir;
                    SET @fullDir = @srcDir + N'\' + @folder + N'\FULL';
                    INSERT #cdir EXEC master.sys.xp_dirtree @fullDir, 1, 1;
                    SELECT @newestFullTs = MAX(LEFT(RIGHT(subdirectory, 19), 15))
                    FROM #cdir WHERE isfile = 1 AND subdirectory LIKE @patFull;

                    IF @newestFullTs >= @cutTs
                        INSERT @list (name, folder, method) VALUES (@folder, @folder, 'FULL');
                    ELSE
                        INSERT @result VALUES (@folder, 'NOT ELIGIBLE',
                            CONCAT(N'No log or full backup in the last ', @RecentDays,
                                   N' day(s). Probably no longer backed up.'));
                END
                ELSE
                    INSERT @result VALUES (@folder, 'NOT ELIGIBLE',
                        CONCAT(N'No log backup in the last ', @RecentDays,
                               N' day(s), and SIMPLE databases were not requested.'));
            END

            FETCH NEXT FROM fc INTO @folder;
        END
        CLOSE fc; DEALLOCATE fc;

        IF NOT EXISTS (SELECT 1 FROM @list) AND EXISTS (SELECT 1 FROM @folders)
            INSERT @result VALUES (NULL, 'NOTHING TO ADD',
                CONCAT(@already, N' source database(s) already configured. No new eligible database found.'));

        SET @Action = 'ADD';
        SET @Seed = 1;
    END

    DECLARE lc CURSOR LOCAL STATIC FOR SELECT name, folder FROM @list ORDER BY name;
    OPEN lc;
    FETCH NEXT FROM lc INTO @db, @folder;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            /* ------------------------------ ADD ------------------------------ */
            IF @Action = 'ADD'
            BEGIN
                SET @logDir  = @srcDir + N'\' + @folder + N'\LOG';
                SET @fullDir = @srcDir + N'\' + @folder + N'\FULL';
                SET @diffDir = @srcDir + N'\' + @folder + N'\DIFF';

                /* How to keep it in step: given by SYNC, forced by @Method, or worked out
                   from whether the source is taking log backups of it */
                SET @dbMethod = (SELECT method FROM @list WHERE name = @db);
                IF @dbMethod IS NULL AND @Method IN ('LOG', 'FULL') SET @dbMethod = @Method;
                IF @dbMethod IS NULL
                BEGIN
                    SET @newestTs = NULL;
                    TRUNCATE TABLE #cdir;
                    INSERT #cdir EXEC master.sys.xp_dirtree @logDir, 1, 1;
                    SELECT @newestTs = MAX(LEFT(RIGHT(subdirectory, 19), 15))
                    FROM #cdir WHERE isfile = 1 AND subdirectory LIKE @patLog;
                    SET @dbMethod = CASE WHEN @newestTs >= CONVERT(char(8), DATEADD(DAY, -@RecentDays, GETDATE()), 112) + '_'
                                           + REPLACE(CONVERT(char(8), DATEADD(DAY, -@RecentDays, GETDATE()), 108), ':', '')
                                       THEN 'LOG' ELSE 'FULL' END;
                END

                /* Newest FULL, and the database name recorded inside it. Ola removes
                   some characters from folder names, so the header is the authority. */
                SELECT @file = NULL, @hdrName = NULL, @btype = NULL;
                TRUNCATE TABLE #cdir;
                INSERT #cdir EXEC master.sys.xp_dirtree @fullDir, 1, 1;
                SELECT TOP (1) @file = subdirectory
                FROM #cdir
                WHERE isfile = 1 AND subdirectory LIKE @patFull
                ORDER BY LEFT(RIGHT(subdirectory, 19), 15) DESC, subdirectory DESC;

                IF @file IS NOT NULL
                BEGIN
                    SET @path = @fullDir + N'\' + @file;
                    TRUNCATE TABLE #chdr;
                    SET @sql = N'RESTORE HEADERONLY FROM DISK = N'''
                             + REPLACE(@path, N'''', N'''''') + N'''';
                    INSERT #chdr EXEC (@sql);
                    SELECT TOP (1) @hdrName = DatabaseName, @btype = BackupType FROM #chdr;
                END

                IF @isSync = 1
                BEGIN
                    IF @hdrName IS NULL
                        RAISERROR('No FULL backup file found in %s.', 16, 1, @fullDir);
                    SET @db = @hdrName;
                END
                ELSE IF @Execute = 1
                    DELETE dbo.LogShipExclude WHERE database_name = @db;   -- asked for by name

                SET @state = (SELECT state_desc FROM sys.databases WHERE name = @db);

                IF @db IN (N'master', N'model', N'msdb', N'tempdb') OR @db = DB_NAME()
                    INSERT @result VALUES (@db, 'REFUSED', N'System and DBA databases are not eligible.');

                ELSE IF @isSync = 1 AND EXISTS (SELECT 1 FROM @excl WHERE name = @db)
                    INSERT @result VALUES (@db, 'EXCLUDED', N'On the exclusion list. ADD it by name to bring it back.');

                ELSE IF @state IS NULL AND @Seed = 0
                    INSERT @result VALUES (@db, 'SKIPPED',
                        N'Database does not exist here and @Seed = 0. Nothing was configured.');

                ELSE IF @state IS NULL
                BEGIN
                    /* Seed from the newest FULL */
                    IF @file IS NULL
                        RAISERROR('No FULL backup file found in %s (or the folder is not readable).',
                                  16, 1, @fullDir);
                    IF @btype <> 1 OR @hdrName <> @db
                    BEGIN
                        SET @err = CONCAT(N'The newest file ', @file, N' holds a backup of [', @hdrName,
                                          N'], not a full backup of [', @db, N'].');
                        RAISERROR('%s', 16, 1, @err);
                    END

                    TRUNCATE TABLE #cfl;
                    SET @sql = N'RESTORE FILELISTONLY FROM DISK = N'''
                             + REPLACE(@path, N'''', N'''''') + N'''';
                    INSERT #cfl EXEC (@sql);

                    SELECT @needData = ISNULL(SUM(CASE WHEN Type <> 'L' THEN CAST(Size / 1048576 AS bigint) END), 0),
                           @needLog  = ISNULL(SUM(CASE WHEN Type =  'L' THEN CAST(Size / 1048576 AS bigint) END), 0)
                    FROM #cfl;

                    SELECT @freeData = MIN(vs.available_bytes) / 1048576
                    FROM sys.master_files mf
                    CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs
                    WHERE @dataPath LIKE vs.volume_mount_point + N'%';
                    SELECT @freeLog = MIN(vs.available_bytes) / 1048576
                    FROM sys.master_files mf
                    CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs
                    WHERE @logPath LIKE vs.volume_mount_point + N'%';

                    IF @freeData IS NULL OR @freeLog IS NULL
                        RAISERROR('Could not read free space for the default data or log volume.', 16, 1);

                    /* In a dry run nothing is restored, so count the earlier databases too */
                    IF @needData + @pendData + @HeadroomMB > @freeData
                       OR @needLog + @pendLog + @HeadroomMB > @freeLog
                    BEGIN
                        SET @unmetData += @needData; SET @unmetLog += @needLog;
                        SET @err = CONCAT(N'Not enough space for ', @file, N'. Data needs ', @needData,
                                          N' MB (free ', @freeData - @pendData, N'), log needs ', @needLog,
                                          N' MB (free ', @freeLog - @pendLog, N'), headroom ', @HeadroomMB, N' MB.');
                        RAISERROR('%s', 16, 1, @err);
                    END

                    SELECT @moves = STRING_AGG(CAST(
                               N'MOVE N''' + REPLACE(LogicalName, N'''', N'''''') + N''' TO N'''
                               + REPLACE(CASE WHEN Type = 'L' THEN @logPath ELSE @dataPath END
                                         + CASE WHEN Type IN ('D', 'L')
                                                THEN RIGHT(PhysicalName, CHARINDEX(N'\', REVERSE(PhysicalName)) - 1)
                                                ELSE LogicalName END,
                                         N'''', N'''''')
                               + N'''' AS nvarchar(max)), N', ')
                    FROM #cfl;

                    SET @cmd = N'RESTORE DATABASE ' + QUOTENAME(@db) + N' FROM DISK = N'''
                             + REPLACE(@path, N'''', N'''''') + N''' WITH NORECOVERY, STATS = 10, ' + @moves;

                    IF @Execute = 1
                    BEGIN
                        EXEC (@cmd);

                        UPDATE dbo.LogShipConfig
                        SET source_server = @SourceServer, log_dir = @logDir, full_dir = @fullDir, diff_dir = @diffDir,
                            sync_method = @dbMethod, is_enabled = 1, seeded_at = SYSDATETIME()
                        WHERE database_name = @db;
                        IF @@ROWCOUNT = 0
                            INSERT dbo.LogShipConfig (database_name, source_server, log_dir, full_dir, diff_dir,
                                                      sync_method, seeded_at)
                            VALUES (@db, @SourceServer, @logDir, @fullDir, @diffDir, @dbMethod, SYSDATETIME());

                        SET @doneData += @needData; SET @doneLog += @needLog;
                        INSERT @result VALUES (@db, 'SEEDED', CONCAT(N'Restored ', @file, N' WITH NORECOVERY. Data ',
                                               @needData, N' MB, log ', @needLog, N' MB. Sync method ', @dbMethod, N'.'));
                    END
                    ELSE
                    BEGIN
                        SET @pendData += @needData; SET @pendLog += @needLog;
                        INSERT @result VALUES (@db, 'WOULD SEED', CONCAT(N'Sync method ', @dbMethod, N'. Data ', @needData,
                                               N' MB, log ', @needLog, N' MB. ', @cmd));
                    END
                END

                ELSE IF @state = N'RESTORING'
                BEGIN
                    IF EXISTS (SELECT 1 FROM dbo.LogShipConfig WHERE database_name = @db)
                    BEGIN
                        IF @Execute = 1
                            UPDATE dbo.LogShipConfig
                            SET source_server = @SourceServer, log_dir = @logDir, full_dir = @fullDir, diff_dir = @diffDir,
                                sync_method = @dbMethod, is_enabled = 1
                            WHERE database_name = @db;
                        INSERT @result VALUES (@db, 'ALREADY CONFIGURED',
                            CONCAT(N'Database is in RESTORING and already configured. Left as is (enabled, sync method ',
                                   @dbMethod, N').'));
                    END
                    ELSE
                    BEGIN
                        IF @Execute = 1
                            INSERT dbo.LogShipConfig (database_name, source_server, log_dir, full_dir, diff_dir,
                                                      sync_method, seeded_at)
                            VALUES (@db, @SourceServer, @logDir, @fullDir, @diffDir, @dbMethod, SYSDATETIME());
                        INSERT @result VALUES (@db, CASE WHEN @Execute = 1 THEN 'ADOPTED' ELSE 'WOULD ADOPT' END,
                            N'Database was already in RESTORING. Configured without reseeding.');
                    END
                END

                ELSE
                    INSERT @result VALUES (@db, 'REFUSED',
                        N'Database exists here in state ' + @state + N'. An existing database is never overwritten.');
            END

            /* ----------------------------- REMOVE ---------------------------- */
            ELSE IF @Action = 'REMOVE'
            BEGIN
                SET @state = (SELECT state_desc FROM sys.databases WHERE name = @db);

                IF EXISTS (SELECT 1 FROM dbo.LogShipConfig WHERE database_name = @db)
                BEGIN
                    IF @Execute = 1
                    BEGIN
                        DELETE dbo.LogShipConfig WHERE database_name = @db;
                        DELETE dbo.LogShipStatusCurrent WHERE database_name = @db;
                        IF NOT EXISTS (SELECT 1 FROM dbo.LogShipExclude WHERE database_name = @db)
                            INSERT dbo.LogShipExclude (database_name, reason) VALUES (@db, N'Removed');
                    END
                    INSERT @result VALUES (@db, CASE WHEN @Execute = 1 THEN 'REMOVED' ELSE 'WOULD REMOVE' END,
                        N'Configuration removed and the database excluded from future syncs. ADD it by name to bring it back.');
                END
                ELSE
                    INSERT @result VALUES (@db, 'NOT CONFIGURED', N'No log shipping configuration for this database.');

                IF @DropDatabase = 1
                BEGIN
                    IF @state = N'RESTORING'
                    BEGIN
                        IF @Execute = 1
                        BEGIN
                            SET @sql = N'DROP DATABASE ' + QUOTENAME(@db);
                            EXEC (@sql);
                        END
                        INSERT @result VALUES (@db, CASE WHEN @Execute = 1 THEN 'DROPPED' ELSE 'WOULD DROP' END,
                            N'The RESTORING copy and its files.');
                    END
                    ELSE IF @state IS NULL
                        INSERT @result VALUES (@db, 'NOTHING TO DROP', N'Database does not exist here.');
                    ELSE
                        INSERT @result VALUES (@db, 'DROP REFUSED',
                            N'Database is in state ' + @state + N'. Only a RESTORING copy is ever dropped.');
                END
            END

            /* ------------------------ ENABLE / DISABLE ----------------------- */
            ELSE
            BEGIN
                IF EXISTS (SELECT 1 FROM dbo.LogShipConfig WHERE database_name = @db)
                BEGIN
                    IF @Execute = 1
                        UPDATE dbo.LogShipConfig
                        SET is_enabled = CASE WHEN @Action = 'ENABLE' THEN 1 ELSE 0 END
                        WHERE database_name = @db;
                    INSERT @result VALUES (@db, CASE WHEN @Execute = 1 THEN @Action + 'D' ELSE 'WOULD ' + @Action END, NULL);
                END
                ELSE
                    INSERT @result VALUES (@db, 'NOT CONFIGURED', N'No log shipping configuration for this database.');
            END
        END TRY
        BEGIN CATCH
            INSERT @result VALUES (@db, 'FAILED', CONCAT(N'Error ', ERROR_NUMBER(), N': ', ERROR_MESSAGE()));
        END CATCH

        FETCH NEXT FROM lc INTO @db, @folder;
    END
    CLOSE lc; DEALLOCATE lc;

    SELECT CASE WHEN @Execute = 1 THEN 'CHANGES' ELSE 'DRY RUN' END AS run_mode,
           CASE WHEN @isSync = 1 THEN 'SYNC' ELSE @Action END AS action_requested,
           database_name, result, detail
    FROM @result ORDER BY seq;

    /* Space summary per drive for SYNC and ADD.
       still_to_restore_mb = everything not yet on this server: in a dry run that is
       every database that would be seeded plus those that do not fit; after a real
       run it is only those that did not fit.
       shortfall_mb = what must be added to the volume for all of it to fit. */
    IF @Action = 'ADD'
    BEGIN
        SELECT @freeData = MIN(vs.available_bytes) / 1048576, @sizeData = MIN(vs.total_bytes) / 1048576,
               @volData = MIN(vs.volume_mount_point)
        FROM sys.master_files mf
        CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs
        WHERE @dataPath LIKE vs.volume_mount_point + N'%';
        SELECT @freeLog = MIN(vs.available_bytes) / 1048576, @sizeLog = MIN(vs.total_bytes) / 1048576,
               @volLog = MIN(vs.volume_mount_point)
        FROM sys.master_files mf
        CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) vs
        WHERE @logPath LIKE vs.volume_mount_point + N'%';

        SELECT x.drive_use, x.volume, x.volume_size_mb, x.free_mb,
               x.restored_this_run_mb, x.still_to_restore_mb, @HeadroomMB AS headroom_mb,
               CASE WHEN x.still_to_restore_mb = 0 THEN 0
                    WHEN x.still_to_restore_mb + @HeadroomMB > x.free_mb
                    THEN x.still_to_restore_mb + @HeadroomMB - x.free_mb ELSE 0 END AS shortfall_mb,
               x.volume_size_mb
               + CASE WHEN x.still_to_restore_mb = 0 THEN 0
                      WHEN x.still_to_restore_mb + @HeadroomMB > x.free_mb
                      THEN x.still_to_restore_mb + @HeadroomMB - x.free_mb ELSE 0 END AS volume_size_needed_mb
        FROM (
            /* data and log on different volumes */
            SELECT 'Data' AS drive_use, @volData AS volume, @sizeData AS volume_size_mb, @freeData AS free_mb,
                   @doneData AS restored_this_run_mb, @pendData + @unmetData AS still_to_restore_mb
            WHERE ISNULL(@volData, N'') <> ISNULL(@volLog, N'')
            UNION ALL
            SELECT 'Log', @volLog, @sizeLog, @freeLog, @doneLog, @pendLog + @unmetLog
            WHERE ISNULL(@volData, N'') <> ISNULL(@volLog, N'')
            UNION ALL
            /* data and log share one volume */
            SELECT 'Data and log', @volData, @sizeData, @freeData, @doneData + @doneLog,
                   @pendData + @unmetData + @pendLog + @unmetLog
            WHERE ISNULL(@volData, N'') = ISNULL(@volLog, N'')
        ) x;
    END

    IF @Execute = 1
        EXEC dbo.LogShipStatus @Persist = 1, @Label = 'AFTER';
    ELSE
        EXEC dbo.LogShipStatus @Label = 'AFTER (unchanged)';
END
GO

/* ---------------------------------------------------------------------
   dbo.LogShipCutover : the target side of a cutover, one database at a time.

     @Action = 'RECOVER' (default)
       1. Brings the database fully up to date (dbo.LogShipRestore).
       2. Checks it is safe to recover: nothing waiting on the share, no GAP or
          ERROR, and the newest restored backup started at or after @TailAfter
          (the time the source was locked, so the final backup is included).
       3. RESTORE ... WITH RECOVERY, then puts back what the final backups carried
          over from the locked source: MULTI_USER and READ_WRITE. Sets PAGE_VERIFY
          CHECKSUM, the owner, and Query Store. Optional CHECKDB and statistics.
       4. Stops shipping it (is_enabled = 0) and reports what still needs a person:
          orphaned users, compatibility level, TRUSTWORTHY, Service Broker.
       With @Execute = 0 (the default) it only reports what it would do.

     @Rehearsal = 1 : a test run. The @TailAfter check is skipped (the source is
       not locked in a rehearsal) and the recovery is marked as a rehearsal, so
       that @Action = 'RESET' may later drop the copy and reseed it.

     @Action = 'RESET' : rehearsal clean-up. Drops a copy this procedure recovered
       in rehearsal mode and reseeds it with LogShipConfigure. It refuses any other
       database, including one recovered in a real cutover.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.LogShipCutover
    @Databases   nvarchar(max),              -- comma-separated, or '*' for every configured database
    @Action      varchar(10) = 'RECOVER',    -- RECOVER | RESET
    @TailAfter   datetime    = NULL,         -- RECOVER: required unless @Rehearsal = 1
    @Rehearsal   bit         = 0,
    @Owner       sysname     = NULL,         -- owner after recovery; NULL = sa, whatever it is named
    @CheckDb     bit         = 0,            -- RECOVER: run DBCC CHECKDB after recovery
    @UpdateStats bit         = 0,            -- RECOVER: run sp_updatestats after recovery
    @Execute     bit         = 0             -- 0 = report what would happen, change nothing
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @db sysname, @state nvarchar(60), @method varchar(4), @enabled bit, @sql nvarchar(max),
            @pending int, @health varchar(20), @lastStart datetime, @lastType char(1), @lastFile nvarchar(512),
            @detail nvarchar(max), @refuse nvarchar(max), @t0 datetime2(3), @compat int, @orphans nvarchar(max),
            @broker bit, @readOnly bit, @lastLog varchar(10), @lastMsg nvarchar(2000), @jobRunning bit = 0,
            @newestOnShare datetime;
    DECLARE @list TABLE (name sysname PRIMARY KEY);
    DECLARE @result TABLE (seq int IDENTITY PRIMARY KEY, database_name sysname NULL, result varchar(20),
                           detail nvarchar(max));
    DECLARE @orph TABLE (name sysname);

    SET @Action = UPPER(LTRIM(RTRIM(ISNULL(@Action, 'RECOVER'))));
    IF @Action NOT IN ('RECOVER', 'RESET')
    BEGIN
        RAISERROR('@Action must be RECOVER or RESET.', 16, 1);
        RETURN;
    END
    IF @Owner IS NULL SET @Owner = SUSER_SNAME(0x01);

    IF LTRIM(RTRIM(ISNULL(@Databases, N''))) = N'*'
        INSERT @list (name) SELECT database_name FROM dbo.LogShipConfig;
    ELSE
        INSERT @list (name)
        SELECT DISTINCT LTRIM(RTRIM(value)) FROM STRING_SPLIT(ISNULL(@Databases, N''), N',')
        WHERE LTRIM(RTRIM(value)) <> N'';
    IF NOT EXISTS (SELECT 1 FROM @list)
    BEGIN
        RAISERROR('@Databases is required: a comma-separated list, or * for every configured database.', 16, 1);
        RETURN;
    END

    IF @Action = 'RECOVER' AND @Rehearsal = 0 AND @TailAfter IS NULL
    BEGIN
        RAISERROR('@TailAfter is required for a real cutover: the time the source databases were locked. Use @Rehearsal = 1 for a test run.', 16, 1);
        RETURN;
    END

    /* The restore job must not be restoring while this runs */
    IF EXISTS (SELECT 1
               FROM msdb.dbo.sysjobactivity a
               JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
               WHERE j.name = N'DBA - LogShip Restore'
                 AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
                 AND a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL)
        SET @jobRunning = 1;
    IF @jobRunning = 1 AND @Execute = 1
    BEGIN
        RAISERROR('The "DBA - LogShip Restore" job is running now. Disable it, wait for it to finish, then run this again.', 16, 1);
        RETURN;
    END
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'DBA - LogShip Restore' AND enabled = 1)
        INSERT @result VALUES (NULL, 'WARNING', N'The "DBA - LogShip Restore" job is still enabled. Disable it for the cutover so it cannot start mid-way.');

    EXEC dbo.LogShipStatus @Label = 'BEFORE';

    DECLARE cc CURSOR LOCAL STATIC FOR SELECT name FROM @list ORDER BY name;
    OPEN cc;
    FETCH NEXT FROM cc INTO @db;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            SELECT @method = NULL, @enabled = NULL, @refuse = NULL;
            SELECT @method = sync_method, @enabled = is_enabled FROM dbo.LogShipConfig WHERE database_name = @db;
            SET @state = (SELECT state_desc FROM sys.databases WHERE name = @db);

            /* ------------------------------ RESET ------------------------------ */
            IF @Action = 'RESET'
            BEGIN
                SELECT TOP (1) @lastLog = action, @lastMsg = message
                FROM dbo.LogShipLog WHERE database_name = @db ORDER BY log_id DESC;

                IF @method IS NULL
                    SET @refuse = N'Not a configured database.';
                ELSE IF ISNULL(@state, N'') <> N'ONLINE'
                    SET @refuse = N'Database is not online here (state ' + ISNULL(@state, N'missing') + N'). Nothing to reset.';
                ELSE IF NOT (ISNULL(@lastLog, '') = 'RECOVERED' AND ISNULL(@lastMsg, N'') LIKE N'Rehearsal%')
                    SET @refuse = N'Its last recovery was not a rehearsal by this procedure. A database recovered in a real cutover is never dropped.';

                IF @refuse IS NOT NULL
                    INSERT @result VALUES (@db, 'REFUSED', @refuse);
                ELSE IF @Execute = 0
                    INSERT @result VALUES (@db, 'WOULD RESET', N'Drop the rehearsal copy, then reseed it from the newest full backup (sync method ' + @method + N').');
                ELSE
                BEGIN
                    SET @sql = N'ALTER DATABASE ' + QUOTENAME(@db) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(@db) + N';';
                    EXEC (@sql);
                    INSERT dbo.LogShipLog (database_name, action, message) VALUES (@db, 'RESET', N'Rehearsal copy dropped for reseeding.');
                    EXEC dbo.LogShipConfigure @Action = 'ADD', @Databases = @db, @Method = @method, @Execute = 1;
                    SET @state = (SELECT state_desc FROM sys.databases WHERE name = @db);
                    INSERT @result VALUES (@db, CASE WHEN @state = N'RESTORING' THEN 'RESEEDED' ELSE 'FAILED' END,
                        CASE WHEN @state = N'RESTORING' THEN N'Dropped and reseeded. Re-enable the restore job to catch it up.'
                             ELSE N'Dropped, but reseeding did not leave it RESTORING. See the LogShipConfigure results above.' END);
                END
            END

            /* ----------------------------- RECOVER ----------------------------- */
            ELSE
            BEGIN
                IF @method IS NULL
                    SET @refuse = N'Not a configured database.';
                ELSE IF ISNULL(@state, N'') <> N'RESTORING'
                    SET @refuse = N'Database is not in RESTORING state (state ' + ISNULL(@state, N'missing') + N').';

                IF @refuse IS NULL
                BEGIN
                    /* 1. Catch up. LogShipRestore raises an error if anything went wrong. */
                    IF @Execute = 1
                    BEGIN
                        BEGIN TRY
                            EXEC dbo.LogShipRestore @Database = @db;
                        END TRY
                        BEGIN CATCH
                            SET @refuse = N'Final restore pass failed: ' + ERROR_MESSAGE();
                        END CATCH
                    END
                    EXEC dbo.LogShipStatus @Database = @db, @Persist = 1, @Quiet = 1;
                END

                IF @refuse IS NULL
                BEGIN
                    SELECT @pending = pending_files, @health = health, @newestOnShare = newest_source_backup
                    FROM dbo.LogShipStatusCurrent WHERE database_name = @db;

                    SELECT @lastStart = NULL, @lastType = NULL, @lastFile = NULL;
                    SELECT TOP (1) @lastStart = bs.backup_start_date, @lastType = bs.type, @lastFile = bmf.physical_device_name
                    FROM msdb.dbo.restorehistory rh
                    JOIN msdb.dbo.backupset bs ON bs.backup_set_id = rh.backup_set_id
                    JOIN msdb.dbo.backupmediafamily bmf ON bmf.media_set_id = bs.media_set_id
                    WHERE rh.destination_database_name = @db
                    ORDER BY rh.restore_history_id DESC;

                    SET @detail = CONCAT(N'Sync ', @method, N'. Last restored: ',
                                         CASE @lastType WHEN 'D' THEN N'full' WHEN 'I' THEN N'differential' WHEN 'L' THEN N'log' ELSE N'?' END,
                                         N' backup started ', CONVERT(varchar(19), @lastStart, 120), N' (', @lastFile, N').',
                                         N'');

                    IF @health IN ('BROKEN', 'ERROR', 'NO ACCESS')
                        SET @refuse = N'Health is ' + @health + N'. Fix that first. ' + @detail;
                    ELSE IF @Execute = 0 AND ISNULL(@pending, 0) > 0
                    BEGIN
                        /* Preview: nothing is restored, so judge by what is on the share */
                        IF @Rehearsal = 0 AND (@newestOnShare IS NULL OR @newestOnShare < DATEADD(MINUTE, -1, @TailAfter))
                            SET @refuse = N'No backup on the share was taken after @TailAfter ('
                                        + CONVERT(varchar(19), @TailAfter, 120) + N'). Has the source been locked? ' + @detail;
                        ELSE
                            SET @detail = CONCAT(@detail, N' ', @pending, N' file(s) on the share, newest from ',
                                                 CONVERT(varchar(19), @newestOnShare, 120),
                                                 N', are restored first; the final checks run after that.');
                    END
                    ELSE IF @Rehearsal = 0 AND ISNULL(@pending, 0) > 0
                        SET @refuse = CONCAT(@pending, N' backup file(s) on the share are not restored yet. ', @detail);
                    ELSE IF @Rehearsal = 0 AND (@lastStart IS NULL OR @lastStart < @TailAfter)
                        SET @refuse = N'The newest restored backup started before @TailAfter ('
                                    + CONVERT(varchar(19), @TailAfter, 120) + N'), so the final backup from the locked source is not here. '
                                    + @detail;
                END

                IF @refuse IS NOT NULL
                    INSERT @result VALUES (@db, 'REFUSED', @refuse);
                ELSE IF @Execute = 0
                    INSERT @result VALUES (@db, 'WOULD RECOVER',
                        @detail + CASE WHEN @Rehearsal = 1 THEN N' Rehearsal: the tail check is skipped.' ELSE N'' END);
                ELSE
                BEGIN
                    /* 2. Recover */
                    SET @t0 = SYSDATETIME();
                    SET @sql = N'RESTORE DATABASE ' + QUOTENAME(@db) + N' WITH RECOVERY;';
                    EXEC (@sql);
                    UPDATE dbo.LogShipConfig SET is_enabled = 0 WHERE database_name = @db;
                    INSERT dbo.LogShipLog (database_name, action, duration_ms, message)
                    VALUES (@db, 'RECOVERED', DATEDIFF(MILLISECOND, @t0, SYSDATETIME()),
                            CASE WHEN @Rehearsal = 1 THEN N'Rehearsal recovery. ' ELSE N'Cutover recovery. ' END + @detail);

                    /* 3. Undo what the locked source carried over, and the standard settings */
                    SET @readOnly = (SELECT is_read_only FROM sys.databases WHERE name = @db);
                    SET @sql = N'ALTER DATABASE ' + QUOTENAME(@db) + N' SET MULTI_USER WITH ROLLBACK IMMEDIATE;'
                             + CASE WHEN @readOnly = 1 THEN N' ALTER DATABASE ' + QUOTENAME(@db) + N' SET READ_WRITE WITH ROLLBACK IMMEDIATE;' ELSE N'' END
                             + N' ALTER DATABASE ' + QUOTENAME(@db) + N' SET PAGE_VERIFY CHECKSUM;'
                             + N' ALTER AUTHORIZATION ON DATABASE::' + QUOTENAME(@db) + N' TO ' + QUOTENAME(@Owner) + N';'
                             + N' ALTER DATABASE ' + QUOTENAME(@db) + N' SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE);';
                    EXEC (@sql);

                    IF @CheckDb = 1
                    BEGIN
                        SET @sql = N'DBCC CHECKDB (' + QUOTENAME(@db) + N') WITH NO_INFOMSGS, ALL_ERRORMSGS;';
                        EXEC (@sql);
                    END
                    IF @UpdateStats = 1
                    BEGIN
                        SET @sql = N'EXEC ' + QUOTENAME(@db) + N'.sys.sp_updatestats;';
                        EXEC (@sql);
                    END

                    /* 4. What still needs a person */
                    DELETE @orph;
                    SET @sql = N'SELECT dp.name FROM ' + QUOTENAME(@db) + N'.sys.database_principals dp
                                 WHERE dp.type IN (''S'', ''U'', ''G'') AND dp.principal_id > 4 AND dp.sid IS NOT NULL
                                   AND dp.authentication_type IN (1, 3)
                                   AND NOT EXISTS (SELECT 1 FROM sys.server_principals sp WHERE sp.sid = dp.sid);';
                    INSERT @orph (name) EXEC (@sql);
                    SELECT @orphans = STRING_AGG(CAST(name AS nvarchar(max)), N', ') FROM @orph;
                    SELECT @compat = compatibility_level, @broker = is_broker_enabled FROM sys.databases WHERE name = @db;

                    INSERT @result VALUES (@db, 'RECOVERED', CONCAT(
                        CASE WHEN @Rehearsal = 1 THEN N'REHEARSAL. ' ELSE N'' END,
                        N'Online, MULTI_USER, READ_WRITE, PAGE_VERIFY CHECKSUM, owner ', @Owner, N', Query Store on. ',
                        N'Compatibility level ', @compat, N' (left as restored). ',
                        CASE WHEN @orphans IS NOT NULL THEN N'Users with no matching login: ' + @orphans + N'. ' ELSE N'No orphaned users. ' END,
                        N'TRUSTWORTHY is OFF after any restore: turn it on only if the source had it. ',
                        N'Service Broker ', CASE WHEN @broker = 1 THEN N'enabled.' ELSE N'disabled: enable it if the source used it.' END,
                        CASE WHEN @CheckDb = 1 THEN N' CHECKDB clean.' ELSE N'' END,
                        N' Took ', DATEDIFF(SECOND, @t0, SYSDATETIME()), N' s.'));
                END
            END
        END TRY
        BEGIN CATCH
            INSERT @result VALUES (@db, 'FAILED', CONCAT(N'Error ', ERROR_NUMBER(), N': ', ERROR_MESSAGE()));
        END CATCH

        FETCH NEXT FROM cc INTO @db;
    END
    CLOSE cc; DEALLOCATE cc;

    SELECT CASE WHEN @Execute = 1 THEN 'CHANGES' ELSE 'DRY RUN' END AS run_mode,
           @Action + CASE WHEN @Rehearsal = 1 AND @Action = 'RECOVER' THEN ' (REHEARSAL)' ELSE '' END AS action_requested,
           database_name, result, detail
    FROM @result ORDER BY seq;

    IF @Execute = 1
        EXEC dbo.LogShipStatus @Persist = 1, @Label = 'AFTER';
END
GO

/* ---------------------------------------------------------------------
   Agent job (created only if it does not exist; an existing job and its
   schedule are left alone)
   --------------------------------------------------------------------- */
DECLARE @owner sysname = SUSER_SNAME(0x01);   -- sa, whatever it has been renamed to

IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'DBA - LogShip Restore')
BEGIN
    EXEC msdb.dbo.sp_add_job
         @job_name = N'DBA - LogShip Restore', @enabled = 1, @owner_login_name = @owner,
         @description = N'Applies source log backups WITH NORECOVERY to the databases in DBA.dbo.LogShipConfig. See DBA.dbo.LogShipLog.';
    EXEC msdb.dbo.sp_add_jobstep
         @job_name = N'DBA - LogShip Restore', @step_name = N'Restore logs',
         @subsystem = N'TSQL', @database_name = N'DBA',
         @command = N'EXEC dbo.LogShipRestore;';
    EXEC msdb.dbo.sp_add_jobschedule
         @job_name = N'DBA - LogShip Restore', @name = N'Every 15 minutes',
         @freq_type = 4, @freq_interval = 1,
         @freq_subday_type = 4, @freq_subday_interval = 15,
         @active_start_time = 500;
    EXEC msdb.dbo.sp_add_jobserver
         @job_name = N'DBA - LogShip Restore', @server_name = N'(local)';
    PRINT 'Created Agent job "DBA - LogShip Restore" (every 15 minutes).';
END
ELSE
    PRINT 'Agent job "DBA - LogShip Restore" already exists. Left unchanged.';
GO

/* Show where this server stands, and refresh the snapshot table */
EXEC dbo.LogShipStatus @Persist = 1, @Label = 'INSTALLED';
GO
GO
SET NOEXEC OFF;
GO
