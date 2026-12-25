/* =====================================================================
   Export-ServerObjects.sql              SOURCE (OLD) SERVER - PRODUCTION
                                         READ-ONLY
   ---------------------------------------------------------------------
   What it does
     Reads the source server and returns ONE result set: a T-SQL script
     that recreates, on the new server, what lives outside the user
     databases:
       1. Logins with their SIDs and password hashes (the method of
          Microsoft's sp_help_revlogin, done inline so nothing is created
          on the source), disabled state, server role membership
       2. Server-level permissions (GRANT / DENY, incl. ON LOGIN / ENDPOINT)
       3. Credentials and Agent proxies (secrets cannot be read: commented out)
       4. Linked servers, their options and login mappings
          (remote passwords cannot be read: commented out), except those
          in @ExcludeLinkedServers, which are listed as comments only
       5. Server (DDL / logon) triggers
       6. Agent operators, alerts and jobs (jobs are created DISABLED)
       7. Default databases, and the jobs to enable at cutover (commented)

   It changes nothing: SELECTs from catalog views and msdb only, no
   temp tables, no objects created. Runs on SQL Server 2008 R2 and later
   (no CONCAT, IIF, THROW, STRING_AGG). Needs sysadmin, or at least
   CONTROL SERVER plus msdb read, to see password hashes and all jobs.

   The generated script is for SQL Server 2025 (ALTER SERVER ROLE etc.)
   and is idempotent: every object is guarded with IF NOT EXISTS.
   It contains password HASHES: store it with restricted access.

   Run it with the wrapper beside it, which saves the output as
   <OutputRoot>\<Server>\<Server> - ServerObjects.sql (overwriting it):
     .\Export-ServerObjects.ps1 -ServerInstance OLDSQL01 -OutputRoot <path>
   or directly:
     sqlcmd -S OLDSQL01 -E -d master -i Export-ServerObjects.sql ^
            -o "OLDSQL01 - ServerObjects.sql" -y 0
   In SSMS: Results to Text (Ctrl+T), and under Query Options > Results
   > Text set "Maximum number of characters" to 8192 or more; long job
   steps can still be cut there, so prefer sqlcmd.

   Verify (the run passes when)
     - The output file opens with the "-- Server objects exported from"
       header and its counts match these read-only queries on the source:
         SELECT COUNT(*) FROM sys.server_principals WHERE type IN ('S','U','G')
           AND principal_id > 1 AND name NOT LIKE '##%';      -- before exclusions
         SELECT COUNT(*) FROM msdb.dbo.sysjobs;
         SELECT COUNT(*) FROM sys.servers WHERE is_linked = 1;  -- minus the
                                         -- "-- EXCLUDED" lines in section 4
     - Every section that has objects on the source has rows.
     - On the DESTINATION, run the file once, then again: the second run
       does nothing and raises no errors.
     - Lines starting "-- WARNING" are reviewed (local machine accounts,
       SQLNCLI providers, secrets to enter by hand).

   Rollback
     Nothing to roll back on the source. On the destination, objects the
     file created can be dropped (DROP LOGIN, sp_delete_job,
     sp_dropserver ... 'droplogins', DROP TRIGGER ... ON ALL SERVER).

   Not tested on 2008 R2: tested on SQL Server 2017 and 2025 containers.
   ===================================================================== */
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;     -- needed by the XML methods below (sqlcmd defaults it OFF)
SET ANSI_NULLS ON; SET ANSI_WARNINGS ON; SET ANSI_PADDING ON; SET CONCAT_NULL_YIELDS_NULL ON; SET ARITHABORT ON;

/* ---- settings ---- */
DECLARE @ExcludeLogins nvarchar(max) = N'';                        -- comma-separated, exact names
DECLARE @ExcludeJobs   nvarchar(max) = N'syspolicy_purge_history';  -- comma-separated, exact names
DECLARE @IncludeJobs   bit = 1;
DECLARE @IncludeAlerts bit = 1;
/* Linked servers NOT to rebuild on the new server (comma-separated, exact names,
   case-insensitive), per source server. They are listed in the output as comments,
   with any Agent job steps that still name them, so the definitions stay on record.
   Add one WHEN line per source server that has links you have decided to retire. */
DECLARE @ExcludeLinkedServers nvarchar(max) =
    CASE UPPER(CAST(SERVERPROPERTY('ServerName') AS nvarchar(256)))
         WHEN N'OLDSQL01' THEN N'OLD_LINK_1,OLD_LINK_2'     -- example
         ELSE N'' END;

/* ------------------------------------------------------------------ */
DECLARE @nl nvarchar(2) = NCHAR(13) + NCHAR(10);
DECLARE @machine nvarchar(256) = CAST(SERVERPROPERTY('MachineName') AS nvarchar(256));
DECLARE @out TABLE (seq int IDENTITY(1,1) PRIMARY KEY, script nvarchar(max) NOT NULL);
DECLARE @logins TABLE (principal_id int PRIMARY KEY, name sysname NOT NULL, type char(1) NOT NULL);

SET @ExcludeLogins = N',' + REPLACE(ISNULL(@ExcludeLogins, N''), N', ', N',') + N',';
SET @ExcludeJobs   = N',' + REPLACE(ISNULL(@ExcludeJobs, N''), N', ', N',') + N',';
SET @ExcludeLinkedServers = UPPER(N',' + REPLACE(ISNULL(@ExcludeLinkedServers, N''), N', ', N',') + N',');

/* Logins in scope: SQL logins, Windows logins and groups; not sa, not
   certificate-mapped (##...##), not per-service SIDs, NT AUTHORITY or BUILTIN. */
INSERT @logins (principal_id, name, type)
SELECT p.principal_id, p.name, p.type
FROM sys.server_principals p
WHERE p.type IN ('S', 'U', 'G')
  AND p.principal_id > 1
  AND p.name NOT LIKE N'##%'
  AND p.name NOT LIKE N'NT SERVICE\%'
  AND p.name NOT LIKE N'NT AUTHORITY\%'
  AND p.name NOT LIKE N'BUILTIN\%'      -- e.g. BUILTIN\Administrators as sysadmin: never carry over
  AND @ExcludeLogins NOT LIKE N'%,' + REPLACE(REPLACE(REPLACE(p.name, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') + N',%';

/* ---- header ---- */
INSERT @out (script) VALUES
 (N'/* ====================================================================='),
 (N'-- Server objects exported from ' + @@SERVERNAME + N' at ' + CONVERT(nvarchar(19), GETDATE(), 120)),
 (N'-- Source version ' + CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(30)) + N' '
     + CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) + N', collation ' + CAST(SERVERPROPERTY('Collation') AS nvarchar(128))),
 (N'-- Run on the NEW server (SQL Server 2025). Safe to re-run. Contains password hashes: restrict access.'),
 (N'-- Agent jobs are created DISABLED. On a UAT server run UAT-LinkedServer-Guard.sql BEFORE this file.'),
 (N'-- Counts: ' + CAST((SELECT COUNT(*) FROM @logins) AS nvarchar(10)) + N' logins, '
     + CAST((SELECT COUNT(*) FROM sys.servers WHERE is_linked = 1
              AND CHARINDEX(N',' + UPPER(name) + N',', @ExcludeLinkedServers) = 0) AS nvarchar(10)) + N' linked servers'
     + CASE WHEN @ExcludeLinkedServers = N',,' THEN N'' ELSE N' (after exclusions)' END + N', '
     + CAST((SELECT COUNT(*) FROM sys.credentials) AS nvarchar(10)) + N' credentials, '
     + CAST((SELECT COUNT(*) FROM sys.server_triggers WHERE is_ms_shipped = 0) AS nvarchar(10)) + N' server triggers, '
     + CAST((SELECT COUNT(*) FROM msdb.dbo.sysjobs) AS nvarchar(10)) + N' Agent jobs on the source'),
 (N'   ===================================================================== */'),
 (N'USE master;'), (N'GO');

/* ---- 1. Logins ---- */
INSERT @out (script) VALUES (N''), (N'/* ---- 1. Logins (created with DEFAULT_DATABASE = master; see section 7) ---- */');

INSERT @out (script)
SELECT
    CASE WHEN l.type IN ('U', 'G') AND l.name LIKE @machine + N'\%'
         THEN N'-- WARNING: local account of the source machine; it will not exist on the new server.' + @nl
         ELSE N'' END
  + N'IF SUSER_ID(N''' + REPLACE(l.name, N'''', N'''''') + N''') IS NULL' + @nl
  + CASE WHEN l.type IN ('U', 'G')
         THEN N'    CREATE LOGIN ' + QUOTENAME(l.name) + N' FROM WINDOWS WITH DEFAULT_DATABASE = [master]'
              + ISNULL(N', DEFAULT_LANGUAGE = ' + QUOTENAME(p.default_language_name), N'') + N';'
         ELSE N'    CREATE LOGIN ' + QUOTENAME(l.name)
              + N' WITH PASSWORD = '
              + ISNULL(CONVERT(nvarchar(max), CAST(LOGINPROPERTY(l.name, 'PasswordHash') AS varbinary(256)), 1), N'0x')
              + N' HASHED, SID = ' + CONVERT(nvarchar(max), p.sid, 1)
              + N', DEFAULT_DATABASE = [master]'
              + ISNULL(N', DEFAULT_LANGUAGE = ' + QUOTENAME(p.default_language_name), N'')
              + N', CHECK_POLICY = ' + CASE WHEN s.is_policy_checked = 1 THEN N'ON' ELSE N'OFF' END
              + N', CHECK_EXPIRATION = ' + CASE WHEN s.is_expiration_checked = 1 THEN N'ON' ELSE N'OFF' END + N';'
    END
  + CASE WHEN p.is_disabled = 1
         THEN @nl + N'ALTER LOGIN ' + QUOTENAME(l.name) + N' DISABLE;   -- disabled on the source'
         ELSE N'' END
  + @nl + N'GO'
FROM @logins l
JOIN sys.server_principals p ON p.principal_id = l.principal_id
LEFT JOIN sys.sql_logins s ON s.principal_id = l.principal_id
ORDER BY CASE l.type WHEN 'G' THEN 1 WHEN 'U' THEN 2 ELSE 3 END, l.name;

/* Server role membership (fixed roles; user-defined server roles do not exist before 2012) */
INSERT @out (script) VALUES (N''), (N'/* ---- 1b. Server role membership ---- */');

INSERT @out (script)
SELECT N'IF SUSER_ID(N''' + REPLACE(m.name, N'''', N'''''') + N''') IS NOT NULL AND NOT EXISTS ('
     + N'SELECT 1 FROM sys.server_role_members rm JOIN sys.server_principals r ON r.principal_id = rm.role_principal_id '
     + N'JOIN sys.server_principals x ON x.principal_id = rm.member_principal_id '
     + N'WHERE r.name = N''' + REPLACE(r.name, N'''', N'''''') + N''' AND x.name = N''' + REPLACE(m.name, N'''', N'''''') + N''')' + @nl
     + N'    ALTER SERVER ROLE ' + QUOTENAME(r.name) + N' ADD MEMBER ' + QUOTENAME(m.name) + N';' + @nl + N'GO'
FROM sys.server_role_members rm
JOIN sys.server_principals r ON r.principal_id = rm.role_principal_id
JOIN @logins m ON m.principal_id = rm.member_principal_id
ORDER BY r.name, m.name;

/* ---- 2. Server-level permissions ---- */
INSERT @out (script) VALUES (N''), (N'/* ---- 2. Server-level permissions (CONNECT SQL grants are implicit and left out) ---- */');

INSERT @out (script)
SELECT N'IF SUSER_ID(N''' + REPLACE(g.name, N'''', N'''''') + N''') IS NOT NULL'
     + CASE WHEN sp.class = 101 THEN N' AND SUSER_ID(N''' + REPLACE(t.name, N'''', N'''''') + N''') IS NOT NULL' ELSE N'' END
     + @nl + N'    '
     + CASE sp.state WHEN 'D' THEN N'DENY ' ELSE N'GRANT ' END
     + sp.permission_name
     + CASE sp.class WHEN 101 THEN N' ON LOGIN::' + QUOTENAME(t.name)
                     WHEN 105 THEN N' ON ENDPOINT::' + QUOTENAME(e.name)
                     ELSE N'' END
     + N' TO ' + QUOTENAME(g.name)
     + CASE sp.state WHEN 'W' THEN N' WITH GRANT OPTION' ELSE N'' END + N';' + @nl + N'GO'
FROM sys.server_permissions sp
JOIN @logins g ON g.principal_id = sp.grantee_principal_id
LEFT JOIN sys.server_principals t ON sp.class = 101 AND t.principal_id = sp.major_id
LEFT JOIN sys.endpoints e ON sp.class = 105 AND e.endpoint_id = sp.major_id
WHERE sp.state IN ('G', 'W', 'D')
  AND NOT (sp.class = 100 AND sp.permission_name = N'CONNECT SQL' AND sp.state = 'G')
  AND (sp.class <> 101 OR t.name IS NOT NULL)
  AND (sp.class <> 105 OR e.name IS NOT NULL)
ORDER BY g.name, sp.permission_name;

/* ---- 3. Credentials and proxies ---- */
INSERT @out (script) VALUES (N''), (N'/* ---- 3. Credentials and Agent proxies (secrets cannot be read: enter them and uncomment) ---- */');

INSERT @out (script)
SELECT N'-- WARNING: secret for credential ' + QUOTENAME(c.name) + N' must be entered by hand.' + @nl
     + N'-- IF NOT EXISTS (SELECT 1 FROM sys.credentials WHERE name = N''' + REPLACE(c.name, N'''', N'''''') + N''')' + @nl
     + N'--     CREATE CREDENTIAL ' + QUOTENAME(c.name) + N' WITH IDENTITY = N''' + REPLACE(c.credential_identity, N'''', N'''''')
     + N''', SECRET = N''<secret>'';' + @nl + N'-- GO'
FROM sys.credentials c
ORDER BY c.name;

INSERT @out (script)
SELECT N'-- Proxy ' + QUOTENAME(px.name) + N' uses credential ' + QUOTENAME(c.name)
     + CASE WHEN px.enabled = 0 THEN N' (disabled)' ELSE N'' END + N'. Create after its credential:' + @nl
     + N'-- IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysproxies WHERE name = N''' + REPLACE(px.name, N'''', N'''''') + N''')' + @nl
     + N'--     EXEC msdb.dbo.sp_add_proxy @proxy_name = N''' + REPLACE(px.name, N'''', N'''''')
     + N''', @credential_name = N''' + REPLACE(c.name, N'''', N'''''') + N''', @enabled = ' + CAST(px.enabled AS nvarchar(1)) + N';'
     + ISNULL((SELECT @nl + N'--     EXEC msdb.dbo.sp_grant_proxy_to_subsystem @proxy_name = N''' + REPLACE(px.name, N'''', N'''''')
                     + N''', @subsystem_id = ' + CAST(ps.subsystem_id AS nvarchar(10)) + N';'
               FROM msdb.dbo.sysproxysubsystem ps WHERE ps.proxy_id = px.proxy_id
               ORDER BY ps.subsystem_id
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
     + ISNULL((SELECT @nl + N'--     EXEC msdb.dbo.sp_grant_login_to_proxy @proxy_name = N''' + REPLACE(px.name, N'''', N'''''')
                     + N''', @login_name = N''' + REPLACE(SUSER_SNAME(pl.sid), N'''', N'''''') + N''';'
               FROM msdb.dbo.sysproxylogin pl WHERE pl.proxy_id = px.proxy_id AND SUSER_SNAME(pl.sid) IS NOT NULL
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
     + @nl + N'-- GO'
FROM msdb.dbo.sysproxies px
JOIN sys.credentials c ON c.credential_id = px.credential_id
ORDER BY px.name;

/* ---- 4. Linked servers ---- */
INSERT @out (script) VALUES (N''),
 (N'/* ---- 4. Linked servers. On UAT, UAT-LinkedServer-Guard.sql must be installed first. ----'),
 (N'   SQL Server 2025 does not ship SQLNCLI; those links are switched to MSOLEDBSQL here. Check'),
 (N'   encryption settings for links to old servers after creating them. */');

/* Excluded links: recorded as comments only, nothing is created for them */
INSERT @out (script)
SELECT N'-- EXCLUDED (not rebuilt, @ExcludeLinkedServers): ' + s.name
     + N'  provider ' + ISNULL(s.provider, N'?') + N', product ' + ISNULL(NULLIF(s.product, N''), N'-')
     + N', data source ' + ISNULL(s.data_source, N'-')
     + ISNULL((SELECT @nl + N'-- WARNING: job "' + j.name + N'" step ' + CAST(js.step_id AS nvarchar(10))
                      + N' (' + js.step_name + N') names excluded link ' + s.name + N'.'
               FROM msdb.dbo.sysjobsteps js
               JOIN msdb.dbo.sysjobs j ON j.job_id = js.job_id
               WHERE CHARINDEX(UPPER(s.name), UPPER(js.command)) > 0
               ORDER BY j.name, js.step_id
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
FROM sys.servers s
WHERE s.is_linked = 1
  AND CHARINDEX(N',' + UPPER(s.name) + N',', @ExcludeLinkedServers) > 0
ORDER BY s.name;

/* Names in the exclude list that do not exist here (a typo would otherwise go unnoticed) */
INSERT @out (script)
SELECT N'-- NOTE: excluded name ' + x.name + N' is not a linked server on this source.'
FROM (SELECT LTRIM(RTRIM(n.v.value('.', 'nvarchar(256)'))) AS name
      FROM (SELECT CAST(N'<x>' + REPLACE((SELECT SUBSTRING(@ExcludeLinkedServers, 2, LEN(@ExcludeLinkedServers) - 2) FOR XML PATH('')),
                                         N',', N'</x><x>') + N'</x>' AS xml) AS doc) d
      CROSS APPLY d.doc.nodes('/x') AS n(v)) x
WHERE x.name <> N''
  AND NOT EXISTS (SELECT 1 FROM sys.servers s WHERE s.is_linked = 1 AND UPPER(s.name) = x.name);

INSERT @out (script)
SELECT CASE WHEN s.provider LIKE N'SQLNCLI%' AND s.product <> N'SQL Server'
            THEN N'-- WARNING: source uses provider ' + s.provider + N'; changed to MSOLEDBSQL.' + @nl ELSE N'' END
     + N'IF NOT EXISTS (SELECT 1 FROM sys.servers WHERE name = N''' + REPLACE(s.name, N'''', N'''''') + N''')' + @nl
     + N'BEGIN' + @nl
     + N'    EXEC master.dbo.sp_addlinkedserver @server = N''' + REPLACE(s.name, N'''', N'''''') + N''''
     + CASE WHEN s.product = N'SQL Server'
            THEN N', @srvproduct = N''SQL Server'';'
            ELSE N', @srvproduct = ' + ISNULL(N'N''' + REPLACE(s.product, N'''', N'''''') + N'''', N'N''''')
               + N', @provider = N''' + CASE WHEN s.provider LIKE N'SQLNCLI%' THEN N'MSOLEDBSQL'
                                             ELSE REPLACE(s.provider, N'''', N'''''') END + N''''
               + ISNULL(N', @datasrc = N'''  + REPLACE(s.data_source, N'''', N'''''') + N'''', N'')
               + ISNULL(N', @location = N''' + REPLACE(s.location, N'''', N'''''') + N'''', N'')
               + ISNULL(N', @provstr = N'''  + REPLACE(s.provider_string, N'''', N'''''') + N'''', N'')
               + ISNULL(N', @catalog = N'''  + REPLACE(s.catalog, N'''', N'''''') + N'''', N'') + N';'
       END + @nl
     /* sp_addlinkedserver adds a "self" mapping for all logins; drop it if the source has none */
     + CASE WHEN NOT EXISTS (SELECT 1 FROM sys.linked_logins ll WHERE ll.server_id = s.server_id AND ll.local_principal_id = 0)
            THEN N'    EXEC master.dbo.sp_droplinkedsrvlogin @rmtsrvname = N''' + REPLACE(s.name, N'''', N'''''') + N''', @locallogin = NULL;' + @nl
            ELSE N'' END
     + N'END' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''rpc'', N'''        + CASE WHEN s.is_remote_login_enabled = 1 THEN N'true' ELSE N'false' END + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''rpc out'', N'''    + CASE WHEN s.is_rpc_out_enabled = 1 THEN N'true' ELSE N'false' END + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''data access'', N''' + CASE WHEN s.is_data_access_enabled = 1 THEN N'true' ELSE N'false' END + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''collation compatible'', N''' + CASE WHEN s.is_collation_compatible = 1 THEN N'true' ELSE N'false' END + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''use remote collation'', N''' + CASE WHEN s.uses_remote_collation = 1 THEN N'true' ELSE N'false' END + N''';' + @nl
     + CASE WHEN s.collation_name IS NOT NULL
            THEN N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''collation name'', N''' + s.collation_name + N''';' + @nl
            ELSE N'' END
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''connect timeout'', N''' + CAST(s.connect_timeout AS nvarchar(10)) + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''query timeout'', N'''   + CAST(s.query_timeout AS nvarchar(10)) + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''lazy schema validation'', N''' + CASE WHEN s.lazy_schema_validation = 1 THEN N'true' ELSE N'false' END + N''';' + @nl
     + N'EXEC master.dbo.sp_serveroption N''' + REPLACE(s.name, N'''', N'''''') + N''', N''remote proc transaction promotion'', N''' + CASE WHEN s.is_remote_proc_transaction_promotion_enabled = 1 THEN N'true' ELSE N'false' END + N''';'
     /* login mappings */
     + ISNULL((SELECT @nl +
                 CASE WHEN ll.uses_self_credential = 1
                      THEN N'EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = N''' + REPLACE(s.name, N'''', N'''''')
                           + N''', @useself = N''True'', @locallogin = ' + ISNULL(N'N''' + REPLACE(p.name, N'''', N'''''') + N'''', N'NULL') + N';'
                      WHEN ll.remote_name IS NULL
                      THEN N'EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = N''' + REPLACE(s.name, N'''', N'''''')
                           + N''', @useself = N''False'', @locallogin = ' + ISNULL(N'N''' + REPLACE(p.name, N'''', N'''''') + N'''', N'NULL')
                           + N', @rmtuser = NULL, @rmtpassword = NULL;'
                      ELSE N'-- WARNING: remote password for ' + ISNULL(p.name, N'all other logins') + N' must be entered by hand.' + @nl
                           + N'-- EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = N''' + REPLACE(s.name, N'''', N'''''')
                           + N''', @useself = N''False'', @locallogin = ' + ISNULL(N'N''' + REPLACE(p.name, N'''', N'''''') + N'''', N'NULL')
                           + N', @rmtuser = N''' + REPLACE(ll.remote_name, N'''', N'''''') + N''', @rmtpassword = N''<password>'';'
                 END
               FROM sys.linked_logins ll
               LEFT JOIN sys.server_principals p ON p.principal_id = ll.local_principal_id
               WHERE ll.server_id = s.server_id
                 AND (ll.local_principal_id = 0 OR p.principal_id IS NOT NULL)
               ORDER BY ll.local_principal_id
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
     + @nl + N'GO'
FROM sys.servers s
WHERE s.is_linked = 1
  AND CHARINDEX(N',' + UPPER(s.name) + N',', @ExcludeLinkedServers) = 0
ORDER BY s.name;

/* ---- 5. Server triggers ---- */
INSERT @out (script) VALUES (N''), (N'/* ---- 5. Server triggers (logon and server DDL triggers) ---- */');

INSERT @out (script)
SELECT CASE WHEN m.definition IS NULL
            THEN N'-- WARNING: server trigger ' + QUOTENAME(t.name) + N' is encrypted; its definition cannot be scripted.'
            ELSE N'IF NOT EXISTS (SELECT 1 FROM sys.server_triggers WHERE name = N''' + REPLACE(t.name, N'''', N'''''') + N''')' + @nl
               + N'    EXEC (N''' + REPLACE(m.definition, N'''', N'''''') + N''');' + @nl + N'GO'
               + CASE WHEN t.is_disabled = 1
                      THEN @nl + N'DISABLE TRIGGER ' + QUOTENAME(t.name) + N' ON ALL SERVER;   -- disabled on the source' + @nl + N'GO'
                      ELSE N'' END
       END
FROM sys.server_triggers t
LEFT JOIN sys.server_sql_modules m ON m.object_id = t.object_id
WHERE t.is_ms_shipped = 0 AND t.parent_class = 100
ORDER BY t.name;

/* ---- 6. Agent operators, alerts, jobs ---- */
INSERT @out (script) VALUES (N''), (N'/* ---- 6a. Agent operators (e-mail needs Database Mail set up on the new server) ---- */');

INSERT @out (script)
SELECT N'IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysoperators WHERE name = N''' + REPLACE(o.name, N'''', N'''''') + N''')' + @nl
     + N'    EXEC msdb.dbo.sp_add_operator @name = N''' + REPLACE(o.name, N'''', N'''''') + N''', @enabled = ' + CAST(o.enabled AS nvarchar(1))
     + N', @email_address = ' + ISNULL(N'N''' + REPLACE(o.email_address, N'''', N'''''') + N'''', N'NULL')
     + N', @pager_address = ' + ISNULL(N'N''' + REPLACE(o.pager_address, N'''', N'''''') + N'''', N'NULL') + N';' + @nl + N'GO'
FROM msdb.dbo.sysoperators o
ORDER BY o.name;

IF @IncludeAlerts = 1
BEGIN
    INSERT @out (script) VALUES (N''), (N'/* ---- 6b. Agent alerts and their operator notifications (alerts that run a job are noted only) ---- */');

    INSERT @out (script)
    SELECT N'IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysalerts WHERE name = N''' + REPLACE(a.name, N'''', N'''''') + N''')' + @nl
         + N'    EXEC msdb.dbo.sp_add_alert @name = N''' + REPLACE(a.name, N'''', N'''''') + N''''
         + N', @message_id = ' + CAST(a.message_id AS nvarchar(10))
         + N', @severity = ' + CAST(a.severity AS nvarchar(10))
         + N', @enabled = ' + CAST(a.enabled AS nvarchar(1))
         + N', @delay_between_responses = ' + CAST(a.delay_between_responses AS nvarchar(10))
         + N', @include_event_description_in = ' + CAST(a.include_event_description AS nvarchar(10))
         + ISNULL(N', @database_name = N''' + REPLACE(a.database_name, N'''', N'''''') + N'''', N'')
         + ISNULL(N', @event_description_keyword = N''' + REPLACE(NULLIF(a.event_description_keyword, N''), N'''', N'''''') + N'''', N'')
         + ISNULL(N', @performance_condition = N''' + REPLACE(NULLIF(a.performance_condition, N''), N'''', N'''''') + N'''', N'')
         + N';'
         + CASE WHEN a.job_id <> CAST(0x00 AS uniqueidentifier)
                THEN @nl + N'-- NOTE: on the source this alert runs job ' + ISNULL(QUOTENAME(j.name), N'(unknown)') + N'; add it with sp_update_alert @job_name.'
                ELSE N'' END
         + ISNULL((SELECT @nl + N'IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysnotifications n JOIN msdb.dbo.sysalerts x ON x.id = n.alert_id '
                         + N'JOIN msdb.dbo.sysoperators y ON y.id = n.operator_id WHERE x.name = N''' + REPLACE(a.name, N'''', N'''''')
                         + N''' AND y.name = N''' + REPLACE(o.name, N'''', N'''''') + N''')' + @nl
                         + N'    EXEC msdb.dbo.sp_add_notification @alert_name = N''' + REPLACE(a.name, N'''', N'''''')
                         + N''', @operator_name = N''' + REPLACE(o.name, N'''', N'''''') + N''', @notification_method = '
                         + CAST(n.notification_method AS nvarchar(10)) + N';'
                   FROM msdb.dbo.sysnotifications n
                   JOIN msdb.dbo.sysoperators o ON o.id = n.operator_id
                   WHERE n.alert_id = a.id
                   ORDER BY o.name
                   FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
         + @nl + N'GO'
    FROM msdb.dbo.sysalerts a
    LEFT JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
    ORDER BY a.name;
END

IF @IncludeJobs = 1
BEGIN
    INSERT @out (script) VALUES (N''),
     (N'/* ---- 6c. Agent jobs: created DISABLED, each in its own transaction. Owner falls back to sa if missing. ----'),
     (N'   A job whose step names a database that is not on this server yet is skipped with a NOT CREATED message.'),
     (N'   Check job steps for server names, file paths and shares that must change on the new server. */');

    INSERT @out (script)
    SELECT N'-- Job ' + QUOTENAME(j.name) + N': ' + CASE WHEN j.enabled = 1 THEN N'enabled' ELSE N'disabled' END + N' on the source' + @nl
         + N'IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N''' + REPLACE(j.name, N'''', N'''''') + N''')' + @nl
         + N'BEGIN TRY' + @nl
         + N'    BEGIN TRANSACTION;' + @nl
         + N'    DECLARE @jobId uniqueidentifier, @owner sysname = N''' + REPLACE(ISNULL(SUSER_SNAME(j.owner_sid), N''), N'''', N'''''') + N''', '
         + N'@op sysname = ' + ISNULL(N'N''' + REPLACE(op.name, N'''', N'''''') + N'''', N'NULL')
         + N', @lvl int = ' + CAST(j.notify_level_email AS nvarchar(10)) + N';' + @nl
         + N'    IF SUSER_ID(@owner) IS NULL SET @owner = SUSER_SNAME(0x01);' + @nl
         + N'    IF @op IS NULL OR NOT EXISTS (SELECT 1 FROM msdb.dbo.sysoperators WHERE name = @op) SELECT @op = NULL, @lvl = 0;' + @nl
         + N'    IF NOT EXISTS (SELECT 1 FROM msdb.dbo.syscategories WHERE name = N''' + REPLACE(c.name, N'''', N'''''') + N''' AND category_class = 1)' + @nl
         + N'        EXEC msdb.dbo.sp_add_category @class = N''JOB'', @type = N''LOCAL'', @name = N''' + REPLACE(c.name, N'''', N'''''') + N''';' + @nl
         + N'    EXEC msdb.dbo.sp_add_job @job_name = N''' + REPLACE(j.name, N'''', N'''''') + N''', @enabled = 0'
         + N', @description = ' + ISNULL(N'N''' + REPLACE(j.description, N'''', N'''''') + N'''', N'NULL')
         + N', @category_name = N''' + REPLACE(c.name, N'''', N'''''') + N''''
         + N', @owner_login_name = @owner, @notify_level_eventlog = ' + CAST(j.notify_level_eventlog AS nvarchar(10))
         + N', @notify_level_email = @lvl, @notify_email_operator_name = @op'
         + N', @delete_level = ' + CAST(j.delete_level AS nvarchar(10))
         + N', @job_id = @jobId OUTPUT;'
         /* steps */
         + ISNULL((SELECT @nl + N'    EXEC msdb.dbo.sp_add_jobstep @job_id = @jobId'
                         + N', @step_id = ' + CAST(st.step_id AS nvarchar(10))
                         + N', @step_name = N''' + REPLACE(st.step_name, N'''', N'''''') + N''''
                         + N', @subsystem = N''' + st.subsystem + N''''
                         + N', @command = ' + ISNULL(N'N''' + REPLACE(st.command, N'''', N'''''') + N'''', N'N''''')
                         + ISNULL(N', @database_name = N''' + REPLACE(st.database_name, N'''', N'''''') + N'''', N'')
                         + ISNULL(N', @database_user_name = N''' + REPLACE(st.database_user_name, N'''', N'''''') + N'''', N'')
                         + N', @cmdexec_success_code = ' + CAST(st.cmdexec_success_code AS nvarchar(10))
                         + N', @on_success_action = ' + CAST(st.on_success_action AS nvarchar(10))
                         + N', @on_success_step_id = ' + CAST(st.on_success_step_id AS nvarchar(10))
                         + N', @on_fail_action = ' + CAST(st.on_fail_action AS nvarchar(10))
                         + N', @on_fail_step_id = ' + CAST(st.on_fail_step_id AS nvarchar(10))
                         + N', @retry_attempts = ' + CAST(st.retry_attempts AS nvarchar(10))
                         + N', @retry_interval = ' + CAST(st.retry_interval AS nvarchar(10))
                         + ISNULL(N', @output_file_name = N''' + REPLACE(st.output_file_name, N'''', N'''''') + N'''', N'')
                         + N', @flags = ' + CAST(st.flags AS nvarchar(10))
                         + ISNULL(N', @proxy_name = N''' + REPLACE(px.name, N'''', N'''''') + N'''', N'')
                         + N';'
                   FROM msdb.dbo.sysjobsteps st
                   LEFT JOIN msdb.dbo.sysproxies px ON px.proxy_id = st.proxy_id
                   WHERE st.job_id = j.job_id
                   ORDER BY st.step_id
                   FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
         + @nl + N'    EXEC msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = ' + CAST(j.start_step_id AS nvarchar(10)) + N';'
         /* schedules */
         + ISNULL((SELECT @nl + N'    EXEC msdb.dbo.sp_add_jobschedule @job_id = @jobId'
                         + N', @name = N''' + REPLACE(sc.name, N'''', N'''''') + N''''
                         + N', @enabled = ' + CAST(sc.enabled AS nvarchar(1))
                         + N', @freq_type = ' + CAST(sc.freq_type AS nvarchar(10))
                         + N', @freq_interval = ' + CAST(sc.freq_interval AS nvarchar(10))
                         + N', @freq_subday_type = ' + CAST(sc.freq_subday_type AS nvarchar(10))
                         + N', @freq_subday_interval = ' + CAST(sc.freq_subday_interval AS nvarchar(10))
                         + N', @freq_relative_interval = ' + CAST(sc.freq_relative_interval AS nvarchar(10))
                         + N', @freq_recurrence_factor = ' + CAST(sc.freq_recurrence_factor AS nvarchar(10))
                         + N', @active_start_date = ' + CAST(sc.active_start_date AS nvarchar(10))
                         + N', @active_end_date = ' + CAST(sc.active_end_date AS nvarchar(10))
                         + N', @active_start_time = ' + CAST(sc.active_start_time AS nvarchar(10))
                         + N', @active_end_time = ' + CAST(sc.active_end_time AS nvarchar(10)) + N';'
                   FROM msdb.dbo.sysjobschedules js
                   JOIN msdb.dbo.sysschedules sc ON sc.schedule_id = js.schedule_id
                   WHERE js.job_id = j.job_id
                   ORDER BY sc.name
                   FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
         + @nl + N'    EXEC msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)'';'
         + @nl + N'    COMMIT;'
         + @nl + N'END TRY'
         + @nl + N'BEGIN CATCH'
         + @nl + N'    IF @@TRANCOUNT > 0 ROLLBACK;'
         + @nl + N'    PRINT N''NOT CREATED: job ' + REPLACE(j.name, N'''', N'''''') + N'. '' + ERROR_MESSAGE() + N'' Re-run this file once the cause is fixed (often a database not restored yet).'';'
         + @nl + N'END CATCH' + @nl + N'GO'
    FROM msdb.dbo.sysjobs j
    JOIN msdb.dbo.syscategories c ON c.category_id = j.category_id
    LEFT JOIN msdb.dbo.sysoperators op ON op.id = j.notify_email_operator_id
    WHERE @ExcludeJobs NOT LIKE N'%,' + REPLACE(REPLACE(REPLACE(j.name, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') + N',%'
      AND c.category_class = 1
    ORDER BY j.name;
END

/* ---- 7. After restore and at cutover ---- */
INSERT @out (script) VALUES (N''),
 (N'/* ---- 7a. Default databases: each applies only once its database is ONLINE, so re-run this file after cutover ---- */');

INSERT @out (script)
SELECT N'IF SUSER_ID(N''' + REPLACE(l.name, N'''', N'''''') + N''') IS NOT NULL AND DATABASEPROPERTYEX(N'''
     + REPLACE(p.default_database_name, N'''', N'''''') + N''', ''Status'') = ''ONLINE''' + @nl
     + N'    ALTER LOGIN ' + QUOTENAME(l.name) + N' WITH DEFAULT_DATABASE = ' + QUOTENAME(p.default_database_name) + N';' + @nl + N'GO'
FROM @logins l
JOIN sys.server_principals p ON p.principal_id = l.principal_id
WHERE p.default_database_name IS NOT NULL AND p.default_database_name <> N'master'
ORDER BY l.name;

IF @IncludeJobs = 1
BEGIN
    INSERT @out (script) VALUES (N''),
     (N'/* ---- 7b. AT CUTOVER ONLY: jobs that were enabled on the source. Uncomment to enable. ---- */');

    INSERT @out (script)
    SELECT N'-- EXEC msdb.dbo.sp_update_job @job_name = N''' + REPLACE(j.name, N'''', N'''''') + N''', @enabled = 1;'
    FROM msdb.dbo.sysjobs j
    JOIN msdb.dbo.syscategories c ON c.category_id = j.category_id
    WHERE j.enabled = 1 AND c.category_class = 1
      AND @ExcludeJobs NOT LIKE N'%,' + REPLACE(REPLACE(REPLACE(j.name, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') + N',%'
    ORDER BY j.name;
END

INSERT @out (script) VALUES (N''), (N'-- End of export from ' + @@SERVERNAME);

SELECT script AS [-- Export-ServerObjects.sql output] FROM @out ORDER BY seq;
