/* =====================================================================
   Stop-DeprecationCapture.sql
   Server:      a SOURCE server where a capture from this folder is running
   Environment: usually PRODUCTION
   Read-only:   NO when @Execute = 1. It removes the DeprecationCapture event
                session and any DeprecationTrace. With @Execute = 0 (the
                default) it only shows what it would remove.
                The capture files stay on disk: delete them by hand when you
                have the report.
   Verify:      run it again. It says there is nothing to remove.
   Rollback:    run the start script again.
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @Execute bit;
SET @Execute = 0;                -- 0 = dry run, 1 = remove

DECLARE @found bit, @session bit, @id int;
SELECT @found = 0, @session = 0;

IF CAST(PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), 4) AS int) >= 10
    EXEC sp_executesql N'IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N''DeprecationCapture'') SET @s = 1;',
         N'@s bit OUTPUT', @s = @session OUTPUT;

IF @session = 1
BEGIN
    SET @found = 1;
    IF @Execute = 1
    BEGIN
        EXEC (N'DROP EVENT SESSION [DeprecationCapture] ON SERVER;');
        PRINT 'Removed the event session DeprecationCapture.';
    END
    ELSE PRINT 'Would remove the event session DeprecationCapture.';
END

SET @id = 0;
WHILE 1 = 1
BEGIN
    SELECT @id = MIN(id) FROM sys.traces WHERE id > @id AND path LIKE N'%DeprecationTrace[_]%';
    IF @id IS NULL BREAK;
    SET @found = 1;
    IF @Execute = 1
    BEGIN
        EXEC sys.sp_trace_setstatus @id, 0;   -- stop
        EXEC sys.sp_trace_setstatus @id, 2;   -- close and delete the definition
        PRINT 'Removed trace ' + CAST(@id AS varchar(10)) + '.';
    END
    ELSE PRINT 'Would remove trace ' + CAST(@id AS varchar(10)) + '.';
END

IF @found = 0 PRINT 'Nothing to remove: no capture is defined on this server.';
ELSE IF @Execute = 0 PRINT 'Dry run. Nothing was changed. Set @Execute = 1 to remove it.';
