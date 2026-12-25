/* =====================================================================
   Start-DeprecationTrace-2005.sql
   Server:      a SOURCE server running SQL Server 2005
                (2008 and later: use Start-DeprecationCapture.sql, it costs less)
   Environment: usually PRODUCTION
   Read-only:   NO when @Execute = 1. It starts one server-side trace and
                writes files to @Folder. No database is changed.
                With @Execute = 0 (the default) nothing is started.
   ---------------------------------------------------------------------
   What it does
     Starts a server-side trace with the events Deprecation Announcement
     (125) and Deprecation Final Support (126).
     The event holds the feature, database, application, host and login, but
     only a handle to the statement. Get-DeprecatedUsage.sql can show the
     statement only while it is still in the plan cache, so run it daily.
     The trace does NOT survive a restart of SQL Server. After a restart,
     run this script again: each run writes to a new file name.
     Oldest files are deleted after @MaxFiles.

   Before you run it: the notes in Start-DeprecationCapture.sql apply here
   too (folder access, sensitive text, run through a month-end).

   Permission:  ALTER TRACE.
   Verify:      the last result set shows one trace with status = 1 (running).
   Rollback:    Stop-DeprecationCapture.sql
   Reference:   https://learn.microsoft.com/en-us/sql/relational-databases/event-classes/deprecation-announcement-event-class
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @Execute bit, @Folder nvarchar(200), @MaxFileMB bigint, @MaxFiles int;
SET @Execute   = 0;              -- 0 = dry run, 1 = start the trace
SET @Folder    = N'D:\XE\';      -- folder on the server; must exist
SET @MaxFileMB = 100;
SET @MaxFiles  = 10;

DECLARE @Sep nchar(1), @File nvarchar(245), @TraceId int, @rc int, @on bit, @event int, @column int;

SET @Sep = CASE WHEN LEFT(@Folder, 1) = N'/' THEN N'/' ELSE N'\' END;
IF RIGHT(@Folder, 1) <> @Sep SET @Folder = @Folder + @Sep;

DECLARE @f TABLE (FileExists int, IsFolder int, ParentExists int);
INSERT @f EXEC master.dbo.xp_fileexist @Folder;
IF NOT EXISTS (SELECT 1 FROM @f WHERE IsFolder = 1)
BEGIN
    RAISERROR('Folder %s was not found on this server. Create it, or change @Folder. Nothing was changed.', 16, 1, @Folder);
    RETURN;
END

IF EXISTS (SELECT 1 FROM sys.traces WHERE path LIKE N'%DeprecationTrace[_]%')
BEGIN
    PRINT 'A DeprecationTrace is already there. Nothing was changed.';
    SELECT id, status, path FROM sys.traces WHERE path LIKE N'%DeprecationTrace[_]%';
    RETURN;
END

-- sp_trace_create adds .trc itself
SET @File = @Folder + N'DeprecationTrace_' + REPLACE(REPLACE(REPLACE(CONVERT(nvarchar(19), GETDATE(), 120), N'-', N''), N':', N''), N' ', N'T');

IF @Execute = 0
BEGIN
    PRINT N'Dry run. Would start a trace of events 125 and 126 to ' + @File + N'.trc';
    PRINT N'Nothing was changed. Set @Execute = 1 to start it.';
    RETURN;
END

EXEC @rc = sys.sp_trace_create @TraceId OUTPUT, 2, @File, @MaxFileMB, NULL, @MaxFiles;   -- 2 = rollover files
IF @rc <> 0
BEGIN
    RAISERROR('sp_trace_create returned %d. Check that the service account can write to the folder. Nothing was started.', 16, 1, @rc);
    RETURN;
END

-- TextData, DatabaseID, NTUserName, HostName, ApplicationName, LoginName, SPID,
-- StartTime, ObjectID, ObjectName, DatabaseName, EventSequence, SqlHandle
DECLARE @c TABLE (ColumnId int PRIMARY KEY);
INSERT @c SELECT 1 UNION ALL SELECT 3 UNION ALL SELECT 6 UNION ALL SELECT 8 UNION ALL SELECT 10 UNION ALL SELECT 11
UNION ALL SELECT 12 UNION ALL SELECT 14 UNION ALL SELECT 22 UNION ALL SELECT 34 UNION ALL SELECT 35 UNION ALL SELECT 51
UNION ALL SELECT 63;

SET @on = 1;
SET @event = 125;
WHILE @event <= 126
BEGIN
    SET @column = 0;
    WHILE 1 = 1
    BEGIN
        SELECT @column = MIN(ColumnId) FROM @c WHERE ColumnId > @column;
        IF @column IS NULL BREAK;
        EXEC sys.sp_trace_setevent @TraceId, @event, @column, @on;
    END
    SET @event = @event + 1;
END

EXEC sys.sp_trace_setstatus @TraceId, 1;   -- 1 = start

/* ---------- Verify ---------- */
SELECT id, status, path FROM sys.traces WHERE id = @TraceId;
