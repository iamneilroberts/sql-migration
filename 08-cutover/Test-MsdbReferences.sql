/* =====================================================================
   Test-MsdbReferences.sql
   Server:      SOURCE (e.g. OLDSQL01) - PRODUCTION
                or DESTINATION (e.g. NEWSQL01) - UAT, after a rehearsal recovery
   READ-ONLY:   SELECTs from catalog views and msdb; a #temp table in tempdb only.
   Works on SQL Server 2008 R2 and later.
   ---------------------------------------------------------------------
   What it does
     For each database in @Databases (must be ONLINE and readable), finds
     every module (procedure, function, view, trigger) that mentions msdb,
     and for each one shows:
       - what it references in msdb (from sys.sql_expression_dependencies,
         or the text around "msdb" when the reference is dynamic)
       - whether that msdb object exists on THIS server
       - the Database Mail profile or Agent job it names, if any, and
         whether that profile / job exists on THIS server
     Then lists this server's Database Mail setting, mail profiles and the
     count of Agent jobs, so the two runs can be compared.

   How to use it
     1. Run on OLDSQL01 now. That is the baseline: what SalesDB and HRDB use.
     2. On NEWSQL01, recover the copies in a rehearsal
        (EXEC DBA.dbo.LogShipCutover @Databases = N'SalesDB,HRDB', @Rehearsal = 1, @Execute = 1;),
        run the server objects file (jobs, operators) and set up Database Mail,
        then run this script there.
     3. Put each database back into log shipping:
        EXEC DBA.dbo.LogShipCutover @Databases = N'SalesDB,HRDB', @Action = 'RESET', @Execute = 1;

   Verify (passes when, on NEWSQL01)
     - Result 1 has the same rows as the OLDSQL01 run.
     - Every row shows MsdbObjectExists = Yes, and ProfileExists / JobExists
       = Yes wherever a profile or job name was found.
     - Result 2 shows 'Database Mail XPs' = 1 if any row calls sp_send_dbmail.
     Then run each procedure once in UAT (with test parameters) and check
     the mail arrives or the job starts. That last step is what proves it.

   Rollback
     Nothing to roll back: the script changes nothing.
   ===================================================================== */
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;     -- needed by the XML split below (sqlcmd defaults it OFF)
SET ANSI_NULLS ON; SET ANSI_WARNINGS ON; SET ANSI_PADDING ON; SET CONCAT_NULL_YIELDS_NULL ON; SET ARITHABORT ON;

DECLARE @Databases nvarchar(max);
SET @Databases = N'SalesDB,HRDB';          -- EDIT: comma-separated

IF OBJECT_ID('tempdb..#ref') IS NOT NULL DROP TABLE #ref;
CREATE TABLE #ref (
    DatabaseName      sysname        NOT NULL,
    ObjectName        nvarchar(300)  NOT NULL,
    ObjectType        nvarchar(60)   NULL,
    ReferencedEntity  nvarchar(300)  NULL,   -- from sys.sql_expression_dependencies
    Snippet           nvarchar(400)  NULL,   -- text around the first "msdb"
    ProfileName       nvarchar(256)  NULL,   -- literal after @profile_name, if any
    JobName           nvarchar(256)  NULL    -- literal after @job_name, if any
);

DECLARE @db sysname, @sql nvarchar(max);
DECLARE dbs CURSOR LOCAL FAST_FORWARD FOR
    SELECT name FROM sys.databases
    WHERE CHARINDEX(N',' + name + N',', N',' + REPLACE(@Databases, N' ', N'') + N',') > 0
      AND state_desc = N'ONLINE'
    ORDER BY name;
OPEN dbs;
FETCH NEXT FROM dbs INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'
USE ' + QUOTENAME(@db) + N';
SELECT DB_NAME(),
       OBJECT_SCHEMA_NAME(m.object_id) + N''.'' + OBJECT_NAME(m.object_id),
       o.type_desc,
       d.ent,
       SUBSTRING(m.definition, CASE WHEN CHARINDEX(N''msdb'', m.definition) > 120
                                    THEN CHARINDEX(N''msdb'', m.definition) - 120 ELSE 1 END, 360),
       p.v, j.v
FROM sys.sql_modules AS m
JOIN sys.objects AS o ON o.object_id = m.object_id
OUTER APPLY (SELECT TOP (1) ISNULL(sd.referenced_schema_name + N''.'', N'''') + sd.referenced_entity_name AS ent
             FROM sys.sql_expression_dependencies AS sd
             WHERE sd.referencing_id = m.object_id AND sd.referenced_database_name = N''msdb''
             ORDER BY sd.referenced_entity_name) AS d
OUTER APPLY (SELECT CHARINDEX(N''@profile_name'', m.definition) AS at) AS pa
OUTER APPLY (SELECT CASE WHEN pa.at > 0 THEN
                 SUBSTRING(m.definition, CHARINDEX(N'''''''', m.definition, pa.at) + 1,
                           CHARINDEX(N'''''''', m.definition, CHARINDEX(N'''''''', m.definition, pa.at) + 1)
                           - CHARINDEX(N'''''''', m.definition, pa.at) - 1) END AS v) AS p
OUTER APPLY (SELECT CHARINDEX(N''@job_name'', m.definition) AS at) AS ja
OUTER APPLY (SELECT CASE WHEN ja.at > 0 THEN
                 SUBSTRING(m.definition, CHARINDEX(N'''''''', m.definition, ja.at) + 1,
                           CHARINDEX(N'''''''', m.definition, CHARINDEX(N'''''''', m.definition, ja.at) + 1)
                           - CHARINDEX(N'''''''', m.definition, ja.at) - 1) END AS v) AS j
WHERE m.definition LIKE N''%msdb%'';';
    BEGIN TRY
        INSERT #ref (DatabaseName, ObjectName, ObjectType, ReferencedEntity, Snippet, ProfileName, JobName)
        EXEC (@sql);
    END TRY
    BEGIN CATCH
        INSERT #ref (DatabaseName, ObjectName, ObjectType, Snippet)
        VALUES (@db, N'(could not read)', NULL, ERROR_MESSAGE());
    END CATCH;
    FETCH NEXT FROM dbs INTO @db;
END
CLOSE dbs; DEALLOCATE dbs;

/* Databases asked for but not readable here (RESTORING on a log shipping target, missing...) */
SELECT N'NOT CHECKED' AS Result, x.name AS DatabaseName,
       ISNULL((SELECT state_desc FROM sys.databases WHERE name = x.name), N'not on this server') AS State
FROM (SELECT LTRIM(RTRIM(n.v.value('.', 'nvarchar(256)'))) AS name
      FROM (SELECT CAST(N'<x>' + REPLACE((SELECT @Databases FOR XML PATH('')), N',', N'</x><x>') + N'</x>' AS xml) AS doc) AS d
      CROSS APPLY d.doc.nodes('/x') AS n(v)) AS x
WHERE x.name <> N''
  AND NOT EXISTS (SELECT 1 FROM sys.databases WHERE name = x.name AND state_desc = N'ONLINE');

/* Result 1: the references, checked against THIS server */
SELECT @@SERVERNAME AS ServerName, r.DatabaseName, r.ObjectName, r.ObjectType,
       r.ReferencedEntity,
       CASE WHEN r.ReferencedEntity IS NULL THEN N'n/a (dynamic: see snippet)'
            WHEN OBJECT_ID(N'msdb.' + CASE WHEN CHARINDEX(N'.', r.ReferencedEntity) > 0
                                           THEN r.ReferencedEntity ELSE N'dbo.' + r.ReferencedEntity END) IS NOT NULL
            THEN N'Yes' ELSE N'NO' END AS MsdbObjectExists,
       r.ProfileName,
       CASE WHEN r.ProfileName IS NULL THEN NULL
            WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profile p WHERE p.name = r.ProfileName) THEN N'Yes' ELSE N'NO' END AS ProfileExists,
       r.JobName,
       CASE WHEN r.JobName IS NULL THEN NULL
            WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobs sj WHERE sj.name = r.JobName) THEN N'Yes' ELSE N'NO' END AS JobExists,
       REPLACE(REPLACE(r.Snippet, NCHAR(13), N' '), NCHAR(10), N' ') AS Snippet
FROM #ref AS r
ORDER BY r.DatabaseName, r.ObjectName;

/* Result 2: this server's Database Mail and Agent context */
SELECT N'Database Mail XPs' AS Item, CAST(value_in_use AS nvarchar(20)) AS Value
FROM sys.configurations WHERE name = N'Database Mail XPs'
UNION ALL
SELECT N'Mail profile' + CASE WHEN pp.is_default = 1 THEN N' (public default)' ELSE N'' END, p.name
FROM msdb.dbo.sysmail_profile AS p
LEFT JOIN msdb.dbo.sysmail_principalprofile AS pp ON pp.profile_id = p.profile_id AND pp.is_default = 1
UNION ALL
SELECT N'Agent jobs', CAST(COUNT(*) AS nvarchar(20)) FROM msdb.dbo.sysjobs;

DROP TABLE #ref;
