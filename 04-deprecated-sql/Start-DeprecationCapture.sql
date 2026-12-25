/* =====================================================================
   Start-DeprecationCapture.sql
   Server:      a SOURCE server, SQL Server 2008 or later
                (SQL Server 2005: use Start-DeprecationTrace-2005.sql)
   Environment: usually PRODUCTION
   Read-only:   NO when @Execute = 1. It adds one server-level Extended Events
                session and writes files to @Folder. No database is changed.
                With @Execute = 0 (the default) it only prints what it would run.
   ---------------------------------------------------------------------
   What it does
     Starts a session named DeprecationCapture. It records each use of a
     deprecated feature that SQL Server announces, with the statement text,
     database, application, host and login. This finds SQL that lives in
     applications, reports and jobs, where a scan of stored procedures
     cannot see it.
     The session restarts with SQL Server. Oldest files are overwritten, so
     it can never use more than @MaxFileMB x @MaxFiles of disk space.

   Before you run it
     - @Folder must exist on the SERVER, and the SQL Server service account
       must be able to write to it.
     - Statement text can hold passwords and personal data. Restrict the
       folder, and never copy the .xel files or the report into a repository.
     - Leave it running through at least one month-end.
     - Watch CPU and the folder for the first hour on a busy server.

   Permission:  CONTROL SERVER (2008 to 2008 R2), ALTER ANY EVENT SESSION (2012 and later).

   Verify:      the last result set shows DeprecationCapture with is_running = 1.
   Rollback:    Stop-DeprecationCapture.sql
   Reference:   https://learn.microsoft.com/en-us/sql/t-sql/statements/create-event-session-transact-sql
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @Execute   bit, @Folder nvarchar(260), @MaxFileMB int, @MaxFiles int;
SET @Execute   = 0;              -- 0 = dry run, 1 = create and start the session
SET @Folder    = N'D:\XE\';      -- folder on the server; must exist
SET @MaxFileMB = 100;
SET @MaxFiles  = 10;

/* ---------- Checks ---------- */
DECLARE @Version int, @Sql nvarchar(max), @Actions nvarchar(max), @Events nvarchar(max), @Sep nchar(1);
SET @Version = CAST(PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), 4) AS int);

IF @Version < 10
BEGIN
    RAISERROR('This server is older than SQL Server 2008. Use Start-DeprecationTrace-2005.sql. Nothing was changed.', 16, 1);
    RETURN;
END

SET @Sep = CASE WHEN LEFT(@Folder, 1) = N'/' THEN N'/' ELSE N'\' END;
IF RIGHT(@Folder, 1) <> @Sep SET @Folder = @Folder + @Sep;

DECLARE @f TABLE (FileExists int, IsFolder int, ParentExists int);
INSERT @f EXEC master.dbo.xp_fileexist @Folder;
IF NOT EXISTS (SELECT 1 FROM @f WHERE IsFolder = 1)
BEGIN
    RAISERROR('Folder %s was not found on this server. Create it, or change @Folder. Nothing was changed.', 16, 1, @Folder);
    RETURN;
END

IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'DeprecationCapture')
BEGIN
    PRINT 'DeprecationCapture already exists. Nothing was changed.';
    SELECT s.name, CASE WHEN r.name IS NULL THEN 0 ELSE 1 END AS is_running
    FROM sys.server_event_sessions AS s
    LEFT JOIN sys.dm_xe_sessions AS r ON r.name = s.name
    WHERE s.name = N'DeprecationCapture';
    RETURN;
END

/* ---------- Build the statement from what this version offers ---------- */
SELECT @Actions = ISNULL(@Actions + N', ', N'') + N'sqlserver.' + o.name
FROM sys.dm_xe_objects AS o
JOIN sys.dm_xe_packages AS p ON p.guid = o.package_guid
WHERE o.object_type = N'action' AND p.name = N'sqlserver'
  AND o.name IN (N'client_app_name', N'client_hostname', N'username', N'database_id', N'session_id', N'sql_text');

SELECT @Events = ISNULL(@Events + N',' + NCHAR(13) + NCHAR(10), N'')
               + N'ADD EVENT sqlserver.' + o.name + N' (ACTION (' + @Actions + N'))'
FROM sys.dm_xe_objects AS o
JOIN sys.dm_xe_packages AS p ON p.guid = o.package_guid
WHERE o.object_type = N'event' AND p.name = N'sqlserver'
  AND o.name IN (N'deprecation_announcement', N'deprecation_final_support');

IF @Events IS NULL
BEGIN
    RAISERROR('This server does not offer the deprecation events. Nothing was changed.', 16, 1);
    RETURN;
END

SET @Sql = N'CREATE EVENT SESSION [DeprecationCapture] ON SERVER' + NCHAR(13) + NCHAR(10) + @Events + NCHAR(13) + NCHAR(10)
    + CASE WHEN @Version = 10
           THEN N'ADD TARGET package0.asynchronous_file_target (SET filename = N'''
                + REPLACE(@Folder, N'''', N'''''') + N'DeprecationCapture.xel'', metadatafile = N'''
                + REPLACE(@Folder, N'''', N'''''') + N'DeprecationCapture.xem'''
           ELSE N'ADD TARGET package0.event_file (SET filename = N'''
                + REPLACE(@Folder, N'''', N'''''') + N'DeprecationCapture.xel''' END
    + N', max_file_size = ' + CAST(@MaxFileMB AS nvarchar(10))
    + N', max_rollover_files = ' + CAST(@MaxFiles AS nvarchar(10)) + N')' + NCHAR(13) + NCHAR(10)
    + N'WITH (EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS, MAX_DISPATCH_LATENCY = 30 SECONDS, STARTUP_STATE = ON);';

PRINT @Sql;
PRINT N'ALTER EVENT SESSION [DeprecationCapture] ON SERVER STATE = START;';

IF @Execute = 0
BEGIN
    PRINT N'';
    PRINT N'Dry run. Nothing was changed. Set @Execute = 1 to run the statements above.';
    RETURN;
END

/* ---------- Create and start; if the start fails, leave nothing behind ---------- */
EXEC (@Sql);

BEGIN TRY
    EXEC (N'ALTER EVENT SESSION [DeprecationCapture] ON SERVER STATE = START;');
END TRY
BEGIN CATCH
    DECLARE @Message nvarchar(2000);
    SET @Message = ERROR_MESSAGE();
    IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'DeprecationCapture')
        EXEC (N'DROP EVENT SESSION [DeprecationCapture] ON SERVER;');
    RAISERROR('The session could not start, so it was removed. Check that the service account can write to the folder. %s', 16, 1, @Message);
    RETURN;
END CATCH

/* ---------- Verify ---------- */
SELECT s.name, CASE WHEN r.name IS NULL THEN 0 ELSE 1 END AS is_running
FROM sys.server_event_sessions AS s
LEFT JOIN sys.dm_xe_sessions AS r ON r.name = s.name
WHERE s.name = N'DeprecationCapture';
