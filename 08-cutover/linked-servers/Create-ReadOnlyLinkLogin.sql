/* =====================================================================
   Create-ReadOnlyLinkLogin.sql       PRODUCTION SERVER behind a READONLY link
   ---------------------------------------------------------------------
   Server      : a production server that is NOT being migrated and that a
                 UAT linked server must read (the TargetDataSource of a
                 READONLY row in DBA.dbo.UatLinkedServerPolicy on UAT)
   Environment : PRODUCTION
   Read-only?  : NO when @Execute = 1. With @Execute = 0 (the default) it
                 only reads metadata and prints the plan.
   Runs on     : SQL Server 2008 R2 and later (no CONCAT, IIF, THROW,
                 ALTER ROLE ... ADD MEMBER; uses sp_addrolemember).
   A production change: run it per server only with the server owner's
   agreement.

   WHAT IT DOES
   Creates one SQL login for UAT linked servers to use, and lets it read
   only the databases you list:
     1. CREATE LOGIN (if missing): SQL authentication, CHECK_POLICY ON,
        CHECK_EXPIRATION OFF (an expiring password would silently break the
        UAT link), default database master. An existing login is left as is
        unless @ResetPassword = 1. It must not be sysadmin or hold server
        roles; the script stops if it does.
     2. In each database in @Databases:
          CREATE USER for the login (if missing; stops if a different user
            already owns that name or the login maps to another user name)
          sp_addrolemember db_datareader
          sp_addrolemember db_denydatawriter   (DENY INSERT/UPDATE/DELETE)
          DENY EXECUTE ON DATABASE             (blocks every procedure and
            scalar function, even ones granted EXECUTE to public)
     3. Prints an UNDO script listing only what this run created.

   WHY THE DENIES
   db_datareader alone is not read-only: a procedure that writes, granted
   EXECUTE to public, lets the login write through OPENQUERY (proven on
   SQL 2025 in a container). Table denies do not stop that because
   of ownership chaining, so EXECUTE is denied at database scope. A DENY at
   database scope overrides a GRANT on an object
   (https://learn.microsoft.com/sql/relational-databases/security/permissions-hierarchy-database-engine).
   Side effect: the login cannot call scalar functions or procedures
   directly. Views that use functions still work (ownership chaining).
   If UAT needs to run a specific procedure, that is a decision per
   procedure: GRANT does not override the database DENY, so it needs a
   different design. Ask before changing this.

   NOT COVERED (reported, not changed)
     - Databases not in @Databases that have guest enabled: the login can
       still connect to them as guest. master, msdb and tempdb always have
       guest; that is the SQL Server default.
     - Server permissions granted to public.
   Check-ReadOnlyLinkLogin.sql reports both.

   TEST STATUS: run on SQL Server 2025 and 2017 containers.
   Passed: dry run, execute, re-run (no changes), name-conflict stop before
   any change, undo script. As the login: SELECT on tables and on a view that
   calls a function works; INSERT, CREATE TABLE, EXEC of a public-granted
   writing procedure and a direct function call all fail (Msg 229 / 262).
   Written to 2008 R2 syntax but NOT yet run on 2008 R2.
   ===================================================================== */
SET NOCOUNT ON;

/* ---- settings (DECLARE then SET, so it also runs on SQL Server 2008 R2) ---- */
DECLARE @Execute bit;
DECLARE @Login sysname;
DECLARE @Password nvarchar(128);
DECLARE @Databases nvarchar(max);
DECLARE @ResetPassword bit;

SET @Execute       = 0;                    -- 0 = plan only (read-only)
SET @Login         = N'uat_link_reader';   -- same as RemoteLogin in the UAT policy row
SET @Password      = NULL;                 -- required to create the login or reset its password; keep it in the password vault
SET @Databases     = N'';                  -- comma-separated databases the UAT link reads, e.g. N'HRDB,Lookup'
SET @ResetPassword = 0;                    -- 1 = set @Password on an existing login

/* ------------------------------------------------------------------ */
DECLARE @sql nvarchar(max), @db sysname, @msg nvarchar(2000), @undo nvarchar(max), @plan nvarchar(max),
        @sid varbinary(85), @loginExists bit, @userName sysname, @nameOwner varbinary(85),
        @pos int, @item nvarchar(256), @list nvarchar(max), @isDataReader bit, @isDenyWriter bit, @hasDenyExec bit,
        @fail bit;

SET @undo = N'';
SET @plan = N'';
SET @fail = 0;

IF @Login IS NULL OR LTRIM(RTRIM(@Login)) = N''
BEGIN RAISERROR(N'Set @Login.', 16, 1); RETURN; END

SELECT @sid = sid FROM sys.server_principals WHERE name = @Login AND type = 'S';
SET @loginExists = CASE WHEN @sid IS NULL THEN 0 ELSE 1 END;

IF @loginExists = 0 AND EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @Login)
BEGIN RAISERROR(N'A principal with this name exists but is not a SQL login. Pick another @Login.', 16, 1); RETURN; END

IF @loginExists = 0 AND @Password IS NULL
BEGIN RAISERROR(N'The login does not exist yet: set @Password.', 16, 1); RETURN; END

IF @loginExists = 1 AND EXISTS (SELECT 1 FROM sys.server_role_members AS rm
                                JOIN sys.server_principals AS m ON m.principal_id = rm.member_principal_id
                                WHERE m.sid = @sid)
BEGIN RAISERROR(N'The login is a member of a server role (e.g. sysadmin). It cannot be used as a read-only login. Stopping.', 16, 1); RETURN; END

/* ---- database list ---- */
CREATE TABLE #db (name sysname NOT NULL PRIMARY KEY, problem nvarchar(400) NULL);
SET @list = @Databases + N',';
WHILE CHARINDEX(N',', @list) > 0
BEGIN
    SET @pos  = CHARINDEX(N',', @list);
    SET @item = LTRIM(RTRIM(LEFT(@list, @pos - 1)));
    SET @list = SUBSTRING(@list, @pos + 1, LEN(@list));
    IF @item <> N'' AND NOT EXISTS (SELECT 1 FROM #db WHERE name = @item)
        INSERT #db (name, problem)
        SELECT @item, CASE WHEN DB_ID(@item) IS NULL THEN N'database not found'
                           WHEN @item IN (N'master', N'model', N'msdb', N'tempdb') THEN N'system database: not allowed'
                           WHEN DATABASEPROPERTYEX(@item, 'Status') <> 'ONLINE' THEN N'not online'
                           WHEN DATABASEPROPERTYEX(@item, 'Updateability') = 'READ_ONLY' THEN N'database is read-only: no user can be created'
                      END;
END
IF NOT EXISTS (SELECT 1 FROM #db)
BEGIN RAISERROR(N'Set @Databases to the databases the UAT link must read.', 16, 1); RETURN; END

/* a user already named like the login but tied to another login (or none): stop before changing anything */
DECLARE pc CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM #db WHERE problem IS NULL;
OPEN pc;
FETCH NEXT FROM pc INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @nameOwner = NULL;
    SET @sql = N'SELECT @o = sid FROM ' + QUOTENAME(@db) + N'.sys.database_principals WHERE name = @login;';
    EXEC sys.sp_executesql @sql, N'@login sysname, @o varbinary(85) OUTPUT', @login = @Login, @o = @nameOwner OUTPUT;
    IF @nameOwner IS NOT NULL AND (@sid IS NULL OR @nameOwner <> @sid)
        UPDATE #db SET problem = N'a user with this name already exists for a different login (or none); resolve by hand'
        WHERE name = @db;
    FETCH NEXT FROM pc INTO @db;
END
CLOSE pc;
DEALLOCATE pc;

IF EXISTS (SELECT 1 FROM #db WHERE problem IS NOT NULL)
BEGIN
    SELECT name AS DatabaseName, problem AS Problem FROM #db WHERE problem IS NOT NULL;
    RAISERROR(N'Fix the database list (see the result set). Nothing was changed.', 16, 1);
    RETURN;
END

/* ---- login ---- */
IF @loginExists = 0
BEGIN
    SET @plan = @plan + N'CREATE LOGIN ' + QUOTENAME(@Login) + N' (SQL auth, CHECK_POLICY ON, CHECK_EXPIRATION OFF, default db master)' + NCHAR(10);
    SET @undo = @undo + N'DROP LOGIN ' + QUOTENAME(@Login) + N';' + NCHAR(10);
END
ELSE IF @ResetPassword = 1
    SET @plan = @plan + N'ALTER LOGIN ' + QUOTENAME(@Login) + N' WITH PASSWORD = <masked> (not undoable: keep the old password if you need it)' + NCHAR(10);
ELSE
    SET @plan = @plan + N'login ' + QUOTENAME(@Login) + N' exists: left as is' + NCHAR(10);

IF @Execute = 1 AND @loginExists = 0
BEGIN
    SET @sql = N'CREATE LOGIN ' + QUOTENAME(@Login) + N' WITH PASSWORD = N''' + REPLACE(@Password, N'''', N'''''')
             + N''', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF, DEFAULT_DATABASE = [master];';
    EXEC sys.sp_executesql @sql;
    SELECT @sid = sid FROM sys.server_principals WHERE name = @Login;
END
IF @Execute = 1 AND @loginExists = 1 AND @ResetPassword = 1
BEGIN
    SET @sql = N'ALTER LOGIN ' + QUOTENAME(@Login) + N' WITH PASSWORD = N''' + REPLACE(@Password, N'''', N'''''') + N''';';
    EXEC sys.sp_executesql @sql;
END
SET @sql = NULL;   -- don't keep the password in a variable longer than needed

/* ---- databases ---- */
DECLARE d CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM #db ORDER BY name;
OPEN d;
FETCH NEXT FROM d INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SELECT @userName = NULL, @nameOwner = NULL, @isDataReader = 0, @isDenyWriter = 0, @hasDenyExec = 0;
    SET @sql = N'USE ' + QUOTENAME(@db) + N';
        SELECT @u = name FROM sys.database_principals WHERE sid = @sid AND @sid IS NOT NULL;
        SELECT @o = sid FROM sys.database_principals WHERE name = @login;
        SELECT @r = CASE WHEN EXISTS (SELECT 1 FROM sys.database_role_members AS rm
                                      WHERE rm.member_principal_id = USER_ID(@u) AND rm.role_principal_id = USER_ID(''db_datareader'')) THEN 1 ELSE 0 END,
               @w = CASE WHEN EXISTS (SELECT 1 FROM sys.database_role_members AS rm
                                      WHERE rm.member_principal_id = USER_ID(@u) AND rm.role_principal_id = USER_ID(''db_denydatawriter'')) THEN 1 ELSE 0 END
        WHERE @u IS NOT NULL;
        SELECT @x = 1 FROM sys.database_permissions
        WHERE class = 0 AND permission_name = ''EXECUTE'' AND state = ''D'' AND grantee_principal_id = USER_ID(@u);';
    EXEC sys.sp_executesql @sql,
         N'@sid varbinary(85), @login sysname, @u sysname OUTPUT, @o varbinary(85) OUTPUT, @r bit OUTPUT, @w bit OUTPUT, @x bit OUTPUT',
         @sid = @sid, @login = @Login, @u = @userName OUTPUT, @o = @nameOwner OUTPUT,
         @r = @isDataReader OUTPUT, @w = @isDenyWriter OUTPUT, @x = @hasDenyExec OUTPUT;

    IF @userName IS NULL AND @nameOwner IS NOT NULL AND (@sid IS NULL OR @nameOwner <> @sid)
    BEGIN
        SET @plan = @plan + QUOTENAME(@db) + N': STOP - a user named ' + QUOTENAME(@Login) + N' already exists for a different login. Resolve by hand.' + NCHAR(10);
        SET @fail = 1;
    END
    ELSE
    BEGIN
        IF @userName IS NULL
        BEGIN
            SET @userName = @Login;
            SET @plan = @plan + QUOTENAME(@db) + N': CREATE USER ' + QUOTENAME(@Login) + N' FOR LOGIN ' + QUOTENAME(@Login) + NCHAR(10);
            SET @undo = N'USE ' + QUOTENAME(@db) + N'; DROP USER ' + QUOTENAME(@Login) + N';' + NCHAR(10) + @undo;
            IF @Execute = 1
            BEGIN
                SET @sql = N'USE ' + QUOTENAME(@db) + N'; CREATE USER ' + QUOTENAME(@Login) + N' FOR LOGIN ' + QUOTENAME(@Login) + N';';
                EXEC sys.sp_executesql @sql;
            END
        END
        ELSE
            SET @plan = @plan + QUOTENAME(@db) + N': user ' + QUOTENAME(@userName) + N' exists' + NCHAR(10);

        IF @isDataReader = 0
        BEGIN
            SET @plan = @plan + QUOTENAME(@db) + N': add to db_datareader' + NCHAR(10);
            SET @undo = N'USE ' + QUOTENAME(@db) + N'; EXEC sp_droprolemember N''db_datareader'', N''' + REPLACE(@userName, N'''', N'''''') + N''';' + NCHAR(10) + @undo;
            IF @Execute = 1
            BEGIN
                SET @sql = N'USE ' + QUOTENAME(@db) + N'; EXEC sp_addrolemember N''db_datareader'', N''' + REPLACE(@userName, N'''', N'''''') + N''';';
                EXEC sys.sp_executesql @sql;
            END
        END
        IF @isDenyWriter = 0
        BEGIN
            SET @plan = @plan + QUOTENAME(@db) + N': add to db_denydatawriter' + NCHAR(10);
            SET @undo = N'USE ' + QUOTENAME(@db) + N'; EXEC sp_droprolemember N''db_denydatawriter'', N''' + REPLACE(@userName, N'''', N'''''') + N''';' + NCHAR(10) + @undo;
            IF @Execute = 1
            BEGIN
                SET @sql = N'USE ' + QUOTENAME(@db) + N'; EXEC sp_addrolemember N''db_denydatawriter'', N''' + REPLACE(@userName, N'''', N'''''') + N''';';
                EXEC sys.sp_executesql @sql;
            END
        END
        IF @hasDenyExec = 0
        BEGIN
            SET @plan = @plan + QUOTENAME(@db) + N': DENY EXECUTE ON DATABASE' + NCHAR(10);
            SET @undo = N'USE ' + QUOTENAME(@db) + N'; REVOKE EXECUTE TO ' + QUOTENAME(@userName) + N';' + NCHAR(10) + @undo;
            IF @Execute = 1
            BEGIN
                SET @sql = N'USE ' + QUOTENAME(@db) + N'; DENY EXECUTE TO ' + QUOTENAME(@userName) + N';';
                EXEC sys.sp_executesql @sql;
            END
        END
    END
    FETCH NEXT FROM d INTO @db;
END
CLOSE d;
DEALLOCATE d;

/* ---- report: guest-enabled user databases outside the list ---- */
CREATE TABLE #guest (name sysname);
DECLARE g CURSOR LOCAL FAST_FORWARD FOR
    SELECT name FROM sys.databases
    WHERE database_id > 4 AND state = 0 AND name NOT IN (SELECT name FROM #db);
OPEN g;
FETCH NEXT FROM g INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'IF EXISTS (SELECT 1 FROM ' + QUOTENAME(@db) + N'.sys.database_permissions
                            WHERE grantee_principal_id = 2 AND permission_name = ''CONNECT'' AND state IN (''G'',''W''))
                     INSERT #guest VALUES (@d);';
    BEGIN TRY
        EXEC sys.sp_executesql @sql, N'@d sysname', @d = @db;
    END TRY
    BEGIN CATCH
    END CATCH;
    FETCH NEXT FROM g INTO @db;
END
CLOSE g;
DEALLOCATE g;
SELECT @list = N'';
SELECT @list = @list + name + N', ' FROM #guest ORDER BY name;
IF @list <> N''
    SET @plan = @plan + N'WARNING: guest is enabled in ' + LEFT(@list, LEN(@list) - 1)
              + N' - the login can connect there as guest. Not changed by this script.' + NCHAR(10);

/* ---- output ---- */
SELECT CASE WHEN @Execute = 1 THEN 'EXECUTED' ELSE 'PLAN ONLY (@Execute = 0)' END AS Mode,
       @Login AS LoginName, @plan AS Steps;
IF @Execute = 1 AND @undo <> N''
    SELECT @undo AS UndoScript_SaveThis;
IF @fail = 1
    RAISERROR(N'At least one database was skipped (see Steps).', 16, 1);

DROP TABLE #db;
DROP TABLE #guest;

/* ---------------------------------------------------------------------
   VERIFY (read-only)
     1. Run Check-ReadOnlyLinkLogin.sql with the same @Login on this server.
        PASS: Verdict 'PASS - read-only'. EXECUTE grants to public now show
        as INFO because the database DENY overrides them.
     2. On the UAT server:
        EXEC DBA.dbo.UatLinkedServerSetReadOnlyLogin @LinkedServer = N'<link>',
             @RemotePassword = N'<password>', @Execute = 1;
        PASS: one row, IsSysadmin 0, HasControlServer 0, MachineName = this server.
     3. From UAT, a write must fail:
        SELECT * FROM OPENQUERY([<link>], 'SET NOCOUNT ON; EXEC <db>.dbo.<any proc>; SELECT 1 AS x');
        PASS: error 229 "The EXECUTE permission was denied".

   ROLLBACK
     Run the UndoScript_SaveThis output from the @Execute = 1 run. It reverses
     only what that run created (users, role memberships, the DENY, the login).
     Generic version, if the undo output was lost and the login is only used by
     UAT links (check first: SELECT * FROM sys.dm_exec_sessions WHERE login_name = N'uat_link_reader'):
       USE [<db>]; REVOKE EXECUTE TO [uat_link_reader];
       EXEC sp_droprolemember N'db_denydatawriter', N'uat_link_reader';
       EXEC sp_droprolemember N'db_datareader', N'uat_link_reader';
       DROP USER [uat_link_reader];          -- each database
       USE master; DROP LOGIN [uat_link_reader];
     UAT links that use the login then fail with error 18456; the UAT guard
     leaves them as they are, so set them PENDING with
       EXEC master.dbo.sp_serveroption N'<link>', 'data access', 'false';
   --------------------------------------------------------------------- */
