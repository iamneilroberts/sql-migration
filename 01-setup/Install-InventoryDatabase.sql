/* =====================================================================
   Install-InventoryDatabase.sql
   Server:      the inventory server (one central server, SQL Server 2016 SP1 or later).
                Never run it on a server you are migrating away from.
   Read-only:   NO. It creates one new database.
   ---------------------------------------------------------------------
   What it does
     Creates the database SQLMigrationInventory, with the tables, views and
     procedures that every other script here uses. Files go to the
     instance's default data and log folders. No other database is changed.
     If SQLMigrationInventory already exists, it stops and changes nothing,
     so an accidental second run is safe. There is no dry run.

   Permission:  CREATE ANY DATABASE (or sysadmin).

   Verify:      see the end of the script. Expect 56 tables,
                30 views, 7 procedures.
   Rollback:    DROP DATABASE SQLMigrationInventory;   -- deletes everything collected
   ===================================================================== */
USE [master];
GO
SET NOEXEC OFF;
GO
IF DB_ID(N'SQLMigrationInventory') IS NOT NULL
BEGIN
    RAISERROR('SQLMigrationInventory already exists on this server. Nothing was changed.', 16, 1);
    SET NOEXEC ON;     -- skip everything below
END
ELSE IF CAST(PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), 4) AS int) < 13
BEGIN
    RAISERROR('The inventory server must be SQL Server 2016 SP1 or later. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO
CREATE DATABASE [SQLMigrationInventory];
GO
ALTER DATABASE [SQLMigrationInventory] SET COMPATIBILITY_LEVEL = 130;
GO
ALTER DATABASE [SQLMigrationInventory] SET RECOVERY SIMPLE;
GO
USE [SQLMigrationInventory]
GO
/* Schema [stg] */
CREATE SCHEMA [stg]
GO
/* Table [dbo].[Instances] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Instances](
	[InstanceID] [int] IDENTITY(1,1) NOT NULL,
	[ServerName] [sysname] NOT NULL,
	[InstanceName] [sysname] NULL,
	[Environment] [varchar](20) NULL,
	[SqlVersion] [varchar](500) NULL,
	[ProductVersion] [varchar](50) NULL,
	[Edition] [varchar](200) NULL,
	[WindowsVersion] [varchar](200) NULL,
	[CpuCount] [int] NULL,
	[MemoryGB] [decimal](18, 2) NULL,
	[ServerCollation] [sysname] NULL,
	[ServiceAccount] [nvarchar](256) NULL,
	[SqlPort] [int] NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
	[SqlInstanceName] [sysname] NULL,
	[MajorVersion] [int] NULL,
	[BuildNumber] [varchar](50) NULL,
	[IsClustered] [bit] NULL,
	[IsAGEnabled] [bit] NULL,
	[IsNamedInstance] [bit] NULL,
	[CollectionStatus] [varchar](20) NULL,
	[LastInventoryDate] [datetime2](7) NULL,
	[LastInventoryError] [nvarchar](4000) NULL,
	[InScope] [bit] NOT NULL,
	[TargetBuildName] [sysname] NULL,
	[TargetVersion] [varchar](50) NULL,
	[MigrationWave] [varchar](20) NULL,
	[CutoverApproach] [varchar](30) NOT NULL,
	[PlannedCutover] [datetime2](0) NULL,
 CONSTRAINT [PK_Instances] PRIMARY KEY CLUSTERED 
(
	[InstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[ServerTlsReadiness] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ServerTlsReadiness](
	[InstanceID] [int] NOT NULL,
	[SqlBuild] [varchar](20) NOT NULL,
	[SqlServicePack] [varchar](10) NULL,
	[SqlEdition] [nvarchar](128) NULL,
	[SqlTls12Capable] [varchar](10) NOT NULL,
	[SqlTls12Basis] [nvarchar](400) NULL,
	[OsCaption] [nvarchar](200) NULL,
	[SchannelTls10Client] [varchar](20) NULL,
	[SchannelTls10Server] [varchar](20) NULL,
	[SchannelTls12Client] [varchar](20) NULL,
	[SchannelTls12Server] [varchar](20) NULL,
	[ClientDrivers] [nvarchar](400) NULL,
	[BuildCheckedDate] [datetime] NOT NULL,
	[SchannelCheckedDate] [datetime] NULL,
	[Notes] [nvarchar](max) NULL,
	[NewToOldTls12] [varchar](12) NULL,
	[NewToOldTestID] [int] NULL,
	[NewToOldTestDate] [datetime] NULL,
	[OldToNewTls12] [varchar](12) NULL,
	[OldToNewTestID] [int] NULL,
	[OldToNewTestDate] [datetime] NULL,
	[Tls12Cause] [nvarchar](400) NULL,
	[Tls12Remediation] [nvarchar](400) NULL,
 CONSTRAINT [PK_ServerTlsReadiness] PRIMARY KEY CLUSTERED 
(
	[InstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[LinkedServerEdges] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[LinkedServerEdges](
	[EdgeID] [int] IDENTITY(1,1) NOT NULL,
	[ScanTime] [datetime2](0) NOT NULL,
	[Caller] [nvarchar](256) NOT NULL,
	[CallerServerName] [nvarchar](256) NULL,
	[CallerVersion] [varchar](30) NULL,
	[CallerInMigration] [bit] NULL,
	[LinkName] [sysname] NOT NULL,
	[Provider] [nvarchar](128) NULL,
	[Product] [nvarchar](128) NULL,
	[DataSource] [nvarchar](4000) NULL,
	[ProviderString] [nvarchar](4000) NULL,
	[TargetKind] [varchar](30) NULL,
	[TargetHost] [nvarchar](256) NULL,
	[TargetInstanceName] [nvarchar](128) NULL,
	[TargetIP] [varchar](200) NULL,
	[TargetMatchedInstance] [nvarchar](256) NULL,
	[TargetClass] [varchar](40) NULL,
	[ViaClientAlias] [nvarchar](400) NULL,
	[RpcOut] [bit] NULL,
	[DataAccess] [bit] NULL,
	[Modified] [datetime] NULL,
 CONSTRAINT [PK_LinkedServerEdges] PRIMARY KEY CLUSTERED 
(
	[EdgeID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* View [dbo].[vw_LinkDependencies] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ===================================================================== 3. Views */
/*  Link roles
      Loopback / Dead or unresolved / Non-SQL - as classified by the scan
      DBA          - link name ends in -DBA
      DBA fan-out  - caller links to 10+ scanned instances. These look like
                     administration link sets (often all created on the same day),
                     not application dependencies. "(verify)" until usage is checked.
      Application  - everything else: these drive wave order.
*/
CREATE   VIEW [dbo].[vw_LinkDependencies]
AS
WITH latest AS
(
    SELECT * FROM dbo.LinkedServerEdges
    WHERE ScanTime = (SELECT MAX(ScanTime) FROM dbo.LinkedServerEdges)
),
fan AS
(
    SELECT Caller, COUNT(DISTINCT TargetMatchedInstance) AS ScannedTargets
    FROM latest
    WHERE TargetClass IN ('Migration group','Other scanned instance')
    GROUP BY Caller
)
SELECT  l.ScanTime, l.Caller, ci.InstanceID AS CallerInstanceID, ISNULL(ci.InScope, 0) AS CallerInScope,
        ci.MigrationWave AS CallerWave,
        l.LinkName, l.Provider, l.DataSource, l.TargetKind, l.TargetClass,
        l.TargetMatchedInstance AS Target, ti.InstanceID AS TargetInstanceID, ISNULL(ti.InScope, 0) AS TargetInScope,
        ti.MigrationWave AS TargetWave,
        l.TargetHost, l.TargetInstanceName, l.ViaClientAlias, l.RpcOut, l.DataAccess, l.Modified,
        ISNULL(f.ScannedTargets, 0) AS CallerScannedTargets,
        CASE
            WHEN l.TargetClass = 'Loopback'                 THEN 'Loopback'
            WHEN l.TargetClass = 'Unresolved'               THEN 'Dead/unresolved'
            WHEN ISNULL(l.TargetKind, '') <> 'SQL'          THEN 'Non-SQL'
            WHEN l.LinkName LIKE N'%-DBA'                   THEN 'DBA'
            WHEN ISNULL(f.ScannedTargets, 0) >= 10          THEN 'DBA fan-out (verify)'
            ELSE 'Application'
        END AS LinkRole,
        ctr.SqlTls12Capable  AS CallerSqlTls12,  ctr.OsCaption AS CallerOs,  ctr.SchannelTls12Client AS CallerOsTls12Client,
        ttr.SqlTls12Capable  AS TargetSqlTls12,  ttr.OsCaption AS TargetOs,  ttr.SchannelTls12Server AS TargetOsTls12Server
FROM latest AS l
LEFT JOIN dbo.Instances          AS ci  ON ci.ServerName = l.Caller
LEFT JOIN dbo.Instances          AS ti  ON ti.ServerName = l.TargetMatchedInstance
LEFT JOIN fan                    AS f   ON f.Caller = l.Caller
LEFT JOIN dbo.ServerTlsReadiness AS ctr ON ctr.InstanceID = ci.InstanceID
LEFT JOIN dbo.ServerTlsReadiness AS ttr ON ttr.InstanceID = ti.InstanceID;
GO
/* View [dbo].[vw_LinkOutsideTargets] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_LinkOutsideTargets]
AS
SELECT  ISNULL(d.Target, d.TargetHost + CASE WHEN d.TargetInstanceName <> 'MSSQLSERVER'
                                             THEN N'\' + d.TargetInstanceName ELSE N'' END) AS OutsideTarget,
        d.TargetClass,
        COUNT(*) AS Links,
        STRING_AGG(CAST(d.Caller + N' (' + d.LinkRole + N')' AS nvarchar(max)), N', ')
            WITHIN GROUP (ORDER BY d.Caller) AS Callers,
        MAX(CASE WHEN d.LinkRole = 'Application' THEN 1 ELSE 0 END) AS HasApplicationCaller
FROM dbo.vw_LinkDependencies AS d
WHERE d.CallerInScope = 1
  AND d.TargetKind = 'SQL'
  AND d.TargetClass IN ('SQL - not scanned','Other scanned instance','Unresolved')
  AND d.TargetInScope = 0
GROUP BY ISNULL(d.Target, d.TargetHost + CASE WHEN d.TargetInstanceName <> 'MSSQLSERVER'
                                              THEN N'\' + d.TargetInstanceName ELSE N'' END), d.TargetClass;
GO
/* Table [dbo].[InventoryExecution] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[InventoryExecution](
	[ExecutionID] [bigint] IDENTITY(1,1) NOT NULL,
	[ExecutionGuid] [uniqueidentifier] NOT NULL,
	[ExecutionName] [nvarchar](200) NULL,
	[ExecutionType] [varchar](50) NOT NULL,
	[StartedBy] [nvarchar](256) NULL,
	[StartedDate] [datetime2](3) NOT NULL,
	[EndedDate] [datetime2](3) NULL,
	[Status] [varchar](25) NOT NULL,
	[SourceFile] [nvarchar](1000) NULL,
	[ServerCount] [int] NULL,
	[Notes] [nvarchar](max) NULL,
 CONSTRAINT [PK_InventoryExecution] PRIMARY KEY CLUSTERED 
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[InventoryExecutionDetail] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[InventoryExecutionDetail](
	[ExecutionDetailID] [bigint] IDENTITY(1,1) NOT NULL,
	[ExecutionID] [bigint] NOT NULL,
	[ServerName] [sysname] NOT NULL,
	[InstanceName] [sysname] NULL,
	[CollectionStarted] [datetime2](3) NOT NULL,
	[CollectionEnded] [datetime2](3) NULL,
	[Status] [varchar](25) NOT NULL,
	[RecordsCollected] [int] NULL,
	[ErrorMessage] [nvarchar](max) NULL,
 CONSTRAINT [PK_InventoryExecutionDetail] PRIMARY KEY CLUSTERED 
(
	[ExecutionDetailID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_InventoryExecutionSummary] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/******************************************************************************
Views
******************************************************************************/

CREATE   VIEW [dbo].[vw_InventoryExecutionSummary]
AS
SELECT
      ie.ExecutionID
    , ie.ExecutionGuid
    , ie.ExecutionName
    , ie.ExecutionType
    , ie.StartedDate
    , ie.EndedDate
    , ie.Status
    , COUNT(DISTINCT ied.ServerName) AS ServersProcessed
FROM dbo.InventoryExecution ie
LEFT JOIN dbo.InventoryExecutionDetail ied
    ON ie.ExecutionID = ied.ExecutionID
GROUP BY
      ie.ExecutionID
    , ie.ExecutionGuid
    , ie.ExecutionName
    , ie.ExecutionType
    , ie.StartedDate
    , ie.EndedDate
    , ie.Status;
GO
/* View [dbo].[vw_LatestInventoryExecution] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_LatestInventoryExecution]
AS
SELECT TOP (1)
       ExecutionID,
       ExecutionGuid,
       ExecutionName,
       ExecutionType,
       StartedDate,
       EndedDate,
       Status
FROM dbo.InventoryExecution
WHERE Status = 'Completed'
ORDER BY StartedDate DESC;
GO
/* Table [dbo].[Databases] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Databases](
	[DatabaseID] [int] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[DatabaseName] [sysname] NOT NULL,
	[OwnerName] [sysname] NULL,
	[StateDesc] [varchar](50) NULL,
	[RecoveryModel] [varchar](50) NULL,
	[CompatibilityLevel] [int] NULL,
	[DataSizeGB] [decimal](18, 2) NULL,
	[LogSizeGB] [decimal](18, 2) NULL,
	[LastFullBackup] [datetime] NULL,
	[LastDiffBackup] [datetime] NULL,
	[LastLogBackup] [datetime] NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
	[InScope] [bit] NOT NULL,
	[ScopeNote] [nvarchar](500) NULL,
	[AssessmentWaived] [bit] NOT NULL,
	[AssessmentWaiverNote] [nvarchar](500) NULL,
 CONSTRAINT [PK_Databases] PRIMARY KEY CLUSTERED 
(
	[DatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* View [dbo].[vw_PilotMigrationInventory] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE VIEW [dbo].[vw_PilotMigrationInventory]
AS
SELECT
    i.ServerName,
    d.DatabaseName,
    d.DataSizeGB,
    d.LogSizeGB,
    d.RecoveryModel,
    d.CompatibilityLevel,
    d.LastFullBackup
FROM dbo.Instances i
JOIN dbo.Databases d
    ON i.InstanceID = d.InstanceID;
GO
/* View [dbo].[vw_InstanceSummary] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE VIEW [dbo].[vw_InstanceSummary]
AS
SELECT
    i.ServerName,
    COUNT(d.DatabaseID) AS DatabaseCount,
    SUM(d.DataSizeGB) AS TotalDataGB,
    SUM(d.LogSizeGB) AS TotalLogGB,
    MAX(d.LastFullBackup) AS LatestBackup
FROM dbo.Instances i
JOIN dbo.Databases d
    ON i.InstanceID = d.InstanceID
GROUP BY i.ServerName;
GO
/* Table [dbo].[Dependencies] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Dependencies](
	[DependencyID] [bigint] IDENTITY(1,1) NOT NULL,
	[DatabaseID] [int] NOT NULL,
	[DependencyType] [varchar](50) NOT NULL,
	[DependencyName] [nvarchar](512) NOT NULL,
	[DependencyDetails] [nvarchar](max) NULL,
	[RiskLevel] [varchar](20) NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_Dependencies] PRIMARY KEY CLUSTERED 
(
	[DependencyID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_MigrationRisk] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE   VIEW [dbo].[vw_MigrationRisk]
AS
SELECT
    i.ServerName,
    d.DatabaseName,
    COUNT(dep.DependencyID) AS DependencyCount,
    SUM(
        CASE dep.RiskLevel
            WHEN 'High' THEN 10
            WHEN 'Medium' THEN 5
            WHEN 'Low' THEN 1
            ELSE 0
        END
    ) AS RiskScore
FROM dbo.Databases d
LEFT JOIN dbo.Dependencies dep
    ON d.DatabaseID = dep.DatabaseID
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID
GROUP BY
    i.ServerName,
    d.DatabaseName;
GO
/* Table [dbo].[ReadinessActions] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ReadinessActions](
	[ActionID] [int] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NULL,
	[DatabaseID] [int] NULL,
	[DatabaseKey]  AS (isnull([DatabaseID],(0))) PERSISTED NOT NULL,
	[ActionKey] [varchar](100) NOT NULL,
	[Category] [varchar](20) NOT NULL,
	[Blocking] [bit] NOT NULL,
	[Description] [nvarchar](500) NOT NULL,
	[ItemCount] [int] NULL,
	[Owner] [nvarchar](200) NULL,
	[Status] [varchar](20) NOT NULL,
	[DueDate] [date] NULL,
	[Notes] [nvarchar](max) NULL,
	[Source] [varchar](10) NOT NULL,
	[CreatedDate] [datetime2](0) NOT NULL,
	[LastSeenDate] [datetime2](0) NULL,
	[ClosedDate] [datetime2](0) NULL,
	[Phase] [varchar](20) NULL,
	[ObjectRef] [nvarchar](2000) NULL,
	[Answer] [nvarchar](max) NULL,
	[DecidedBy] [nvarchar](200) NULL,
	[DecisionDate] [date] NULL,
 CONSTRAINT [PK_ReadinessActions] PRIMARY KEY CLUSTERED 
(
	[ActionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_ServerReadinessOpen] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_ServerReadinessOpen]
AS
WITH a AS (
    SELECT InstanceID,
           SUM(CASE WHEN Status IN ('Open', 'In progress') AND Blocking = 1 THEN 1 ELSE 0 END) AS OpenBlocking,
           SUM(CASE WHEN Status IN ('Open', 'In progress') AND Blocking = 0 THEN 1 ELSE 0 END) AS OpenOther,
           SUM(CASE WHEN Status IN ('Open', 'In progress') AND DueDate < CAST(GETDATE() AS date) THEN 1 ELSE 0 END) AS Overdue,
           SUM(CASE WHEN Status IN ('Open', 'In progress') AND Owner IS NULL THEN 1 ELSE 0 END) AS Unowned,
           SUM(CASE WHEN Status IN ('Done', 'Waived', 'Resolved') THEN 1 ELSE 0 END) AS Closed
    FROM dbo.ReadinessActions
    GROUP BY InstanceID
)
SELECT i.MigrationWave,
       i.ServerName,
       i.PlannedCutover,
       ISNULL(a.OpenBlocking, 0) AS OpenBlocking,
       ISNULL(a.OpenOther, 0)    AS OpenOther,
       ISNULL(a.Overdue, 0)      AS Overdue,
       ISNULL(a.Unowned, 0)      AS Unowned,
       ISNULL(a.Closed, 0)       AS Closed,
       CASE WHEN ISNULL(a.OpenBlocking, 0) > 0 THEN 'Blocked'
            WHEN ISNULL(a.OpenOther, 0) > 0    THEN 'Ready with actions'
            ELSE 'Ready' END     AS ReadinessStatus,
       (SELECT STRING_AGG(CONVERT(nvarchar(max),
                   CONCAT(CASE WHEN x.Blocking = 1 THEN N'[BLOCKING] ' END,
                          ISNULL(d.DatabaseName + N': ', N''), x.Description)), N' | ')
                   WITHIN GROUP (ORDER BY x.Blocking DESC, x.Category, d.DatabaseName)
        FROM dbo.ReadinessActions x
        LEFT JOIN dbo.Databases d ON d.DatabaseID = x.DatabaseID
        WHERE x.InstanceID = i.InstanceID AND x.Status IN ('Open', 'In progress')) AS OpenActions
FROM dbo.Instances i
LEFT JOIN a ON a.InstanceID = i.InstanceID
WHERE i.InScope = 1;
GO
/* View [dbo].[vw_MigrationTracker] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   3. Views
   --------------------------------------------------------------------- */
-- Everything, open and closed: the single source of truth
CREATE   VIEW [dbo].[vw_MigrationTracker]
AS
SELECT a.ActionID,
       ISNULL(i.ServerName, N'(project-wide)') AS ServerName,
       i.MigrationWave,
       i.InScope                                AS ServerInScope,
       d.DatabaseName,
       a.Category,
       a.Phase,
       a.Blocking,
       a.Status,
       a.Description,
       a.ObjectRef,
       a.ItemCount,
       a.Owner,
       a.DueDate,
       CASE WHEN a.Status IN ('Open', 'In progress') AND a.DueDate < CAST(GETDATE() AS date)
            THEN 1 ELSE 0 END                   AS Overdue,
       a.Answer,
       a.DecidedBy,
       a.DecisionDate,
       a.Notes,
       a.Source,
       a.ActionKey,
       a.CreatedDate,
       a.ClosedDate
FROM dbo.ReadinessActions a
LEFT JOIN dbo.Instances i ON i.InstanceID = a.InstanceID
LEFT JOIN dbo.Databases d ON d.DatabaseID = a.DatabaseID;
GO
/* View [dbo].[vw_StatusReport] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_StatusReport]
AS
WITH ver AS
(
    SELECT r.InstanceID,
           CASE CAST(PARSENAME(r.SqlBuild, 4) AS int)
                WHEN 9  THEN '2005'
                WHEN 10 THEN CASE WHEN PARSENAME(r.SqlBuild, 3) = '50' THEN '2008 R2' ELSE '2008' END
                WHEN 11 THEN '2012'
                WHEN 12 THEN '2014'
                WHEN 13 THEN '2016'
                ELSE r.SqlBuild END AS SourceVersion
    FROM dbo.ServerTlsReadiness AS r
),
blk AS   -- open blocking items, grouped by key so "COMPAT_BELOW_90 x8" reads as one line
(
    SELECT ServerName,
           STRING_AGG(CAST(CONCAT(ActionKey, CASE WHEN n > 1 THEN ' x' + CAST(n AS varchar(10)) END) AS nvarchar(max)), N'; ')
               WITHIN GROUP (ORDER BY n DESC, ActionKey) AS Blockers
    FROM (SELECT ServerName, ActionKey, COUNT(*) AS n
          FROM dbo.vw_MigrationTracker
          WHERE Blocking = 1 AND Status IN ('Open','In progress')
          GROUP BY ServerName, ActionKey) AS b
    GROUP BY ServerName
),
cnt AS
(
    SELECT ServerName,
           SUM(CASE WHEN Status IN ('Open','In progress') AND Category = 'Question' THEN 1 ELSE 0 END) AS OpenQuestions,
           SUM(CASE WHEN Status IN ('Open','In progress') AND Category = 'Build'    THEN 1 ELSE 0 END) AS OpenBuildSteps,
           SUM(CASE WHEN Status IN ('Done','Waived','Resolved')
                     AND ClosedDate >= DATEADD(day, -7, CAST(GETDATE() AS date)) THEN 1 ELSE 0 END) AS ClosedLast7Days
    FROM dbo.vw_MigrationTracker
    GROUP BY ServerName
)
SELECT  s.ServerName,
        v.SourceVersion,
        s.MigrationWave,
        s.PlannedCutover,
        s.ReadinessStatus,
        s.OpenBlocking,
        s.OpenBlocking + s.OpenOther AS OpenItems,
        ISNULL(c.OpenQuestions, 0)   AS OpenQuestions,
        ISNULL(c.OpenBuildSteps, 0)  AS OpenBuildSteps,
        s.Overdue,
        s.Unowned,
        ISNULL(c.ClosedLast7Days, 0) AS ClosedLast7Days,
        b.Blockers
FROM dbo.vw_ServerReadinessOpen AS s
JOIN dbo.Instances AS i ON i.ServerName = s.ServerName
LEFT JOIN ver AS v ON v.InstanceID = i.InstanceID
LEFT JOIN blk AS b ON b.ServerName = s.ServerName
LEFT JOIN cnt AS c ON c.ServerName = s.ServerName;
GO
/* View [dbo].[vw_StatusReportProject] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_StatusReportProject]
AS
SELECT ActionKey, Category, Status, Blocking, Owner, LEFT(Description, 150) AS Description
FROM dbo.vw_MigrationTracker
WHERE ServerName = N'(project-wide)'
  AND Status IN ('Open','In progress')
  AND (Blocking = 1 OR Category = 'Decision');
GO
/* Table [dbo].[AssessmentFindings] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AssessmentFindings](
	[FindingID] [bigint] IDENTITY(1,1) NOT NULL,
	[AssessmentDatabaseID] [bigint] NOT NULL,
	[Category] [nvarchar](255) NULL,
	[RuleName] [nvarchar](500) NULL,
	[Severity] [nvarchar](50) NULL,
	[Impact] [nvarchar](max) NULL,
	[Recommendation] [nvarchar](max) NULL,
	[TargetCompatibilityLevel] [int] NULL,
	[ChangeCategory] [nvarchar](100) NULL,
	[RuleId] [nvarchar](200) NULL,
	[MoreInfo] [nvarchar](max) NULL,
	[ImpactedObjectCount] [int] NULL,
PRIMARY KEY CLUSTERED 
(
	[FindingID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[AgentJobs] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AgentJobs](
	[JobID] [bigint] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[JobName] [sysname] NOT NULL,
	[OwnerLogin] [sysname] NULL,
	[Enabled] [bit] NULL,
	[CategoryName] [sysname] NULL,
	[AvgDurationMinutes] [decimal](18, 2) NULL,
	[LastRunDate] [datetime] NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_AgentJobs] PRIMARY KEY CLUSTERED 
(
	[JobID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[AgentJobSteps] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AgentJobSteps](
	[JobStepID] [bigint] IDENTITY(1,1) NOT NULL,
	[JobID] [bigint] NOT NULL,
	[StepNumber] [int] NOT NULL,
	[StepName] [sysname] NOT NULL,
	[Subsystem] [varchar](50) NULL,
	[CommandText] [nvarchar](max) NULL,
 CONSTRAINT [PK_AgentJobSteps] PRIMARY KEY CLUSTERED 
(
	[JobStepID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[AssessmentImports] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AssessmentImports](
	[AssessmentImportID] [bigint] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[AssessmentFileName] [nvarchar](500) NOT NULL,
	[ImportedDate] [datetime2](0) NOT NULL,
	[AssessmentTool] [varchar](50) NULL,
	[AssessmentVersion] [varchar](50) NULL,
	[RawJson] [nvarchar](max) NOT NULL,
	[FileWriteTime] [datetime2](0) NULL,
	[ServerNameInFile] [sysname] NULL,
	[AssessmentName] [nvarchar](256) NULL,
	[AssessmentStartedOn] [datetimeoffset](7) NULL,
	[TargetPlatform] [nvarchar](100) NULL,
	[AssessmentStatus] [nvarchar](50) NULL,
PRIMARY KEY CLUSTERED 
(
	[AssessmentImportID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[AssessmentDatabases] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AssessmentDatabases](
	[AssessmentDatabaseID] [bigint] IDENTITY(1,1) NOT NULL,
	[AssessmentImportID] [bigint] NOT NULL,
	[DatabaseName] [sysname] NOT NULL,
	[CompatibilityLevel] [int] NULL,
	[AssessmentStatus] [varchar](50) NULL,
	[Scope] [varchar](10) NOT NULL,
	[SizeMB] [decimal](18, 2) NULL,
	[DatabaseID] [int] NULL,
PRIMARY KEY CLUSTERED 
(
	[AssessmentDatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* View [dbo].[vw_AssessmentFindingsCurrent] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   2. Findings: latest assessment per database
   --------------------------------------------------------------------- */
CREATE   VIEW [dbo].[vw_AssessmentFindingsCurrent]
AS
WITH ranked AS (
    SELECT ad.AssessmentDatabaseID, ad.Scope, ad.DatabaseName, ad.DatabaseID,
           ad.AssessmentStatus AS DatabaseStatus, ad.CompatibilityLevel,
           ai.AssessmentImportID, ai.InstanceID, ai.AssessmentStartedOn,
           ai.TargetPlatform, ai.AssessmentStatus,
           ROW_NUMBER() OVER (PARTITION BY ai.InstanceID, ad.Scope, ad.DatabaseName
                              ORDER BY ai.AssessmentStartedOn DESC, ai.FileWriteTime DESC,
                                       ai.AssessmentImportID DESC) AS rn
    FROM dbo.AssessmentDatabases ad
    JOIN dbo.AssessmentImports ai ON ai.AssessmentImportID = ad.AssessmentImportID
)
SELECT r.AssessmentImportID                         AS AssessmentRawId,
       i.ServerName,
       r.AssessmentStartedOn                        AS StartedOn,
       r.TargetPlatform,
       r.AssessmentStatus,
       r.Scope,
       CASE WHEN r.Scope = 'Server' THEN NULL ELSE r.DatabaseName END AS DatabaseName,
       r.DatabaseStatus,
       r.CompatibilityLevel                         AS SourceCompat,
       CASE WHEN r.CompatibilityLevel < 100 THEN 100 ELSE r.CompatibilityLevel END AS EffectiveTargetCompat,
       f.RuleId,
       f.RuleName                                   AS Title,
       f.Category,
       f.Severity,
       f.ChangeCategory,
       f.TargetCompatibilityLevel                   AS RecCompat,
       f.ImpactedObjectCount,
       f.FindingID
FROM ranked r
JOIN dbo.Instances i              ON i.InstanceID = r.InstanceID
LEFT JOIN dbo.Databases d         ON d.DatabaseID = r.DatabaseID
LEFT JOIN dbo.AssessmentFindings f ON f.AssessmentDatabaseID = r.AssessmentDatabaseID
WHERE r.rn = 1
  AND ISNULL(d.InScope, 1) = 1                       -- drop excluded databases
  AND (   f.FindingID IS NULL
       OR r.Scope = 'Server'
       OR f.TargetCompatibilityLevel IS NULL
       OR f.TargetCompatibilityLevel =
          CASE WHEN r.CompatibilityLevel < 100 THEN 100 ELSE r.CompatibilityLevel END);
GO
/* Table [dbo].[AssessmentImpactedObjects] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AssessmentImpactedObjects](
	[ImpactedObjectID] [bigint] IDENTITY(1,1) NOT NULL,
	[FindingID] [bigint] NOT NULL,
	[ObjectName] [nvarchar](512) NULL,
	[ObjectType] [nvarchar](100) NULL,
	[ImpactDetail] [nvarchar](max) NULL,
 CONSTRAINT [PK_AssessmentImpactedObjects] PRIMARY KEY CLUSTERED 
(
	[ImpactedObjectID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_RemediationItems] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_RemediationItems]
AS
/* ---------- 1. Assessment findings, one row per impacted object ---------- */
SELECT  f.ServerName,
        ISNULL(f.DatabaseName, N'(server)')                                         AS DatabaseName,
        CASE WHEN o.ObjectType IS NOT NULL THEN o.ObjectType
             WHEN f.Scope = 'Server'       THEN N'Server setting'
             ELSE N'Database' END                                                    AS ObjectType,
        o.ObjectName,
        CASE
          WHEN f.ChangeCategory LIKE 'Breaking%'
               AND (f.Title LIKE 'Syntax issue on the source server%'
                    OR (f.Scope = 'Database' AND f.SourceCompat >= f.EffectiveTargetCompat)) THEN 'Nice to have'
          WHEN f.ChangeCategory LIKE 'Breaking%'                                             THEN 'Must do'
          WHEN f.ChangeCategory LIKE 'Behavior%'
               AND (f.Scope = 'Server' OR f.SourceCompat < f.EffectiveTargetCompat)          THEN 'Must do'
          ELSE 'Nice to have'
        END                                                                          AS Priority,
        CASE
          WHEN f.ChangeCategory LIKE 'Breaking%'
               AND (f.Title LIKE 'Syntax issue on the source server%'
                    OR (f.Scope = 'Database' AND f.SourceCompat >= f.EffectiveTargetCompat))
               THEN N'Already broken on the current server: confirm unused, then drop or fix'
          WHEN f.ChangeCategory LIKE 'Breaking%'
               THEN CONCAT(N'Breaks on the new version at compatibility level ', f.EffectiveTargetCompat)
          WHEN f.ChangeCategory LIKE 'Behavior%'
               AND (f.Scope = 'Server' OR f.SourceCompat < f.EffectiveTargetCompat)
               THEN CONCAT(N'Behaves differently at compatibility level ', f.EffectiveTargetCompat,
                           N' (now ', f.SourceCompat, N'): test in UAT, fix if results differ')
          ELSE CONCAT(ISNULL(f.ChangeCategory, N'Other'), N': does not stop the migration; clean up when convenient')
        END                                                                          AS Reason,
        CASE WHEN f.Scope = 'Server' THEN N'DBA' ELSE N'Developers' END              AS AssignedTo,
        N'Assessment'                                                                AS Source,
        f.RuleId,
        f.Title,
        f.Severity,
        f.ChangeCategory,
        f.SourceCompat,
        f.EffectiveTargetCompat                                                      AS TargetCompat,
        o.ImpactDetail,
        af.Recommendation,
        af.MoreInfo
FROM dbo.vw_AssessmentFindingsCurrent AS f
JOIN dbo.AssessmentFindings          AS af ON af.FindingID = f.FindingID
LEFT JOIN dbo.AssessmentImpactedObjects AS o ON o.FindingID = f.FindingID
WHERE f.FindingID IS NOT NULL

UNION ALL

/* ---------- 2. Job step pattern scan ---------- */
SELECT  i.ServerName,
        N'(job)'                                                   AS DatabaseName,
        CONCAT(N'Job step (', ISNULL(st.Subsystem, N'?'), N')')    AS ObjectType,
        CONCAT(j.JobName, N' / step ', st.StepNumber, N': ', st.StepName,
               CASE WHEN j.Enabled = 0 THEN N' [job disabled]' ELSE N'' END) AS ObjectName,
        p.Priority,
        p.Reason,
        N'Developers'                                              AS AssignedTo,
        N'Job step scan'                                           AS Source,
        p.RuleId,
        p.Title,
        NULL                                                       AS Severity,
        NULL                                                       AS ChangeCategory,
        NULL                                                       AS SourceCompat,
        NULL                                                       AS TargetCompat,
        LEFT(st.CommandText, 4000)                                 AS ImpactDetail,
        NULL                                                       AS Recommendation,
        NULL                                                       AS MoreInfo
FROM dbo.AgentJobSteps st
JOIN dbo.AgentJobs     j ON j.JobID = st.JobID
JOIN dbo.Instances     i ON i.InstanceID = j.InstanceID
CROSS APPLY (VALUES
  ('JS_SQLNCLI',      N'%SQLNCLI%',             'Must do',      N'SQL Server Native Client (SQLNCLI)',      N'SQLNCLI is not shipped with SQL 2022 or later: switch to MSOLEDBSQL or ODBC Driver 18'),
  ('JS_JET',          N'%Microsoft.Jet.OLEDB%', 'Must do',      N'Jet OLE DB provider',                     N'Jet is unavailable on 64-bit SQL Server: switch to ACE or retire'),
  ('JS_RAISERROR',    N'%RAISERROR [0-9]%',     'Must do',      N'Old-style RAISERROR syntax',              N'RAISERROR <number> <text> was removed in SQL 2012: use RAISERROR(...) or THROW'),
  ('JS_OUTERJOIN_L',  N'%*=%',                  'Must do',      N'Old-style outer join (*=)',               N'*= / =* joins only work at compat 80: rewrite as LEFT/RIGHT OUTER JOIN (check it is T-SQL, not a script operator)'),
  ('JS_OUTERJOIN_R',  N'%=*%',                  'Must do',      N'Old-style outer join (=*)',               N'*= / =* joins only work at compat 80: rewrite as LEFT/RIGHT OUTER JOIN (check it is T-SQL, not a script operator)'),
  ('JS_DBCMPTLEVEL',  N'%sp_dbcmptlevel%',      'Must do',      N'sp_dbcmptlevel',                          N'Removed in SQL 2012: use ALTER DATABASE ... SET COMPATIBILITY_LEVEL'),
  ('JS_TRUNCATEONLY', N'%TRUNCATE_ONLY%',       'Must do',      N'BACKUP LOG WITH TRUNCATE_ONLY',           N'Removed in SQL 2008: remove (take real log backups instead)'),
  ('JS_NOLOG',        N'%WITH NO_LOG%',         'Must do',      N'BACKUP LOG WITH NO_LOG',                  N'Removed in SQL 2008: remove (take real log backups instead)'),
  ('JS_DTS',          N'%DTSRun%',              'Must do',      N'DTS package execution',                   N'DTS is not supported: rebuild as SSIS or retire'),
  ('JS_XPCMDSHELL',   N'%xp_cmdshell%',         'Nice to have', N'xp_cmdshell',                             N'Confirm still needed; xp_cmdshell must be enabled on the new server'),
  ('JS_OLEAUTO',      N'%sp_OA%',               'Nice to have', N'OLE Automation (sp_OA*)',                 N'Confirm still needed; OLE Automation must be enabled on the new server'),
  ('JS_OPENROWSET',   N'%OPENROWSET%',          'Nice to have', N'Ad hoc OPENROWSET',                       N'Needs Ad Hoc Distributed Queries and the right provider on the new server; BULK loads are fine'),
  ('JS_OPENDS',       N'%OPENDATASOURCE%',      'Nice to have', N'Ad hoc OPENDATASOURCE',                   N'Needs Ad Hoc Distributed Queries and the right provider on the new server'),
  ('JS_SYSPROCESSES', N'%sysprocesses%',        'Nice to have', N'Deprecated sysprocesses',                 N'Still works but deprecated: move to sys.dm_exec_sessions / sys.dm_exec_requests'),
  ('JS_SYSOBJECTS',   N'%sysobjects%',          'Nice to have', N'Deprecated sysobjects',                   N'Still works but deprecated: move to sys.objects')
) AS p (RuleId, Pattern, Priority, Title, Reason)
WHERE i.InScope = 1
  AND st.CommandText LIKE p.Pattern;
GO
/* View [dbo].[vw_DependencyAnalysis] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_DependencyAnalysis]
AS

SELECT
    ie.ExecutionID,
    i.ServerName,
    d.DatabaseName,
    dep.DependencyType,
    dep.DependencyName,
    dep.DependencyDetails,
    dep.RiskLevel
FROM dbo.Dependencies dep
INNER JOIN dbo.Databases d
    ON dep.DatabaseID = d.DatabaseID
INNER JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.InventoryExecution ie
    ON dep.ExecutionID = ie.ExecutionID;
GO
/* Table [dbo].[MigrationAssessments] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[MigrationAssessments](
	[AssessmentID] [bigint] IDENTITY(1,1) NOT NULL,
	[DatabaseID] [int] NOT NULL,
	[ExecutionID] [bigint] NOT NULL,
	[RiskScore] [int] NOT NULL,
	[RiskLevel] [varchar](20) NOT NULL,
	[RecommendedWave] [varchar](20) NOT NULL,
	[AssessmentDate] [datetime2](0) NOT NULL,
	[AssessmentNotes] [nvarchar](max) NULL,
PRIMARY KEY CLUSTERED 
(
	[AssessmentID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_MigrationRiskAssessment] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO


CREATE   VIEW [dbo].[vw_MigrationRiskAssessment]
AS

SELECT
    ie.ExecutionID,
    i.ServerName,
    d.DatabaseName,
    d.DataSizeGB,
    d.LogSizeGB,
    ma.RiskScore,
    ma.RiskLevel,
    ma.RecommendedWave,
    COUNT(dep.DependencyID) AS DependencyCount,
    ma.AssessmentNotes,
    ma.AssessmentDate
FROM dbo.MigrationAssessments ma
INNER JOIN dbo.Databases d
    ON ma.DatabaseID = d.DatabaseID
INNER JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID
INNER JOIN dbo.InventoryExecution ie
    ON ma.ExecutionID = ie.ExecutionID
LEFT JOIN dbo.Dependencies dep
    ON dep.DatabaseID = d.DatabaseID
   AND dep.ExecutionID = ma.ExecutionID
GROUP BY
    ie.ExecutionID,
    i.ServerName,
    d.DatabaseName,
    d.DataSizeGB,
    d.LogSizeGB,
    ma.RiskScore,
    ma.RiskLevel,
    ma.RecommendedWave,
    ma.AssessmentNotes,
    ma.AssessmentDate;
GO
/* View [dbo].[vw_PilotCandidates] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_PilotCandidates]
AS

SELECT
    *
FROM dbo.vw_MigrationRiskAssessment
WHERE RecommendedWave = 'Wave 1'
AND RiskLevel IN ('Low','Medium');
GO
/* View [dbo].[vw_MigrationWaveSummary] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_MigrationWaveSummary]
AS

SELECT
    ServerName,
    RecommendedWave,

    COUNT(*) AS DatabaseCount,

    SUM(DataSizeGB) AS TotalDataGB,

    SUM(LogSizeGB) AS TotalLogGB,

    AVG(CAST(RiskScore AS decimal(10,2))) AS AvgRiskScore

FROM dbo.vw_MigrationRiskAssessment

GROUP BY
    ServerName,
    RecommendedWave;
GO
/* View [dbo].[vw_MigrationDependencySummary] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE   VIEW [dbo].[vw_MigrationDependencySummary]
AS
SELECT
    d.DatabaseName,
    dep.DependencyType,
    COUNT(*) AS DependencyCount
FROM dbo.Dependencies dep
JOIN dbo.Databases d
    ON dep.DatabaseID = d.DatabaseID
GROUP BY
    d.DatabaseName,
    dep.DependencyType;
GO
/* Table [dbo].[InstanceConfigurations] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[InstanceConfigurations](
	[ConfigID] [bigint] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[ConfigName] [sysname] NOT NULL,
	[ConfigValue] [sql_variant] NULL,
	[ConfigValueInUse] [sql_variant] NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_InstanceConfigurations] PRIMARY KEY CLUSTERED 
(
	[ConfigID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[DatabaseFeatures] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[DatabaseFeatures](
	[FeatureID] [bigint] IDENTITY(1,1) NOT NULL,
	[DatabaseID] [int] NOT NULL,
	[IsCDCEnabled] [bit] NULL,
	[IsBrokerEnabled] [bit] NULL,
	[IsChangeTrackingEnabled] [bit] NULL,
	[IsPublished] [bit] NULL,
	[IsSubscribed] [bit] NULL,
	[IsEncrypted] [bit] NULL,
	[HasClrObjects] [bit] NULL,
	[HasFileStream] [bit] NULL,
	[UsesPartitioning] [bit] NULL,
	[UsesCompression] [bit] NULL,
	[SnapshotIsolationState] [varchar](50) NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
	[IsMergePublished] [bit] NULL,
	[IsDistributor] [bit] NULL,
	[IsReadCommittedSnapshotOn] [bit] NULL,
	[IsTrustworthyOn] [bit] NULL,
 CONSTRAINT [PK_DatabaseFeatures] PRIMARY KEY CLUSTERED 
(
	[FeatureID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[LinkedServers] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[LinkedServers](
	[LinkedServerID] [bigint] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[LinkedServerName] [sysname] NOT NULL,
	[ProductName] [nvarchar](256) NULL,
	[ProviderName] [nvarchar](256) NULL,
	[DataSource] [nvarchar](512) NULL,
	[ProviderString] [nvarchar](max) NULL,
	[IsRpcOutEnabled] [bit] NULL,
	[IsDataAccessEnabled] [bit] NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_LinkedServers] PRIMARY KEY CLUSTERED 
(
	[LinkedServerID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_ServerReadinessFull] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   Readiness view: waived databases are not "unassessed"
   --------------------------------------------------------------------- */
CREATE   VIEW [dbo].[vw_ServerReadinessFull]
AS
WITH db AS (
    SELECT d.InstanceID,
           COUNT(*)                                                         AS UserDbs,
           SUM(ISNULL(d.DataSizeGB, 0) + ISNULL(d.LogSizeGB, 0))            AS TotalGB,
           SUM(CASE WHEN d.CompatibilityLevel < 90  THEN 1 ELSE 0 END)      AS CompatBelow90,
           SUM(CASE WHEN d.CompatibilityLevel < 100 THEN 1 ELSE 0 END)      AS CompatBelow100,
           SUM(CASE WHEN d.RecoveryModel IN ('FULL', 'BULK_LOGGED') THEN 1 ELSE 0 END) AS LogShippableDbs,
           SUM(CASE WHEN d.RecoveryModel = 'SIMPLE' THEN 1 ELSE 0 END)      AS SimpleRecoveryDbs,
           SUM(CASE WHEN d.StateDesc <> 'ONLINE' THEN 1 ELSE 0 END)         AS NotOnlineDbs
    FROM dbo.Databases d
    WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb')
      AND d.InScope = 1
    GROUP BY d.InstanceID
), feat AS (
    SELECT d.InstanceID,
           SUM(CASE WHEN 1 IN (f.IsPublished, f.IsMergePublished, f.IsSubscribed, f.IsDistributor) THEN 1 ELSE 0 END) AS ReplicationDbs,
           SUM(CAST(ISNULL(f.IsCDCEnabled, 0)    AS int)) AS CdcDbs,
           SUM(CAST(ISNULL(f.IsEncrypted, 0)     AS int)) AS TdeDbs,
           SUM(CAST(ISNULL(f.IsBrokerEnabled, 0) AS int)) AS BrokerDbs,
           SUM(CAST(ISNULL(f.IsTrustworthyOn, 0) AS int)) AS TrustworthyDbs,
           SUM(CAST(ISNULL(f.HasClrObjects, 0)   AS int)) AS ClrDbs,
           SUM(CAST(ISNULL(f.HasFileStream, 0)   AS int)) AS FileStreamDbs
    FROM dbo.DatabaseFeatures f
    JOIN dbo.Databases d ON f.DatabaseID = d.DatabaseID
    WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb')
      AND d.InScope = 1
    GROUP BY d.InstanceID
), ls AS (
    SELECT InstanceID,
           COUNT(*)                                                          AS LinkedServers,
           SUM(CASE WHEN ProviderName LIKE 'SQLNCLI%'       THEN 1 ELSE 0 END) AS SqlnclLinks,
           SUM(CASE WHEN ProviderName LIKE 'OraOLEDB%'      THEN 1 ELSE 0 END) AS OracleLinks,
           SUM(CASE WHEN ProviderName LIKE 'Microsoft.ACE%' THEN 1 ELSE 0 END) AS AceLinks,
           SUM(CASE WHEN ProviderName = 'MSDASQL'           THEN 1 ELSE 0 END) AS OdbcLinks
    FROM dbo.LinkedServers
    GROUP BY InstanceID
), cfg AS (
    SELECT InstanceID,
           STRING_AGG(CONVERT(nvarchar(max), ConfigName), ', ') AS RiskyConfigsOn
    FROM dbo.InstanceConfigurations
    WHERE ConfigName IN ('xp_cmdshell', 'Ad Hoc Distributed Queries', 'clr enabled', 'Ole Automation Procedures')
      AND TRY_CAST(ConfigValueInUse AS int) = 1
    GROUP BY InstanceID
), asm AS (
    SELECT ServerName,
           MAX(StartedOn)        AS LastAssessment,
           MAX(TargetPlatform)   AS AssessedTarget,
           MAX(AssessmentStatus) AS AssessmentStatus,
           COUNT(DISTINCT CASE WHEN Scope = 'Database' THEN DatabaseName END) AS DbsAssessed,
           COUNT(DISTINCT CASE WHEN Scope = 'Database' AND DatabaseStatus <> 'Completed' THEN DatabaseName END) AS DbsAssessmentFailed,
           -- Breaking findings on objects that already fail on the source (syntax errors, or rules for a
           -- compat level the database is already at) are pre-existing, not caused by the upgrade
           COUNT(DISTINCT CASE WHEN ChangeCategory LIKE 'Breaking%' AND NOT (Title LIKE 'Syntax issue on the source server%' OR (Scope = 'Database' AND SourceCompat >= EffectiveTargetCompat))
                               THEN CONCAT(DatabaseName, '|', RuleId) END) AS BreakingChanges,
           COUNT(DISTINCT CASE WHEN ChangeCategory LIKE 'Breaking%' AND (Title LIKE 'Syntax issue on the source server%' OR (Scope = 'Database' AND SourceCompat >= EffectiveTargetCompat))
                               THEN CONCAT(DatabaseName, '|', RuleId) END) AS PreExistingBroken,
           -- Behaviour changes only matter where the compat level actually changes (source < 100)
           COUNT(DISTINCT CASE WHEN ChangeCategory LIKE 'Behavior%'
                                AND (Scope = 'Server' OR SourceCompat < EffectiveTargetCompat)
                               THEN CONCAT(DatabaseName, '|', RuleId) END) AS BehaviorChanges,
           COUNT(DISTINCT CASE WHEN ChangeCategory LIKE 'Deprecat%' THEN CONCAT(DatabaseName, '|', RuleId) END) AS DeprecatedFeatures,
           COUNT(DISTINCT CASE WHEN RuleId IS NOT NULL
                                AND ChangeCategory NOT LIKE 'Breaking%'
                                AND ChangeCategory NOT LIKE 'Behavior%'
                                AND ChangeCategory NOT LIKE 'Deprecat%'
                               THEN CONCAT(DatabaseName, '|', RuleId) END) AS OtherFindings
    FROM dbo.vw_AssessmentFindingsCurrent
    GROUP BY ServerName
), unassessed AS (
    -- Online user databases in the inventory that the latest assessment did not cover
    SELECT d.InstanceID, COUNT(*) AS UnassessedDbs
    FROM dbo.Databases d
    JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
    WHERE d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb')
      AND d.InScope = 1
      AND d.StateDesc = 'ONLINE'
      AND d.AssessmentWaived = 0
      AND NOT EXISTS (SELECT 1
                      FROM dbo.vw_AssessmentFindingsCurrent a
                      WHERE a.ServerName COLLATE DATABASE_DEFAULT = i.ServerName COLLATE DATABASE_DEFAULT
                        AND a.DatabaseName COLLATE DATABASE_DEFAULT = d.DatabaseName COLLATE DATABASE_DEFAULT)
    GROUP BY d.InstanceID
), x AS (
    SELECT i.ServerName,
           i.MajorVersion,
           i.Edition,
           i.CollectionStatus,
           i.LastInventoryDate,
           ISNULL(db.UserDbs, 0)            AS UserDbs,
           ISNULL(db.TotalGB, 0)            AS TotalGB,
           ISNULL(db.LogShippableDbs, 0)    AS LogShippableDbs,
           ISNULL(db.SimpleRecoveryDbs, 0)  AS SimpleRecoveryDbs,
           ISNULL(db.NotOnlineDbs, 0)       AS NotOnlineDbs,
           ISNULL(db.CompatBelow90, 0)      AS CompatBelow90,
           ISNULL(db.CompatBelow100, 0)     AS CompatBelow100,
           a.LastAssessment,
           a.AssessedTarget,
           ISNULL(a.DbsAssessed, 0)          AS DbsAssessed,
           ISNULL(u.UnassessedDbs, 0)        AS UnassessedDbs,
           ISNULL(a.DbsAssessmentFailed, 0)  AS DbsAssessmentFailed,
           ISNULL(a.BreakingChanges, 0)      AS BreakingChanges,
           ISNULL(a.PreExistingBroken, 0)    AS PreExistingBroken,
           ISNULL(a.BehaviorChanges, 0)      AS BehaviorChanges,
           ISNULL(a.DeprecatedFeatures, 0)   AS DeprecatedFeatures,
           ISNULL(a.OtherFindings, 0)        AS OtherFindings,
           ISNULL(ls.LinkedServers, 0)       AS LinkedServers,
           ISNULL(ls.SqlnclLinks, 0)         AS SqlnclLinks,
           ISNULL(ls.OracleLinks, 0)         AS OracleLinks,
           ISNULL(ls.AceLinks, 0)            AS AceLinks,
           ISNULL(ls.OdbcLinks, 0)           AS OdbcLinks,
           ISNULL(f.ReplicationDbs, 0)       AS ReplicationDbs,
           ISNULL(f.CdcDbs, 0)               AS CdcDbs,
           ISNULL(f.TdeDbs, 0)               AS TdeDbs,
           ISNULL(f.BrokerDbs, 0)            AS BrokerDbs,
           ISNULL(f.TrustworthyDbs, 0)       AS TrustworthyDbs,
           ISNULL(f.ClrDbs, 0)               AS ClrDbs,
           ISNULL(f.FileStreamDbs, 0)        AS FileStreamDbs,
           c.RiskyConfigsOn,
           CASE WHEN a.ServerName IS NULL THEN 1 ELSE 0 END AS NoAssessment
    FROM dbo.Instances i
    LEFT JOIN db              ON db.InstanceID = i.InstanceID
    LEFT JOIN feat f          ON f.InstanceID  = i.InstanceID
    LEFT JOIN ls              ON ls.InstanceID = i.InstanceID
    LEFT JOIN cfg c           ON c.InstanceID  = i.InstanceID
    LEFT JOIN unassessed u    ON u.InstanceID  = i.InstanceID
    LEFT JOIN asm a           ON a.ServerName COLLATE DATABASE_DEFAULT = i.ServerName COLLATE DATABASE_DEFAULT
    WHERE i.InScope = 1
)
SELECT x.*,
       CASE
         WHEN NoAssessment = 1 OR CompatBelow90 > 0 OR BreakingChanges > 0 OR DbsAssessmentFailed > 0
              THEN 'Blocked'
         WHEN BehaviorChanges > 0 OR PreExistingBroken > 0 OR UnassessedDbs > 0 OR SqlnclLinks > 0 OR OracleLinks > 0
           OR AceLinks > 0 OR OdbcLinks > 0 OR ReplicationDbs > 0 OR CdcDbs > 0 OR TdeDbs > 0
           OR TrustworthyDbs > 0 OR ClrDbs > 0 OR FileStreamDbs > 0
           OR RiskyConfigsOn IS NOT NULL OR NotOnlineDbs > 0
              THEN 'Ready with actions'
         ELSE 'Ready'
       END AS ReadinessStatus,
       CONCAT_WS('; ',
         CASE WHEN NoAssessment = 1          THEN 'No SSMS assessment loaded' END,
         CASE WHEN CompatBelow90 > 0         THEN CONCAT(CompatBelow90, ' DB(s) below compat 90 - raise before migrating') END,
         CASE WHEN BreakingChanges > 0       THEN CONCAT(BreakingChanges, ' breaking change(s) caused by the upgrade') END,
         CASE WHEN PreExistingBroken > 0     THEN CONCAT(PreExistingBroken, ' finding(s) on objects already broken on the source - confirm unused') END,
         CASE WHEN DbsAssessmentFailed > 0   THEN CONCAT(DbsAssessmentFailed, ' DB assessment(s) failed - re-run') END,
         CASE WHEN UnassessedDbs > 0         THEN CONCAT(UnassessedDbs, ' online DB(s) not in the assessment') END,
         CASE WHEN BehaviorChanges > 0       THEN CONCAT(BehaviorChanges, ' behavior change(s) from a compat level change - test in UAT') END,
         CASE WHEN SqlnclLinks > 0           THEN CONCAT(SqlnclLinks, ' SQLNCLI linked server(s) - rebuild with MSOLEDBSQL') END,
         CASE WHEN OracleLinks > 0           THEN CONCAT(OracleLinks, ' Oracle linked server(s) - Oracle client') END,
         CASE WHEN AceLinks > 0              THEN CONCAT(AceLinks, ' ACE linked server(s) - Access Database Engine') END,
         CASE WHEN OdbcLinks > 0             THEN CONCAT(OdbcLinks, ' ODBC linked server(s) - driver and DSN') END,
         CASE WHEN ReplicationDbs > 0        THEN CONCAT(ReplicationDbs, ' replication DB(s)') END,
         CASE WHEN CdcDbs > 0                THEN CONCAT(CdcDbs, ' CDC DB(s)') END,
         CASE WHEN TdeDbs > 0                THEN CONCAT(TdeDbs, ' TDE DB(s) - move certificate first') END,
         CASE WHEN TrustworthyDbs > 0        THEN CONCAT(TrustworthyDbs, ' TRUSTWORTHY DB(s) - reset after restore') END,
         CASE WHEN ClrDbs > 0                THEN CONCAT(ClrDbs, ' CLR DB(s) - check clr strict security') END,
         CASE WHEN FileStreamDbs > 0         THEN CONCAT(FileStreamDbs, ' FILESTREAM DB(s)') END,
         CASE WHEN RiskyConfigsOn IS NOT NULL THEN CONCAT('Configs on: ', RiskyConfigsOn) END,
         CASE WHEN NotOnlineDbs > 0          THEN CONCAT(NotOnlineDbs, ' DB(s) not online - decide migrate/exclude') END
       ) AS ReadinessReasons
FROM x;
GO
/* Table [dbo].[MigrationPlans] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[MigrationPlans](
	[MigrationID] [int] IDENTITY(1,1) NOT NULL,
	[DatabaseID] [int] NOT NULL,
	[TargetServer] [sysname] NULL,
	[TargetVersion] [varchar](50) NULL,
	[MigrationMethod] [varchar](50) NULL,
	[EstimatedDowntimeMinutes] [int] NULL,
	[UATRequired] [bit] NOT NULL,
	[UATCompleted] [bit] NOT NULL,
	[ReadyForMigration] [bit] NOT NULL,
	[CutoverWindow] [nvarchar](500) NULL,
	[RollbackStrategy] [nvarchar](max) NULL,
	[CurrentStatus] [varchar](50) NULL,
	[Notes] [nvarchar](max) NULL,
	[PlanSource] [varchar](10) NOT NULL,
	[LastRefreshed] [datetime2](0) NULL,
 CONSTRAINT [PK_MigrationPlans] PRIMARY KEY CLUSTERED 
(
	[MigrationID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_MigrationWavePlan] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   Part 5. Server / wave summary
   --------------------------------------------------------------------- */
CREATE   VIEW [dbo].[vw_MigrationWavePlan]
AS
SELECT i.MigrationWave,
       i.ServerName,
       i.MajorVersion,
       i.TargetVersion,
       i.TargetBuildName,
       i.CutoverApproach,
       i.PlannedCutover,
       r.ReadinessStatus,
       COUNT(mp.MigrationID)                                                        AS PlannedDbs,
       SUM(CASE WHEN mp.MigrationMethod = 'Log shipping' THEN 1 ELSE 0 END)                   AS LogShipping,
       SUM(CASE WHEN mp.MigrationMethod = 'Backup/restore at cutover' THEN 1 ELSE 0 END)      AS BackupRestore,
       SUM(CASE WHEN mp.MigrationMethod = 'Full + differential at cutover' THEN 1 ELSE 0 END) AS FullPlusDiff,
       SUM(CASE WHEN mp.MigrationMethod = 'Exclude' THEN 1 ELSE 0 END)                        AS Excluded,
       SUM(CASE WHEN mp.MigrationMethod = 'Owner decision' THEN 1 ELSE 0 END)                 AS OwnerDecision,
       SUM(CASE WHEN mp.CurrentStatus LIKE 'Blocked%' OR mp.CurrentStatus = 'Needs assessment'
                THEN 1 ELSE 0 END)                                                             AS DbsNotReady,
       SUM(CASE WHEN mp.MigrationMethod NOT IN ('Exclude', 'Owner decision')
                THEN ISNULL(d.DataSizeGB, 0) + ISNULL(d.LogSizeGB, 0) ELSE 0 END)              AS MigratingGB,
       SUM(CASE WHEN mp.MigrationMethod NOT IN ('Exclude', 'Owner decision')
                THEN ISNULL(mp.EstimatedDowntimeMinutes, 0) ELSE 0 END)                        AS EstDowntimeMinSequential
FROM dbo.Instances i
LEFT JOIN dbo.Databases d       ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.MigrationPlans mp ON mp.DatabaseID = d.DatabaseID
LEFT JOIN dbo.vw_ServerReadinessFull r ON r.ServerName = i.ServerName
WHERE i.InScope = 1
GROUP BY i.MigrationWave, i.ServerName, i.MajorVersion, i.TargetVersion, i.TargetBuildName,
         i.CutoverApproach, i.PlannedCutover, r.ReadinessStatus;
GO
/* View [dbo].[vw_ReadinessActionsOpen] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

-- Open work only (in-scope servers, plus project-wide and manual handoff items)
CREATE   VIEW [dbo].[vw_ReadinessActionsOpen]
AS
SELECT t.*
FROM dbo.vw_MigrationTracker t
WHERE t.Status IN ('Open', 'In progress')
  AND (t.ServerInScope = 1 OR t.ServerInScope IS NULL OR t.Source = 'Manual');
GO
/* View [dbo].[vw_DatabaseInventory] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/******************************************************************************
VIEWS
******************************************************************************/

CREATE VIEW [dbo].[vw_DatabaseInventory]
AS
SELECT
      i.ServerName
    , i.InstanceName
    , d.DatabaseName
    , d.RecoveryModel
    , d.CompatibilityLevel
    , d.DataSizeGB
    , d.LogSizeGB
    , d.LastFullBackup
    , d.LastDiffBackup
    , d.LastLogBackup
FROM dbo.Databases d
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID;
GO
/* View [dbo].[vw_MigrationReadiness] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE VIEW [dbo].[vw_MigrationReadiness]
AS
SELECT
      i.ServerName
    , d.DatabaseName
    , mp.TargetServer
    , mp.TargetVersion
    , mp.MigrationMethod
    , mp.CurrentStatus
    , mp.UATCompleted
    , mp.ReadyForMigration
FROM dbo.MigrationPlans mp
JOIN dbo.Databases d
    ON mp.DatabaseID = d.DatabaseID
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID;
GO
/* Table [dbo].[ConnectionTests] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ConnectionTests](
	[TestID] [int] IDENTITY(1,1) NOT NULL,
	[FromInstance] [nvarchar](256) NOT NULL,
	[FromInstanceID] [int] NULL,
	[ToInstance] [nvarchar](256) NOT NULL,
	[ToInstanceID] [int] NULL,
	[Direction] [varchar](10) NOT NULL,
	[Provider] [nvarchar](128) NOT NULL,
	[ProviderString] [nvarchar](400) NULL,
	[Result] [varchar](40) NOT NULL,
	[Tls12Proven] [bit] NOT NULL,
	[FromHostLegacyTlsClientDisabled] [bit] NULL,
	[ErrorText] [nvarchar](max) NULL,
	[TestedBy] [sysname] NOT NULL,
	[TestedOn] [datetime] NOT NULL,
	[HandshakeSucceeded] [bit] NULL,
	[AuthenticationSucceeded] [bit] NULL,
	[AuthenticationFailed] [bit] NULL,
	[ToHostLegacyTlsServerDisabled] [bit] NULL,
 CONSTRAINT [PK_ConnectionTests] PRIMARY KEY CLUSTERED 
(
	[TestID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_ConnectionTestLatest] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   VIEW [dbo].[vw_ConnectionTestLatest]
AS
SELECT FromInstance, ToInstance, Direction, Provider, ProviderString, Result,
       Tls12Proven, FromHostLegacyTlsClientDisabled, ErrorText, TestedBy, TestedOn
FROM (
    SELECT ct.*, ROW_NUMBER() OVER (PARTITION BY ct.FromInstance, ct.ToInstance, ct.Direction, ct.Provider
                                    ORDER BY ct.TestedOn DESC, ct.TestID DESC) AS rn
    FROM dbo.ConnectionTests AS ct
) AS x
WHERE rn = 1;
GO
/* Table [dbo].[Issues] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Issues](
	[IssueID] [int] IDENTITY(1,1) NOT NULL,
	[MigrationID] [int] NOT NULL,
	[Severity] [varchar](20) NULL,
	[Status] [varchar](20) NULL,
	[Description] [nvarchar](max) NULL,
	[Resolution] [nvarchar](max) NULL,
	[OpenedDate] [datetime] NULL,
	[ClosedDate] [datetime] NULL,
 CONSTRAINT [PK_Issues] PRIMARY KEY CLUSTERED 
(
	[IssueID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_OpenIssues] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE VIEW [dbo].[vw_OpenIssues]
AS
SELECT
      i.ServerName
    , d.DatabaseName
    , iss.Severity
    , iss.Status
    , iss.Description
FROM dbo.Issues iss
JOIN dbo.MigrationPlans mp
    ON iss.MigrationID = mp.MigrationID
JOIN dbo.Databases d
    ON mp.DatabaseID = d.DatabaseID
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID
WHERE iss.Status <> 'Closed';
GO
/* View [dbo].[vw_DependencyRisk] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE VIEW [dbo].[vw_DependencyRisk]
AS
SELECT
      i.ServerName
    , d.DatabaseName
    , dep.DependencyType
    , dep.DependencyName
    , dep.RiskLevel
FROM dbo.Dependencies dep
JOIN dbo.Databases d
    ON dep.DatabaseID = d.DatabaseID
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID;
GO
/* View [dbo].[vw_CutoverCandidates] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE VIEW [dbo].[vw_CutoverCandidates]
AS
SELECT
      i.ServerName
    , d.DatabaseName
    , mp.TargetServer
    , mp.MigrationMethod
FROM dbo.MigrationPlans mp
JOIN dbo.Databases d
    ON mp.DatabaseID = d.DatabaseID
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID
WHERE mp.UATCompleted = 1
  AND mp.ReadyForMigration = 1;
GO
/* Table [dbo].[Backups] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Backups](
	[BackupID] [bigint] IDENTITY(1,1) NOT NULL,
	[DatabaseID] [int] NOT NULL,
	[BackupType] [varchar](25) NOT NULL,
	[BackupStartDate] [datetime] NULL,
	[BackupFinishDate] [datetime] NULL,
	[FirstLSN] [numeric](25, 0) NULL,
	[LastLSN] [numeric](25, 0) NULL,
	[CheckpointLSN] [numeric](25, 0) NULL,
	[DatabaseBackupLSN] [numeric](25, 0) NULL,
	[BackupSizeGB] [decimal](18, 2) NULL,
	[PhysicalDeviceName] [nvarchar](4000) NULL,
	[BackupSoftware] [varchar](50) NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_Backups] PRIMARY KEY CLUSTERED 
(
	[BackupID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* View [dbo].[vw_BackupChainHealth] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE VIEW [dbo].[vw_BackupChainHealth]
AS
SELECT
      i.ServerName
    , d.DatabaseName
    , MAX(CASE WHEN b.BackupType='FULL'
        THEN b.BackupFinishDate END) AS LastFull
    , MAX(CASE WHEN b.BackupType='DIFF'
        THEN b.BackupFinishDate END) AS LastDiff
    , MAX(CASE WHEN b.BackupType='LOG'
        THEN b.BackupFinishDate END) AS LastLog
FROM dbo.Backups b
JOIN dbo.Databases d
    ON b.DatabaseID = d.DatabaseID
JOIN dbo.Instances i
    ON d.InstanceID = i.InstanceID
GROUP BY
      i.ServerName
    , d.DatabaseName;
GO
/* Table [dbo].[ProjectSettings] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ProjectSettings](
	[SettingName] [varchar](100) NOT NULL,
	[SettingValue] [nvarchar](400) NOT NULL,
	[Notes] [nvarchar](max) NULL,
	[ModifiedDate] [datetime] NOT NULL,
 CONSTRAINT [PK_ProjectSettings] PRIMARY KEY CLUSTERED 
(
	[SettingName] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* View [dbo].[vw_LinkOrderingConstraints] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ===================================================================== 2. Ordering view: evidence first, OS heuristic only as fallback */
CREATE   VIEW [dbo].[vw_LinkOrderingConstraints]
AS
WITH s AS
(
    SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.ProjectSettings
                             WHERE SettingName = 'NewServersAcceptTls10' AND SettingValue = N'Yes')
                THEN 1 ELSE 0 END AS AcceptTls10
),
d AS
(
    SELECT d.*,
        -- Can a NEW caller reach the OLD target over TLS 1.2?
        CASE WHEN ttr.NewToOldTls12 = 'Proven' THEN 1
             WHEN ttr.NewToOldTls12 = 'Failed' THEN 0
             WHEN d.TargetSqlTls12 IN ('No','Likely no') THEN 0
             ELSE 1 END AS TargetTls12Ok,
        CASE WHEN ttr.NewToOldTls12 IN ('Proven','Failed') THEN 'Tested' ELSE 'Assumed' END AS TargetEvidence,
        -- Can the OLD caller reach a NEW target over TLS 1.2?
        CASE WHEN ctr.OldToNewTls12 = 'Proven' THEN 1
             WHEN ctr.OldToNewTls12 = 'Failed' THEN 0
             WHEN d.CallerOs LIKE N'%2008 R2%' AND ISNULL(d.CallerOsTls12Client, '(no key)') <> 'Enabled' THEN 0
             WHEN d.CallerSqlTls12 IN ('No','Likely no') THEN 0
             ELSE 1 END AS CallerTls12ClientOk,
        CASE WHEN ctr.OldToNewTls12 IN ('Proven','Failed') THEN 'Tested' ELSE 'Assumed' END AS CallerEvidence
    FROM dbo.vw_LinkDependencies AS d
    LEFT JOIN dbo.ServerTlsReadiness AS ttr ON ttr.InstanceID = d.TargetInstanceID
    LEFT JOIN dbo.ServerTlsReadiness AS ctr ON ctr.InstanceID = d.CallerInstanceID
    WHERE d.LinkRole = 'Application' AND d.CallerInScope = 1 AND d.TargetInScope = 1
)
SELECT  d.Caller, d.Target, d.LinkName, d.CallerWave, d.TargetWave,
        d.TargetTls12Ok, d.TargetEvidence, d.CallerTls12ClientOk, d.CallerEvidence,
        CASE WHEN EXISTS (SELECT 1 FROM dbo.vw_LinkDependencies AS r
                          WHERE r.LinkRole = 'Application' AND r.Caller = d.Target AND r.Target = d.Caller)
             THEN 1 ELSE 0 END AS Mutual,
        CASE
            WHEN s.AcceptTls10 = 1                                   THEN 'Any order (TLS 1.0 accepted)'
            WHEN d.TargetTls12Ok = 0 AND d.CallerTls12ClientOk = 0   THEN 'Same cutover window'
            WHEN d.TargetTls12Ok = 0                                 THEN 'Target before or with caller'
            WHEN d.CallerTls12ClientOk = 0                           THEN 'Caller before or with target'
            ELSE 'Any order'
        END AS RequiredOrder,
        CONCAT(
          CASE WHEN d.TargetTls12Ok = 0
               THEN N'Old ' + d.Target + N' cannot do TLS 1.2 (' + d.TargetEvidence + N'): a new ' + d.Caller
                  + N' needs a TLS 1.0 exception, or ' + d.Target + N' moves first. ' ELSE N'' END,
          CASE WHEN d.CallerTls12ClientOk = 0
               THEN N'Old ' + d.Caller + N' may not connect with TLS 1.2 (' + d.CallerEvidence + N'): run an OldToNew test before a new '
                  + d.Target + N' refuses TLS 1.0. ' ELSE N'' END,
          N'Pause ' + d.Caller + N' jobs/procs that use ' + d.LinkName + N' during ' + d.Target + N' cutover.') AS OrderingRule,
        CASE
            WHEN s.AcceptTls10 = 1 OR d.CallerWave IS NULL OR d.TargetWave IS NULL THEN 0
            WHEN d.CallerWave < d.TargetWave AND d.TargetTls12Ok = 0       THEN 1
            WHEN d.TargetWave < d.CallerWave AND d.CallerTls12ClientOk = 0 THEN 1
            ELSE 0
        END AS WaveViolation
FROM d CROSS JOIN s;
GO
/* Table [dbo].[AgentSchedules] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AgentSchedules](
	[ScheduleID] [bigint] IDENTITY(1,1) NOT NULL,
	[JobID] [bigint] NOT NULL,
	[ScheduleName] [sysname] NOT NULL,
	[FrequencyDescription] [nvarchar](500) NULL,
	[IsEnabled] [bit] NULL,
 CONSTRAINT [PK_AgentSchedules] PRIMARY KEY CLUSTERED 
(
	[ScheduleID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[ApplicationDatabases] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ApplicationDatabases](
	[ApplicationDatabaseID] [int] IDENTITY(1,1) NOT NULL,
	[ApplicationID] [int] NOT NULL,
	[DatabaseID] [int] NOT NULL,
 CONSTRAINT [PK_ApplicationDatabases] PRIMARY KEY CLUSTERED 
(
	[ApplicationDatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[ApplicationOwners] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ApplicationOwners](
	[OwnerID] [int] IDENTITY(1,1) NOT NULL,
	[OwnerName] [nvarchar](200) NOT NULL,
	[Department] [nvarchar](200) NULL,
	[EmailAddress] [nvarchar](300) NULL,
 CONSTRAINT [PK_ApplicationOwners] PRIMARY KEY CLUSTERED 
(
	[OwnerID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[Applications] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Applications](
	[ApplicationID] [int] IDENTITY(1,1) NOT NULL,
	[ApplicationName] [nvarchar](256) NOT NULL,
	[VendorName] [nvarchar](256) NULL,
	[CertifiedSqlVersion] [varchar](50) NULL,
	[BusinessCriticality] [varchar](25) NULL,
	[OwnerID] [int] NULL,
 CONSTRAINT [PK_Applications] PRIMARY KEY CLUSTERED 
(
	[ApplicationID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[Approvals] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Approvals](
	[ApprovalID] [int] IDENTITY(1,1) NOT NULL,
	[MigrationID] [int] NOT NULL,
	[ApprovalType] [varchar](50) NULL,
	[ApprovedBy] [nvarchar](256) NULL,
	[ApprovalDate] [datetime] NULL,
	[Comments] [nvarchar](max) NULL,
 CONSTRAINT [PK_Approvals] PRIMARY KEY CLUSTERED 
(
	[ApprovalID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[AuditHistory] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[AuditHistory](
	[AuditID] [bigint] IDENTITY(1,1) NOT NULL,
	[ExecutionTime] [datetime2](7) NOT NULL,
	[ScriptName] [nvarchar](256) NULL,
	[ActionType] [varchar](50) NULL,
	[TargetObject] [nvarchar](512) NULL,
	[ResultStatus] [varchar](20) NULL,
	[MessageText] [nvarchar](max) NULL,
 CONSTRAINT [PK_AuditHistory] PRIMARY KEY CLUSTERED 
(
	[AuditID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[Credentials] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Credentials](
	[CredentialID] [int] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[CredentialName] [sysname] NOT NULL,
	[IdentityName] [nvarchar](512) NULL,
	[CollectionDate] [datetime2](7) NULL,
 CONSTRAINT [PK_Credentials] PRIMARY KEY CLUSTERED 
(
	[CredentialID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[CutoverEvents] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[CutoverEvents](
	[CutoverID] [int] IDENTITY(1,1) NOT NULL,
	[MigrationID] [int] NOT NULL,
	[EventTime] [datetime] NULL,
	[EventType] [varchar](50) NULL,
	[EventDescription] [nvarchar](max) NULL,
	[PerformedBy] [nvarchar](256) NULL,
 CONSTRAINT [PK_CutoverEvents] PRIMARY KEY CLUSTERED 
(
	[CutoverID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[ExtendedProcedures] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ExtendedProcedures](
	[ExtendedProcedureID] [bigint] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[ProcName] [sysname] NOT NULL,
	[DllName] [nvarchar](260) NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_ExtendedProcedures] PRIMARY KEY CLUSTERED 
(
	[ExtendedProcedureID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[LinkedServerLogins] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[LinkedServerLogins](
	[LinkedServerLoginID] [bigint] IDENTITY(1,1) NOT NULL,
	[LinkedServerID] [bigint] NOT NULL,
	[LocalLogin] [nvarchar](256) NOT NULL,
	[UsesSelfCredential] [bit] NULL,
	[RemoteLogin] [sysname] NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
 CONSTRAINT [PK_LinkedServerLogins] PRIMARY KEY CLUSTERED 
(
	[LinkedServerLoginID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[LoginRoleMembership] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[LoginRoleMembership](
	[MembershipID] [bigint] IDENTITY(1,1) NOT NULL,
	[LoginID] [bigint] NOT NULL,
	[RoleID] [int] NOT NULL,
 CONSTRAINT [PK_LoginRoleMembership] PRIMARY KEY CLUSTERED 
(
	[MembershipID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[Logins] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Logins](
	[LoginID] [bigint] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[LoginName] [sysname] NOT NULL,
	[LoginType] [varchar](50) NULL,
	[IsDisabled] [bit] NULL,
	[DefaultDatabase] [sysname] NULL,
	[SidHash] [varbinary](256) NULL,
	[CollectionDate] [datetime2](7) NOT NULL,
	[ExecutionID] [bigint] NULL,
	[LoginSid] [varbinary](85) NULL,
	[IsSysAdmin] [bit] NULL,
	[IsPolicyChecked] [bit] NULL,
	[IsExpirationChecked] [bit] NULL,
 CONSTRAINT [PK_Logins] PRIMARY KEY CLUSTERED 
(
	[LoginID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[Proxies] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[Proxies](
	[ProxyID] [int] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[ProxyName] [sysname] NOT NULL,
	[CredentialName] [sysname] NULL,
	[CollectionDate] [datetime2](7) NULL,
 CONSTRAINT [PK_Proxies] PRIMARY KEY CLUSTERED 
(
	[ProxyID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[RestoreTracking] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[RestoreTracking](
	[RestoreTrackingID] [bigint] IDENTITY(1,1) NOT NULL,
	[MigrationID] [int] NOT NULL,
	[BackupID] [bigint] NOT NULL,
	[RestoreStartTime] [datetime2](7) NULL,
	[RestoreEndTime] [datetime2](7) NULL,
	[RestoreStatus] [varchar](25) NOT NULL,
	[FirstLSN] [numeric](25, 0) NULL,
	[LastLSN] [numeric](25, 0) NULL,
	[ErrorMessage] [nvarchar](max) NULL,
 CONSTRAINT [PK_RestoreTracking] PRIMARY KEY CLUSTERED 
(
	[RestoreTrackingID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[ServerRoles] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ServerRoles](
	[RoleID] [int] IDENTITY(1,1) NOT NULL,
	[InstanceID] [int] NOT NULL,
	[RoleName] [sysname] NOT NULL,
 CONSTRAINT [PK_ServerRoles] PRIMARY KEY CLUSTERED 
(
	[RoleID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[SSRSArtifacts] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[SSRSArtifacts](
	[ArtifactID] [bigint] IDENTITY(1,1) NOT NULL,
	[SSRSInstanceID] [int] NOT NULL,
	[ArtifactType] [varchar](50) NULL,
	[ArtifactPath] [nvarchar](1024) NULL,
	[LastModified] [datetime] NULL,
 CONSTRAINT [PK_SSRSArtifacts] PRIMARY KEY CLUSTERED 
(
	[ArtifactID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[SSRSInstances] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[SSRSInstances](
	[SSRSInstanceID] [int] IDENTITY(1,1) NOT NULL,
	[ServerName] [sysname] NOT NULL,
	[SSRSVersion] [varchar](100) NULL,
	[ReportServerDatabase] [sysname] NULL,
 CONSTRAINT [PK_SSRSInstances] PRIMARY KEY CLUSTERED 
(
	[SSRSInstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY]
GO
/* Table [dbo].[UATResults] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[UATResults](
	[UATID] [int] IDENTITY(1,1) NOT NULL,
	[MigrationID] [int] NOT NULL,
	[TestDate] [datetime] NULL,
	[TesterName] [nvarchar](256) NULL,
	[ResultStatus] [varchar](25) NULL,
	[Findings] [nvarchar](max) NULL,
	[SignoffReceived] [bit] NULL,
 CONSTRAINT [PK_UATResults] PRIMARY KEY CLUSTERED 
(
	[UATID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [dbo].[ValidationResults] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[ValidationResults](
	[ValidationID] [int] IDENTITY(1,1) NOT NULL,
	[MigrationID] [int] NOT NULL,
	[ValidationName] [nvarchar](256) NULL,
	[ValidationResult] [varchar](20) NULL,
	[ValidationDetails] [nvarchar](max) NULL,
	[ValidationDate] [datetime] NULL,
 CONSTRAINT [PK_ValidationResults] PRIMARY KEY CLUSTERED 
(
	[ValidationID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [stg].[AgentJobs] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[AgentJobs](
	[InstanceID] [int] NOT NULL,
	[JobName] [sysname] NOT NULL,
	[OwnerLogin] [sysname] NULL,
	[Enabled] [bit] NULL,
	[CategoryName] [sysname] NULL
) ON [PRIMARY]
GO
/* Table [stg].[AgentJobSteps] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[AgentJobSteps](
	[InstanceID] [int] NOT NULL,
	[JobName] [sysname] NOT NULL,
	[StepNumber] [int] NOT NULL,
	[StepName] [sysname] NULL,
	[Subsystem] [nvarchar](40) NULL,
	[CommandText] [nvarchar](max) NULL
) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY]
GO
/* Table [stg].[Credentials] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[Credentials](
	[InstanceID] [int] NOT NULL,
	[CredentialName] [sysname] NOT NULL,
	[IdentityName] [nvarchar](4000) NULL
) ON [PRIMARY]
GO
/* Table [stg].[DatabaseFeatureDetail] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[DatabaseFeatureDetail](
	[InstanceID] [int] NOT NULL,
	[DatabaseName] [sysname] NOT NULL,
	[HasClrObjects] [bit] NULL,
	[HasFileStream] [bit] NULL,
	[UsesPartitioning] [bit] NULL,
	[UsesCompression] [bit] NULL
) ON [PRIMARY]
GO
/* Table [stg].[DatabaseFeatures] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[DatabaseFeatures](
	[InstanceID] [int] NOT NULL,
	[DatabaseName] [sysname] NOT NULL,
	[StateDesc] [nvarchar](60) NULL,
	[IsCdcEnabled] [bit] NULL,
	[IsBrokerEnabled] [bit] NULL,
	[IsChangeTrackingEnabled] [bit] NULL,
	[IsPublished] [bit] NULL,
	[IsMergePublished] [bit] NULL,
	[IsSubscribed] [bit] NULL,
	[IsDistributor] [bit] NULL,
	[IsEncrypted] [bit] NULL,
	[SnapshotIsolationState] [nvarchar](60) NULL,
	[IsReadCommittedSnapshotOn] [bit] NULL,
	[IsTrustworthyOn] [bit] NULL
) ON [PRIMARY]
GO
/* Table [stg].[Databases] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[Databases](
	[InstanceID] [int] NOT NULL,
	[DatabaseName] [sysname] NOT NULL,
	[CompatibilityLevel] [int] NULL,
	[RecoveryModel] [nvarchar](60) NULL,
	[StateDesc] [nvarchar](60) NULL,
	[OwnerName] [sysname] NULL
) ON [PRIMARY]
GO
/* Table [stg].[DatabaseSizes] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[DatabaseSizes](
	[InstanceID] [int] NOT NULL,
	[DatabaseName] [sysname] NOT NULL,
	[DataSizeGB] [decimal](18, 2) NULL,
	[LogSizeGB] [decimal](18, 2) NULL,
	[LastFullBackup] [datetime] NULL,
	[LastDiffBackup] [datetime] NULL,
	[LastLogBackup] [datetime] NULL
) ON [PRIMARY]
GO
/* Table [stg].[ExtendedProcedures] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[ExtendedProcedures](
	[InstanceID] [int] NOT NULL,
	[ProcName] [sysname] NOT NULL,
	[DllName] [nvarchar](260) NULL
) ON [PRIMARY]
GO
/* Table [stg].[InstanceConfigurations] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[InstanceConfigurations](
	[InstanceID] [int] NOT NULL,
	[ConfigName] [nvarchar](128) NOT NULL,
	[ConfigValue] [bigint] NULL,
	[ConfigValueInUse] [bigint] NULL
) ON [PRIMARY]
GO
/* Table [stg].[LinkedServerLogins] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[LinkedServerLogins](
	[InstanceID] [int] NOT NULL,
	[LinkedServerName] [sysname] NOT NULL,
	[LocalLogin] [nvarchar](256) NOT NULL,
	[UsesSelfCredential] [bit] NULL,
	[RemoteLogin] [sysname] NULL
) ON [PRIMARY]
GO
/* Table [stg].[LinkedServers] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[LinkedServers](
	[InstanceID] [int] NOT NULL,
	[LinkedServerName] [sysname] NOT NULL,
	[ProductName] [sysname] NULL,
	[ProviderName] [sysname] NULL,
	[DataSource] [nvarchar](4000) NULL,
	[ProviderString] [nvarchar](4000) NULL,
	[IsRpcOutEnabled] [bit] NULL,
	[IsDataAccessEnabled] [bit] NULL
) ON [PRIMARY]
GO
/* Table [stg].[Logins] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[Logins](
	[InstanceID] [int] NOT NULL,
	[LoginName] [sysname] NOT NULL,
	[LoginType] [nvarchar](60) NULL,
	[LoginSid] [varbinary](85) NULL,
	[IsDisabled] [bit] NULL,
	[DefaultDatabase] [sysname] NULL,
	[IsPolicyChecked] [bit] NULL,
	[IsExpirationChecked] [bit] NULL,
	[IsSysAdmin] [bit] NULL
) ON [PRIMARY]
GO
/* Table [stg].[Proxies] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [stg].[Proxies](
	[InstanceID] [int] NOT NULL,
	[ProxyName] [sysname] NOT NULL,
	[CredentialName] [sysname] NULL
) ON [PRIMARY]
GO
/* Index [IX_AgentJobs_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_AgentJobs_ExecutionID] ON [dbo].[AgentJobs]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_AgentJobs_Instance] */
CREATE NONCLUSTERED INDEX [IX_AgentJobs_Instance] ON [dbo].[AgentJobs]
(
	[InstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_AssessmentDatabases_Import] */
CREATE NONCLUSTERED INDEX [IX_AssessmentDatabases_Import] ON [dbo].[AssessmentDatabases]
(
	[AssessmentImportID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_AssessmentFindings_Db] */
CREATE NONCLUSTERED INDEX [IX_AssessmentFindings_Db] ON [dbo].[AssessmentFindings]
(
	[AssessmentDatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_AssessmentImpactedObjects_Finding] */
CREATE NONCLUSTERED INDEX [IX_AssessmentImpactedObjects_Finding] ON [dbo].[AssessmentImpactedObjects]
(
	[FindingID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [UQ_AssessmentImports_File] */
CREATE UNIQUE NONCLUSTERED INDEX [UQ_AssessmentImports_File] ON [dbo].[AssessmentImports]
(
	[AssessmentFileName] ASC,
	[FileWriteTime] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Backups_Database_Date] */
CREATE NONCLUSTERED INDEX [IX_Backups_Database_Date] ON [dbo].[Backups]
(
	[DatabaseID] ASC,
	[BackupFinishDate] DESC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Backups_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_Backups_ExecutionID] ON [dbo].[Backups]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Backups_LSN] */
CREATE NONCLUSTERED INDEX [IX_Backups_LSN] ON [dbo].[Backups]
(
	[DatabaseID] ASC,
	[FirstLSN] ASC,
	[LastLSN] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_DatabaseFeatures_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_DatabaseFeatures_ExecutionID] ON [dbo].[DatabaseFeatures]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [UQ_DatabaseFeatures_DatabaseID] */
CREATE UNIQUE NONCLUSTERED INDEX [UQ_DatabaseFeatures_DatabaseID] ON [dbo].[DatabaseFeatures]
(
	[DatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Databases_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_Databases_ExecutionID] ON [dbo].[Databases]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [IX_Databases_Instance_Database] */
CREATE UNIQUE NONCLUSTERED INDEX [IX_Databases_Instance_Database] ON [dbo].[Databases]
(
	[InstanceID] ASC,
	[DatabaseName] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Databases_InstanceID] */
CREATE NONCLUSTERED INDEX [IX_Databases_InstanceID] ON [dbo].[Databases]
(
	[InstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Dependencies_Database] */
CREATE NONCLUSTERED INDEX [IX_Dependencies_Database] ON [dbo].[Dependencies]
(
	[DatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Dependencies_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_Dependencies_ExecutionID] ON [dbo].[Dependencies]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_ExtendedProcedures_InstanceID] */
CREATE NONCLUSTERED INDEX [IX_ExtendedProcedures_InstanceID] ON [dbo].[ExtendedProcedures]
(
	[InstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [UQ_InstanceConfigurations_Instance_Config] */
CREATE UNIQUE NONCLUSTERED INDEX [UQ_InstanceConfigurations_Instance_Config] ON [dbo].[InstanceConfigurations]
(
	[InstanceID] ASC,
	[ConfigName] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Instances_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_Instances_ExecutionID] ON [dbo].[Instances]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [IX_Instances_Server_Instance] */
CREATE UNIQUE NONCLUSTERED INDEX [IX_Instances_Server_Instance] ON [dbo].[Instances]
(
	[ServerName] ASC,
	[InstanceName] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_InventoryExecution_GUID] */
CREATE UNIQUE NONCLUSTERED INDEX [IX_InventoryExecution_GUID] ON [dbo].[InventoryExecution]
(
	[ExecutionGuid] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_InventoryExecution_StartedDate] */
CREATE NONCLUSTERED INDEX [IX_InventoryExecution_StartedDate] ON [dbo].[InventoryExecution]
(
	[StartedDate] DESC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [IX_InventoryExecution_Status] */
CREATE NONCLUSTERED INDEX [IX_InventoryExecution_Status] ON [dbo].[InventoryExecution]
(
	[Status] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_InventoryExecutionDetail_Execution] */
CREATE NONCLUSTERED INDEX [IX_InventoryExecutionDetail_Execution] ON [dbo].[InventoryExecutionDetail]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [IX_InventoryExecutionDetail_Server] */
CREATE NONCLUSTERED INDEX [IX_InventoryExecutionDetail_Server] ON [dbo].[InventoryExecutionDetail]
(
	[ServerName] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [IX_Issues_Status] */
CREATE NONCLUSTERED INDEX [IX_Issues_Status] ON [dbo].[Issues]
(
	[Status] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_LinkedServerEdges_ScanTime] */
CREATE NONCLUSTERED INDEX [IX_LinkedServerEdges_ScanTime] ON [dbo].[LinkedServerEdges]
(
	[ScanTime] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_LinkedServerLogins_LinkedServerID] */
CREATE NONCLUSTERED INDEX [IX_LinkedServerLogins_LinkedServerID] ON [dbo].[LinkedServerLogins]
(
	[LinkedServerID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_LinkedServers_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_LinkedServers_ExecutionID] ON [dbo].[LinkedServers]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_LinkedServers_Instance] */
CREATE NONCLUSTERED INDEX [IX_LinkedServers_Instance] ON [dbo].[LinkedServers]
(
	[InstanceID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_Logins_ExecutionID] */
CREATE NONCLUSTERED INDEX [IX_Logins_ExecutionID] ON [dbo].[Logins]
(
	[ExecutionID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [UQ_Logins_Instance_Login] */
CREATE UNIQUE NONCLUSTERED INDEX [UQ_Logins_Instance_Login] ON [dbo].[Logins]
(
	[InstanceID] ASC,
	[LoginName] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [IX_MigrationPlans_Readiness] */
CREATE NONCLUSTERED INDEX [IX_MigrationPlans_Readiness] ON [dbo].[MigrationPlans]
(
	[ReadyForMigration] ASC,
	[UATCompleted] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/* Index [IX_MigrationPlans_Status] */
CREATE NONCLUSTERED INDEX [IX_MigrationPlans_Status] ON [dbo].[MigrationPlans]
(
	[CurrentStatus] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
/* Index [UQ_MigrationPlans_DatabaseID] */
CREATE UNIQUE NONCLUSTERED INDEX [UQ_MigrationPlans_DatabaseID] ON [dbo].[MigrationPlans]
(
	[DatabaseID] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
SET ARITHABORT ON
SET CONCAT_NULL_YIELDS_NULL ON
SET QUOTED_IDENTIFIER ON
SET ANSI_NULLS ON
SET ANSI_PADDING ON
SET ANSI_WARNINGS ON
SET NUMERIC_ROUNDABORT OFF
GO
/* Index [UQ_ReadinessActions_Key] */
CREATE UNIQUE NONCLUSTERED INDEX [UQ_ReadinessActions_Key] ON [dbo].[ReadinessActions]
(
	[InstanceID] ASC,
	[ActionKey] ASC,
	[DatabaseKey] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON) ON [PRIMARY]
GO
ALTER TABLE [dbo].[AssessmentDatabases] ADD  CONSTRAINT [DF_AssessmentDatabases_Scope]  DEFAULT ('Database') FOR [Scope]
GO
ALTER TABLE [dbo].[AssessmentImports] ADD  DEFAULT (sysutcdatetime()) FOR [ImportedDate]
GO
ALTER TABLE [dbo].[AuditHistory] ADD  DEFAULT (sysutcdatetime()) FOR [ExecutionTime]
GO
ALTER TABLE [dbo].[ConnectionTests] ADD  CONSTRAINT [DF_ConnectionTests_Tls]  DEFAULT ((0)) FOR [Tls12Proven]
GO
ALTER TABLE [dbo].[ConnectionTests] ADD  CONSTRAINT [DF_ConnectionTests_By]  DEFAULT (suser_sname()) FOR [TestedBy]
GO
ALTER TABLE [dbo].[ConnectionTests] ADD  CONSTRAINT [DF_ConnectionTests_On]  DEFAULT (getdate()) FOR [TestedOn]
GO
ALTER TABLE [dbo].[Credentials] ADD  CONSTRAINT [DF_Credentials_CollectionDate]  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[DatabaseFeatures] ADD  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[Databases] ADD  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[Databases] ADD  CONSTRAINT [DF_Databases_InScope]  DEFAULT ((1)) FOR [InScope]
GO
ALTER TABLE [dbo].[Databases] ADD  CONSTRAINT [DF_Databases_AssessmentWaived]  DEFAULT ((0)) FOR [AssessmentWaived]
GO
ALTER TABLE [dbo].[ExtendedProcedures] ADD  CONSTRAINT [DF_ExtendedProcedures_CollectionDate]  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[InstanceConfigurations] ADD  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[Instances] ADD  CONSTRAINT [DF_Instances_CollectionDate]  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[Instances] ADD  CONSTRAINT [DF_Instances_InScope]  DEFAULT ((1)) FOR [InScope]
GO
ALTER TABLE [dbo].[Instances] ADD  CONSTRAINT [DF_Instances_CutoverApproach]  DEFAULT ('Name/IP swap') FOR [CutoverApproach]
GO
ALTER TABLE [dbo].[InventoryExecution] ADD  CONSTRAINT [DF_InventoryExecution_Guid]  DEFAULT (newsequentialid()) FOR [ExecutionGuid]
GO
ALTER TABLE [dbo].[InventoryExecution] ADD  CONSTRAINT [DF_InventoryExecution_StartedDate]  DEFAULT (sysutcdatetime()) FOR [StartedDate]
GO
ALTER TABLE [dbo].[InventoryExecution] ADD  CONSTRAINT [DF_InventoryExecution_Status]  DEFAULT ('Running') FOR [Status]
GO
ALTER TABLE [dbo].[InventoryExecutionDetail] ADD  CONSTRAINT [DF_InventoryExecutionDetail_Start]  DEFAULT (sysutcdatetime()) FOR [CollectionStarted]
GO
ALTER TABLE [dbo].[InventoryExecutionDetail] ADD  CONSTRAINT [DF_InventoryExecutionDetail_Status]  DEFAULT ('Running') FOR [Status]
GO
ALTER TABLE [dbo].[LinkedServerLogins] ADD  CONSTRAINT [DF_LinkedServerLogins_CollectionDate]  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[LinkedServers] ADD  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[Logins] ADD  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[MigrationAssessments] ADD  CONSTRAINT [DF_MigrationAssessments_AssessmentDate]  DEFAULT (sysutcdatetime()) FOR [AssessmentDate]
GO
ALTER TABLE [dbo].[MigrationPlans] ADD  DEFAULT ((1)) FOR [UATRequired]
GO
ALTER TABLE [dbo].[MigrationPlans] ADD  DEFAULT ((0)) FOR [UATCompleted]
GO
ALTER TABLE [dbo].[MigrationPlans] ADD  DEFAULT ((0)) FOR [ReadyForMigration]
GO
ALTER TABLE [dbo].[MigrationPlans] ADD  CONSTRAINT [DF_MigrationPlans_PlanSource]  DEFAULT ('Auto') FOR [PlanSource]
GO
ALTER TABLE [dbo].[ProjectSettings] ADD  CONSTRAINT [DF_ProjectSettings_Mod]  DEFAULT (getdate()) FOR [ModifiedDate]
GO
ALTER TABLE [dbo].[Proxies] ADD  CONSTRAINT [DF_Proxies_CollectionDate]  DEFAULT (sysutcdatetime()) FOR [CollectionDate]
GO
ALTER TABLE [dbo].[ReadinessActions] ADD  CONSTRAINT [DF_ReadinessActions_Blocking]  DEFAULT ((0)) FOR [Blocking]
GO
ALTER TABLE [dbo].[ReadinessActions] ADD  CONSTRAINT [DF_ReadinessActions_Status]  DEFAULT ('Open') FOR [Status]
GO
ALTER TABLE [dbo].[ReadinessActions] ADD  CONSTRAINT [DF_ReadinessActions_Source]  DEFAULT ('Auto') FOR [Source]
GO
ALTER TABLE [dbo].[ReadinessActions] ADD  CONSTRAINT [DF_ReadinessActions_Created]  DEFAULT (sysutcdatetime()) FOR [CreatedDate]
GO
ALTER TABLE [dbo].[ServerTlsReadiness] ADD  CONSTRAINT [DF_ServerTlsReadiness_Build]  DEFAULT (getdate()) FOR [BuildCheckedDate]
GO
ALTER TABLE [dbo].[AgentJobs]  WITH CHECK ADD  CONSTRAINT [FK_AgentJobs_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[AgentJobs] CHECK CONSTRAINT [FK_AgentJobs_Instances]
GO
ALTER TABLE [dbo].[AgentJobs]  WITH CHECK ADD  CONSTRAINT [FK_AgentJobs_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[AgentJobs] CHECK CONSTRAINT [FK_AgentJobs_InventoryExecution]
GO
ALTER TABLE [dbo].[AgentJobSteps]  WITH CHECK ADD  CONSTRAINT [FK_AgentJobSteps_Jobs] FOREIGN KEY([JobID])
REFERENCES [dbo].[AgentJobs] ([JobID])
GO
ALTER TABLE [dbo].[AgentJobSteps] CHECK CONSTRAINT [FK_AgentJobSteps_Jobs]
GO
ALTER TABLE [dbo].[AgentSchedules]  WITH CHECK ADD  CONSTRAINT [FK_AgentSchedules_Jobs] FOREIGN KEY([JobID])
REFERENCES [dbo].[AgentJobs] ([JobID])
GO
ALTER TABLE [dbo].[AgentSchedules] CHECK CONSTRAINT [FK_AgentSchedules_Jobs]
GO
ALTER TABLE [dbo].[ApplicationDatabases]  WITH CHECK ADD  CONSTRAINT [FK_ApplicationDatabases_Applications] FOREIGN KEY([ApplicationID])
REFERENCES [dbo].[Applications] ([ApplicationID])
GO
ALTER TABLE [dbo].[ApplicationDatabases] CHECK CONSTRAINT [FK_ApplicationDatabases_Applications]
GO
ALTER TABLE [dbo].[ApplicationDatabases]  WITH CHECK ADD  CONSTRAINT [FK_ApplicationDatabases_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[ApplicationDatabases] CHECK CONSTRAINT [FK_ApplicationDatabases_Databases]
GO
ALTER TABLE [dbo].[Applications]  WITH CHECK ADD  CONSTRAINT [FK_Applications_Owners] FOREIGN KEY([OwnerID])
REFERENCES [dbo].[ApplicationOwners] ([OwnerID])
GO
ALTER TABLE [dbo].[Applications] CHECK CONSTRAINT [FK_Applications_Owners]
GO
ALTER TABLE [dbo].[Approvals]  WITH CHECK ADD  CONSTRAINT [FK_Approvals_MigrationPlans] FOREIGN KEY([MigrationID])
REFERENCES [dbo].[MigrationPlans] ([MigrationID])
GO
ALTER TABLE [dbo].[Approvals] CHECK CONSTRAINT [FK_Approvals_MigrationPlans]
GO
ALTER TABLE [dbo].[AssessmentDatabases]  WITH CHECK ADD  CONSTRAINT [FK_AssessmentDatabases_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[AssessmentDatabases] CHECK CONSTRAINT [FK_AssessmentDatabases_Databases]
GO
ALTER TABLE [dbo].[AssessmentDatabases]  WITH CHECK ADD  CONSTRAINT [FK_AssessmentDatabases_Imports] FOREIGN KEY([AssessmentImportID])
REFERENCES [dbo].[AssessmentImports] ([AssessmentImportID])
GO
ALTER TABLE [dbo].[AssessmentDatabases] CHECK CONSTRAINT [FK_AssessmentDatabases_Imports]
GO
ALTER TABLE [dbo].[AssessmentFindings]  WITH CHECK ADD  CONSTRAINT [FK_AssessmentFindings_Databases] FOREIGN KEY([AssessmentDatabaseID])
REFERENCES [dbo].[AssessmentDatabases] ([AssessmentDatabaseID])
GO
ALTER TABLE [dbo].[AssessmentFindings] CHECK CONSTRAINT [FK_AssessmentFindings_Databases]
GO
ALTER TABLE [dbo].[AssessmentImpactedObjects]  WITH CHECK ADD  CONSTRAINT [FK_AssessmentImpactedObjects_Findings] FOREIGN KEY([FindingID])
REFERENCES [dbo].[AssessmentFindings] ([FindingID])
GO
ALTER TABLE [dbo].[AssessmentImpactedObjects] CHECK CONSTRAINT [FK_AssessmentImpactedObjects_Findings]
GO
ALTER TABLE [dbo].[AssessmentImports]  WITH CHECK ADD  CONSTRAINT [FK_AssessmentImports_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[AssessmentImports] CHECK CONSTRAINT [FK_AssessmentImports_Instances]
GO
ALTER TABLE [dbo].[Backups]  WITH CHECK ADD  CONSTRAINT [FK_Backups_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[Backups] CHECK CONSTRAINT [FK_Backups_Databases]
GO
ALTER TABLE [dbo].[Backups]  WITH CHECK ADD  CONSTRAINT [FK_Backups_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[Backups] CHECK CONSTRAINT [FK_Backups_InventoryExecution]
GO
ALTER TABLE [dbo].[Credentials]  WITH CHECK ADD  CONSTRAINT [FK_Credentials_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[Credentials] CHECK CONSTRAINT [FK_Credentials_Instances]
GO
ALTER TABLE [dbo].[CutoverEvents]  WITH CHECK ADD  CONSTRAINT [FK_CutoverEvents_MigrationPlans] FOREIGN KEY([MigrationID])
REFERENCES [dbo].[MigrationPlans] ([MigrationID])
GO
ALTER TABLE [dbo].[CutoverEvents] CHECK CONSTRAINT [FK_CutoverEvents_MigrationPlans]
GO
ALTER TABLE [dbo].[DatabaseFeatures]  WITH CHECK ADD  CONSTRAINT [FK_DatabaseFeatures_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[DatabaseFeatures] CHECK CONSTRAINT [FK_DatabaseFeatures_Databases]
GO
ALTER TABLE [dbo].[DatabaseFeatures]  WITH CHECK ADD  CONSTRAINT [FK_DatabaseFeatures_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[DatabaseFeatures] CHECK CONSTRAINT [FK_DatabaseFeatures_InventoryExecution]
GO
ALTER TABLE [dbo].[Databases]  WITH CHECK ADD  CONSTRAINT [FK_Databases_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[Databases] CHECK CONSTRAINT [FK_Databases_Instances]
GO
ALTER TABLE [dbo].[Databases]  WITH CHECK ADD  CONSTRAINT [FK_Databases_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[Databases] CHECK CONSTRAINT [FK_Databases_InventoryExecution]
GO
ALTER TABLE [dbo].[Dependencies]  WITH CHECK ADD  CONSTRAINT [FK_Dependencies_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[Dependencies] CHECK CONSTRAINT [FK_Dependencies_Databases]
GO
ALTER TABLE [dbo].[Dependencies]  WITH CHECK ADD  CONSTRAINT [FK_Dependencies_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[Dependencies] CHECK CONSTRAINT [FK_Dependencies_InventoryExecution]
GO
ALTER TABLE [dbo].[ExtendedProcedures]  WITH CHECK ADD  CONSTRAINT [FK_ExtendedProcedures_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[ExtendedProcedures] CHECK CONSTRAINT [FK_ExtendedProcedures_Instances]
GO
ALTER TABLE [dbo].[ExtendedProcedures]  WITH CHECK ADD  CONSTRAINT [FK_ExtendedProcedures_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[ExtendedProcedures] CHECK CONSTRAINT [FK_ExtendedProcedures_InventoryExecution]
GO
ALTER TABLE [dbo].[InstanceConfigurations]  WITH CHECK ADD  CONSTRAINT [FK_InstanceConfigurations_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[InstanceConfigurations] CHECK CONSTRAINT [FK_InstanceConfigurations_Instances]
GO
ALTER TABLE [dbo].[Instances]  WITH CHECK ADD  CONSTRAINT [FK_Instances_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[Instances] CHECK CONSTRAINT [FK_Instances_InventoryExecution]
GO
ALTER TABLE [dbo].[InventoryExecutionDetail]  WITH CHECK ADD  CONSTRAINT [FK_InventoryExecutionDetail_Execution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[InventoryExecutionDetail] CHECK CONSTRAINT [FK_InventoryExecutionDetail_Execution]
GO
ALTER TABLE [dbo].[Issues]  WITH CHECK ADD  CONSTRAINT [FK_Issues_MigrationPlans] FOREIGN KEY([MigrationID])
REFERENCES [dbo].[MigrationPlans] ([MigrationID])
GO
ALTER TABLE [dbo].[Issues] CHECK CONSTRAINT [FK_Issues_MigrationPlans]
GO
ALTER TABLE [dbo].[LinkedServerLogins]  WITH CHECK ADD  CONSTRAINT [FK_LinkedServerLogins_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[LinkedServerLogins] CHECK CONSTRAINT [FK_LinkedServerLogins_InventoryExecution]
GO
ALTER TABLE [dbo].[LinkedServerLogins]  WITH CHECK ADD  CONSTRAINT [FK_LinkedServerLogins_LinkedServers] FOREIGN KEY([LinkedServerID])
REFERENCES [dbo].[LinkedServers] ([LinkedServerID])
GO
ALTER TABLE [dbo].[LinkedServerLogins] CHECK CONSTRAINT [FK_LinkedServerLogins_LinkedServers]
GO
ALTER TABLE [dbo].[LinkedServers]  WITH CHECK ADD  CONSTRAINT [FK_LinkedServers_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[LinkedServers] CHECK CONSTRAINT [FK_LinkedServers_Instances]
GO
ALTER TABLE [dbo].[LinkedServers]  WITH CHECK ADD  CONSTRAINT [FK_LinkedServers_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[LinkedServers] CHECK CONSTRAINT [FK_LinkedServers_InventoryExecution]
GO
ALTER TABLE [dbo].[LoginRoleMembership]  WITH CHECK ADD  CONSTRAINT [FK_LoginRoleMembership_Logins] FOREIGN KEY([LoginID])
REFERENCES [dbo].[Logins] ([LoginID])
GO
ALTER TABLE [dbo].[LoginRoleMembership] CHECK CONSTRAINT [FK_LoginRoleMembership_Logins]
GO
ALTER TABLE [dbo].[LoginRoleMembership]  WITH CHECK ADD  CONSTRAINT [FK_LoginRoleMembership_Roles] FOREIGN KEY([RoleID])
REFERENCES [dbo].[ServerRoles] ([RoleID])
GO
ALTER TABLE [dbo].[LoginRoleMembership] CHECK CONSTRAINT [FK_LoginRoleMembership_Roles]
GO
ALTER TABLE [dbo].[Logins]  WITH CHECK ADD  CONSTRAINT [FK_Logins_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[Logins] CHECK CONSTRAINT [FK_Logins_Instances]
GO
ALTER TABLE [dbo].[Logins]  WITH CHECK ADD  CONSTRAINT [FK_Logins_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[Logins] CHECK CONSTRAINT [FK_Logins_InventoryExecution]
GO
ALTER TABLE [dbo].[MigrationAssessments]  WITH CHECK ADD  CONSTRAINT [FK_MigrationAssessments_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[MigrationAssessments] CHECK CONSTRAINT [FK_MigrationAssessments_Databases]
GO
ALTER TABLE [dbo].[MigrationAssessments]  WITH CHECK ADD  CONSTRAINT [FK_MigrationAssessments_InventoryExecution] FOREIGN KEY([ExecutionID])
REFERENCES [dbo].[InventoryExecution] ([ExecutionID])
GO
ALTER TABLE [dbo].[MigrationAssessments] CHECK CONSTRAINT [FK_MigrationAssessments_InventoryExecution]
GO
ALTER TABLE [dbo].[MigrationPlans]  WITH CHECK ADD  CONSTRAINT [FK_MigrationPlans_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[MigrationPlans] CHECK CONSTRAINT [FK_MigrationPlans_Databases]
GO
ALTER TABLE [dbo].[Proxies]  WITH CHECK ADD  CONSTRAINT [FK_Proxies_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[Proxies] CHECK CONSTRAINT [FK_Proxies_Instances]
GO
ALTER TABLE [dbo].[ReadinessActions]  WITH CHECK ADD  CONSTRAINT [FK_ReadinessActions_Databases] FOREIGN KEY([DatabaseID])
REFERENCES [dbo].[Databases] ([DatabaseID])
GO
ALTER TABLE [dbo].[ReadinessActions] CHECK CONSTRAINT [FK_ReadinessActions_Databases]
GO
ALTER TABLE [dbo].[ReadinessActions]  WITH CHECK ADD  CONSTRAINT [FK_ReadinessActions_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[ReadinessActions] CHECK CONSTRAINT [FK_ReadinessActions_Instances]
GO
ALTER TABLE [dbo].[RestoreTracking]  WITH CHECK ADD  CONSTRAINT [FK_RestoreTracking_Backups] FOREIGN KEY([BackupID])
REFERENCES [dbo].[Backups] ([BackupID])
GO
ALTER TABLE [dbo].[RestoreTracking] CHECK CONSTRAINT [FK_RestoreTracking_Backups]
GO
ALTER TABLE [dbo].[RestoreTracking]  WITH CHECK ADD  CONSTRAINT [FK_RestoreTracking_MigrationPlans] FOREIGN KEY([MigrationID])
REFERENCES [dbo].[MigrationPlans] ([MigrationID])
GO
ALTER TABLE [dbo].[RestoreTracking] CHECK CONSTRAINT [FK_RestoreTracking_MigrationPlans]
GO
ALTER TABLE [dbo].[ServerRoles]  WITH CHECK ADD  CONSTRAINT [FK_ServerRoles_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[ServerRoles] CHECK CONSTRAINT [FK_ServerRoles_Instances]
GO
ALTER TABLE [dbo].[ServerTlsReadiness]  WITH CHECK ADD  CONSTRAINT [FK_ServerTlsReadiness_Instances] FOREIGN KEY([InstanceID])
REFERENCES [dbo].[Instances] ([InstanceID])
GO
ALTER TABLE [dbo].[ServerTlsReadiness] CHECK CONSTRAINT [FK_ServerTlsReadiness_Instances]
GO
ALTER TABLE [dbo].[SSRSArtifacts]  WITH CHECK ADD  CONSTRAINT [FK_SSRSArtifacts_SSRSInstances] FOREIGN KEY([SSRSInstanceID])
REFERENCES [dbo].[SSRSInstances] ([SSRSInstanceID])
GO
ALTER TABLE [dbo].[SSRSArtifacts] CHECK CONSTRAINT [FK_SSRSArtifacts_SSRSInstances]
GO
ALTER TABLE [dbo].[UATResults]  WITH CHECK ADD  CONSTRAINT [FK_UATResults_MigrationPlans] FOREIGN KEY([MigrationID])
REFERENCES [dbo].[MigrationPlans] ([MigrationID])
GO
ALTER TABLE [dbo].[UATResults] CHECK CONSTRAINT [FK_UATResults_MigrationPlans]
GO
ALTER TABLE [dbo].[ValidationResults]  WITH CHECK ADD  CONSTRAINT [FK_ValidationResults_MigrationPlans] FOREIGN KEY([MigrationID])
REFERENCES [dbo].[MigrationPlans] ([MigrationID])
GO
ALTER TABLE [dbo].[ValidationResults] CHECK CONSTRAINT [FK_ValidationResults_MigrationPlans]
GO
ALTER TABLE [dbo].[ConnectionTests]  WITH CHECK ADD  CONSTRAINT [CK_ConnectionTests_Direction] CHECK  (([Direction]='Other' OR [Direction]='OldToNew' OR [Direction]='NewToOld'))
GO
ALTER TABLE [dbo].[ConnectionTests] CHECK CONSTRAINT [CK_ConnectionTests_Direction]
GO
ALTER TABLE [dbo].[ReadinessActions]  WITH CHECK ADD  CONSTRAINT [CK_ReadinessActions_Category] CHECK  (([Category]='Task' OR [Category]='Risk' OR [Category]='Decision' OR [Category]='Question' OR [Category]='Manual' OR [Category]='UAT' OR [Category]='Build' OR [Category]='Change' OR [Category]='Check'))
GO
ALTER TABLE [dbo].[ReadinessActions] CHECK CONSTRAINT [CK_ReadinessActions_Category]
GO
ALTER TABLE [dbo].[ReadinessActions]  WITH CHECK ADD  CONSTRAINT [CK_ReadinessActions_Status] CHECK  (([Status]='Resolved' OR [Status]='Waived' OR [Status]='Done' OR [Status]='In progress' OR [Status]='Open'))
GO
ALTER TABLE [dbo].[ReadinessActions] CHECK CONSTRAINT [CK_ReadinessActions_Status]
GO
/* StoredProcedure [dbo].[usp_ApplyInventoryStage] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE PROCEDURE [dbo].[usp_ApplyInventoryStage]
    @InstanceID  int,
    @ExecutionID bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRAN;

    /* ---------- Databases ---------- */
    UPDATE d
    SET OwnerName          = s.OwnerName,
        StateDesc          = s.StateDesc,
        RecoveryModel      = s.RecoveryModel,
        CompatibilityLevel = s.CompatibilityLevel,
        CollectionDate     = SYSUTCDATETIME(),
        ExecutionID        = @ExecutionID
    FROM dbo.Databases d
    JOIN stg.Databases s ON s.InstanceID = d.InstanceID AND s.DatabaseName = d.DatabaseName
    WHERE s.InstanceID = @InstanceID;

    INSERT dbo.Databases (InstanceID, DatabaseName, OwnerName, StateDesc, RecoveryModel,
                          CompatibilityLevel, CollectionDate, ExecutionID)
    SELECT s.InstanceID, s.DatabaseName, s.OwnerName, s.StateDesc, s.RecoveryModel,
           s.CompatibilityLevel, SYSUTCDATETIME(), @ExecutionID
    FROM stg.Databases s
    WHERE s.InstanceID = @InstanceID
      AND NOT EXISTS (SELECT 1 FROM dbo.Databases d
                      WHERE d.InstanceID = s.InstanceID AND d.DatabaseName = s.DatabaseName);

    /* ---------- Database sizes and last backups (NEW) ---------- */
    UPDATE d
    SET DataSizeGB     = s.DataSizeGB,
        LogSizeGB      = s.LogSizeGB,
        LastFullBackup = s.LastFullBackup,
        LastDiffBackup = s.LastDiffBackup,
        LastLogBackup  = s.LastLogBackup
    FROM dbo.Databases d
    JOIN stg.DatabaseSizes s ON s.InstanceID = d.InstanceID AND s.DatabaseName = d.DatabaseName
    WHERE s.InstanceID = @InstanceID;

    /* ---------- Database features ---------- */
    SELECT d.DatabaseID,
           f.IsCdcEnabled, f.IsBrokerEnabled, f.IsChangeTrackingEnabled,
           f.IsPublished, f.IsMergePublished, f.IsSubscribed, f.IsDistributor, f.IsEncrypted,
           x.HasClrObjects, x.HasFileStream, x.UsesPartitioning, x.UsesCompression,
           f.SnapshotIsolationState, f.IsReadCommittedSnapshotOn, f.IsTrustworthyOn
    INTO #feat
    FROM stg.DatabaseFeatures f
    JOIN dbo.Databases d
      ON d.InstanceID = f.InstanceID AND d.DatabaseName = f.DatabaseName
    LEFT JOIN stg.DatabaseFeatureDetail x
      ON x.InstanceID = f.InstanceID AND x.DatabaseName = f.DatabaseName
    WHERE f.InstanceID = @InstanceID;

    UPDATE t
    SET IsCDCEnabled              = s.IsCdcEnabled,
        IsBrokerEnabled           = s.IsBrokerEnabled,
        IsChangeTrackingEnabled   = s.IsChangeTrackingEnabled,
        IsPublished               = s.IsPublished,
        IsMergePublished          = s.IsMergePublished,
        IsSubscribed              = s.IsSubscribed,
        IsDistributor             = s.IsDistributor,
        IsEncrypted               = s.IsEncrypted,
        HasClrObjects             = s.HasClrObjects,
        HasFileStream             = s.HasFileStream,
        UsesPartitioning          = s.UsesPartitioning,
        UsesCompression           = s.UsesCompression,
        SnapshotIsolationState    = s.SnapshotIsolationState,
        IsReadCommittedSnapshotOn = s.IsReadCommittedSnapshotOn,
        IsTrustworthyOn           = s.IsTrustworthyOn,
        CollectionDate            = SYSUTCDATETIME(),
        ExecutionID               = @ExecutionID
    FROM dbo.DatabaseFeatures t
    JOIN #feat s ON s.DatabaseID = t.DatabaseID;

    INSERT dbo.DatabaseFeatures (DatabaseID, IsCDCEnabled, IsBrokerEnabled, IsChangeTrackingEnabled,
                                 IsPublished, IsMergePublished, IsSubscribed, IsDistributor, IsEncrypted,
                                 HasClrObjects, HasFileStream, UsesPartitioning, UsesCompression,
                                 SnapshotIsolationState, IsReadCommittedSnapshotOn, IsTrustworthyOn,
                                 CollectionDate, ExecutionID)
    SELECT s.DatabaseID, s.IsCdcEnabled, s.IsBrokerEnabled, s.IsChangeTrackingEnabled,
           s.IsPublished, s.IsMergePublished, s.IsSubscribed, s.IsDistributor, s.IsEncrypted,
           s.HasClrObjects, s.HasFileStream, s.UsesPartitioning, s.UsesCompression,
           s.SnapshotIsolationState, s.IsReadCommittedSnapshotOn, s.IsTrustworthyOn,
           SYSUTCDATETIME(), @ExecutionID
    FROM #feat s
    WHERE NOT EXISTS (SELECT 1 FROM dbo.DatabaseFeatures t WHERE t.DatabaseID = s.DatabaseID);

    /* ---------- Logins ---------- */
    UPDATE l
    SET LoginType           = s.LoginType,
        LoginSid            = s.LoginSid,
        SidHash             = HASHBYTES('SHA2_256', s.LoginSid),
        IsDisabled          = s.IsDisabled,
        DefaultDatabase     = s.DefaultDatabase,
        IsPolicyChecked     = s.IsPolicyChecked,
        IsExpirationChecked = s.IsExpirationChecked,
        IsSysAdmin          = s.IsSysAdmin,
        CollectionDate      = SYSUTCDATETIME(),
        ExecutionID         = @ExecutionID
    FROM dbo.Logins l
    JOIN stg.Logins s ON s.InstanceID = l.InstanceID AND s.LoginName = l.LoginName
    WHERE s.InstanceID = @InstanceID;

    INSERT dbo.Logins (InstanceID, LoginName, LoginType, LoginSid, SidHash, IsDisabled, DefaultDatabase,
                       IsPolicyChecked, IsExpirationChecked, IsSysAdmin, CollectionDate, ExecutionID)
    SELECT s.InstanceID, s.LoginName, s.LoginType, s.LoginSid, HASHBYTES('SHA2_256', s.LoginSid), s.IsDisabled,
           s.DefaultDatabase, s.IsPolicyChecked, s.IsExpirationChecked, s.IsSysAdmin, SYSUTCDATETIME(), @ExecutionID
    FROM stg.Logins s
    WHERE s.InstanceID = @InstanceID
      AND NOT EXISTS (SELECT 1 FROM dbo.Logins l
                      WHERE l.InstanceID = s.InstanceID AND l.LoginName = s.LoginName);

    /* ---------- Instance configurations ---------- */
    UPDATE c
    SET ConfigValue      = s.ConfigValue,
        ConfigValueInUse = s.ConfigValueInUse,
        CollectionDate   = SYSUTCDATETIME(),
        ExecutionID      = @ExecutionID
    FROM dbo.InstanceConfigurations c
    JOIN stg.InstanceConfigurations s ON s.InstanceID = c.InstanceID AND s.ConfigName = c.ConfigName
    WHERE s.InstanceID = @InstanceID;

    INSERT dbo.InstanceConfigurations (InstanceID, ConfigName, ConfigValue, ConfigValueInUse,
                                       CollectionDate, ExecutionID)
    SELECT s.InstanceID, s.ConfigName, s.ConfigValue, s.ConfigValueInUse, SYSUTCDATETIME(), @ExecutionID
    FROM stg.InstanceConfigurations s
    WHERE s.InstanceID = @InstanceID
      AND NOT EXISTS (SELECT 1 FROM dbo.InstanceConfigurations c
                      WHERE c.InstanceID = s.InstanceID AND c.ConfigName = s.ConfigName);

    /* ---------- Linked servers ---------- */
    UPDATE ls
    SET ProductName         = s.ProductName,
        ProviderName        = s.ProviderName,
        DataSource          = s.DataSource,
        ProviderString      = s.ProviderString,
        IsRpcOutEnabled     = s.IsRpcOutEnabled,
        IsDataAccessEnabled = s.IsDataAccessEnabled,
        ExecutionID         = @ExecutionID
    FROM dbo.LinkedServers ls
    JOIN stg.LinkedServers s ON s.InstanceID = ls.InstanceID AND s.LinkedServerName = ls.LinkedServerName
    WHERE s.InstanceID = @InstanceID;

    INSERT dbo.LinkedServers (InstanceID, LinkedServerName, ProductName, ProviderName, DataSource,
                              ProviderString, IsRpcOutEnabled, IsDataAccessEnabled, ExecutionID)
    SELECT s.InstanceID, s.LinkedServerName, s.ProductName, s.ProviderName, s.DataSource,
           s.ProviderString, s.IsRpcOutEnabled, s.IsDataAccessEnabled, @ExecutionID
    FROM stg.LinkedServers s
    WHERE s.InstanceID = @InstanceID
      AND NOT EXISTS (SELECT 1 FROM dbo.LinkedServers ls
                      WHERE ls.InstanceID = s.InstanceID AND ls.LinkedServerName = s.LinkedServerName);

    /* ---------- Linked server login mappings (NEW; replaced per instance) ---------- */
    DELETE lsl
    FROM dbo.LinkedServerLogins lsl
    JOIN dbo.LinkedServers ls ON lsl.LinkedServerID = ls.LinkedServerID
    WHERE ls.InstanceID = @InstanceID;

    INSERT dbo.LinkedServerLogins (LinkedServerID, LocalLogin, UsesSelfCredential, RemoteLogin,
                                   CollectionDate, ExecutionID)
    SELECT ls.LinkedServerID, s.LocalLogin, s.UsesSelfCredential, s.RemoteLogin,
           SYSUTCDATETIME(), @ExecutionID
    FROM stg.LinkedServerLogins s
    JOIN dbo.LinkedServers ls ON ls.InstanceID = s.InstanceID AND ls.LinkedServerName = s.LinkedServerName
    WHERE s.InstanceID = @InstanceID;

    /* ---------- Credentials (NEW; replaced per instance) ---------- */
    DELETE dbo.Credentials WHERE InstanceID = @InstanceID;

    INSERT dbo.Credentials (InstanceID, CredentialName, IdentityName, CollectionDate)
    SELECT s.InstanceID, s.CredentialName, LEFT(s.IdentityName, 512), SYSUTCDATETIME()
    FROM stg.Credentials s
    WHERE s.InstanceID = @InstanceID;

    /* ---------- Agent proxies (NEW; replaced per instance) ---------- */
    DELETE dbo.Proxies WHERE InstanceID = @InstanceID;

    INSERT dbo.Proxies (InstanceID, ProxyName, CredentialName, CollectionDate)
    SELECT s.InstanceID, s.ProxyName, s.CredentialName, SYSUTCDATETIME()
    FROM stg.Proxies s
    WHERE s.InstanceID = @InstanceID;

    /* ---------- Extended procedures (NEW; replaced per instance) ---------- */
    DELETE dbo.ExtendedProcedures WHERE InstanceID = @InstanceID;

    INSERT dbo.ExtendedProcedures (InstanceID, ProcName, DllName, CollectionDate, ExecutionID)
    SELECT s.InstanceID, s.ProcName, s.DllName, SYSUTCDATETIME(), @ExecutionID
    FROM stg.ExtendedProcedures s
    WHERE s.InstanceID = @InstanceID;

    /* ---------- Agent jobs ---------- */
    UPDATE j
    SET OwnerLogin   = s.OwnerLogin,
        Enabled      = s.Enabled,
        CategoryName = s.CategoryName,
        ExecutionID  = @ExecutionID
    FROM dbo.AgentJobs j
    JOIN stg.AgentJobs s ON s.InstanceID = j.InstanceID AND s.JobName = j.JobName
    WHERE s.InstanceID = @InstanceID;

    INSERT dbo.AgentJobs (InstanceID, JobName, OwnerLogin, Enabled, CategoryName, ExecutionID)
    SELECT s.InstanceID, s.JobName, s.OwnerLogin, s.Enabled, s.CategoryName, @ExecutionID
    FROM stg.AgentJobs s
    WHERE s.InstanceID = @InstanceID
      AND NOT EXISTS (SELECT 1 FROM dbo.AgentJobs j
                      WHERE j.InstanceID = s.InstanceID AND j.JobName = s.JobName);

    /* ---------- Agent job steps (replace for this instance) ---------- */
    DELETE st
    FROM dbo.AgentJobSteps st
    JOIN dbo.AgentJobs aj ON st.JobID = aj.JobID
    WHERE aj.InstanceID = @InstanceID;

    INSERT dbo.AgentJobSteps (JobID, StepNumber, StepName, Subsystem, CommandText)
    SELECT aj.JobID, s.StepNumber, s.StepName, s.Subsystem, s.CommandText
    FROM stg.AgentJobSteps s
    JOIN dbo.AgentJobs aj ON aj.InstanceID = s.InstanceID AND aj.JobName = s.JobName
    WHERE s.InstanceID = @InstanceID;

    /* ---------- Counts for the log ---------- */
    SELECT
        (SELECT COUNT(*) FROM stg.Databases              WHERE InstanceID = @InstanceID) AS Databases,
        (SELECT COUNT(*) FROM stg.DatabaseSizes          WHERE InstanceID = @InstanceID) AS DatabaseSizes,
        (SELECT COUNT(*) FROM stg.DatabaseFeatureDetail  WHERE InstanceID = @InstanceID) AS DbDetailChecks,
        (SELECT COUNT(*) FROM stg.Logins                 WHERE InstanceID = @InstanceID) AS Logins,
        (SELECT COUNT(*) FROM stg.InstanceConfigurations WHERE InstanceID = @InstanceID) AS Configurations,
        (SELECT COUNT(*) FROM stg.LinkedServers          WHERE InstanceID = @InstanceID) AS LinkedServers,
        (SELECT COUNT(*) FROM stg.LinkedServerLogins     WHERE InstanceID = @InstanceID) AS LinkedServerLogins,
        (SELECT COUNT(*) FROM stg.Credentials            WHERE InstanceID = @InstanceID) AS Credentials,
        (SELECT COUNT(*) FROM stg.Proxies                WHERE InstanceID = @InstanceID) AS Proxies,
        (SELECT COUNT(*) FROM stg.ExtendedProcedures     WHERE InstanceID = @InstanceID) AS ExtendedProcedures,
        (SELECT COUNT(*) FROM stg.AgentJobs              WHERE InstanceID = @InstanceID) AS AgentJobs,
        (SELECT COUNT(*) FROM stg.AgentJobSteps          WHERE InstanceID = @InstanceID) AS AgentJobSteps;

    /* ---------- Clear this instance's staging rows ---------- */
    DELETE stg.Databases              WHERE InstanceID = @InstanceID;
    DELETE stg.DatabaseSizes          WHERE InstanceID = @InstanceID;
    DELETE stg.DatabaseFeatures       WHERE InstanceID = @InstanceID;
    DELETE stg.DatabaseFeatureDetail  WHERE InstanceID = @InstanceID;
    DELETE stg.Logins                 WHERE InstanceID = @InstanceID;
    DELETE stg.InstanceConfigurations WHERE InstanceID = @InstanceID;
    DELETE stg.LinkedServers          WHERE InstanceID = @InstanceID;
    DELETE stg.LinkedServerLogins     WHERE InstanceID = @InstanceID;
    DELETE stg.Credentials            WHERE InstanceID = @InstanceID;
    DELETE stg.Proxies                WHERE InstanceID = @InstanceID;
    DELETE stg.ExtendedProcedures     WHERE InstanceID = @InstanceID;
    DELETE stg.AgentJobs              WHERE InstanceID = @InstanceID;
    DELETE stg.AgentJobSteps          WHERE InstanceID = @InstanceID;

    COMMIT;
END;

GO
/* StoredProcedure [dbo].[usp_AssessMigrationRisk] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
/*
DECLARE @ExecutionID BIGINT;

SELECT @ExecutionID = MAX(ExecutionID)
FROM dbo.InventoryExecution;

EXEC dbo.usp_AssessMigrationRisk
    @ExecutionID = @ExecutionID;
*/

CREATE   PROCEDURE [dbo].[usp_AssessMigrationRisk]
(
    @ExecutionID BIGINT
)
AS
BEGIN

    SET NOCOUNT ON;

    DELETE
    FROM dbo.MigrationAssessments
    WHERE ExecutionID = @ExecutionID;

    ;WITH DependencyScores AS
    (
        SELECT
            d.DatabaseID,
            d.DatabaseName,

            COALESCE
            (
                SUM
                (
                    CASE dep.DependencyType
                        WHEN 'LinkedServerReference' THEN 10
                        WHEN 'Synonym' THEN 5
                        WHEN 'ServiceBroker' THEN 10
                        WHEN 'SQLAgentJob' THEN 3
                        WHEN 'CrossDatabaseReference' THEN 2
                        WHEN 'DatabaseMail' THEN 3
                        WHEN 'SSRS' THEN 15
                        WHEN 'ConfigurationManager' THEN 20
                        WHEN 'MBAM' THEN 20
                        ELSE 0
                    END
                ),
                0
            ) AS RiskScore,

            MAX
            (
                CASE
                    WHEN dep.DependencyType IN
                    (
                        'ConfigurationManager',
                        'MBAM'
                    )
                    THEN 1
                    ELSE 0
                END
            ) AS HasCriticalApp,

            MAX
            (
                CASE
                    WHEN dep.DependencyType = 'SSRS'
                    THEN 1
                    ELSE 0
                END
            ) AS HasSSRS

        FROM dbo.Databases d
        LEFT JOIN dbo.Dependencies dep
            ON dep.DatabaseID = d.DatabaseID
           AND dep.ExecutionID = @ExecutionID
        WHERE d.ExecutionID = @ExecutionID
        GROUP BY
            d.DatabaseID,
            d.DatabaseName
    )

    INSERT dbo.MigrationAssessments
    (
        DatabaseID,
        ExecutionID,
        RiskScore,
        RiskLevel,
        RecommendedWave,
        AssessmentNotes
    )
    SELECT
        ds.DatabaseID,

        @ExecutionID,

        ds.RiskScore,

        CASE
            WHEN ds.HasCriticalApp = 1 THEN 'Critical'
            WHEN ds.RiskScore >= 100 THEN 'Critical'
            WHEN ds.RiskScore >= 40 THEN 'High'
            WHEN ds.RiskScore >= 15 THEN 'Medium'
            ELSE 'Low'
        END,

        CASE
            WHEN ds.DatabaseName LIKE 'CM[_]%' THEN 'Wave 3'
            WHEN ds.DatabaseName LIKE 'MBAM%' THEN 'Wave 4'
            WHEN ds.HasSSRS = 1 THEN 'Wave 2'
            WHEN ds.RiskScore <= 15 THEN 'Wave 1'
            WHEN ds.RiskScore <= 40 THEN 'Wave 2'
            WHEN ds.RiskScore <= 80 THEN 'Wave 3'
            ELSE 'Wave 4'
        END,

        CONCAT
        (
            'Dependencies: ',
            ds.RiskScore,
            ' points'
        )

    FROM DependencyScores ds;

END;
GO
/* StoredProcedure [dbo].[usp_CollectDependencies] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   PROCEDURE [dbo].[usp_CollectDependencies]
(
    @ExecutionID BIGINT
)
AS
BEGIN

    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @DatabaseID INT,
        @DatabaseName SYSNAME,
        @SQL NVARCHAR(MAX);

    ---------------------------------------------------------
    -- CLEANUP
    ---------------------------------------------------------

    DELETE dbo.Dependencies
    WHERE ExecutionID = @ExecutionID;

    ---------------------------------------------------------
    -- DATABASES TO SCAN
    ---------------------------------------------------------

    DECLARE db_cursor CURSOR LOCAL FAST_FORWARD
    FOR
    SELECT
        DatabaseID,
        DatabaseName
    FROM dbo.Databases
    WHERE ExecutionID = @ExecutionID
      AND DatabaseName NOT IN
      (
          'master',
          'model',
          'msdb',
          'tempdb'
      )
      AND DatabaseName NOT LIKE 'ReportServer%';

    OPEN db_cursor;

    FETCH NEXT FROM db_cursor
    INTO @DatabaseID,@DatabaseName;

    WHILE @@FETCH_STATUS = 0
    BEGIN

        BEGIN TRY

            ---------------------------------------------------------
            -- ACTUAL CROSS-DATABASE REFERENCES ONLY
            ---------------------------------------------------------

            SET @SQL = N'

            USE ' + QUOTENAME(@DatabaseName) + N';

            INSERT SQLMigrationInventory.dbo.Dependencies
            (
                DatabaseID,
                DependencyType,
                DependencyName,
                DependencyDetails,
                RiskLevel,
                ExecutionID
            )
            SELECT DISTINCT
                ' + CAST(@DatabaseID AS VARCHAR(20)) + N',
                ''CrossDatabaseReference'',
                sed.referenced_database_name,
                ''References database '' +
                    sed.referenced_database_name,
                ''Medium'',
                ' + CAST(@ExecutionID AS VARCHAR(20)) + N'
            FROM sys.sql_expression_dependencies sed
            WHERE sed.referenced_database_name IS NOT NULL

            AND sed.referenced_database_name
                COLLATE SQL_Latin1_General_CP1_CI_AS
                <>
                DB_NAME()
                COLLATE SQL_Latin1_General_CP1_CI_AS

            AND EXISTS
            (
                SELECT 1
                FROM master.sys.databases d
                WHERE d.name
                    COLLATE SQL_Latin1_General_CP1_CI_AS
                    =
                    sed.referenced_database_name
                    COLLATE SQL_Latin1_General_CP1_CI_AS
            );
            ';

            EXEC sys.sp_executesql @SQL;

            ---------------------------------------------------------
            -- SYNONYMS
            ---------------------------------------------------------

            SET @SQL = N'

            USE ' + QUOTENAME(@DatabaseName) + N';

            INSERT SQLMigrationInventory.dbo.Dependencies
            (
                DatabaseID,
                DependencyType,
                DependencyName,
                DependencyDetails,
                RiskLevel,
                ExecutionID
            )
            SELECT
                ' + CAST(@DatabaseID AS VARCHAR(20)) + N',
                ''Synonym'',
                name,
                base_object_name,
                ''High'',
                ' + CAST(@ExecutionID AS VARCHAR(20)) + N'
            FROM sys.synonyms
            WHERE
                base_object_name LIKE ''%].[%''
                OR base_object_name LIKE ''%..%'';
            ';

            EXEC sys.sp_executesql @SQL;

            ---------------------------------------------------------
            -- LINKED SERVER REFERENCES
            ---------------------------------------------------------

            SET @SQL = N'

            USE ' + QUOTENAME(@DatabaseName) + N';

            INSERT SQLMigrationInventory.dbo.Dependencies
            (
                DatabaseID,
                DependencyType,
                DependencyName,
                DependencyDetails,
                RiskLevel,
                ExecutionID
            )
            SELECT DISTINCT
                ' + CAST(@DatabaseID AS VARCHAR(20)) + N',
                ''LinkedServerReference'',
                s.name,
                o.name,
                ''High'',
                ' + CAST(@ExecutionID AS VARCHAR(20)) + N'
            FROM sys.sql_modules m
            INNER JOIN sys.objects o
                ON m.object_id = o.object_id
            CROSS JOIN master.sys.servers s
            WHERE s.server_id > 0
            AND
            (
                m.definition
                    COLLATE SQL_Latin1_General_CP1_CI_AS
                LIKE
                ''%'' +
                s.name
                    COLLATE SQL_Latin1_General_CP1_CI_AS
                + ''%''
            );
            ';

            EXEC sys.sp_executesql @SQL;

            ---------------------------------------------------------
            -- SERVICE BROKER
            ---------------------------------------------------------

            SET @SQL = N'

            USE ' + QUOTENAME(@DatabaseName) + N';

            IF EXISTS
            (
                SELECT 1
                FROM sys.databases
                WHERE name = DB_NAME()
                AND is_broker_enabled = 1
            )
            BEGIN

                INSERT SQLMigrationInventory.dbo.Dependencies
                (
                    DatabaseID,
                    DependencyType,
                    DependencyName,
                    DependencyDetails,
                    RiskLevel,
                    ExecutionID
                )
                VALUES
                (
                    ' + CAST(@DatabaseID AS VARCHAR(20)) + N',
                    ''ServiceBroker'',
                    DB_NAME(),
                    ''Service Broker Enabled'',
                    ''High'',
                    ' + CAST(@ExecutionID AS VARCHAR(20)) + N'
                );

            END;
            ';

            EXEC sys.sp_executesql @SQL;

        END TRY
        BEGIN CATCH

            INSERT dbo.Dependencies
            (
                DatabaseID,
                DependencyType,
                DependencyName,
                DependencyDetails,
                RiskLevel,
                ExecutionID
            )
            VALUES
            (
                @DatabaseID,
                'CollectionError',
                @DatabaseName,
                ERROR_MESSAGE(),
                'Low',
                @ExecutionID
            );

        END CATCH;

        FETCH NEXT FROM db_cursor
        INTO @DatabaseID,@DatabaseName;

    END

    CLOSE db_cursor;
    DEALLOCATE db_cursor;

    ---------------------------------------------------------
    -- SQL AGENT JOBS
    ---------------------------------------------------------

    INSERT dbo.Dependencies
    (
        DatabaseID,
        DependencyType,
        DependencyName,
        DependencyDetails,
        RiskLevel,
        ExecutionID
    )
    SELECT DISTINCT
        d.DatabaseID,
        'SQLAgentJob',
        j.JobName,
        ISNULL(js.StepName,'Job Step'),
        'Medium',
        @ExecutionID
    FROM dbo.Databases d
    JOIN dbo.AgentJobs j
        ON j.ExecutionID = @ExecutionID
    JOIN dbo.AgentJobSteps js
        ON js.JobID = j.JobID
    WHERE d.ExecutionID = @ExecutionID
      AND
      (
            js.CommandText LIKE '%' + d.DatabaseName + '%'
         OR js.CommandText LIKE '%USE [' + d.DatabaseName + ']%'
      );

    ---------------------------------------------------------
    -- SCCM
    ---------------------------------------------------------

    INSERT dbo.Dependencies
    (
        DatabaseID,
        DependencyType,
        DependencyName,
        DependencyDetails,
        RiskLevel,
        ExecutionID
    )
    SELECT
        DatabaseID,
        'ConfigurationManager',
        DatabaseName,
        'SCCM Site Database',
        'High',
        @ExecutionID
    FROM dbo.Databases
    WHERE ExecutionID = @ExecutionID
      AND DatabaseName LIKE 'CM[_]%';

    ---------------------------------------------------------
    -- MBAM
    ---------------------------------------------------------

    INSERT dbo.Dependencies
    (
        DatabaseID,
        DependencyType,
        DependencyName,
        DependencyDetails,
        RiskLevel,
        ExecutionID
    )
    SELECT
        DatabaseID,
        'MBAM',
        DatabaseName,
        'Microsoft BitLocker Administration and Monitoring',
        'High',
        @ExecutionID
    FROM dbo.Databases
    WHERE ExecutionID = @ExecutionID
      AND DatabaseName LIKE 'MBAM%';

    ---------------------------------------------------------
    -- SSRS
    ---------------------------------------------------------

    INSERT dbo.Dependencies
    (
        DatabaseID,
        DependencyType,
        DependencyName,
        DependencyDetails,
        RiskLevel,
        ExecutionID
    )
    SELECT
        DatabaseID,
        'SSRS',
        DatabaseName,
        'SQL Server Reporting Services',
        'High',
        @ExecutionID
    FROM dbo.Databases
    WHERE ExecutionID = @ExecutionID
      AND DatabaseName LIKE 'ReportServer%';

END;
GO
/* StoredProcedure [dbo].[usp_CollectMigrationInventory] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE   PROCEDURE [dbo].[usp_CollectMigrationInventory]
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE
        @ExecutionID BIGINT,
        @ExecutionDetailID BIGINT,
        @InstanceID INT,
        @StartTime DATETIME2(3) = SYSUTCDATETIME();

    BEGIN TRY

        --------------------------------------------------------
        -- EXECUTION HEADER
        --------------------------------------------------------

        INSERT dbo.InventoryExecution
        (
            ExecutionName,
            ExecutionType,
            StartedBy,
            StartedDate,
            Status
        )
        VALUES
        (
            @@SERVERNAME + ' Migration Inventory',
            'Discovery',
            SUSER_SNAME(),
            @StartTime,
            'Running'
        );

        SET @ExecutionID = SCOPE_IDENTITY();

        INSERT dbo.InventoryExecutionDetail
        (
            ExecutionID,
            ServerName,
            InstanceName,
            CollectionStarted,
            Status
        )
        VALUES
        (
            @ExecutionID,
            CAST(SERVERPROPERTY('MachineName') AS sysname),
            CAST(SERVERPROPERTY('InstanceName') AS sysname),
            SYSUTCDATETIME(),
            'Running'
        );

        SET @ExecutionDetailID = SCOPE_IDENTITY();

        --------------------------------------------------------
        -- INSTANCE
        --------------------------------------------------------

        INSERT dbo.Instances
        (
            ServerName,
            InstanceName,
            SqlVersion,
            ProductVersion,
            Edition,
            ServerCollation,
            CpuCount,
            MemoryGB,
            ExecutionID
        )
        SELECT
            CAST(SERVERPROPERTY('MachineName') AS sysname),
            CAST(SERVERPROPERTY('InstanceName') AS sysname),
            @@VERSION,
            CAST(SERVERPROPERTY('ProductVersion') AS varchar(50)),
            CAST(SERVERPROPERTY('Edition') AS varchar(200)),
            CAST(SERVERPROPERTY('Collation') AS sysname),
            osi.cpu_count,
            CAST(osm.total_physical_memory_kb / 1024.0 / 1024.0 AS decimal(18,2)),
            @ExecutionID
        FROM sys.dm_os_sys_info osi
        CROSS JOIN sys.dm_os_sys_memory osm;

        SET @InstanceID = SCOPE_IDENTITY();

        --------------------------------------------------------
        -- DATABASES
        --------------------------------------------------------

        INSERT dbo.Databases
        (
            InstanceID,
            DatabaseName,
            OwnerName,
            StateDesc,
            RecoveryModel,
            CompatibilityLevel,
            DataSizeGB,
            LogSizeGB,
            LastFullBackup,
            LastDiffBackup,
            LastLogBackup,
            ExecutionID
        )
        SELECT
            @InstanceID,
            d.name,
            SUSER_SNAME(d.owner_sid),
            d.state_desc,
            d.recovery_model_desc,
            d.compatibility_level,

            CAST(SUM(CASE WHEN mf.type_desc='ROWS'
                 THEN mf.size ELSE 0 END) * 8.0 /1024/1024 AS decimal(18,2)),

            CAST(SUM(CASE WHEN mf.type_desc='LOG'
                 THEN mf.size ELSE 0 END) * 8.0 /1024/1024 AS decimal(18,2)),

            MAX(CASE WHEN bs.type='D'
                THEN bs.backup_finish_date END),

            MAX(CASE WHEN bs.type='I'
                THEN bs.backup_finish_date END),

            MAX(CASE WHEN bs.type='L'
                THEN bs.backup_finish_date END),

            @ExecutionID

        FROM sys.databases d
        LEFT JOIN sys.master_files mf
            ON d.database_id = mf.database_id
        LEFT JOIN msdb.dbo.backupset bs
            ON bs.database_name = d.name
        GROUP BY
            d.name,
            d.owner_sid,
            d.state_desc,
            d.recovery_model_desc,
            d.compatibility_level;

        --------------------------------------------------------
        -- DATABASE FEATURES
        --------------------------------------------------------

        INSERT dbo.DatabaseFeatures
        (
            DatabaseID,
            IsCDCEnabled,
            IsBrokerEnabled,
            IsPublished,
            IsSubscribed,
            SnapshotIsolationState,
            CollectionDate,
            ExecutionID
        )
        SELECT
            di.DatabaseID,
            d.is_cdc_enabled,
            d.is_broker_enabled,
            d.is_published,
            d.is_subscribed,
            d.snapshot_isolation_state_desc,
            SYSUTCDATETIME(),
            @ExecutionID
        FROM dbo.Databases di
        JOIN sys.databases d
            ON d.name = di.DatabaseName
        WHERE di.ExecutionID = @ExecutionID;

        --------------------------------------------------------
        -- BACKUPS
        --------------------------------------------------------

        INSERT dbo.Backups
        (
            DatabaseID,
            BackupType,
            BackupStartDate,
            BackupFinishDate,
            FirstLSN,
            LastLSN,
            CheckpointLSN,
            DatabaseBackupLSN,
            BackupSizeGB,
            PhysicalDeviceName,
            ExecutionID
        )
        SELECT
            d.DatabaseID,

            CASE bs.type
                WHEN 'D' THEN 'FULL'
                WHEN 'I' THEN 'DIFF'
                WHEN 'L' THEN 'LOG'
            END,

            bs.backup_start_date,
            bs.backup_finish_date,
            bs.first_lsn,
            bs.last_lsn,
            bs.checkpoint_lsn,
            bs.database_backup_lsn,

            CAST(bs.backup_size /
                 1024.0 /1024.0 /1024.0 AS decimal(18,2)),

            bmf.physical_device_name,

            @ExecutionID

        FROM msdb.dbo.backupset bs
        INNER JOIN msdb.dbo.backupmediafamily bmf
            ON bs.media_set_id = bmf.media_set_id
        INNER JOIN dbo.Databases d
            ON d.DatabaseName = bs.database_name
           AND d.ExecutionID = @ExecutionID;

        --------------------------------------------------------
        -- LOGINS
        --------------------------------------------------------

        INSERT dbo.Logins
        (
            InstanceID,
            LoginName,
            LoginType,
            IsDisabled,
            DefaultDatabase,
            SidHash,
            ExecutionID
        )
        SELECT
            @InstanceID,
            name,
            type_desc,
            is_disabled,
            default_database_name,
            sid,
            @ExecutionID
        FROM sys.server_principals
        WHERE type IN ('S','U','G')
        AND name NOT LIKE '##%';

        --------------------------------------------------------
        -- SERVER ROLES
        --------------------------------------------------------

        INSERT dbo.ServerRoles
        (
            InstanceID,
            RoleName
        )
        SELECT
            @InstanceID,
            name
        FROM sys.server_principals
        WHERE type = 'R';

        --------------------------------------------------------
        -- ROLE MEMBERSHIP
        --------------------------------------------------------

        INSERT dbo.LoginRoleMembership
        (
            LoginID,
            RoleID
        )
        SELECT
            l.LoginID,
            r.RoleID
        FROM sys.server_role_members rm
        JOIN sys.server_principals p
            ON rm.member_principal_id = p.principal_id
        JOIN sys.server_principals rp
            ON rm.role_principal_id = rp.principal_id
        JOIN dbo.Logins l
            ON l.LoginName = p.name
           AND l.ExecutionID = @ExecutionID
        JOIN dbo.ServerRoles r
            ON r.RoleName = rp.name
           AND r.InstanceID = @InstanceID;

        --------------------------------------------------------
        -- LINKED SERVERS
        --------------------------------------------------------

        INSERT dbo.LinkedServers
        (
            InstanceID,
            LinkedServerName,
            ProductName,
            ProviderName,
            DataSource,
            ProviderString,
            IsRpcOutEnabled,
            IsDataAccessEnabled,
            ExecutionID
        )
        SELECT
            @InstanceID,
            name,
            product,
            provider,
            data_source,
            provider_string,
            is_rpc_out_enabled,
            is_data_access_enabled,
            @ExecutionID
        FROM sys.servers
        WHERE server_id > 0;

        --------------------------------------------------------
        -- AGENT JOBS
        --------------------------------------------------------

        INSERT dbo.AgentJobs
        (
            InstanceID,
            JobName,
            OwnerLogin,
            Enabled,
            CategoryName,
            ExecutionID
        )
        SELECT
            @InstanceID,
            j.name,
            SUSER_SNAME(j.owner_sid),
            j.enabled,
            c.name,
            @ExecutionID
        FROM msdb.dbo.sysjobs j
        JOIN msdb.dbo.syscategories c
            ON j.category_id = c.category_id;

        --------------------------------------------------------
        -- JOB STEPS
        --------------------------------------------------------

        INSERT dbo.AgentJobSteps
        (
            JobID,
            StepNumber,
            StepName,
            Subsystem,
            CommandText
        )
        SELECT
            aj.JobID,
            js.step_id,
            js.step_name,
            js.subsystem,
            js.command
        FROM msdb.dbo.sysjobs j
        JOIN msdb.dbo.sysjobsteps js
            ON j.job_id = js.job_id
        JOIN dbo.AgentJobs aj
            ON aj.JobName = j.name
           AND aj.ExecutionID = @ExecutionID;

        --------------------------------------------------------
        -- CREDENTIALS
        --------------------------------------------------------

        INSERT dbo.Credentials
        (
            InstanceID,
            CredentialName,
            IdentityName
        )
        SELECT
            @InstanceID,
            name,
            credential_identity
        FROM sys.credentials;

        --------------------------------------------------------
        -- PROXIES
        --------------------------------------------------------

        INSERT dbo.Proxies
        (
            InstanceID,
            ProxyName,
            CredentialName
        )
        SELECT
            @InstanceID,
            p.name,
            c.name
        FROM msdb.dbo.sysproxies p
        LEFT JOIN sys.credentials c
            ON p.credential_id = c.credential_id;

        --------------------------------------------------------
        -- CONFIGURATION
        --------------------------------------------------------

        INSERT dbo.InstanceConfigurations
        (
            InstanceID,
            ConfigName,
            ConfigValue,
            ConfigValueInUse
        )
        SELECT
            @InstanceID,
            name,
            value,
            value_in_use
        FROM sys.configurations;

        --------------------------------------------------------
        -- COMPLETE EXECUTION
        --------------------------------------------------------

        UPDATE dbo.InventoryExecutionDetail
        SET
            CollectionEnded = SYSUTCDATETIME(),
            Status = 'Completed'
        WHERE ExecutionDetailID = @ExecutionDetailID;

        UPDATE dbo.InventoryExecution
        SET
            EndedDate = SYSUTCDATETIME(),
            Status = 'Completed'
        WHERE ExecutionID = @ExecutionID;

    END TRY
    BEGIN CATCH

        UPDATE dbo.InventoryExecution
        SET
            EndedDate = SYSUTCDATETIME(),
            Status = 'Failed',
            Notes = ERROR_MESSAGE()
        WHERE ExecutionID = @ExecutionID;

        UPDATE dbo.InventoryExecutionDetail
        SET
            CollectionEnded = SYSUTCDATETIME(),
            Status = 'Failed',
            ErrorMessage = ERROR_MESSAGE()
        WHERE ExecutionDetailID = @ExecutionDetailID;

        THROW;

    END CATCH
END;
GO
/* StoredProcedure [dbo].[usp_ParseAssessmentImports] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   2. Parse procedure
      Parses every import that has no AssessmentDatabases rows yet.
      @ReparseAll = 1 clears and reparses everything (raw JSON is kept).
   --------------------------------------------------------------------- */
CREATE   PROCEDURE [dbo].[usp_ParseAssessmentImports]
    @ReparseAll bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRAN;

    IF @ReparseAll = 1
    BEGIN
        DELETE io FROM dbo.AssessmentImpactedObjects io;
        DELETE f  FROM dbo.AssessmentFindings f;
        DELETE ad FROM dbo.AssessmentDatabases ad;
    END;

    -- Header fields
    UPDATE ai
    SET AssessmentName      = JSON_VALUE(ai.RawJson, '$.Name'),
        AssessmentStartedOn = TRY_CAST(JSON_VALUE(ai.RawJson, '$.StartedOn') AS datetimeoffset(7)),
        TargetPlatform      = JSON_VALUE(ai.RawJson, '$.TargetPlatform'),
        AssessmentStatus    = JSON_VALUE(ai.RawJson, '$.Status'),
        ServerNameInFile    = COALESCE(JSON_VALUE(ai.RawJson, '$.ServerInstances[0].ServerName'),
                                       JSON_VALUE(ai.RawJson, '$.Databases[0].ServerName'),
                                       ai.ServerNameInFile)
    FROM dbo.AssessmentImports ai
    WHERE ISJSON(ai.RawJson) = 1
      AND NOT EXISTS (SELECT 1 FROM dbo.AssessmentDatabases ad WHERE ad.AssessmentImportID = ai.AssessmentImportID);

    -- Databases + one '(server)' row per file; carry the recommendations JSON forward
    CREATE TABLE #dbmap (AssessmentDatabaseID bigint, Recs nvarchar(max));

    MERGE dbo.AssessmentDatabases AS t
    USING (
        SELECT ai.AssessmentImportID, 'Database' AS Scope, db.DatabaseName,
               TRY_CAST(REPLACE(db.CompatibilityLevel, 'CompatLevel', '') AS int) AS CompatibilityLevel,
               db.DatabaseStatus, db.SizeMB, db.Recs
        FROM dbo.AssessmentImports ai
        CROSS APPLY OPENJSON(ai.RawJson, '$.Databases')
             WITH (DatabaseName       nvarchar(128)  '$.Name',
                   DatabaseStatus     nvarchar(50)   '$.Status',
                   SizeMB             decimal(18,2)  '$.SizeMB',
                   CompatibilityLevel nvarchar(50)   '$.CompatibilityLevel',
                   Recs               nvarchar(max)  '$.AssessmentRecommendations' AS JSON) db
        WHERE ISJSON(ai.RawJson) = 1
          AND NOT EXISTS (SELECT 1 FROM dbo.AssessmentDatabases x WHERE x.AssessmentImportID = ai.AssessmentImportID)
        UNION ALL
        SELECT ai.AssessmentImportID, 'Server', N'(server)', NULL, si.ServerStatus, NULL, si.Recs
        FROM dbo.AssessmentImports ai
        CROSS APPLY OPENJSON(ai.RawJson, '$.ServerInstances')
             WITH (ServerStatus nvarchar(50)  '$.Status',
                   Recs         nvarchar(max) '$.AssessmentRecommendations' AS JSON) si
        WHERE ISJSON(ai.RawJson) = 1
          AND NOT EXISTS (SELECT 1 FROM dbo.AssessmentDatabases x WHERE x.AssessmentImportID = ai.AssessmentImportID)
    ) AS s
    ON 1 = 0
    WHEN NOT MATCHED THEN
        INSERT (AssessmentImportID, Scope, DatabaseName, CompatibilityLevel, AssessmentStatus, SizeMB)
        VALUES (s.AssessmentImportID, s.Scope, s.DatabaseName, s.CompatibilityLevel, s.DatabaseStatus, s.SizeMB)
    OUTPUT inserted.AssessmentDatabaseID, s.Recs INTO #dbmap (AssessmentDatabaseID, Recs);

    -- Findings (all compat levels, exactly as emitted); carry impacted objects forward
    CREATE TABLE #fmap (FindingID bigint, ImpactedObjects nvarchar(max));

    MERGE dbo.AssessmentFindings AS t
    USING (
        SELECT m.AssessmentDatabaseID, r.*
        FROM #dbmap m
        CROSS APPLY OPENJSON(m.Recs)
             WITH (RuleId             nvarchar(200) '$.RuleId',
                   Title              nvarchar(500) '$.Title',
                   Category           nvarchar(255) '$.Category',
                   Severity           nvarchar(50)  '$.Severity',
                   ChangeCategory     nvarchar(100) '$.ChangeCategory',
                   CompatibilityLevel nvarchar(50)  '$.CompatibilityLevel',
                   Impact             nvarchar(max) '$.Impact',
                   Recommendation     nvarchar(max) '$.Recommendation',
                   MoreInfo           nvarchar(max) '$.MoreInfo',
                   ImpactedObjects    nvarchar(max) '$.ImpactedObjects' AS JSON) r
        WHERE m.Recs IS NOT NULL
    ) AS s
    ON 1 = 0
    WHEN NOT MATCHED THEN
        INSERT (AssessmentDatabaseID, Category, RuleName, Severity, Impact, Recommendation,
                TargetCompatibilityLevel, ChangeCategory, RuleId, MoreInfo, ImpactedObjectCount)
        VALUES (s.AssessmentDatabaseID, s.Category, s.Title, s.Severity, s.Impact, s.Recommendation,
                TRY_CAST(REPLACE(s.CompatibilityLevel, 'CompatLevel', '') AS int),
                s.ChangeCategory, s.RuleId, s.MoreInfo,
                (SELECT COUNT(*) FROM OPENJSON(s.ImpactedObjects)))
    OUTPUT inserted.FindingID, s.ImpactedObjects INTO #fmap (FindingID, ImpactedObjects);

    -- Impacted objects
    INSERT dbo.AssessmentImpactedObjects (FindingID, ObjectName, ObjectType, ImpactDetail)
    SELECT f.FindingID, o.ObjectName, o.ObjectType, o.ImpactDetail
    FROM #fmap f
    CROSS APPLY OPENJSON(f.ImpactedObjects)
         WITH (ObjectName   nvarchar(512) '$.Name',
               ObjectType   nvarchar(100) '$.ObjectType',
               ImpactDetail nvarchar(max) '$.ImpactDetail') o
    WHERE f.ImpactedObjects IS NOT NULL;

    -- Link assessed databases to the inventory
    UPDATE ad
    SET DatabaseID = d.DatabaseID
    FROM dbo.AssessmentDatabases ad
    JOIN dbo.AssessmentImports ai ON ai.AssessmentImportID = ad.AssessmentImportID
    JOIN dbo.Databases d
      ON d.InstanceID = ai.InstanceID
     AND d.DatabaseName = ad.DatabaseName COLLATE DATABASE_DEFAULT
    WHERE ad.Scope = 'Database' AND ad.DatabaseID IS NULL;

    COMMIT;

    SELECT (SELECT COUNT(*) FROM #dbmap) AS DatabasesParsed,
           (SELECT COUNT(*) FROM #fmap)  AS FindingsParsed;
END;
GO
/* StoredProcedure [dbo].[usp_RefreshMigrationPlans] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   Plans: waived databases get a waiver note instead of "Needs assessment"
   --------------------------------------------------------------------- */
CREATE   PROCEDURE [dbo].[usp_RefreshMigrationPlans]
    @DefaultTargetVersion varchar(50)  = 'SQL Server 2025',
    @SmallDbGB            decimal(9,2) = 20,
    @ThroughputGBPerMin   decimal(9,2) = 1.0,
    @DiffFraction         decimal(5,2) = 0.10,
    @LogShipCutoverMin    int          = 10,
    @PilotServer         sysname      = NULL     -- sets MigrationWave '0' for this server
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* ---------- assessment state per database ---------- */
    SELECT ServerName, DatabaseName,
           MAX(CASE WHEN DatabaseStatus <> 'Completed' THEN 1 ELSE 0 END) AS AssessmentFailed
    INTO #asm
    FROM dbo.vw_AssessmentFindingsCurrent
    WHERE Scope = 'Database'
    GROUP BY ServerName, DatabaseName;

    /* ---------- candidate plan per database ---------- */
    SELECT d.DatabaseID,
           i.InstanceID,
           i.ServerName,
           d.DatabaseName,
           d.InScope,
           d.ScopeNote,
           d.StateDesc,
           d.RecoveryModel,
           d.CompatibilityLevel,
           ISNULL(d.DataSizeGB, 0) AS DataSizeGB,
           a.AssessmentFailed,
           CASE WHEN a.DatabaseName IS NULL AND d.AssessmentWaived = 0 THEN 1 ELSE 0 END AS NotAssessed,
           d.AssessmentWaived,
           d.AssessmentWaiverNote,
           CASE
             WHEN d.DatabaseName LIKE 'ReportServer%'                       THEN 'SSRS'
             WHEN d.DatabaseName LIKE 'WSS[_]%' OR d.DatabaseName LIKE 'SharePoint[_]%'
               OR d.DatabaseName LIKE '%Service[_]Application%' OR d.DatabaseName LIKE 'Search[_]Service%'
               OR d.DatabaseName LIKE 'Secure[_]Store%' OR d.DatabaseName LIKE 'StateService%'
               OR d.DatabaseName LIKE 'TranslationService%' OR d.DatabaseName LIKE 'WordAutomation%'
               OR d.DatabaseName LIKE 'AppMng[_]Service%' OR d.DatabaseName LIKE 'Bdc[_]Service%'
               OR d.DatabaseName LIKE 'Managed Metadata%'                   THEN 'SharePoint'
             WHEN d.DatabaseName LIKE 'EV%' OR d.DatabaseName LIKE 'EnterpriseVault%'     THEN 'Enterprise Vault'
             WHEN d.DatabaseName LIKE 'CM[_]%'                              THEN 'Configuration Manager'
             WHEN d.DatabaseName LIKE 'ePO[_]%'                             THEN 'McAfee/Trellix ePO'
             WHEN d.DatabaseName LIKE 'Citrix%'                             THEN 'Citrix'
             WHEN d.DatabaseName LIKE 'MBAM%'                               THEN 'MBAM'
             WHEN d.DatabaseName LIKE 'Adfs%'                               THEN 'ADFS'
             WHEN d.DatabaseName LIKE 'Tfs[_]%'                             THEN 'TFS'
             WHEN d.DatabaseName LIKE 'SolarWinds%'                         THEN 'SolarWinds'
             WHEN d.DatabaseName LIKE 'Spotlight%'                          THEN 'Spotlight'
             WHEN d.DatabaseName LIKE 'Veeam%'                              THEN 'Veeam'
             WHEN d.DatabaseName LIKE 'Netwrix%' THEN 'Netwrix'
             WHEN d.DatabaseName LIKE 'moveit%'                             THEN 'MOVEit'
           END AS VendorApp
    INTO #c
    FROM dbo.Databases d
    JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
    LEFT JOIN #asm a
      ON a.ServerName = i.ServerName AND a.DatabaseName = d.DatabaseName
    WHERE i.InScope = 1
      AND d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb');

    SELECT c.*,
           CASE
             WHEN c.InScope = 0                                   THEN 'Exclude'
             WHEN c.StateDesc <> 'ONLINE'                         THEN 'Owner decision'
             WHEN c.RecoveryModel IN ('FULL', 'BULK_LOGGED')      THEN 'Log shipping'
             WHEN c.DataSizeGB < @SmallDbGB                       THEN 'Backup/restore at cutover'
             ELSE 'Full + differential at cutover'
           END AS Method,
           CASE
             WHEN c.InScope = 0                                   THEN 'Excluded'
             WHEN c.StateDesc <> 'ONLINE'                         THEN 'Owner decision'
             WHEN c.CompatibilityLevel < 90                       THEN 'Blocked - compat below 90'
             WHEN c.AssessmentFailed = 1                          THEN 'Blocked - assessment failed'
             WHEN c.NotAssessed = 1                               THEN 'Needs assessment'
             ELSE 'Planned'
           END AS Status
    INTO #p
    FROM #c c;

    /* ---------- write plans (Auto rows only) ---------- */
    BEGIN TRAN;

    MERGE dbo.MigrationPlans AS t
    USING (
        SELECT p.DatabaseID,
               i.TargetBuildName                                           AS TargetServer,
               COALESCE(i.TargetVersion, @DefaultTargetVersion)           AS TargetVersion,
               p.Method                                                   AS MigrationMethod,
               CASE p.Method
                 WHEN 'Log shipping' THEN @LogShipCutoverMin
                 WHEN 'Backup/restore at cutover'
                   THEN CAST(CEILING(p.DataSizeGB / @ThroughputGBPerMin * 2) AS int) + 5
                 WHEN 'Full + differential at cutover'
                   THEN CAST(CEILING(p.DataSizeGB * @DiffFraction / @ThroughputGBPerMin * 2) AS int) + 5
               END                                                        AS EstimatedDowntimeMinutes,
               CASE WHEN p.Method IN ('Exclude', 'Owner decision') OR p.DatabaseName = 'DBA'
                    THEN 0 ELSE 1 END                                     AS UATRequired,
               CASE p.Method
                 WHEN 'Exclude'        THEN NULL
                 WHEN 'Owner decision' THEN NULL
                 ELSE 'Source database left intact (read-only) until sign-off; reverse the name/IP swap to fall back'
               END                                                        AS RollbackStrategy,
               p.Status                                                   AS CurrentStatus,
               CONCAT_WS('; ',
                   CASE WHEN p.InScope = 0 THEN p.ScopeNote END,
                   CASE WHEN p.VendorApp IS NOT NULL
                        THEN p.VendorApp + ': confirm vendor support for the target version' END,
                   CASE WHEN p.VendorApp = 'SSRS'
                        THEN 'Back up and restore the SSRS encryption key' END,
                   CASE WHEN p.CompatibilityLevel < 90
                        THEN 'Raise compat to 90+ on the source first (currently ' + CAST(p.CompatibilityLevel AS varchar(5)) + ')' END,
                   CASE WHEN p.CompatibilityLevel >= 90 AND p.CompatibilityLevel < 100
                        THEN 'Compat becomes 100 on the target' END,
                   CASE WHEN p.AssessmentFailed = 1 THEN 'Re-run the SSMS assessment' END,
                   CASE WHEN p.AssessmentWaived = 1 THEN 'Assessment waived: ' + ISNULL(p.AssessmentWaiverNote, '') END,
                   CASE WHEN p.NotAssessed = 1 AND p.InScope = 1 AND p.StateDesc = 'ONLINE'
                        THEN 'Not in any SSMS assessment yet' END,
                   CASE WHEN p.Method = 'Full + differential at cutover'
                        THEN 'Restore full WITH NORECOVERY days ahead; differential at cutover' END
               )                                                          AS Notes
        FROM #p p
        JOIN dbo.Instances i ON i.InstanceID = p.InstanceID
    ) AS s
    ON t.DatabaseID = s.DatabaseID
    WHEN MATCHED AND t.PlanSource = 'Auto' THEN
        UPDATE SET TargetServer             = s.TargetServer,
                   TargetVersion            = s.TargetVersion,
                   MigrationMethod          = s.MigrationMethod,
                   EstimatedDowntimeMinutes = s.EstimatedDowntimeMinutes,
                   UATRequired              = s.UATRequired,
                   RollbackStrategy         = s.RollbackStrategy,
                   -- keep progress statuses set later in the project
                   CurrentStatus            = CASE WHEN t.CurrentStatus IN ('Planned', 'Excluded', 'Owner decision',
                                                                           'Blocked - compat below 90',
                                                                           'Blocked - assessment failed',
                                                                           'Needs assessment')
                                                     OR t.CurrentStatus IS NULL
                                                   THEN s.CurrentStatus ELSE t.CurrentStatus END,
                   Notes                    = s.Notes,
                   LastRefreshed            = SYSUTCDATETIME()
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (DatabaseID, TargetServer, TargetVersion, MigrationMethod, EstimatedDowntimeMinutes,
                UATRequired, UATCompleted, ReadyForMigration, RollbackStrategy, CurrentStatus,
                Notes, PlanSource, LastRefreshed)
        VALUES (s.DatabaseID, s.TargetServer, s.TargetVersion, s.MigrationMethod, s.EstimatedDowntimeMinutes,
                s.UATRequired, 0, 0, s.RollbackStrategy, s.CurrentStatus,
                s.Notes, 'Auto', SYSUTCDATETIME());

    /* ---------- suggested waves (only where none is set yet) ---------- */
    UPDATE i
    SET MigrationWave = CASE r.ReadinessStatus
                          WHEN 'Ready'              THEN '1'
                          WHEN 'Ready with actions' THEN '2'
                          ELSE '3' END
    FROM dbo.Instances i
    JOIN dbo.vw_ServerReadinessFull r ON r.ServerName = i.ServerName
    WHERE i.MigrationWave IS NULL;

    IF @PilotServer IS NOT NULL
        UPDATE dbo.Instances SET MigrationWave = '0' WHERE ServerName = @PilotServer;

    UPDATE dbo.Instances SET TargetVersion = @DefaultTargetVersion
    WHERE InScope = 1 AND TargetVersion IS NULL;

    COMMIT;

    SELECT Method, Status, COUNT(*) AS Databases, SUM(DataSizeGB) AS DataGB
    FROM #p
    GROUP BY Method, Status
    ORDER BY Method, Status;
END;
GO
/* StoredProcedure [dbo].[usp_RefreshReadinessActions] */
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/* ---------------------------------------------------------------------
   2. Refresh procedure
   --------------------------------------------------------------------- */
CREATE   PROCEDURE [dbo].[usp_RefreshReadinessActions]
    @LeadDays int = 14     -- default due date = PlannedCutover minus this many days
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    CREATE TABLE #cond (
        InstanceID  int           NOT NULL,
        DatabaseID  int           NULL,
        ActionKey   varchar(100)  NOT NULL,
        Category    varchar(20)   NOT NULL,
        Blocking    bit           NOT NULL,
        Description nvarchar(500) NOT NULL,
        ItemCount   int           NULL
    );

    /* ---------- server-level conditions ---------- */
    INSERT #cond (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount)
    SELECT i.InstanceID, NULL, v.ActionKey, v.Category, v.Blocking, v.Description, v.ItemCount
    FROM dbo.vw_ServerReadinessFull r
    JOIN dbo.Instances i ON i.ServerName = r.ServerName
    CROSS APPLY (VALUES
        ('NO_ASSESSMENT',  'Check', 1, N'No SSMS assessment loaded for this server', r.NoAssessment),
        ('LINK_SQLNCLI',   'Build', 0, CONCAT(r.SqlnclLinks, N' SQLNCLI linked server(s): rebuild with MSOLEDBSQL on the new server; drop any no longer needed'), r.SqlnclLinks),
        ('LINK_ORACLE',    'Build', 0, CONCAT(r.OracleLinks, N' Oracle linked server(s): install the 64-bit Oracle client; use direct connection strings'), r.OracleLinks),
        ('LINK_ACE',       'Build', 0, CONCAT(r.AceLinks, N' ACE (Excel/Access) linked server(s): install the Access Database Engine, or retire the links'), r.AceLinks),
        ('LINK_ODBC',      'Build', 0, CONCAT(r.OdbcLinks, N' ODBC linked server(s): install the driver and create the DSN on the new server'), r.OdbcLinks),
        ('REPLICATION',    'Build', 0, CONCAT(r.ReplicationDbs, N' replication database(s): plan replication rebuild'), r.ReplicationDbs),
        ('CDC',            'Build', 0, CONCAT(r.CdcDbs, N' CDC database(s): re-enable CDC after restore'), r.CdcDbs),
        ('TDE',            'Build', 1, CONCAT(r.TdeDbs, N' TDE database(s): move the certificate and key to the new server before restoring'), r.TdeDbs),
        ('TRUSTWORTHY',    'Build', 0, CONCAT(r.TrustworthyDbs, N' TRUSTWORTHY database(s): set TRUSTWORTHY ON again after restore'), r.TrustworthyDbs),
        ('CLR',            'Build', 0, CONCAT(r.ClrDbs, N' database(s) with CLR assemblies: sign or trust them (clr strict security) on the new server'), r.ClrDbs),
        ('FILESTREAM',     'Build', 0, CONCAT(r.FileStreamDbs, N' FILESTREAM database(s): enable FILESTREAM on the new instance before restoring'), r.FileStreamDbs)
    ) v (ActionKey, Category, Blocking, Description, ItemCount)
    WHERE v.ItemCount > 0;

    -- Risky configuration settings, one action per setting
    INSERT #cond (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount)
    SELECT c.InstanceID, NULL,
           'CONFIG_' + UPPER(REPLACE(c.ConfigName, ' ', '_')),
           'Check', 0,
           CONCAT(N'''', c.ConfigName, N''' is on: find what uses it; enable on the new server only if needed'),
           1
    FROM dbo.InstanceConfigurations c
    JOIN dbo.Instances i ON i.InstanceID = c.InstanceID
    WHERE i.InScope = 1
      AND c.ConfigName IN ('xp_cmdshell', 'Ad Hoc Distributed Queries', 'clr enabled', 'Ole Automation Procedures')
      AND TRY_CAST(c.ConfigValueInUse AS int) = 1;

    /* ---------- database-level conditions ---------- */
    -- Compat level below 90
    INSERT #cond (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount)
    SELECT d.InstanceID, d.DatabaseID, 'COMPAT_BELOW_90', 'Change', 1,
           CONCAT(N'Compat level ', d.CompatibilityLevel,
                  N': raise to 90+ on the source (test on a copy first), or exclude as an archive'),
           1
    FROM dbo.Databases d
    JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
    WHERE i.InScope = 1 AND d.InScope = 1 AND d.CompatibilityLevel < 90
      AND d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb');

    -- Not online
    INSERT #cond (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount)
    SELECT d.InstanceID, d.DatabaseID, 'NOT_ONLINE', 'Check', 0,
           CONCAT(N'Database is ', d.StateDesc, N': decide whether it migrates or is excluded'), 1
    FROM dbo.Databases d
    JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
    WHERE i.InScope = 1 AND d.InScope = 1 AND d.StateDesc <> 'ONLINE'
      AND d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb');

    -- Not in any assessment (and not waived)
    INSERT #cond (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount)
    SELECT d.InstanceID, d.DatabaseID, 'NOT_ASSESSED', 'Check', 0,
           N'Not in any SSMS assessment: assess, or waive with a reason (e.g. vendor-supported schema)', 1
    FROM dbo.Databases d
    JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
    WHERE i.InScope = 1 AND d.InScope = 1 AND d.StateDesc = 'ONLINE' AND d.AssessmentWaived = 0
      AND d.DatabaseName NOT IN ('master', 'model', 'msdb', 'tempdb')
      AND NOT EXISTS (SELECT 1 FROM dbo.vw_AssessmentFindingsCurrent a
                      WHERE a.ServerName = i.ServerName AND a.DatabaseName = d.DatabaseName);

    -- Assessment-derived, per database
    WITH f AS (
        SELECT a.ServerName, a.DatabaseName,
               MAX(CASE WHEN a.DatabaseStatus <> 'Completed' THEN 1 ELSE 0 END) AS AssessFailed,
               COUNT(DISTINCT CASE WHEN a.ChangeCategory LIKE 'Breaking%'
                                    AND NOT (a.Title LIKE 'Syntax issue on the source server%'
                                             OR a.SourceCompat >= a.EffectiveTargetCompat)
                                   THEN a.RuleId END) AS Breaking,
               COUNT(DISTINCT CASE WHEN a.ChangeCategory LIKE 'Breaking%'
                                    AND (a.Title LIKE 'Syntax issue on the source server%'
                                         OR a.SourceCompat >= a.EffectiveTargetCompat)
                                   THEN a.RuleId END) AS PreBroken,
               SUM(CASE WHEN a.ChangeCategory LIKE 'Breaking%'
                         AND (a.Title LIKE 'Syntax issue on the source server%'
                              OR a.SourceCompat >= a.EffectiveTargetCompat)
                        THEN ISNULL(a.ImpactedObjectCount, 0) ELSE 0 END) AS PreBrokenObjects,
               COUNT(DISTINCT CASE WHEN a.ChangeCategory LIKE 'Behavior%'
                                    AND a.SourceCompat < a.EffectiveTargetCompat
                                   THEN a.RuleId END) AS Behavior
        FROM dbo.vw_AssessmentFindingsCurrent a
        WHERE a.Scope = 'Database'
        GROUP BY a.ServerName, a.DatabaseName
    ), fd AS (
        SELECT d.InstanceID, d.DatabaseID, f.*
        FROM f
        JOIN dbo.Instances i ON i.ServerName = f.ServerName AND i.InScope = 1
        JOIN dbo.Databases d ON d.InstanceID = i.InstanceID AND d.DatabaseName = f.DatabaseName AND d.InScope = 1
    )
    INSERT #cond (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount)
    SELECT InstanceID, DatabaseID, 'ASSESS_FAILED', 'Check', 1,
           N'SSMS assessment failed for this database: re-run it (fresh SSMS session), or waive with a reason', 1
    FROM fd WHERE AssessFailed = 1
    UNION ALL
    SELECT InstanceID, DatabaseID, 'BREAKING', 'Change', 1,
           CONCAT(Breaking, N' breaking change rule(s) caused by the upgrade: fix the code before migrating'), Breaking
    FROM fd WHERE Breaking > 0
    UNION ALL
    SELECT InstanceID, DatabaseID, 'PRE_BROKEN', 'Check', 0,
           CONCAT(PreBrokenObjects, N' object(s) already broken on the source: confirm unused with the owner; drop or leave'), PreBrokenObjects
    FROM fd WHERE PreBroken > 0
    UNION ALL
    SELECT InstanceID, DatabaseID, 'BEHAVIOR_UAT', 'UAT', 0,
           CONCAT(Behavior, N' behavior change rule(s) from the compat level change: include in UAT'), Behavior
    FROM fd WHERE Behavior > 0;

    /* ---------- apply ---------- */
    BEGIN TRAN;

    MERGE dbo.ReadinessActions AS t
    USING (
        SELECT c.*,
               CASE WHEN i.PlannedCutover IS NOT NULL
                    THEN CAST(DATEADD(DAY, -@LeadDays, i.PlannedCutover) AS date) END AS DefaultDue
        FROM #cond c
        JOIN dbo.Instances i ON i.InstanceID = c.InstanceID
    ) AS s
    ON  t.InstanceID  = s.InstanceID
    AND t.ActionKey   = s.ActionKey
    AND t.DatabaseKey = ISNULL(s.DatabaseID, 0)
    WHEN MATCHED THEN
        UPDATE SET Description  = s.Description,
                   ItemCount    = s.ItemCount,
                   Category     = s.Category,
                   Blocking     = s.Blocking,
                   LastSeenDate = SYSUTCDATETIME(),
                   DueDate      = ISNULL(t.DueDate, s.DefaultDue),
                   Status       = CASE WHEN t.Status = 'Resolved' THEN 'Open' ELSE t.Status END,
                   ClosedDate   = CASE WHEN t.Status = 'Resolved' THEN NULL ELSE t.ClosedDate END
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (InstanceID, DatabaseID, ActionKey, Category, Blocking, Description, ItemCount,
                Status, DueDate, Source, LastSeenDate)
        VALUES (s.InstanceID, s.DatabaseID, s.ActionKey, s.Category, s.Blocking, s.Description, s.ItemCount,
                'Open', s.DefaultDue, 'Auto', SYSUTCDATETIME())
    WHEN NOT MATCHED BY SOURCE AND t.Source = 'Auto' AND t.Status IN ('Open', 'In progress') THEN
        UPDATE SET Status = 'Resolved', ClosedDate = SYSUTCDATETIME();

    -- Fill due dates for servers whose PlannedCutover was set after the action was created
    UPDATE a
    SET DueDate = CAST(DATEADD(DAY, -@LeadDays, i.PlannedCutover) AS date)
    FROM dbo.ReadinessActions a
    JOIN dbo.Instances i ON i.InstanceID = a.InstanceID
    WHERE a.DueDate IS NULL AND i.PlannedCutover IS NOT NULL
      AND a.Status IN ('Open', 'In progress');

    COMMIT;

    SELECT Status, Category, COUNT(*) AS Actions
    FROM dbo.ReadinessActions
    GROUP BY Status, Category
    ORDER BY Status, Category;
END;
GO
/* Columns for the server description and the used space */
ALTER TABLE dbo.Instances ADD
    Description       nvarchar(400) NULL,
    DescriptionSource nvarchar(200) NULL;
GO
ALTER TABLE dbo.Databases ADD
    DataUsedGB           decimal(18,2) NULL,
    LogUsedGB            decimal(18,2) NULL,
    SpaceUsedCollectedAt datetime2(0)  NULL;
GO
/* Deviations log: findings that change what must be done at cutover */
CREATE TABLE dbo.MigrationDeviations (
    DeviationID   int IDENTITY(1,1) NOT NULL CONSTRAINT PK_MigrationDeviations PRIMARY KEY CLUSTERED,
    DeviationKey  varchar(10)    NOT NULL CONSTRAINT UQ_MigrationDeviations_Key UNIQUE,
    Area          varchar(30)    NOT NULL,
    Category      varchar(20)    NOT NULL CONSTRAINT DF_MigrationDeviations_Category DEFAULT ('Deviation')
                  CONSTRAINT CK_MigrationDeviations_Category
                  CHECK (Category IN ('Deviation', 'Decision', 'Rehearsal result', 'Script behaviour', 'Tooling to-do')),
    InstanceID    int            NULL CONSTRAINT FK_MigrationDeviations_Instances REFERENCES dbo.Instances (InstanceID),
    DatabaseNames nvarchar(400)  NULL,
    Finding       nvarchar(1000) NOT NULL,
    Evidence      nvarchar(1000) NULL,
    PlanAction    nvarchar(2000) NULL,
    Status        varchar(20)    NOT NULL CONSTRAINT CK_MigrationDeviations_Status
                  CHECK (Status IN ('Open', 'Test pending', 'Handled in scripts', 'Proven on UAT', 'Decided', 'Info only')),
    Owner         nvarchar(200)  NULL,
    FoundDate     date           NOT NULL,
    ClosedDate    date           NULL,
    CreatedDate   datetime2(0)   NOT NULL CONSTRAINT DF_MigrationDeviations_Created  DEFAULT (SYSDATETIME()),
    ModifiedDate  datetime2(0)   NOT NULL CONSTRAINT DF_MigrationDeviations_Modified DEFAULT (SYSDATETIME())
);
GO
CREATE VIEW dbo.vw_MigrationDeviations
AS
SELECT d.DeviationID, d.DeviationKey, d.Area, d.Category,
       ISNULL(i.ServerName, N'(project-wide)') AS ServerName,
       d.InstanceID, d.DatabaseNames, d.Finding, d.Evidence, d.PlanAction, d.Status,
       CAST(CASE WHEN d.Category = 'Deviation' AND d.Status IN ('Open', 'Test pending') THEN 1 ELSE 0 END AS bit) AS IsOpen,
       d.Owner, d.FoundDate, d.ClosedDate, d.ModifiedDate
FROM dbo.MigrationDeviations AS d
LEFT JOIN dbo.Instances AS i ON i.InstanceID = d.InstanceID;
GO

/* ---------- Verify (read-only) ---------- */
SELECT (SELECT COUNT(*) FROM sys.tables)     AS tables_created,
       (SELECT COUNT(*) FROM sys.views)      AS views_created,
       (SELECT COUNT(*) FROM sys.procedures) AS procedures_created;
GO
SET NOEXEC OFF;
GO
USE [master];
GO
