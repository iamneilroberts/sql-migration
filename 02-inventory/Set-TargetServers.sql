/* =====================================================================
   Set-TargetServers.sql
   Server: the inventory server (SQLMigrationInventory database)
   Environment: inventory only. No source or target server is touched.
   Changes anything? Yes with @Execute = 1; @Execute = 0 (default) shows before/after only.

   What it does
     1. Sets dbo.Instances.TargetBuildName (and TargetVersion) for each source
        server listed in @Map below. The dashboard then shows the server at
        "Target assigned", and reads log shipping from that target, moving it
        to "Shipping logs" once LogShipStatusCurrent there reports Configured.
        Stages are worked out from these facts; there is no status column to type.
     2. Runs dbo.usp_RefreshMigrationPlans so the per-database plans
        (MigrationPlans.TargetServer, Auto rows only) follow the new target.
        Manual plan rows (PlanSource <> 'Auto') are left alone and listed.
   Safe to re-run: a row already holding the value is reported as "no change".
   ===================================================================== */
USE [SQLMigrationInventory];
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Execute bit = 0;           -- 0 = dry run, 1 = apply
DECLARE @TargetVersion varchar(50) = 'SQL Server 2025';

DECLARE @Map TABLE (SourceServer sysname PRIMARY KEY, TargetServer sysname NOT NULL);
/* EDIT: one line per server: old name, new name. Change the same list in Verify below. */
INSERT @Map (SourceServer, TargetServer) VALUES
    (N'OLDSQL01', N'NEWSQL01'),
    (N'OLDSQL02', N'NEWSQL02');

/* Each source must match exactly one in-scope default-instance row. */
SELECT m.SourceServer, m.TargetServer,
       COUNT(i.InstanceID) AS MatchingRows,
       CASE COUNT(i.InstanceID) WHEN 1 THEN 'OK' WHEN 0 THEN 'NOT FOUND - check ServerName' ELSE 'MORE THAN ONE ROW - named instances?' END AS [Check]
FROM @Map m
LEFT JOIN dbo.Instances i ON i.ServerName = m.SourceServer AND i.InScope = 1
GROUP BY m.SourceServer, m.TargetServer
ORDER BY m.SourceServer;

IF EXISTS (SELECT 1 FROM @Map m LEFT JOIN dbo.Instances i ON i.ServerName = m.SourceServer AND i.InScope = 1
           GROUP BY m.SourceServer HAVING COUNT(i.InstanceID) <> 1)
BEGIN
    RAISERROR('A source server matched 0 or more than 1 in-scope row (see the Check column). Nothing changed.', 16, 1);
    RETURN;
END;

/* Before -> after */
SELECT i.ServerName AS SourceServer, i.InstanceName,
       i.TargetBuildName AS TargetNow, m.TargetServer AS TargetNew,
       i.TargetVersion AS VersionNow, @TargetVersion AS VersionNew,
       CASE WHEN ISNULL(i.TargetBuildName, N'') = m.TargetServer AND ISNULL(i.TargetVersion, '') = @TargetVersion
            THEN 'no change'
            WHEN i.TargetBuildName IS NOT NULL AND i.TargetBuildName <> m.TargetServer
            THEN 'REPLACES ' + i.TargetBuildName
            ELSE 'set' END AS Action
FROM dbo.Instances i
JOIN @Map m ON m.SourceServer = i.ServerName
WHERE i.InScope = 1
ORDER BY i.ServerName;

/* Manual plan rows the refresh will not touch */
SELECT i.ServerName, d.DatabaseName, mp.TargetServer AS ManualPlanTarget, mp.PlanSource
FROM dbo.MigrationPlans mp
JOIN dbo.Databases d ON d.DatabaseID = mp.DatabaseID
JOIN dbo.Instances i ON i.InstanceID = d.InstanceID
JOIN @Map m ON m.SourceServer = i.ServerName
WHERE mp.PlanSource <> 'Auto'
  AND ISNULL(mp.TargetServer, N'') <> m.TargetServer;

IF @Execute = 0
BEGIN
    PRINT 'Dry run: nothing changed. Set @Execute = 1 to apply.';
    RETURN;
END;

BEGIN TRANSACTION;

    UPDATE i
    SET TargetBuildName = m.TargetServer,
        TargetVersion   = @TargetVersion
    FROM dbo.Instances i
    JOIN @Map m ON m.SourceServer = i.ServerName
    WHERE i.InScope = 1
      AND (ISNULL(i.TargetBuildName, N'') <> m.TargetServer OR ISNULL(i.TargetVersion, '') <> @TargetVersion);

    PRINT CONCAT('Instances updated: ', @@ROWCOUNT);

COMMIT;

/* Push the new targets into the Auto database plans (TargetVersion default is 2025). */
EXEC dbo.usp_RefreshMigrationPlans;
GO

/* ---------------------------------------------------------------------
   Verify (expected: TargetBuildName = the new server for every server listed; every
   Auto plan row shows the same TargetServer; PlanTargetsDiffer = 0)
   --------------------------------------------------------------------- */
SELECT i.ServerName, i.TargetBuildName, i.TargetVersion,
       SUM(CASE WHEN mp.PlanSource = 'Auto' AND ISNULL(mp.TargetServer, N'') <> i.TargetBuildName THEN 1 ELSE 0 END) AS PlanTargetsDiffer,
       COUNT(mp.MigrationID) AS PlanRows
FROM dbo.Instances i
LEFT JOIN dbo.Databases d ON d.InstanceID = i.InstanceID
LEFT JOIN dbo.MigrationPlans mp ON mp.DatabaseID = d.DatabaseID
WHERE i.ServerName IN (N'OLDSQL01', N'OLDSQL02')
GROUP BY i.ServerName, i.TargetBuildName, i.TargetVersion;
GO

/* ---------------------------------------------------------------------
   Rollback: put back the "TargetNow" values from the dry-run output, e.g.
     UPDATE dbo.Instances SET TargetBuildName = N'NEWSQL01' WHERE ServerName = N'OLDSQL01' AND InScope = 1;
     UPDATE dbo.Instances SET TargetBuildName = NULL WHERE ServerName = N'OLDSQL02' AND InScope = 1;
     EXEC dbo.usp_RefreshMigrationPlans;
   --------------------------------------------------------------------- */
