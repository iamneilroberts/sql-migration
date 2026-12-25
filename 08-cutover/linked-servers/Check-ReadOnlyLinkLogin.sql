/* =====================================================================
   Check-ReadOnlyLinkLogin.sql        PRODUCTION SERVER behind a READONLY link
   ---------------------------------------------------------------------
   Server      : the production server a UAT READONLY linked server reaches
                 (one that is NOT being migrated), e.g. the TargetDataSource
                 of a READONLY row in DBA.dbo.UatLinkedServerPolicy
   Environment : PRODUCTION
   Read-only?  : YES. Reads catalog views only. Creates no objects (temp
                 table only), changes no permissions.
   Runs on     : SQL Server 2008 R2 and later (no CONCAT, IIF, THROW,
                 STRING_AGG).

   WHAT IT DOES
   Lists every way @Login could change data or objects on this server, so
   you can prove a UAT READONLY link really is read-only. Checks:
     - server roles and server permissions (its own and public's)
     - in every online database: the user it maps to (or guest), its role
       memberships (nested roles included), and permissions granted to the
       user, its roles, public and guest
   EXECUTE matters most: a read-only login that can EXECUTE a procedure that
   writes CAN write, through OPENQUERY(L, 'EXEC ...'), even with rpc out OFF.
   Tested on SQL Server 2025 (container): a login with only db_datareader
   plus a GRANT EXECUTE ... TO public wrote a row through OPENQUERY.

   Grade per finding:
     FAIL   - can write or change objects/security (fix before UAT uses the link)
     REVIEW - may allow writes depending on code (EXECUTE on user procedures,
              non-standard roles, msdb Agent/Mail roles); decide per item
     INFO   - context (user mapping, read roles)
   PASS = no FAIL rows, and every REVIEW row looked at and accepted.
   EXECUTE grants count as INFO where the user has DENY EXECUTE at database
   scope (what Create-ReadOnlyLinkLogin.sql sets), because that DENY wins.
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @Login sysname;
SET @Login = N'uat_link_reader';      -- the policy's RemoteLogin

/* ------------------------------------------------------------------ */
DECLARE @sid varbinary(85), @db sysname, @sql nvarchar(max);
SELECT @sid = sid FROM sys.server_principals WHERE name = @Login;

IF OBJECT_ID('tempdb..#f') IS NOT NULL DROP TABLE #f;
CREATE TABLE #f (Grade varchar(6), DatabaseName sysname NULL, Area varchar(40), Item nvarchar(512), Detail nvarchar(1000));

IF @sid IS NULL
    INSERT #f VALUES ('FAIL', NULL, 'Login', @Login, N'login does not exist on this server');
ELSE
BEGIN
    INSERT #f
    SELECT 'INFO', NULL, 'Login', name,
           N'type ' + type_desc + CASE WHEN is_disabled = 1 THEN N', DISABLED' ELSE N'' END
    FROM sys.server_principals WHERE sid = @sid;

    INSERT #f
    SELECT 'FAIL', NULL, 'Server role', r.name, N'member of a fixed or user server role'
    FROM sys.server_role_members AS rm
    JOIN sys.server_principals AS r ON r.principal_id = rm.role_principal_id
    JOIN sys.server_principals AS m ON m.principal_id = rm.member_principal_id
    WHERE m.sid = @sid;

    INSERT #f
    SELECT CASE WHEN p.permission_name IN (N'CONNECT SQL', N'CONNECT ANY DATABASE', N'SELECT ALL USER SECURABLES')
                     OR p.permission_name LIKE N'VIEW %' OR p.state = 'D' THEN 'INFO' ELSE 'FAIL' END,
           NULL, 'Server permission', gp.name + N': ' + p.permission_name,
           p.state_desc + CASE WHEN p.class = 101 THEN N' on login ' + ISNULL(SUSER_NAME(p.major_id), N'?')
                               WHEN p.class = 105 THEN N' on endpoint' ELSE N'' END
    FROM sys.server_permissions AS p
    JOIN sys.server_principals AS gp ON gp.principal_id = p.grantee_principal_id
    WHERE (gp.sid = @sid OR gp.name = N'public')
      AND NOT (gp.name = N'public' AND p.permission_name IN (N'CONNECT', N'VIEW ANY DATABASE'))
      AND NOT (gp.name = N'public' AND p.class = 105);   -- default endpoint CONNECT grants

    DECLARE d CURSOR LOCAL FAST_FORWARD FOR
        SELECT name FROM sys.databases WHERE state = 0 AND name <> N'tempdb' ORDER BY name;
    OPEN d;
    FETCH NEXT FROM d INTO @db;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @sql = N'
USE ' + QUOTENAME(@db) + N';
DECLARE @uid int, @guest bit;
SELECT @uid = principal_id FROM sys.database_principals WHERE sid = @sid AND type IN (''S'',''U'',''G'');
SELECT @guest = CASE WHEN EXISTS (SELECT 1 FROM sys.database_permissions
                                  WHERE grantee_principal_id = USER_ID(''guest'') AND permission_name = ''CONNECT'' AND state IN (''G'',''W''))
                     THEN 1 ELSE 0 END;

IF @uid IS NULL AND @guest = 0 RETURN;      -- no access to this database

INSERT #f SELECT ''INFO'', DB_NAME(), ''User'',
       ISNULL(USER_NAME(@uid), N''guest''),
       CASE WHEN @uid IS NULL THEN N''no user: reaches this database through guest'' ELSE N''mapped user'' END;

/* principals whose rights apply: the user (or guest), every role it is in (nested), public */
;WITH r AS (
    SELECT ISNULL(@uid, USER_ID(''guest'')) AS principal_id
    UNION ALL
    SELECT rm.role_principal_id FROM sys.database_role_members AS rm JOIN r ON rm.member_principal_id = r.principal_id
)
SELECT DISTINCT principal_id INTO #p FROM r;
INSERT #p SELECT USER_ID(''public'') WHERE NOT EXISTS (SELECT 1 FROM #p WHERE principal_id = USER_ID(''public''));

INSERT #f
SELECT CASE WHEN dp.name IN (''db_owner'',''db_datawriter'',''db_ddladmin'',''db_securityadmin'',''db_accessadmin'') THEN ''FAIL''
            WHEN dp.name IN (''db_datareader'',''db_denydatawriter'',''db_denydatareader'') THEN ''INFO''
            ELSE ''REVIEW'' END,
       DB_NAME(), ''Database role'', dp.name, N''member (directly or through a nested role)''
FROM #p JOIN sys.database_principals AS dp ON dp.principal_id = #p.principal_id
WHERE dp.type = ''R'' AND dp.name <> ''public'';

/* a DENY EXECUTE at database scope on the user overrides every EXECUTE grant (to public too) */
DECLARE @denyExec bit;
SELECT @denyExec = CASE WHEN EXISTS (SELECT 1 FROM sys.database_permissions
                                     WHERE class = 0 AND permission_name = ''EXECUTE'' AND state = ''D''
                                       AND grantee_principal_id = ISNULL(@uid, USER_ID(''guest''))) THEN 1 ELSE 0 END;

INSERT #f
SELECT CASE
         WHEN p.state = ''D'' THEN ''INFO''
         WHEN p.permission_name = ''EXECUTE'' AND @denyExec = 1 THEN ''INFO''
         WHEN p.permission_name IN (''SELECT'',''CONNECT'',''REFERENCES'',''SHOWPLAN'') OR p.permission_name LIKE ''VIEW %'' THEN ''INFO''
         WHEN p.permission_name = ''EXECUTE'' AND p.class = 1 THEN ''REVIEW''
         ELSE ''FAIL'' END,
       DB_NAME(), ''Permission'',
       USER_NAME(p.grantee_principal_id) + N'': '' + p.permission_name + N'' '' + p.state_desc,
       CASE WHEN p.permission_name = ''EXECUTE'' AND p.state <> ''D'' AND @denyExec = 1 THEN N''(overridden by DENY EXECUTE ON DATABASE) '' ELSE N'''' END +
       CASE p.class WHEN 0 THEN N''on DATABASE''
                    WHEN 1 THEN N''on '' + ISNULL(OBJECT_SCHEMA_NAME(p.major_id) + N''.'' + OBJECT_NAME(p.major_id), N''object '' + CAST(p.major_id AS nvarchar(20)))
                                + ISNULL(N'' ('' + o.type_desc + N'')'', N'''')
                    WHEN 3 THEN N''on SCHEMA::'' + ISNULL(SCHEMA_NAME(p.major_id), N''?'')
                    ELSE N''class '' + p.class_desc END
FROM sys.database_permissions AS p
JOIN #p ON #p.principal_id = p.grantee_principal_id
LEFT JOIN sys.objects AS o ON p.class = 1 AND o.object_id = p.major_id
WHERE NOT (p.class = 0 AND p.permission_name = ''CONNECT'')
  AND NOT (p.class = 1 AND o.is_ms_shipped = 1)
  AND NOT (p.class = 1 AND o.object_id IS NULL AND p.major_id < 0);   -- system objects

DROP TABLE #p;';
        BEGIN TRY
            EXEC sys.sp_executesql @sql, N'@sid varbinary(85)', @sid = @sid;
        END TRY
        BEGIN CATCH
            INSERT #f VALUES ('REVIEW', @db, 'Not checked', ERROR_MESSAGE(), N'could not read this database');
        END CATCH;
        FETCH NEXT FROM d INTO @db;
    END
    CLOSE d;
    DEALLOCATE d;
END

SELECT Grade, DatabaseName, Area, Item, Detail
FROM #f
ORDER BY CASE Grade WHEN 'FAIL' THEN 1 WHEN 'REVIEW' THEN 2 ELSE 3 END, DatabaseName, Area, Item;

SELECT CASE WHEN EXISTS (SELECT 1 FROM #f WHERE Grade = 'FAIL') THEN 'FAIL - login can write; do not enable the UAT link'
            WHEN EXISTS (SELECT 1 FROM #f WHERE Grade = 'REVIEW') THEN 'REVIEW - no direct write rights; check each REVIEW row'
            ELSE 'PASS - read-only' END AS Verdict;
DROP TABLE #f;

/* ---------------------------------------------------------------------
   VERIFY
     Verdict row says PASS, or REVIEW with every REVIEW row accepted.
     Expected for a correctly set-up login: INFO rows only (login, user,
     db_datareader or SELECT grants, perhaps VIEW DEFINITION).
   ROLLBACK
     Nothing to roll back: the script changes nothing.
   Notes
     - Not yet run on SQL Server 2008 R2. Written to its syntax (no CONCAT,
       IIF, THROW, STRING_AGG); test on OLDSQL01 or another 2008 R2 box first.
     - Fixing a FAIL (e.g. revoking an EXECUTE granted to public) is a
       production change: it is not in this script.
   --------------------------------------------------------------------- */
