/* =====================================================================
   Get-DeprecatedUsage.sql
   Server:      a SOURCE server, SQL Server 2005 or later
   Environment: usually PRODUCTION
   Read-only:   YES. It reads system views and the capture files.
   ---------------------------------------------------------------------
   What it returns
     1. Counters: how often each deprecated feature was used since SQL
        Server last started. Works even without a capture.
     2. Capture summary: feature, database, application, host, login,
        number of uses, first and last time.
     3. Captured statements: each distinct statement text per feature, with
        the number of uses. These are the ones to give to the developers.
     The counters count every use. The capture shows only what happened
     while it ran, so the numbers will not match.

   Settings
     @Folder       NULL = find the folder from the running session or trace.
                   Set it when the capture was stopped, or when you copied
                   the files to another server to read them there.
     @TopStatements  number of rows in result 3.
     Reading large files uses CPU on the server that runs this. For more than
     a few hundred MB, copy the files to a test server and run it there.

   The text in result 3 can hold passwords and personal data.

   Permission:  VIEW SERVER STATE; ALTER TRACE to read .trc files.
   Verify:      result 1 returns rows. Results 2 and 3 return rows once the
                capture has recorded something (allow 30 seconds).
   Rollback:    not needed.
   References:
     https://learn.microsoft.com/en-us/sql/relational-databases/performance-monitor/sql-server-deprecated-features-object
     https://learn.microsoft.com/en-us/sql/relational-databases/system-functions/sys-fn-xe-file-target-read-file-transact-sql
   ===================================================================== */
SET QUOTED_IDENTIFIER ON;   -- sqlcmd turns this off, and the XML reads need it
SET ANSI_NULLS ON;
GO
SET NOCOUNT ON;

DECLARE @Folder nvarchar(260), @TopStatements int;
SET @Folder        = NULL;       -- e.g. N'D:\XE\'
SET @TopStatements = 500;

DECLARE @Version int, @Sep nchar(1), @XelPattern nvarchar(400), @XemPattern nvarchar(400), @Trc nvarchar(400), @Sql nvarchar(max);
SET @Version = CAST(PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), 4) AS int);

/* ---------- 1. Counters since SQL Server started ---------- */
SELECT RTRIM(c.instance_name)  AS deprecated_feature,
       c.cntr_value            AS uses_since_start,
       (SELECT create_date FROM sys.databases WHERE name = N'tempdb') AS counting_since
FROM sys.dm_os_performance_counters AS c
WHERE c.object_name LIKE N'%:Deprecated Features%'
  AND c.cntr_value > 0
ORDER BY c.cntr_value DESC;

/* ---------- 2. Find the capture ---------- */
IF OBJECT_ID('tempdb..#use') IS NOT NULL DROP TABLE #use;
CREATE TABLE #use (
    Feature       nvarchar(400)  COLLATE DATABASE_DEFAULT NULL,
    Stage         varchar(30)    COLLATE DATABASE_DEFAULT NULL,
    EventTimeUtc  datetime       NULL,
    DatabaseName  nvarchar(128)  COLLATE DATABASE_DEFAULT NULL,
    AppName       nvarchar(256)  COLLATE DATABASE_DEFAULT NULL,
    HostName      nvarchar(256)  COLLATE DATABASE_DEFAULT NULL,
    LoginName     nvarchar(256)  COLLATE DATABASE_DEFAULT NULL,
    SqlText       nvarchar(max)  COLLATE DATABASE_DEFAULT NULL);

IF @Folder IS NULL AND @Version >= 10
    EXEC sp_executesql N'
        SELECT @out = CAST(f.value AS nvarchar(260))
        FROM sys.server_event_sessions AS s
        JOIN sys.server_event_session_fields AS f ON f.event_session_id = s.event_session_id
        WHERE s.name = N''DeprecationCapture'' AND f.name = N''filename'';
        IF @out IS NOT NULL
            SET @out = LEFT(@out, LEN(@out) - LEN(N''DeprecationCapture.xel''));',
        N'@out nvarchar(260) OUTPUT', @out = @Folder OUTPUT;

IF @Folder IS NULL
BEGIN
    DECLARE @path nvarchar(260);
    SELECT TOP (1) @path = path FROM sys.traces WHERE path LIKE N'%DeprecationTrace[_]%';
    IF @path IS NOT NULL
        SET @Folder = LEFT(@path, PATINDEX(N'%DeprecationTrace[_]%', @path) - 1);
END

IF @Folder IS NULL
BEGIN
    PRINT 'No capture is defined on this server, so only the counters are shown. Start one, or set @Folder.';
    RETURN;
END

SET @Sep = CASE WHEN LEFT(@Folder, 1) = N'/' THEN N'/' ELSE N'\' END;
IF RIGHT(@Folder, 1) <> @Sep SET @Folder = @Folder + @Sep;
SET @XelPattern = @Folder + N'DeprecationCapture*.xel';
SET @XemPattern = @Folder + N'DeprecationCapture*.xem';

DECLARE @files TABLE (Name nvarchar(260), Depth int, IsFile bit);
INSERT @files EXEC master.sys.xp_dirtree @Folder, 1, 1;

/* ---------- 3a. Extended Events files (2008 and later) ---------- */
IF @Version >= 10 AND EXISTS (SELECT 1 FROM @files WHERE IsFile = 1 AND Name LIKE N'DeprecationCapture%.xel')
BEGIN
    IF OBJECT_ID('tempdb..#raw') IS NOT NULL DROP TABLE #raw;
    CREATE TABLE #raw (EventId int IDENTITY(1,1) PRIMARY KEY, EventData nvarchar(max) COLLATE DATABASE_DEFAULT NULL, X xml NULL);

    -- 2008 and 2008 R2 need the metadata file; later versions ignore it
    IF @Version = 10
        SET @Sql = N'INSERT #raw (EventData) SELECT event_data FROM sys.fn_xe_file_target_read_file(@xel, @xem, NULL, NULL);';
    ELSE
        SET @Sql = N'INSERT #raw (EventData) SELECT event_data FROM sys.fn_xe_file_target_read_file(@xel, NULL, NULL, NULL);';
    EXEC sp_executesql @Sql, N'@xel nvarchar(400), @xem nvarchar(400)', @xel = @XelPattern, @xem = @XemPattern;

    /* A control character in a statement makes the XML cast fail, so replace the
       ones XML does not allow (tab, line feed and carriage return are allowed). */
    DECLARE @i int;
    SET @i = 1;
    WHILE @i < 32
    BEGIN
        IF @i NOT IN (9, 10, 13)
        BEGIN
            UPDATE #raw SET EventData = REPLACE(EventData COLLATE Latin1_General_BIN2, NCHAR(@i), N'?')
            WHERE CHARINDEX(NCHAR(@i), EventData COLLATE Latin1_General_BIN2) > 0;
            UPDATE #raw SET EventData = REPLACE(EventData, N'&#x' + LOWER(CONVERT(varchar(2), CASE WHEN @i < 16 THEN SUBSTRING('0123456789abcdef', @i + 1, 1)
                                                         ELSE '1' + SUBSTRING('0123456789abcdef', @i - 15, 1) END)) + N';', N'?')
            WHERE EventData LIKE N'%&#x%';
        END
        SET @i = @i + 1;
    END

    BEGIN TRY
        UPDATE #raw SET X = CONVERT(xml, EventData, 2);
    END TRY
    BEGIN CATCH
        -- One bad row fails the whole update: go row by row and skip the bad ones
        DECLARE @id int, @bad int;
        SELECT @id = 0, @bad = 0;
        WHILE 1 = 1
        BEGIN
            SELECT @id = MIN(EventId) FROM #raw WHERE EventId > @id;
            IF @id IS NULL BREAK;
            BEGIN TRY
                UPDATE #raw SET X = CONVERT(xml, EventData, 2) WHERE EventId = @id;
            END TRY
            BEGIN CATCH
                SET @bad = @bad + 1;
            END CATCH
        END
        PRINT CAST(@bad AS varchar(10)) + ' event(s) could not be read and are left out.';
    END CATCH

    INSERT #use (Feature, Stage, EventTimeUtc, DatabaseName, AppName, HostName, LoginName, SqlText)
    SELECT e.Feature, e.Stage, e.EventTimeUtc,
           ISNULL(DB_NAME(e.DatabaseId), N'id ' + CAST(e.DatabaseId AS nvarchar(10))),
           e.AppName, e.HostName, e.LoginName, e.SqlText
    FROM (
        SELECT X.value('(/event/data[@name="feature"]/value)[1]', 'nvarchar(400)')                AS Feature,
               CASE X.value('(/event/@name)[1]', 'varchar(60)')
                    WHEN 'deprecation_final_support' THEN 'Removed in next version'
                    ELSE 'Deprecated' END                                                          AS Stage,
               X.value('(/event/@timestamp)[1]', 'datetime')                                       AS EventTimeUtc,
               X.value('(/event/action[@name="database_id"]/value)[1]', 'int')                     AS DatabaseId,
               X.value('(/event/action[@name="client_app_name"]/value)[1]', 'nvarchar(256)')       AS AppName,
               X.value('(/event/action[@name="client_hostname"]/value)[1]', 'nvarchar(256)')       AS HostName,
               X.value('(/event/action[@name="username"]/value)[1]', 'nvarchar(256)')              AS LoginName,
               X.value('(/event/action[@name="sql_text"]/value)[1]', 'nvarchar(max)')              AS SqlText
        FROM #raw
        WHERE X IS NOT NULL
    ) AS e;
END

/* ---------- 3b. Trace files (2005). Not read when event files are there, so nothing counts twice ---------- */
DECLARE @t TABLE (Name nvarchar(260) PRIMARY KEY);
INSERT @t SELECT Name FROM @files WHERE IsFile = 1 AND Name LIKE N'DeprecationTrace[_]%.trc'
  AND NOT EXISTS (SELECT 1 FROM @files WHERE IsFile = 1 AND Name LIKE N'DeprecationCapture%.xel');
SET @Trc = N'';
WHILE 1 = 1
BEGIN
    SELECT @Trc = MIN(Name) FROM @t WHERE Name > @Trc;
    IF @Trc IS NULL BREAK;
    SET @Sql = @Folder + @Trc;
    INSERT #use (Feature, Stage, EventTimeUtc, DatabaseName, AppName, HostName, LoginName, SqlText)
    -- The trace holds a handle, not the statement: the text is found only while it is still cached
    SELECT t.ObjectName, CASE t.EventClass WHEN 126 THEN 'Removed in next version' ELSE 'Deprecated' END,
           DATEADD(MINUTE, DATEDIFF(MINUTE, GETDATE(), GETUTCDATE()), t.StartTime),   -- trace time is server local
           ISNULL(t.DatabaseName, DB_NAME(t.DatabaseID)), t.ApplicationName, t.HostName, t.LoginName,
           ISNULL(q.text, N'(statement no longer cached)')
    FROM sys.fn_trace_gettable(@Sql, 1) AS t     -- 1 = this file only; each file is read in turn
    OUTER APPLY sys.dm_exec_sql_text(CAST(t.SqlHandle AS varbinary(64))) AS q
    WHERE t.EventClass IN (125, 126);
END

/* ---------- 4. Results, without this toolkit's own statements ---------- */
DELETE #use WHERE SqlText LIKE N'%Get-DeprecatedUsage.sql%' OR SqlText LIKE N'%Deprecation%.sql%Server:      a SOURCE server%';

SELECT Feature, Stage, DatabaseName, AppName, HostName, LoginName,
       COUNT(*) AS uses, MIN(EventTimeUtc) AS first_seen_utc, MAX(EventTimeUtc) AS last_seen_utc
FROM #use
GROUP BY Feature, Stage, DatabaseName, AppName, HostName, LoginName
ORDER BY uses DESC, Feature;

SELECT TOP (@TopStatements)
       Feature, DatabaseName, AppName, LoginName, COUNT(*) AS uses,
       MAX(EventTimeUtc) AS last_seen_utc, SqlText
FROM #use
GROUP BY Feature, DatabaseName, AppName, LoginName, SqlText
ORDER BY uses DESC, Feature;
