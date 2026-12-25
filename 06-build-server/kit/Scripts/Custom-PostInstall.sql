/* =====================================================================
   Custom-PostInstall.sql
   Server:     a NEW server built with SQLServerOfflineInstall.ps1
   Read-only:  NO. It changes the new instance.
   ---------------------------------------------------------------------
   What it does
     Part 1 applies the values in SqlSettings (SQLServerBuildConfig.psd1).
     Part 2 creates an empty DBA database if there is none. The log
            shipping scripts keep their objects there.
     Part 3 is yours: add the logins, jobs and settings your site needs.

   The build script runs it with sqlcmd and passes the $(...) values.
   Any error stops the build. It runs again with -SkipSetup, so write code
   that is safe to repeat (IF NOT EXISTS ...).
   Do not write passwords in this file.

   Verify:   Verify-PostInstall.sql (run next by the build script)
   Rollback: before go-live, rebuild the server. Undo your own Part 3 code
             by hand.
   ===================================================================== */
SET NOCOUNT ON;
USE [master];
GO

-------------------------------------------------------------------------------
-- Part 1. Instance settings, from SqlSettings in SQLServerBuildConfig.psd1.
-------------------------------------------------------------------------------
EXEC sys.sp_configure 'show advanced options', 1;
RECONFIGURE;
GO

EXEC sys.sp_configure 'max server memory (MB)', $(MaxServerMemoryMB);
EXEC sys.sp_configure 'max degree of parallelism', $(MaxDop);
EXEC sys.sp_configure 'cost threshold for parallelism', $(CostThreshold);
EXEC sys.sp_configure 'optimize for ad hoc workloads', $(OptimizeForAdHoc);
EXEC sys.sp_configure 'backup compression default', $(BackupCompression);
EXEC sys.sp_configure 'remote admin connections', $(RemoteAdminConnections);
EXEC sys.sp_configure 'blocked process threshold (s)', $(BlockedProcessThreshold);

EXEC sys.sp_configure 'xp_cmdshell', 0;
EXEC sys.sp_configure 'Ole Automation Procedures', 0;

RECONFIGURE;
GO

-------------------------------------------------------------------------------
-- Size tempdb.
-- Sizes come from SqlSettings in SQLServerBuildConfig.psd1.
-- Safe to re-run: a file already at the target size is left alone, a smaller
-- file is grown, and a larger file is shrunk back to the target.
-------------------------------------------------------------------------------
DECLARE @TempDbDataSizeMB int = $(TempDbDataSizeMB);   -- per data file
DECLARE @TempDbDataGrowthMB int = $(TempDbDataGrowthMB);
DECLARE @TempDbLogSizeMB int = $(TempDbLogSizeMB);
DECLARE @TempDbLogGrowthMB int = $(TempDbLogGrowthMB);

DECLARE @Files table
(
    name sysname NOT NULL PRIMARY KEY,
    type_desc nvarchar(60) NOT NULL,
    current_mb int NOT NULL
);

INSERT @Files (name, type_desc, current_mb)
SELECT name, type_desc, size / 128
FROM tempdb.sys.database_files
WHERE type_desc IN (N'ROWS', N'LOG');

DECLARE @name sysname;
DECLARE @type_desc nvarchar(60);
DECLARE @current_mb int;
DECLARE @target_mb int;
DECLARE @growth_mb int;
DECLARE @sql nvarchar(max);

DECLARE tempdb_file_cur CURSOR LOCAL STATIC FORWARD_ONLY FOR
SELECT name, type_desc, current_mb
FROM @Files
ORDER BY name;

OPEN tempdb_file_cur;
FETCH NEXT FROM tempdb_file_cur INTO @name, @type_desc, @current_mb;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @target_mb = CASE WHEN @type_desc = N'LOG' THEN @TempDbLogSizeMB ELSE @TempDbDataSizeMB END;
    SET @growth_mb = CASE WHEN @type_desc = N'LOG' THEN @TempDbLogGrowthMB ELSE @TempDbDataGrowthMB END;

    IF @current_mb < @target_mb
    BEGIN
        SET @sql = N'ALTER DATABASE [tempdb] MODIFY FILE '
                 + N'(NAME = ' + QUOTENAME(@name, '''')
                 + N', SIZE = ' + CONVERT(varchar(20), @target_mb) + N'MB'
                 + N', FILEGROWTH = ' + CONVERT(varchar(20), @growth_mb) + N'MB);';
    END
    ELSE
    BEGIN
        -- SIZE cannot be set to the current size or lower, so set growth only.
        SET @sql = N'ALTER DATABASE [tempdb] MODIFY FILE '
                 + N'(NAME = ' + QUOTENAME(@name, '''')
                 + N', FILEGROWTH = ' + CONVERT(varchar(20), @growth_mb) + N'MB);';
    END;

    EXEC sys.sp_executesql @sql;

    IF @current_mb > @target_mb
    BEGIN
        SET @sql = N'USE [tempdb]; DBCC SHRINKFILE (' + QUOTENAME(@name, '''')
                 + N', ' + CONVERT(varchar(20), @target_mb) + N') WITH NO_INFOMSGS;';
        EXEC sys.sp_executesql @sql;
    END;

    FETCH NEXT FROM tempdb_file_cur INTO @name, @type_desc, @current_mb;
END;

CLOSE tempdb_file_cur;
DEALLOCATE tempdb_file_cur;
GO

-------------------------------------------------------------------------------
-- Part 2. DBA database.
-------------------------------------------------------------------------------
IF DB_ID(N'DBA') IS NULL
    CREATE DATABASE [DBA];
GO

-------------------------------------------------------------------------------
-- Part 3. >>> ADD YOUR OWN CODE BELOW <<<
-- Examples (remove the leading dashes and change the names):
--
-- Windows group with read access to the DBA database
-- IF SUSER_ID(N'CONTOSO\SQL_ReadOnly') IS NULL
--     CREATE LOGIN [CONTOSO\SQL_ReadOnly] FROM WINDOWS;
-- GO
-- USE [DBA];
-- IF USER_ID(N'CONTOSO\SQL_ReadOnly') IS NULL
--     CREATE USER [CONTOSO\SQL_ReadOnly] FOR LOGIN [CONTOSO\SQL_ReadOnly];
-- ALTER ROLE [db_datareader] ADD MEMBER [CONTOSO\SQL_ReadOnly];
-- GO
--
-- Disable sa (the Windows logins in SysadminWindowsLogins stay sysadmin)
-- ALTER LOGIN [sa] DISABLE;
-- GO
--
-- Backup jobs: install the Ola Hallengren maintenance solution
-- (https://ola.hallengren.com) from here with  :r C:\path\MaintenanceSolution.sql
-------------------------------------------------------------------------------
