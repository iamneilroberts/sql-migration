/* =====================================================================
   Fix-LoginSidMismatch.sql
   Server:      DESTINATION (e.g. NEWSQL01) - UAT
   *** CHANGES THE DESTINATION when @Execute = 1 ***  (drops and recreates one login)
   Never run on a source server.
   ---------------------------------------------------------------------
   What it does
     A login that already existed on the destination before the logins
     were copied (sp_help_revlogin skips existing names) keeps its own SID
     and password. Database users restored from the source then do not
     map to it, and applications fail to sign in with the source password.
     Compare-LoginMigration.ps1 shows this as SID DIFFERS + PASSWORD DIFFERS.

     This script recreates the login with the SOURCE SID and password hash:
       1. Preflight (always): shows the login now, its sessions, anything it
          owns, its server roles and permissions, and every user in an ONLINE
          database with this name or either SID. Stops if it has sessions
          or owns a database or job.
       2. With @Execute = 1: prints an UNDO statement (old SID + old hash),
          drops the login, creates it with the source SID and hash and the
          same policy, default database, server roles and server-level
          permissions, then remaps users in ONLINE databases that still
          point at the old SID (ALTER USER ... WITH LOGIN).
     Users in databases still RESTORING need nothing: they carry the source
     SID and map by themselves when the database is recovered.

   Settings: @Sid is the source SID from the comparison. @PasswordHash is the
   0x... value after "PASSWORD =" on the MonitorUser line of your sp_help_revlogin
   output from OLDSQL01 (it ends with HASHED). Safe to re-run: when the login
   already has the source SID and hash, only the user remap step runs.

   Verify (passes when)
     - The second result of a re-run with @Execute = 0 shows
       SidMatchesSource = Yes and HashMatchesSource = Yes.
     - Compare-LoginMigration.ps1 shows MonitorUser as OK, and MonitorUser is gone
       from its orphan list.
     - The application signs in to NEWSQL01 as MonitorUser with the production
       password (UAT test).

   Rollback
     Run the UNDO statement the script printed before it dropped the login
     (DROP LOGIN, then CREATE LOGIN with the old SID and old hash), and
     re-add the roles listed in the preflight.

   Tested in a SQL Server 2022 container, and used once on a real UAT server.
   ===================================================================== */
USE master;
SET NOCOUNT ON;

DECLARE @Execute      bit            = 0;                                     -- 0 = preflight only
DECLARE @Login        sysname        = N'MonitorUser';                        -- EDIT
DECLARE @Sid          varbinary(85)  = 0x00000000000000000000000000000000;     -- EDIT: source SID (from Compare-LoginMigration)
DECLARE @PasswordHash varbinary(256) = NULL;                                  -- paste 0x... from sp_help_revlogin output

/* ------------------------------------------------------------------ */
DECLARE @nl nchar(2) = NCHAR(13) + NCHAR(10);
DECLARE @oldSid varbinary(85), @oldHash varbinary(256), @policy bit, @expiry bit, @defDb sysname, @defLang sysname,
        @disabled bit, @pid int, @stop nvarchar(400) = N'';

SELECT @pid = p.principal_id, @oldSid = p.sid, @oldHash = l.password_hash, @policy = l.is_policy_checked,
       @expiry = l.is_expiration_checked, @defDb = p.default_database_name, @defLang = p.default_language_name,
       @disabled = p.is_disabled
FROM sys.server_principals AS p
JOIN sys.sql_logins AS l ON l.principal_id = p.principal_id
WHERE p.name = @Login;

IF @pid IS NULL AND NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @Login)
    SET @stop = N'Login ' + @Login + N' does not exist here. Create it from the sp_help_revlogin line instead.';
ELSE IF @pid IS NULL
    SET @stop = N'Login ' + @Login + N' is not a SQL login. This script only handles SQL logins.';

/* Result 1: the login now */
SELECT @Login AS Login, CONVERT(varchar(200), @oldSid, 1) AS CurrentSid, CONVERT(varchar(200), @Sid, 1) AS SourceSid,
       CASE WHEN @oldSid = @Sid THEN 'Yes' ELSE 'No' END AS SidMatchesSource,
       CASE WHEN @PasswordHash IS NULL THEN 'not given' WHEN @oldHash = @PasswordHash THEN 'Yes' ELSE 'No' END AS HashMatchesSource,
       @policy AS CheckPolicy, @expiry AS CheckExpiration, @disabled AS IsDisabled, @defDb AS DefaultDatabase,
       (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE original_login_name = @Login OR login_name = @Login) AS Sessions;

/* Result 2: what depends on the login */
DECLARE @dep TABLE (Kind nvarchar(40), Name nvarchar(400), Blocks bit);
INSERT @dep SELECT N'Owns database', name, 1 FROM sys.databases WHERE owner_sid = @oldSid AND @oldSid IS NOT NULL;
INSERT @dep SELECT N'Owns Agent job', name, 1 FROM msdb.dbo.sysjobs WHERE owner_sid = @oldSid AND @oldSid IS NOT NULL;
INSERT @dep SELECT N'Server role', r.name, 0
FROM sys.server_role_members AS rm JOIN sys.server_principals AS r ON r.principal_id = rm.role_principal_id
WHERE rm.member_principal_id = @pid;
INSERT @dep SELECT N'Server permission', sp.state_desc + N' ' + sp.permission_name
                   + CASE WHEN sp.class = 100 THEN N'' ELSE N' (class ' + sp.class_desc + N': re-grant by hand)' END, 0
FROM sys.server_permissions AS sp WHERE sp.grantee_principal_id = @pid AND sp.permission_name <> N'CONNECT SQL';
IF EXISTS (SELECT 1 FROM sys.dm_exec_sessions WHERE original_login_name = @Login OR login_name = @Login)
    INSERT @dep VALUES (N'Open sessions', N'Stop the application or wait, then re-run', 1);
SELECT Kind, Name, CASE WHEN Blocks = 1 THEN 'STOPS the script' ELSE 'kept' END AS Effect FROM @dep;

/* Result 3: users in ONLINE databases with this name or either SID */
DECLARE @users TABLE (DatabaseName sysname, UserName sysname, UserSid varbinary(85), MapsTo nvarchar(20));
DECLARE @db sysname, @sql nvarchar(max);
DECLARE dbs CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.databases WHERE state_desc = N'ONLINE' AND is_read_only = 0;
OPEN dbs; FETCH NEXT FROM dbs INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'SELECT @d, name, sid, CASE WHEN sid = @s THEN N''source SID'' WHEN sid = @o THEN N''current SID'' ELSE N''other'' END
                 FROM ' + QUOTENAME(@db) + N'.sys.database_principals
                 WHERE type = ''S'' AND (name = @n OR sid = @s OR sid = @o);';
    INSERT @users EXEC sp_executesql @sql, N'@d sysname, @n sysname, @s varbinary(85), @o varbinary(85)', @db, @Login, @Sid, @oldSid;
    FETCH NEXT FROM dbs INTO @db;
END
CLOSE dbs; DEALLOCATE dbs;
SELECT DatabaseName, UserName, CONVERT(varchar(200), UserSid, 1) AS UserSid, MapsTo,
       CASE WHEN MapsTo = N'source SID' THEN N'maps once the login has the source SID'
            WHEN MapsTo = N'current SID' THEN N'remapped with ALTER USER ... WITH LOGIN'
            ELSE N'left alone: same name, but a SID of neither login (check by hand)' END AS Plan_
FROM @users ORDER BY DatabaseName;

IF @stop = N'' AND EXISTS (SELECT 1 FROM @dep WHERE Blocks = 1)
    SET @stop = N'Something in result 2 stops the script. Reassign ownership or close the sessions first.';
IF @stop = N'' AND @Execute = 1 AND @PasswordHash IS NULL
    SET @stop = N'@PasswordHash is not set. Paste the 0x... hash from the sp_help_revlogin output.';
IF @stop <> N''
BEGIN
    PRINT N'STOPPED: ' + @stop;
    RETURN;
END

IF @Execute = 0
BEGIN
    PRINT N'Preflight only. Set @PasswordHash and @Execute = 1 to recreate ' + @Login + N' with the source SID.';
    RETURN;
END

/* ---- the change ---- */
IF @oldSid = @Sid AND @oldHash = @PasswordHash
    PRINT N'Login already has the source SID and hash: no login change.';
ELSE
BEGIN
    PRINT N'UNDO (keep this): DROP LOGIN ' + QUOTENAME(@Login) + N'; CREATE LOGIN ' + QUOTENAME(@Login)
        + N' WITH PASSWORD = ' + CONVERT(varchar(600), @oldHash, 1) + N' HASHED, SID = ' + CONVERT(varchar(200), @oldSid, 1)
        + N', DEFAULT_DATABASE = ' + QUOTENAME(@defDb) + N', CHECK_POLICY = ' + CASE WHEN @policy = 1 THEN N'ON' ELSE N'OFF' END
        + N', CHECK_EXPIRATION = ' + CASE WHEN @expiry = 1 THEN N'ON' ELSE N'OFF' END + N';';

    DECLARE @redo nvarchar(max) = N'';
    SELECT @redo += N'ALTER SERVER ROLE ' + QUOTENAME(Name) + N' ADD MEMBER ' + QUOTENAME(@Login) + N';' + @nl
    FROM @dep WHERE Kind = N'Server role';
    SELECT @redo += sp.state_desc + N' ' + sp.permission_name + N' TO ' + QUOTENAME(@Login) + N';' + @nl
    FROM sys.server_permissions AS sp
    WHERE sp.grantee_principal_id = @pid AND sp.class = 100 AND sp.permission_name <> N'CONNECT SQL';
    SET @redo = REPLACE(@redo, N'GRANT_WITH_GRANT_OPTION ', N'GRANT ');   -- WITH GRANT OPTION is listed for review

    SET @sql = N'DROP LOGIN ' + QUOTENAME(@Login) + N';' + @nl
             + N'CREATE LOGIN ' + QUOTENAME(@Login) + N' WITH PASSWORD = ' + CONVERT(varchar(600), @PasswordHash, 1)
             + N' HASHED, SID = ' + CONVERT(varchar(200), @Sid, 1)
             + N', DEFAULT_DATABASE = ' + QUOTENAME(ISNULL(@defDb, N'master'))
             + N', CHECK_POLICY = ' + CASE WHEN @policy = 1 THEN N'ON' ELSE N'OFF' END
             + N', CHECK_EXPIRATION = ' + CASE WHEN @expiry = 1 THEN N'ON' ELSE N'OFF' END + N';' + @nl
             + CASE WHEN @disabled = 1 THEN N'ALTER LOGIN ' + QUOTENAME(@Login) + N' DISABLE;' + @nl ELSE N'' END
             + @redo;
    PRINT @sql;
    EXEC (@sql);
    PRINT N'Recreated ' + @Login + N' with the source SID.';
END

/* remap users that still carry the old (destination) SID */
DECLARE @d sysname, @u sysname;
DECLARE fix CURSOR LOCAL FAST_FORWARD FOR SELECT DatabaseName, UserName FROM @users WHERE MapsTo = N'current SID';
OPEN fix; FETCH NEXT FROM fix INTO @d, @u;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'USE ' + QUOTENAME(@d) + N'; ALTER USER ' + QUOTENAME(@u) + N' WITH LOGIN = ' + QUOTENAME(@Login) + N';';
    PRINT @sql;
    EXEC (@sql);
    FETCH NEXT FROM fix INTO @d, @u;
END
CLOSE fix; DEALLOCATE fix;
PRINT N'Done. Re-run with @Execute = 0 and check result 1 shows Yes / Yes.';
