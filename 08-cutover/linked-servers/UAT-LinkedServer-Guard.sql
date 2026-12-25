/* =====================================================================
   UAT-LinkedServer-Guard.sql                 UAT DESTINATION - e.g. NEWSQL01
   ---------------------------------------------------------------------
   Server      : the UAT destination server (never a source, never production)
   Environment : UAT
   Read-only?  : NO. Installing creates objects in DBA and master (server
                 trigger) and an Agent job. The procedures change linked
                 servers ONLY when called with @Execute = 1 (default is 0).
   Requires    : SQL Server 2022 or 2025 (CREATE OR ALTER, CONCAT_WS,
                 SESSION_CONTEXT, FOR JSON), a DBA database, sysadmin.

   WHAT IT DOES
   Makes sure no linked server on a UAT server can write to production.
   Every linked server must have a row in DBA.dbo.UatLinkedServerPolicy;
   anything without one is treated as BLOCK (deny by default).

     Action         Meaning on UAT                     Enforced as
     -------------  ---------------------------------  ---------------------------------
     REDIRECT       target is being migrated: point    re-created at the policy's UAT
                    at its UAT counterpart instead     data source, same name
     READONLY       must reach a production server     rpc out OFF, no self or per-login
                    that is NOT being migrated          mappings, one mapping for all
                                                       logins to a remote login that is
                                                       read-only on the remote server
     BLOCK          anything else that points at prod  re-created at BLOCKED-UAT.invalid,
                    (and every link with no policy)    data access OFF, rpc out OFF,
                                                       no login mappings
     ALLOW_NONPROD  target is not production           left alone unless its host is in
                                                       the production host list

   Three layers, so one mistake doesn't reach production:
     1. dbo.UatLinkedServerGuard        fixes violations (scheduled every 15 min)
     2. trg_UatLinkedServerGuard        server DDL trigger: rolls back any manual
                                        linked-server change that leaves a violation
     3. dbo.UatLinkedServerProbe        asks each live link which machine it reached
                                        and as whom (catches DNS aliases and
                                        sysadmin "read-only" logins)
   Plus dbo.UatProdPathReport for routes around linked servers (job steps,
   OPENROWSET, client aliases, SSIS environments, Ad Hoc Distributed Queries).

   WHAT "READ-ONLY" REALLY DEPENDS ON
   SQL Server has no read-only setting for a linked server. OPENQUERY sends
   any text to the remote server (OPENQUERY(L, 'EXEC dbo.WriteProc') works
   with rpc out OFF), so a READONLY link is only read-only if the remote
   login it maps to can't write. That login lives on the production server
   and is checked with Check-ReadOnlyLinkLogin.sql (PRODUCTION, read-only).
   A firewall rule from UAT to production SQL ports is the only control a
   sysadmin on UAT can't undo; this script can't provide that.

   ORDER OF USE ON A UAT SERVER
     1. Run this file in the DBA database (settings below).
     2. Load dbo.UatProdHost (production hosts) and dbo.UatLinkedServerPolicy.
        Seed query for the host list: see SEED at the end of this file.
     3. EXEC DBA.dbo.UatLinkedServerGuard;                 -- dry run: the plan
        EXEC DBA.dbo.UatLinkedServerGuard @Execute = 1;    -- apply
     4. For each READONLY link (password is never stored or printed):
        EXEC DBA.dbo.UatLinkedServerSetReadOnlyLogin @LinkedServer = N'X',
             @RemotePassword = N'...', @Execute = 1;
     5. Verify (section at the end).
   Copying linked servers from production AFTER install is safe: the trigger
   rolls back any copy that points at production, and the guard creates
   REDIRECT links from the policy.

   TEST STATUS
   Run end to end on SQL Server 2025 CU11 Linux containers (UAT, a fake
   production server, a second UAT server). Passed: install and re-install,
   dry run, enforce, trigger rollback of manual changes (create, login
   mapping, sp_serveroption), read-only login refused when sysadmin, reads
   work and INSERT / EXEC AT fail through a READONLY link, probe catching a
   DNS alias to production, Agent job failing on it, Rollback section.
   NOT yet run on Windows: client aliases (registry),
   SSISDB, real DNS/Kerberos, and Encrypt=Mandatory with real certificates.

   Microsoft documentation:
     sp_addlinkedserver   https://learn.microsoft.com/sql/relational-databases/system-stored-procedures/sp-addlinkedserver-transact-sql
     sp_addlinkedsrvlogin https://learn.microsoft.com/sql/relational-databases/system-stored-procedures/sp-addlinkedsrvlogin-transact-sql
     sp_serveroption      https://learn.microsoft.com/sql/relational-databases/system-stored-procedures/sp-serveroption-transact-sql
     DDL event groups     https://learn.microsoft.com/sql/relational-databases/triggers/ddl-event-groups
     2025 OLE DB 19 / Encrypt breaking change
                          https://learn.microsoft.com/sql/database-engine/breaking-changes-to-database-engine-features-in-sql-server-2025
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
IF OBJECT_ID(N'dbo.UatProdHost', N'U') IS NULL
    CREATE TABLE dbo.UatProdHost (
        HostName nvarchar(256) NOT NULL CONSTRAINT PK_UatProdHost PRIMARY KEY,  -- host, FQDN, or IPv4
        Note     nvarchar(400) NULL,
        AddedOn  datetime2(0)  NOT NULL CONSTRAINT DF_UatProdHost_AddedOn DEFAULT (SYSDATETIME()));
GO
IF OBJECT_ID(N'dbo.UatLinkedServerPolicy', N'U') IS NULL
    CREATE TABLE dbo.UatLinkedServerPolicy (
        LinkedServerName  sysname        NOT NULL CONSTRAINT PK_UatLinkedServerPolicy PRIMARY KEY,
        Action            varchar(15)    NOT NULL,
        TargetDataSource  nvarchar(4000) NULL,   -- REDIRECT: UAT data source; READONLY: production data source
        Provider          nvarchar(128)  NULL,   -- NULL = MSOLEDBSQL19 when the guard creates the link
        ProviderString    nvarchar(4000) NULL,   -- e.g. Encrypt=Mandatory;  never Server= / Data Source=
        CatalogName       sysname        NULL,
        RemoteLogin       sysname        NULL,   -- READONLY: read-only SQL login on the remote server
        ExpectedMachine   sysname        NULL,   -- READONLY: remote SERVERPROPERTY('MachineName') if the
                                                 -- data source is an alias; NULL = host of TargetDataSource
        Reason            nvarchar(400)  NOT NULL,
        DecidedBy         nvarchar(128)  NULL,
        DecidedOn         date           NULL,
        CONSTRAINT CK_UatLinkedServerPolicy_Action CHECK (Action IN ('REDIRECT','READONLY','BLOCK','ALLOW_NONPROD')),
        CONSTRAINT CK_UatLinkedServerPolicy_Redirect CHECK (Action <> 'REDIRECT' OR TargetDataSource IS NOT NULL),
        CONSTRAINT CK_UatLinkedServerPolicy_ReadOnly CHECK (Action <> 'READONLY' OR (TargetDataSource IS NOT NULL AND RemoteLogin IS NOT NULL)));
GO
IF OBJECT_ID(N'dbo.UatLinkedServerAudit', N'U') IS NULL
    CREATE TABLE dbo.UatLinkedServerAudit (
        AuditID      bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_UatLinkedServerAudit PRIMARY KEY,
        RunAt        datetime2(0)   NOT NULL CONSTRAINT DF_UatLinkedServerAudit_RunAt DEFAULT (SYSDATETIME()),
        RunBy        nvarchar(128)  NOT NULL CONSTRAINT DF_UatLinkedServerAudit_RunBy DEFAULT (ORIGINAL_LOGIN()),
        LinkedServer sysname        NOT NULL,
        Step         varchar(30)    NOT NULL,
        Command      nvarchar(max)  NOT NULL,   -- passwords are masked
        BeforeState  nvarchar(max)  NULL,       -- JSON: sys.servers row and mappings (no passwords)
        Executed     bit            NOT NULL,
        ErrorText    nvarchar(4000) NULL);
GO

IF OBJECT_ID(N'dbo.UatLinkedServerProbeResult', N'U') IS NULL
    CREATE TABLE dbo.UatLinkedServerProbeResult (    -- last probe run only
        LinkedServer      sysname        NOT NULL CONSTRAINT PK_UatLinkedServerProbeResult PRIMARY KEY,
        ProbedAt          datetime2(0)   NOT NULL,
        EffAction         varchar(15)    NOT NULL,
        RemoteMachine     nvarchar(256)  NULL,
        RemoteLogin       nvarchar(256)  NULL,
        IsSysadmin        int            NULL,
        HasControlServer  int            NULL,
        ProbeError        nvarchar(4000) NULL,
        PolicyRemoteLogin sysname        NULL,
        Verdict           varchar(60)    NOT NULL);
GO

/* ---------------------------------------------------------------------
   Helpers
   --------------------------------------------------------------------- */
-- Host part of a SQL data source: tcp:host.dom,1433 -> HOST.DOM ; np:\\host\pipe\x -> HOST
CREATE OR ALTER FUNCTION dbo.UatLinkHost (@DataSource nvarchar(4000))
RETURNS nvarchar(256)
AS
BEGIN
    DECLARE @s nvarchar(4000) = LTRIM(RTRIM(ISNULL(@DataSource, N'')));
    IF @s LIKE N'tcp:%'        SET @s = SUBSTRING(@s, 5, 4000);
    ELSE IF @s LIKE N'np:%'    SET @s = SUBSTRING(@s, 4, 4000);
    ELSE IF @s LIKE N'lpc:%'   SET @s = SUBSTRING(@s, 5, 4000);
    ELSE IF @s LIKE N'admin:%' SET @s = SUBSTRING(@s, 7, 4000);
    IF @s LIKE N'\\%' SET @s = SUBSTRING(@s, 3, 4000);
    DECLARE @p int = PATINDEX(N'%[,\]%', @s);
    IF @p > 0 SET @s = LEFT(@s, @p - 1);
    SET @s = LTRIM(RTRIM(@s));
    IF @s IN (N'.', N'(local)', N'localhost', N'127.0.0.1')
        SET @s = CONVERT(nvarchar(256), SERVERPROPERTY('MachineName'));
    RETURN UPPER(@s);
END;
GO
-- First label of a host name (IP addresses are returned whole)
CREATE OR ALTER FUNCTION dbo.UatShortHost (@Host nvarchar(256))
RETURNS nvarchar(256)
AS
BEGIN
    SET @Host = UPPER(LTRIM(RTRIM(ISNULL(@Host, N''))));
    IF @Host NOT LIKE N'%[^0-9.]%' RETURN @Host;
    RETURN LEFT(@Host, CHARINDEX(N'.', @Host + N'.') - 1);
END;
GO
CREATE OR ALTER FUNCTION dbo.UatIsProdHost (@Host nvarchar(256))
RETURNS bit
AS
BEGIN
    IF @Host IS NULL OR @Host = N'' RETURN 0;
    RETURN CASE WHEN EXISTS (SELECT 1 FROM dbo.UatProdHost AS h
                             WHERE UPPER(h.HostName) = UPPER(@Host)
                                OR dbo.UatShortHost(h.HostName) = dbo.UatShortHost(@Host))
                THEN 1 ELSE 0 END;
END;
GO

/* ---------------------------------------------------------------------
   The rules, in one place (used by the guard, the trigger and Verify)
   Status: OK | PENDING (READONLY link waiting for its login; unusable) | VIOLATION
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.UatLinkedServerCheck
AS
WITH s AS (
    SELECT sv.server_id, sv.name, sv.provider, sv.data_source, sv.provider_string,
           sv.is_data_access_enabled AS DataAccess, sv.is_rpc_out_enabled AS RpcOut,
           dbo.UatLinkHost(sv.data_source) AS Host
    FROM sys.servers AS sv
    WHERE sv.is_linked = 1 AND sv.server_id <> 0
), m AS (
    SELECT ll.server_id,
           COUNT(*)                                                             AS Mappings,
           SUM(CASE WHEN ll.uses_self_credential = 1 THEN 1 ELSE 0 END)         AS SelfMappings,
           SUM(CASE WHEN ll.local_principal_id <> 0 THEN 1 ELSE 0 END)          AS PerLoginMappings,
           SUM(CASE WHEN ll.uses_self_credential = 0 AND ll.remote_name IS NOT NULL THEN 1 ELSE 0 END) AS CredMappings,
           MAX(CASE WHEN ll.local_principal_id = 0 AND ll.uses_self_credential = 0 THEN ll.remote_name END) AS DefaultRemoteLogin
    FROM sys.linked_logins AS ll
    GROUP BY ll.server_id
), j AS (
    SELECT s.*, p.Action AS PolicyAction, ISNULL(p.Action, 'BLOCK') AS EffAction,
           p.TargetDataSource, p.RemoteLogin,
           dbo.UatLinkHost(p.TargetDataSource) AS PolicyHost,
           dbo.UatIsProdHost(s.Host)           AS IsProdHost,
           CASE WHEN s.provider_string LIKE N'%server=%'  OR s.provider_string LIKE N'%data source=%'
                  OR s.provider_string LIKE N'%address=%' OR s.provider_string LIKE N'%addr=%'
                THEN 1 ELSE 0 END              AS ProvStrOverride,
           ISNULL(m.Mappings, 0) AS Mappings, ISNULL(m.SelfMappings, 0) AS SelfMappings,
           ISNULL(m.PerLoginMappings, 0) AS PerLoginMappings, ISNULL(m.CredMappings, 0) AS CredMappings,
           m.DefaultRemoteLogin,
           CASE WHEN s.data_source = N'BLOCKED-UAT.invalid' AND s.DataAccess = 0 AND s.RpcOut = 0
                 AND ISNULL(m.SelfMappings, 0) = 0 AND ISNULL(m.CredMappings, 0) = 0
                THEN 1 ELSE 0 END              AS IsBlocked
    FROM s
    LEFT JOIN dbo.UatLinkedServerPolicy AS p ON p.LinkedServerName = s.name
    LEFT JOIN m ON m.server_id = s.server_id
), r AS (
    SELECT j.*,
           CONCAT_WS(N'; ',
             CASE WHEN j.PolicyAction IS NULL AND j.IsBlocked = 0
                  THEN N'no policy row, so it must be blocked' END,
             CASE WHEN j.PolicyAction = 'BLOCK' AND j.IsBlocked = 0
                  THEN N'policy BLOCK but the link is live' END,
             CASE WHEN j.EffAction IN ('REDIRECT','ALLOW_NONPROD') AND j.IsProdHost = 1
                  THEN CONCAT(N'points at production host ', j.Host, N' but policy is ', j.EffAction) END,
             CASE WHEN j.EffAction IN ('REDIRECT','READONLY') AND j.Host <> j.PolicyHost
                  THEN CONCAT(N'points at ', j.Host, N', policy says ', j.PolicyHost) END,
             CASE WHEN j.EffAction <> 'BLOCK' AND j.ProvStrOverride = 1
                  THEN N'provider string names a server (overrides the data source)' END,
             CASE WHEN j.EffAction = 'READONLY' AND j.RpcOut = 1
                  THEN N'rpc out is on' END,
             CASE WHEN j.EffAction = 'READONLY' AND j.DataAccess = 1
                   AND (j.SelfMappings > 0 OR j.PerLoginMappings > 0 OR ISNULL(j.DefaultRemoteLogin, N'') <> j.RemoteLogin)
                  THEN N'data access on without the single read-only login mapping' END
           ) AS Reasons
    FROM j
)
SELECT r.name AS LinkedServer, r.PolicyAction, r.EffAction, r.provider AS Provider, r.data_source AS DataSource,
       r.Host, r.IsProdHost, r.PolicyHost, r.DataAccess, r.RpcOut, r.Mappings, r.SelfMappings,
       r.PerLoginMappings, r.DefaultRemoteLogin, r.RemoteLogin AS PolicyRemoteLogin, r.ProvStrOverride, r.IsBlocked,
       CASE WHEN r.Reasons <> N'' THEN 'VIOLATION'
            WHEN r.EffAction = 'READONLY' AND r.DataAccess = 0 THEN 'PENDING'
            ELSE 'OK' END AS Status,
       NULLIF(r.Reasons, N'') AS Reasons
FROM r;
GO

/* ---------------------------------------------------------------------
   dbo.UatLinkedServerGuard - fixes every VIOLATION; creates missing REDIRECT links
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.UatLinkedServerGuard
    @Execute     bit = 0,   -- 0 = return the plan, change nothing
    @AdHocOff    bit = 1    -- also set 'Ad Hoc Distributed Queries' to 0 (OPENROWSET/OPENDATASOURCE)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @plan TABLE (Seq int IDENTITY(1,1), LinkedServer sysname, Step varchar(30),
                         Command nvarchar(max), BeforeState nvarchar(max), Why nvarchar(1000));
    DECLARE @name sysname, @eff varchar(15), @host nvarchar(256), @phost nvarchar(256), @pov bit,
            @reasons nvarchar(1000), @prov nvarchar(128), @before nvarchar(max), @q sysname,
            @tgt nvarchar(4000), @pprov nvarchar(128), @pstr nvarchar(4000), @pcat sysname,
            @rl sysname, @da bit, @ro bit, @fix varchar(30);

    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT k.LinkedServer, k.EffAction, k.Host, k.PolicyHost, k.ProvStrOverride, k.Reasons, k.Provider,
               k.DataAccess, k.RpcOut, p.TargetDataSource, p.Provider, p.ProviderString, p.CatalogName, p.RemoteLogin
        FROM dbo.UatLinkedServerCheck AS k
        LEFT JOIN dbo.UatLinkedServerPolicy AS p ON p.LinkedServerName = k.LinkedServer
        WHERE k.Status = 'VIOLATION';
    OPEN c;
    FETCH NEXT FROM c INTO @name, @eff, @host, @phost, @pov, @reasons, @prov, @da, @ro, @tgt, @pprov, @pstr, @pcat, @rl;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @q = REPLACE(@name, N'''', N'''''');
        SET @before = (SELECT sv.name, sv.provider, sv.product, sv.data_source, sv.provider_string, sv.catalog,
                              sv.is_data_access_enabled, sv.is_rpc_out_enabled,
                              (SELECT ISNULL(sp.name, N'(all logins)') AS local_login, ll.uses_self_credential, ll.remote_name
                               FROM sys.linked_logins AS ll
                               LEFT JOIN sys.server_principals AS sp ON sp.principal_id = ll.local_principal_id AND ll.local_principal_id <> 0
                               WHERE ll.server_id = sv.server_id FOR JSON PATH) AS mappings
                       FROM sys.servers AS sv WHERE sv.name = @name FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);

        SET @fix = CASE
            WHEN @eff = 'READONLY' AND @host = @phost AND @pov = 0 THEN 'TIGHTEN_READONLY'
            WHEN @eff = 'REDIRECT' AND dbo.UatIsProdHost(@phost) = 0
                 AND ISNULL(@pstr, N'') NOT LIKE N'%server=%' AND ISNULL(@pstr, N'') NOT LIKE N'%data source=%'
                 AND ISNULL(@pstr, N'') NOT LIKE N'%address=%' AND ISNULL(@pstr, N'') NOT LIKE N'%addr=%'
                 THEN 'RECREATE_REDIRECT'
            ELSE 'RECREATE_BLOCKED' END;

        IF @fix = 'TIGHTEN_READONLY'
        BEGIN
            IF @ro = 1
                INSERT @plan VALUES (@name, 'RPC_OUT_OFF',
                    CONCAT(N'EXEC master.dbo.sp_serveroption @server = N''', @q, N''', @optname = ''rpc out'', @optvalue = ''false'';'), @before, @reasons);
            INSERT @plan VALUES (@name, 'PROMOTION_OFF',
                CONCAT(N'EXEC master.dbo.sp_serveroption @server = N''', @q, N''', @optname = ''remote proc transaction promotion'', @optvalue = ''false'';'), @before, @reasons);
            INSERT @plan (LinkedServer, Step, Command, BeforeState, Why)
            SELECT @name, 'DROP_MAPPING',
                   CONCAT(N'EXEC master.dbo.sp_droplinkedsrvlogin @rmtsrvname = N''', @q, N''', @locallogin = ',
                          CASE WHEN ll.local_principal_id = 0 THEN N'NULL'
                               ELSE CONCAT(N'N''', REPLACE(sp.name, N'''', N''''''), N'''') END, N';'),
                   @before, N'only one mapping is allowed: all logins -> the read-only remote login'
            FROM sys.linked_logins AS ll
            JOIN sys.servers AS sv ON sv.server_id = ll.server_id AND sv.name = @name
            LEFT JOIN sys.server_principals AS sp ON sp.principal_id = ll.local_principal_id
            WHERE NOT (ll.local_principal_id = 0 AND ll.uses_self_credential = 0 AND ll.remote_name = @rl);
            IF NOT EXISTS (SELECT 1 FROM sys.linked_logins AS ll JOIN sys.servers AS sv ON sv.server_id = ll.server_id
                           WHERE sv.name = @name AND ll.local_principal_id = 0 AND ll.uses_self_credential = 0 AND ll.remote_name = @rl)
               AND @da = 1
                INSERT @plan VALUES (@name, 'DATA_ACCESS_OFF',
                    CONCAT(N'EXEC master.dbo.sp_serveroption @server = N''', @q, N''', @optname = ''data access'', @optvalue = ''false'';'),
                    @before, N'no read-only login mapping yet: run dbo.UatLinkedServerSetReadOnlyLogin');
        END
        ELSE
        BEGIN
            DECLARE @ds nvarchar(4000) = CASE WHEN @fix = 'RECREATE_REDIRECT' THEN @tgt ELSE N'BLOCKED-UAT.invalid' END;
            DECLARE @np nvarchar(128)  = CASE WHEN @fix = 'RECREATE_REDIRECT' THEN ISNULL(@pprov, N'MSOLEDBSQL19')
                                              ELSE ISNULL(NULLIF(@prov, N'SQLNCLI'), N'MSOLEDBSQL19') END;
            INSERT @plan VALUES (@name, 'DROP_SERVER',
                CONCAT(N'EXEC master.dbo.sp_dropserver @server = N''', @q, N''', @droplogins = ''droplogins'';'), @before, @reasons);
            INSERT @plan VALUES (@name, CASE WHEN @fix = 'RECREATE_REDIRECT' THEN 'CREATE_REDIRECT' ELSE 'CREATE_BLOCKED' END,
                CONCAT(N'EXEC master.dbo.sp_addlinkedserver @server = N''', @q, N''', @srvproduct = N'''', @provider = N''',
                       REPLACE(@np, N'''', N''''''), N''', @datasrc = N''', REPLACE(@ds, N'''', N''''''), N''''
                       , CASE WHEN @fix = 'RECREATE_REDIRECT' AND @pstr IS NOT NULL THEN CONCAT(N', @provstr = N''', REPLACE(@pstr, N'''', N''''''), N'''') END
                       , CASE WHEN @fix = 'RECREATE_REDIRECT' AND @pcat IS NOT NULL THEN CONCAT(N', @catalog = N''', REPLACE(@pcat, N'''', N''''''), N'''') END
                       , N';'),
                @before, CASE WHEN @fix = 'RECREATE_REDIRECT' THEN CONCAT(N'redirect to UAT ', @tgt)
                              WHEN @eff = 'REDIRECT' THEN N'policy REDIRECT target is production or provider string names a server: blocked instead'
                              ELSE ISNULL(@reasons, N'blocked') END);
            IF @fix = 'RECREATE_BLOCKED'
            BEGIN
                INSERT @plan VALUES (@name, 'BLOCK_OPTIONS',
                    CONCAT(N'EXEC master.dbo.sp_serveroption @server = N''', @q, N''', @optname = ''data access'', @optvalue = ''false''; ',
                           N'EXEC master.dbo.sp_serveroption @server = N''', @q, N''', @optname = ''rpc out'', @optvalue = ''false''; ',
                           N'EXEC master.dbo.sp_droplinkedsrvlogin @rmtsrvname = N''', @q, N''', @locallogin = NULL;'),
                    @before, N'blocked: no data access, no rpc, no login mapping');
            END
            ELSE IF @ro = 1
                INSERT @plan VALUES (@name, 'RPC_OUT_ON',
                    CONCAT(N'EXEC master.dbo.sp_serveroption @server = N''', @q, N''', @optname = ''rpc out'', @optvalue = ''true'';'),
                    @before, N'keep rpc out as it was (target is UAT)');
        END
        FETCH NEXT FROM c INTO @name, @eff, @host, @phost, @pov, @reasons, @prov, @da, @ro, @tgt, @pprov, @pstr, @pcat, @rl;
    END
    CLOSE c; DEALLOCATE c;

    /* REDIRECT links in the policy that don't exist yet */
    INSERT @plan (LinkedServer, Step, Command, BeforeState, Why)
    SELECT p.LinkedServerName, 'CREATE_REDIRECT',
           CONCAT(N'EXEC master.dbo.sp_addlinkedserver @server = N''', REPLACE(p.LinkedServerName, N'''', N''''''),
                  N''', @srvproduct = N'''', @provider = N''', REPLACE(ISNULL(p.Provider, N'MSOLEDBSQL19'), N'''', N''''''),
                  N''', @datasrc = N''', REPLACE(p.TargetDataSource, N'''', N''''''), N''''
                  , CASE WHEN p.ProviderString IS NOT NULL THEN CONCAT(N', @provstr = N''', REPLACE(p.ProviderString, N'''', N''''''), N'''') END
                  , CASE WHEN p.CatalogName IS NOT NULL THEN CONCAT(N', @catalog = N''', REPLACE(p.CatalogName, N'''', N''''''), N'''') END
                  , N';'),
           NULL, CONCAT(N'missing; policy REDIRECT to ', p.TargetDataSource)
    FROM dbo.UatLinkedServerPolicy AS p
    WHERE p.Action = 'REDIRECT'
      AND NOT EXISTS (SELECT 1 FROM sys.servers AS sv WHERE sv.name = p.LinkedServerName)
      AND dbo.UatIsProdHost(dbo.UatLinkHost(p.TargetDataSource)) = 0
      AND ISNULL(p.ProviderString, N'') NOT LIKE N'%server=%' AND ISNULL(p.ProviderString, N'') NOT LIKE N'%data source=%'
      AND ISNULL(p.ProviderString, N'') NOT LIKE N'%address=%' AND ISNULL(p.ProviderString, N'') NOT LIKE N'%addr=%';

    IF @AdHocOff = 1 AND EXISTS (SELECT 1 FROM sys.configurations WHERE name = N'Ad Hoc Distributed Queries' AND value_in_use = 1)
        INSERT @plan VALUES (N'(server)', 'ADHOC_OFF',
            N'EXEC sys.sp_configure N''show advanced options'', 1; RECONFIGURE; EXEC sys.sp_configure N''Ad Hoc Distributed Queries'', 0; RECONFIGURE;',
            NULL, N'OPENROWSET / OPENDATASOURCE can reach any server without a linked server');

    IF @Execute = 0
    BEGIN
        SELECT Seq, LinkedServer, Step, Why, Command FROM @plan ORDER BY Seq;
        SELECT LinkedServer, EffAction, Status, Reasons FROM dbo.UatLinkedServerCheck
        WHERE Status <> 'OK' ORDER BY LinkedServer;
        RETURN;
    END

    DECLARE @seq int = 0, @cmd nvarchar(max), @step varchar(30), @why nvarchar(1000), @err nvarchar(4000);
    EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = 1;
    BEGIN TRY
        WHILE 1 = 1
        BEGIN
            SELECT TOP (1) @seq = Seq, @name = LinkedServer, @step = Step, @cmd = Command, @before = BeforeState
            FROM @plan WHERE Seq > @seq ORDER BY Seq;
            IF @@ROWCOUNT = 0 BREAK;
            SET @err = NULL;
            BEGIN TRY
                EXEC sys.sp_executesql @cmd;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(N'Msg ', ERROR_NUMBER(), N': ', ERROR_MESSAGE());
            END CATCH;
            INSERT dbo.UatLinkedServerAudit (LinkedServer, Step, Command, BeforeState, Executed, ErrorText)
            VALUES (@name, @step, @cmd, @before, CASE WHEN @err IS NULL THEN 1 ELSE 0 END, @err);
        END
    END TRY
    BEGIN CATCH
        EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = NULL;
        THROW;
    END CATCH;
    EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = NULL;

    SELECT a.AuditID, a.LinkedServer, a.Step, a.Executed, a.ErrorText
    FROM dbo.UatLinkedServerAudit AS a
    WHERE a.RunAt >= DATEADD(MINUTE, -5, SYSDATETIME()) AND a.RunBy = ORIGINAL_LOGIN()
    ORDER BY a.AuditID;
    SELECT LinkedServer, EffAction, Status, Reasons FROM dbo.UatLinkedServerCheck
    WHERE Status <> 'OK' ORDER BY LinkedServer;
END;
GO

/* ---------------------------------------------------------------------
   dbo.UatLinkedServerSetReadOnlyLogin - the only way a READONLY link gets data access
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.UatLinkedServerSetReadOnlyLogin
    @LinkedServer   sysname,
    @RemotePassword nvarchar(128) = NULL,   -- password of the policy's RemoteLogin; never stored or printed
    @Execute        bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET ANSI_WARNINGS ON;
    DECLARE @tgt nvarchar(4000), @prov nvarchar(128), @pstr nvarchar(4000), @cat sysname, @rl sysname,
            @expect sysname, @phost nvarchar(256), @q sysname = REPLACE(@LinkedServer, N'''', N''''''),
            @recreate bit = 0, @cmd nvarchar(max), @steps nvarchar(max) = N'';

    SELECT @tgt = TargetDataSource, @prov = ISNULL(Provider, N'MSOLEDBSQL19'), @pstr = ProviderString,
           @cat = CatalogName, @rl = RemoteLogin, @expect = ExpectedMachine
    FROM dbo.UatLinkedServerPolicy WHERE LinkedServerName = @LinkedServer AND Action = 'READONLY';
    IF @rl IS NULL
        THROW 50010, N'No READONLY row for this linked server in dbo.UatLinkedServerPolicy.', 1;
    IF ISNULL(@pstr, N'') LIKE N'%server=%' OR ISNULL(@pstr, N'') LIKE N'%data source=%'
       OR ISNULL(@pstr, N'') LIKE N'%address=%' OR ISNULL(@pstr, N'') LIKE N'%addr=%'
        THROW 50011, N'Policy ProviderString names a server. Remove it; use TargetDataSource only.', 1;
    SET @phost  = dbo.UatLinkHost(@tgt);
    SET @expect = UPPER(ISNULL(@expect, dbo.UatShortHost(@phost)));

    IF NOT EXISTS (SELECT 1 FROM sys.servers WHERE name = @LinkedServer AND is_linked = 1)
       OR EXISTS (SELECT 1 FROM sys.servers WHERE name = @LinkedServer
                  AND (dbo.UatLinkHost(data_source) <> @phost OR ISNULL(provider_string, N'') <> ISNULL(@pstr, N'')
                       OR provider <> @prov OR ISNULL(catalog, N'') <> ISNULL(@cat, N'')))
        SET @recreate = 1;

    SET @steps = CONCAT(
        CASE WHEN @recreate = 1 THEN CONCAT(N'(re)create ', @LinkedServer, N' -> ', @tgt, N' via ', @prov, NCHAR(10)) END,
        N'rpc out OFF, rpc OFF, remote proc transaction promotion OFF', NCHAR(10),
        N'drop every login mapping; add ONE mapping: all logins -> ', @rl, N' (password masked)', NCHAR(10),
        N'data access ON, then probe: remote MachineName must be ', @expect,
        N', login must be ', @rl, N', not sysadmin, no CONTROL SERVER; otherwise data access OFF and mapping dropped');
    IF @Execute = 0
    BEGIN
        SELECT @LinkedServer AS LinkedServer, @steps AS PlannedSteps;
        RETURN;
    END
    IF @RemotePassword IS NULL
        THROW 50012, N'@RemotePassword is required with @Execute = 1.', 1;

    EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = 1;
    BEGIN TRY
        IF @recreate = 1
        BEGIN
            IF EXISTS (SELECT 1 FROM sys.servers WHERE name = @LinkedServer)
                EXEC master.dbo.sp_dropserver @server = @LinkedServer, @droplogins = 'droplogins';
            EXEC master.dbo.sp_addlinkedserver @server = @LinkedServer, @srvproduct = N'', @provider = @prov,
                 @datasrc = @tgt, @provstr = @pstr, @catalog = @cat;
        END
        EXEC master.dbo.sp_serveroption @server = @LinkedServer, @optname = 'data access', @optvalue = 'false';
        EXEC master.dbo.sp_serveroption @server = @LinkedServer, @optname = 'rpc out', @optvalue = 'false';
        EXEC master.dbo.sp_serveroption @server = @LinkedServer, @optname = 'rpc', @optvalue = 'false';
        EXEC master.dbo.sp_serveroption @server = @LinkedServer, @optname = 'remote proc transaction promotion', @optvalue = 'false';

        DECLARE @ll sysname, @lp int;
        DECLARE m CURSOR LOCAL FAST_FORWARD FOR
            SELECT ll.local_principal_id, sp.name FROM sys.linked_logins AS ll
            JOIN sys.servers AS sv ON sv.server_id = ll.server_id AND sv.name = @LinkedServer
            LEFT JOIN sys.server_principals AS sp ON sp.principal_id = ll.local_principal_id;
        OPEN m; FETCH NEXT FROM m INTO @lp, @ll;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            IF @lp = 0 SET @ll = NULL;
            EXEC master.dbo.sp_droplinkedsrvlogin @rmtsrvname = @LinkedServer, @locallogin = @ll;
            FETCH NEXT FROM m INTO @lp, @ll;
        END
        CLOSE m; DEALLOCATE m;

        EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = @LinkedServer, @useself = 'FALSE', @locallogin = NULL,
             @rmtuser = @rl, @rmtpassword = @RemotePassword;
        EXEC master.dbo.sp_serveroption @server = @LinkedServer, @optname = 'data access', @optvalue = 'true';

        DECLARE @probe TABLE (MachineName nvarchar(256), ServerName nvarchar(256), LoginName nvarchar(256),
                              IsSysadmin int, HasControlServer int);
        SET @cmd = CONCAT(N'SELECT * FROM OPENQUERY(', QUOTENAME(@LinkedServer), N', ',
             N'''SELECT CONVERT(nvarchar(256), SERVERPROPERTY(''''MachineName'''')), CONVERT(nvarchar(256), @@SERVERNAME), ',
             N'CONVERT(nvarchar(256), SUSER_SNAME()), IS_SRVROLEMEMBER(''''sysadmin''''), HAS_PERMS_BY_NAME(NULL, NULL, ''''CONTROL SERVER'''')'');');
        DECLARE @perr nvarchar(4000) = NULL;
        BEGIN TRY
            INSERT @probe EXEC sys.sp_executesql @cmd;
        END TRY
        BEGIN CATCH
            SET @perr = CONCAT(N'probe failed: Msg ', ERROR_NUMBER(), N' ', ERROR_MESSAGE());
        END CATCH;
        IF @perr IS NULL
            SELECT @perr = CONCAT_WS(N'; ',
                CASE WHEN UPPER(dbo.UatShortHost(MachineName)) <> @expect THEN CONCAT(N'reached machine ', MachineName, N', expected ', @expect) END,
                CASE WHEN LoginName <> @rl THEN CONCAT(N'remote login is ', LoginName, N', expected ', @rl) END,
                CASE WHEN IsSysadmin = 1 THEN N'remote login is sysadmin' END,
                CASE WHEN HasControlServer = 1 THEN N'remote login has CONTROL SERVER' END)
            FROM @probe;
        IF NULLIF(@perr, N'') IS NOT NULL
        BEGIN
            EXEC master.dbo.sp_serveroption @server = @LinkedServer, @optname = 'data access', @optvalue = 'false';
            EXEC master.dbo.sp_droplinkedsrvlogin @rmtsrvname = @LinkedServer, @locallogin = NULL;
            INSERT dbo.UatLinkedServerAudit (LinkedServer, Step, Command, Executed, ErrorText)
            VALUES (@LinkedServer, 'SET_READONLY_LOGIN', @steps, 0, @perr);
            EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = NULL;
            SET @perr = CONCAT(N'Left PENDING (data access off): ', @perr);
            THROW 50013, @perr, 1;
        END
        INSERT dbo.UatLinkedServerAudit (LinkedServer, Step, Command, Executed)
        VALUES (@LinkedServer, 'SET_READONLY_LOGIN', @steps, 1);
        SELECT @LinkedServer AS LinkedServer, p.*, N'OK - now run Check-ReadOnlyLinkLogin.sql on the remote server' AS NextStep
        FROM @probe AS p;
    END TRY
    BEGIN CATCH
        EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = NULL;
        THROW;
    END CATCH;
    EXEC sys.sp_set_session_context @key = N'UatLinkGuard', @value = NULL;
END;
GO

/* ---------------------------------------------------------------------
   dbo.UatLinkedServerProbe - read-only; asks each live SQL link where it landed
   Runs one SELECT of server properties on each remote server (production
   included, for READONLY links). Changes nothing anywhere.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.UatLinkedServerProbe
    @Quiet bit = 0     -- 1 = only refresh dbo.UatLinkedServerProbeResult (used by the Assert)
AS
BEGIN
    SET NOCOUNT ON;
    SET ANSI_WARNINGS ON;   -- distributed queries fail with Msg 7405 without it (Agent sessions may have it off)
    DECLARE @out TABLE (LinkedServer sysname, EffAction varchar(15), RemoteMachine nvarchar(256), RemoteLogin nvarchar(256),
                        IsSysadmin int, HasControlServer int, ProbeError nvarchar(4000));
    DECLARE @name sysname, @eff varchar(15), @cmd nvarchar(max), @err nvarchar(4000);
    DECLARE @r TABLE (MachineName nvarchar(256), LoginName nvarchar(256), IsSysadmin int, HasControlServer int);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT k.LinkedServer, k.EffAction FROM dbo.UatLinkedServerCheck AS k
        JOIN sys.servers AS sv ON sv.name = k.LinkedServer
        WHERE k.DataAccess = 1
          AND (sv.provider LIKE N'MSOLEDBSQL%' OR sv.provider LIKE N'SQLNCLI%' OR sv.provider = N'SQLOLEDB' OR sv.product = N'SQL Server');
    OPEN c; FETCH NEXT FROM c INTO @name, @eff;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        DELETE @r; SET @err = NULL;
        SET @cmd = CONCAT(N'SELECT * FROM OPENQUERY(', QUOTENAME(@name), N', ',
             N'''SELECT CONVERT(nvarchar(256), SERVERPROPERTY(''''MachineName'''')), CONVERT(nvarchar(256), SUSER_SNAME()), ',
             N'IS_SRVROLEMEMBER(''''sysadmin''''), HAS_PERMS_BY_NAME(NULL, NULL, ''''CONTROL SERVER'''')'');');
        BEGIN TRY
            INSERT @r EXEC sys.sp_executesql @cmd;
        END TRY
        BEGIN CATCH
            SET @err = CONCAT(N'Msg ', ERROR_NUMBER(), N': ', ERROR_MESSAGE());
        END CATCH;
        INSERT @out SELECT @name, @eff, r.MachineName, r.LoginName, r.IsSysadmin, r.HasControlServer, @err
                    FROM (SELECT 1 AS x) AS one LEFT JOIN @r AS r ON 1 = 1;
        FETCH NEXT FROM c INTO @name, @eff;
    END
    CLOSE c; DEALLOCATE c;

    DELETE dbo.UatLinkedServerProbeResult;
    INSERT dbo.UatLinkedServerProbeResult (LinkedServer, ProbedAt, EffAction, RemoteMachine, RemoteLogin, IsSysadmin,
                                           HasControlServer, ProbeError, PolicyRemoteLogin, Verdict)
    SELECT o.LinkedServer, SYSDATETIME(), o.EffAction, o.RemoteMachine, o.RemoteLogin, o.IsSysadmin, o.HasControlServer, o.ProbeError,
           p.RemoteLogin AS PolicyRemoteLogin,
           CASE
             WHEN o.ProbeError IS NOT NULL THEN 'UNREACHABLE'
             WHEN o.EffAction <> 'READONLY' AND dbo.UatIsProdHost(o.RemoteMachine) = 1 THEN 'VIOLATION: reaches production'
             WHEN o.EffAction = 'READONLY' AND (o.IsSysadmin = 1 OR o.HasControlServer = 1) THEN 'VIOLATION: remote login is admin'
             WHEN o.EffAction = 'READONLY' AND o.RemoteLogin <> p.RemoteLogin THEN 'VIOLATION: unexpected remote login'
             WHEN o.EffAction = 'READONLY'
                  AND UPPER(dbo.UatShortHost(o.RemoteMachine)) <> UPPER(ISNULL(p.ExpectedMachine, dbo.UatShortHost(dbo.UatLinkHost(p.TargetDataSource))))
                  THEN 'VIOLATION: reached an unexpected machine'
             ELSE 'OK' END AS Verdict
    FROM @out AS o
    LEFT JOIN dbo.UatLinkedServerPolicy AS p ON p.LinkedServerName = o.LinkedServer;

    IF @Quiet = 0
        SELECT LinkedServer, EffAction, RemoteMachine, RemoteLogin, IsSysadmin, HasControlServer, ProbeError, PolicyRemoteLogin, Verdict
        FROM dbo.UatLinkedServerProbeResult ORDER BY LinkedServer;
END;
GO

/* ---------------------------------------------------------------------
   dbo.UatProdPathReport - read-only; routes to production that bypass linked servers
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.UatProdPathReport
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @f TABLE (Area varchar(30), Item nvarchar(512), Detail nvarchar(2000));

    INSERT @f SELECT 'Server config', N'Ad Hoc Distributed Queries', N'is ON: OPENROWSET/OPENDATASOURCE can reach any server'
    FROM sys.configurations WHERE name = N'Ad Hoc Distributed Queries' AND value_in_use = 1;

    /* Agent job steps naming a production host (CmdExec, PowerShell, SSIS /SERVER, T-SQL text) */
    INSERT @f
    SELECT DISTINCT 'Agent job step', CONCAT(j.name, N' / step ', s.step_id, N' (', s.subsystem, N')'),
           CONCAT(N'mentions ', h.HostName, CASE WHEN j.enabled = 1 THEN N'; job ENABLED' ELSE N'; job disabled' END)
    FROM msdb.dbo.sysjobsteps AS s
    JOIN msdb.dbo.sysjobs AS j ON j.job_id = s.job_id
    JOIN dbo.UatProdHost AS h
      ON s.command LIKE N'%' + h.HostName + N'%'
      OR (dbo.UatShortHost(h.HostName) <> h.HostName AND s.command LIKE N'%' + dbo.UatShortHost(h.HostName) + N'%')
      OR s.server LIKE N'%' + dbo.UatShortHost(h.HostName) + N'%';

    /* SQL client aliases on this machine (an alias can send a harmless-looking name to production).
       Uses xp_regenumvalues, which is UNDOCUMENTED; Windows only. Errors are reported, not raised. */
    DECLARE @alias TABLE (AliasName nvarchar(256), AliasValue nvarchar(1000));
    BEGIN TRY
        INSERT @alias EXEC master.dbo.xp_regenumvalues N'HKEY_LOCAL_MACHINE', N'SOFTWARE\Microsoft\MSSQLServer\Client\ConnectTo';
    END TRY BEGIN CATCH END CATCH;
    BEGIN TRY
        INSERT @alias EXEC master.dbo.xp_regenumvalues N'HKEY_LOCAL_MACHINE', N'SOFTWARE\WOW6432Node\Microsoft\MSSQLServer\Client\ConnectTo';
    END TRY BEGIN CATCH END CATCH;
    INSERT @f SELECT 'Client alias', a.AliasName, CONCAT(a.AliasValue,
                     CASE WHEN EXISTS (SELECT 1 FROM dbo.UatProdHost AS h WHERE a.AliasValue LIKE N'%' + dbo.UatShortHost(h.HostName) + N'%')
                          THEN N'  <-- PRODUCTION HOST' ELSE N'' END)
    FROM @alias AS a;

    /* SSIS catalog environment variables naming a production host (sensitive values are not visible) */
    IF DB_ID(N'SSISDB') IS NOT NULL
    BEGIN
    BEGIN TRY
        INSERT @f
        EXEC sys.sp_executesql N'
            SELECT ''SSIS environment'', CONCAT(f.name, N''/'', e.name, N'' : '', v.name), CONCAT(N''mentions '', h.HostName)
            FROM SSISDB.catalog.environment_variables AS v
            JOIN SSISDB.catalog.environments AS e ON e.environment_id = v.environment_id
            JOIN SSISDB.catalog.folders AS f ON f.folder_id = e.folder_id
            JOIN DBA.dbo.UatProdHost AS h ON CONVERT(nvarchar(4000), v.value) LIKE N''%'' + DBA.dbo.UatShortHost(h.HostName) + N''%''
            WHERE v.sensitive = 0;';
    END TRY BEGIN CATCH
        INSERT @f VALUES ('SSIS environment', N'(not read)', ERROR_MESSAGE());
    END CATCH;
    END;

    /* Modules in user databases using OPENROWSET / OPENDATASOURCE */
    DECLARE @db sysname, @sql nvarchar(max);
    DECLARE d CURSOR LOCAL FAST_FORWARD FOR
        SELECT name FROM sys.databases WHERE database_id > 4 AND state = 0 AND name NOT IN (N'DBA', N'SSISDB');
    OPEN d; FETCH NEXT FROM d INTO @db;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @sql = CONCAT(N'SELECT ''Ad hoc remote call'', CONCAT(N', QUOTENAME(@db, N''''), N', N''.'', OBJECT_SCHEMA_NAME(m.object_id, DB_ID(',
                          QUOTENAME(@db, N''''), N')), N''.'', OBJECT_NAME(m.object_id, DB_ID(', QUOTENAME(@db, N''''), N'))), ',
                          N'N''uses OPENROWSET or OPENDATASOURCE'' FROM ', QUOTENAME(@db), N'.sys.sql_modules AS m ',
                          N'WHERE m.definition LIKE N''%OPENROWSET%'' OR m.definition LIKE N''%OPENDATASOURCE%'';');
        BEGIN TRY
            INSERT @f EXEC sys.sp_executesql @sql;
        END TRY BEGIN CATCH
            INSERT @f VALUES ('Ad hoc remote call', @db, ERROR_MESSAGE());
        END CATCH;
        FETCH NEXT FROM d INTO @db;
    END
    CLOSE d; DEALLOCATE d;

    /* This server itself must not be in the production list */
    INSERT @f SELECT 'Host list', h.HostName, N'this UAT server is listed as production: fix dbo.UatProdHost'
    FROM dbo.UatProdHost AS h
    WHERE dbo.UatShortHost(h.HostName) = UPPER(CONVERT(nvarchar(256), SERVERPROPERTY('MachineName')));

    SELECT Area, Item, Detail FROM @f ORDER BY Area, Item;
END;
GO

/* Raises an error if anything is in violation (for the Agent job and for scripts).
   @Probe = 1 also runs dbo.UatLinkedServerProbe (one read-only SELECT per live link) and
   fails on its VIOLATION verdicts (e.g. a DNS alias that lands on a production machine)
   and on UNREACHABLE: a live link whose landing machine can't be confirmed is not a pass. */
CREATE OR ALTER PROCEDURE dbo.UatLinkedServerAssert
    @Probe bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @msg nvarchar(2048) =
        (SELECT STRING_AGG(CONVERT(nvarchar(max), CONCAT(LinkedServer, N': ', Reasons)), N' | ')
         FROM dbo.UatLinkedServerCheck WHERE Status = 'VIOLATION');
    IF @Probe = 1
    BEGIN
        EXEC dbo.UatLinkedServerProbe @Quiet = 1;
        SELECT @msg = CONCAT_WS(N' | ', @msg,
            (SELECT STRING_AGG(CONVERT(nvarchar(max), CONCAT(LinkedServer, N': ', Verdict, N' (', RemoteMachine, N' as ', RemoteLogin, N')')), N' | ')
             FROM dbo.UatLinkedServerProbeResult WHERE Verdict LIKE 'VIOLATION%' OR Verdict = 'UNREACHABLE'));
        IF @msg = N'' SET @msg = NULL;
    END
    IF @msg IS NOT NULL
    BEGIN
        SET @msg = LEFT(CONCAT(N'UAT linked server violation(s): ', @msg), 2047);
        THROW 50020, @msg, 1;
    END
END;
GO

/* ---------------------------------------------------------------------
   Server DDL trigger (lives in master). Fires on CREATE / ALTER / DROP
   LINKED SERVER and CREATE / DROP LINKED SERVER LOGIN. After any change
   made outside the guard procedures, it rolls the change back if ANY
   linked server is then in violation. Deny by default: a new link with no
   policy row is rolled back.
   --------------------------------------------------------------------- */
USE master;
GO
CREATE OR ALTER TRIGGER trg_UatLinkedServerGuard
ON ALL SERVER
FOR DDL_LINKED_SERVER_EVENTS
AS
BEGIN
    SET NOCOUNT ON;
    IF CONVERT(int, SESSION_CONTEXT(N'UatLinkGuard')) = 1 RETURN;   -- change made by the guard procedures
    IF OBJECT_ID(N'DBA.dbo.UatLinkedServerCheck', N'V') IS NULL RETURN;
    DECLARE @msg nvarchar(2048) =
        (SELECT STRING_AGG(CONVERT(nvarchar(max), CONCAT(LinkedServer, N': ', Reasons)), N' | ')
         FROM DBA.dbo.UatLinkedServerCheck WHERE Status = 'VIOLATION');
    IF @msg IS NOT NULL
    BEGIN
        ROLLBACK;
        SET @msg = LEFT(CONCAT(N'UAT linked server guard rolled this back. ', @msg,
                    N' -- Add or fix the row in DBA.dbo.UatLinkedServerPolicy, then run DBA.dbo.UatLinkedServerGuard.'), 2047);
        RAISERROR(@msg, 16, 1);
    END
END;
GO
USE DBA;
GO

/* ---------------------------------------------------------------------
   Agent job: enforce every 15 minutes; the job FAILS if a violation remains
   or the probe finds a link landing on production (attach your usual
   failure alert/operator to it). The probe is one read-only SELECT of
   server properties per live link, production included.
   --------------------------------------------------------------------- */
DECLARE @job sysname = N'DBA - UAT LinkedServer Guard';
-- older layout (one step running both procedures): replace it. Agent was seen to skip the second
-- EXEC in one step after the guard's result sets (tested on SQL 2025 Linux Agent).
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs AS j WHERE j.name = @job
           AND NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobsteps AS s WHERE s.job_id = j.job_id AND s.step_name = N'Assert'))
    EXEC msdb.dbo.sp_delete_job @job_name = @job;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job)
BEGIN
    DECLARE @owner sysname = SUSER_SNAME(0x01);
    EXEC msdb.dbo.sp_add_job @job_name = @job, @owner_login_name = @owner,
         @description = N'Keeps UAT linked servers off production writes. See DBA.dbo.UatLinkedServerPolicy.';
    EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_name = N'Enforce', @subsystem = N'TSQL',
         @database_name = N'DBA', @command = N'EXEC dbo.UatLinkedServerGuard @Execute = 1;',
         @on_success_action = 3, @on_fail_action = 3;     -- always go on to the Assert
    EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_name = N'Assert', @subsystem = N'TSQL',
         @database_name = N'DBA', @command = N'EXEC dbo.UatLinkedServerAssert @Probe = 1;';
    EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = N'Every 15 minutes', @freq_type = 4, @freq_interval = 1,
         @freq_subday_type = 4, @freq_subday_interval = 15;
    EXEC msdb.dbo.sp_add_jobserver @job_name = @job;
END
GO

/* =====================================================================
   SEED - run on the INVENTORY server (read-only SELECT); paste the output
   into the UAT server's DBA database. Lists every inventoried instance,
   every NEW target build (production after cutover), and every link target
   the scan found. Remove rows that really are non-production.
   ---------------------------------------------------------------------
   USE SQLMigrationInventory;
   SELECT DISTINCT CONCAT('IF NOT EXISTS (SELECT 1 FROM DBA.dbo.UatProdHost WHERE HostName = N''', h.HostName,
                          ''') INSERT DBA.dbo.UatProdHost (HostName, Note) VALUES (N''', h.HostName, ''', N''', h.Src, ''');')
   FROM (
       SELECT UPPER(ServerName) AS HostName, 'inventory instance' AS Src FROM dbo.Instances
       UNION SELECT UPPER(TargetBuildName), 'new target build' FROM dbo.Instances WHERE TargetBuildName IS NOT NULL
       UNION SELECT UPPER(TargetHost), 'link scan target - delete if not production' FROM dbo.LinkedServerEdges
             WHERE TargetHost IS NOT NULL AND ISNULL(TargetClass, '') <> 'Loopback'
       UNION SELECT TargetIP, 'link scan target IP - delete if not production' FROM dbo.LinkedServerEdges
             WHERE TargetIP IS NOT NULL AND TargetIP NOT LIKE '%,%' AND ISNULL(TargetClass, '') <> 'Loopback'
   ) AS h
   WHERE h.HostName IS NOT NULL
     AND h.HostName NOT IN (N'NEWSQL01');   -- never list the UAT servers themselves
   (Instances stores ServerName as HOST or HOST\INSTANCE; strip "\INSTANCE" if present.)

   Policy rows (examples; one per linked server on the SOURCE):
   INSERT DBA.dbo.UatLinkedServerPolicy (LinkedServerName, Action, TargetDataSource, Provider, ProviderString, RemoteLogin, Reason, DecidedBy, DecidedOn)
   VALUES (N'OLDSQL01',   'REDIRECT', N'NEWSQL01', N'MSOLEDBSQL19', N'Encrypt=Mandatory', NULL, N'migrating: UAT copy', N'<your name>', '2027-01-15'),
          (N'REFSQL01',  'READONLY', N'REFSQL01',    N'MSOLEDBSQL19', N'Encrypt=Mandatory', N'uat_link_reader', N'not migrating; reads only', N'<your name>', '2027-01-15'),
          (N'FINANCE',  'BLOCK',    NULL, NULL, NULL, NULL, N'an export job writes here', N'<your name>', '2027-01-15');
   ===================================================================== */

/* =====================================================================
   VERIFY (run in DBA on the UAT server; all read-only)
   ---------------------------------------------------------------------
   1. SELECT LinkedServer, EffAction, Status, Reasons FROM dbo.UatLinkedServerCheck ORDER BY 1;
        PASS: no row with Status = 'VIOLATION'. PENDING = READONLY link with no
        login yet (data access off; unusable). Every row has a PolicyAction.
   2. EXEC dbo.UatLinkedServerAssert @Probe = 1;              PASS: completes, no error 50020.
   3. EXEC dbo.UatLinkedServerProbe;                          PASS: every Verdict = 'OK'
        (UNREACHABLE also fails the Assert: fix the link or set data access off.)
        (BLOCK and PENDING links are not probed: they have no data access).
   4. EXEC dbo.UatProdPathReport;                             PASS: no rows, or only rows you
        have reviewed (e.g. disabled jobs). Any ENABLED job naming a production host is a FAIL.
   5. Trigger is live:
        SELECT name, is_disabled FROM sys.server_triggers WHERE name = N'trg_UatLinkedServerGuard';
        PASS: one row, is_disabled = 0.
      Negative test (should FAIL with "UAT linked server guard rolled this back"):
        EXEC master.dbo.sp_addlinkedserver @server = N'ZZ_GUARD_TEST', @srvproduct = N'',
             @provider = N'MSOLEDBSQL19', @datasrc = N'<a production host>';
        SELECT COUNT(*) FROM sys.servers WHERE name = N'ZZ_GUARD_TEST';   -- PASS: 0
   6. Job: SELECT name, enabled FROM msdb.dbo.sysjobs WHERE name = N'DBA - UAT LinkedServer Guard';
        PASS: enabled = 1, and its history shows Succeeded.
   7. On each production server behind a READONLY link: Check-ReadOnlyLinkLogin.sql.

   ROLLBACK (UAT only)
   ---------------------------------------------------------------------
   Removing the guard does not reconnect anything. Each changed link's previous
   state is in dbo.UatLinkedServerAudit.BeforeState (JSON, no passwords). Putting
   a link back as it was would point UAT at production again, so it is
   deliberately not automated: rebuild it by hand from BeforeState only if you
   mean to.
     USE master;  DROP TRIGGER IF EXISTS trg_UatLinkedServerGuard ON ALL SERVER;
     IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'DBA - UAT LinkedServer Guard')
         EXEC msdb.dbo.sp_delete_job @job_name = N'DBA - UAT LinkedServer Guard';
     USE DBA;
     DROP PROCEDURE IF EXISTS dbo.UatLinkedServerGuard, dbo.UatLinkedServerSetReadOnlyLogin,
          dbo.UatLinkedServerProbe, dbo.UatProdPathReport, dbo.UatLinkedServerAssert;
     DROP VIEW IF EXISTS dbo.UatLinkedServerCheck;
     DROP TABLE IF EXISTS dbo.UatLinkedServerProbeResult;
     DROP FUNCTION IF EXISTS dbo.UatIsProdHost, dbo.UatShortHost, dbo.UatLinkHost;
     -- keep the tables (policy, host list, audit) unless you want them gone:
     -- DROP TABLE IF EXISTS dbo.UatLinkedServerAudit, dbo.UatLinkedServerPolicy, dbo.UatProdHost;
     -- If the guard turned off Ad Hoc Distributed Queries and you need it back:
     -- EXEC sp_configure 'Ad Hoc Distributed Queries', 1; RECONFIGURE;
   ===================================================================== */
GO
SET NOEXEC OFF;
GO
