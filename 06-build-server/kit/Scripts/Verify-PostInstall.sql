-- Verify-PostInstall.sql
--
-- Server: a NEW server built with SQLServerOfflineInstall.ps1. READ-ONLY.
-- Passes when no row shows FAIL. Nothing to roll back.
-- Add checks for your own code from Custom-PostInstall.sql at the marked place.
--
-- Two ways to run this:
--   1. From SQLServerOfflineInstall.ps1 (PostBuild.RunVerify). The build script
--      passes the expected version, build, max memory and MAXDOP as sqlcmd
--      variables.
--   2. By hand in SSMS with SQLCMD mode OFF. The placeholders below stay
--      as plain text, so tempdb is checked against 4096 MB files with
--      1024 MB growth, and max memory and MAXDOP are calculated with the same
--      formula the build script uses, and version/build are reported only.
--      To check specific values by hand, replace a placeholder with the value.
--
-- Running it by hand through sqlcmd needs the -x switch (and -C on 2025).
USE master;
SET NOCOUNT ON;

DECLARE @MajorText nvarchar(100) = N'$(ExpectedMajorVersion)';   -- 16 = SQL 2022, 17 = SQL 2025
DECLARE @BuildText nvarchar(100) = N'$(ExpectedBuild)';          -- lowest acceptable build, e.g. 17.0.5075.4
DECLARE @MemText   nvarchar(100) = N'$(ExpectedMaxMemory)';      -- MB
DECLARE @DopText   nvarchar(100) = N'$(ExpectedMaxDop)';
DECLARE @TempDataText       nvarchar(100) = N'$(ExpectedTempDbDataMB)';        -- per data file
DECLARE @TempDataGrowthText nvarchar(100) = N'$(ExpectedTempDbDataGrowthMB)';
DECLARE @TempLogText        nvarchar(100) = N'$(ExpectedTempDbLogMB)';
DECLARE @TempLogGrowthText  nvarchar(100) = N'$(ExpectedTempDbLogGrowthMB)';

DECLARE @ExpectedMajorVersion int = TRY_CONVERT(int, NULLIF(@MajorText, N''));
DECLARE @ExpectedMaxMemory    int = TRY_CONVERT(int, NULLIF(@MemText, N''));
DECLARE @ExpectedMaxDop       int = TRY_CONVERT(int, NULLIF(@DopText, N''));
-- tempdb sizes fall back to the build defaults when not passed in.
DECLARE @ExpTempDataMB       int = COALESCE(TRY_CONVERT(int, NULLIF(@TempDataText, N'')), 4096);
DECLARE @ExpTempDataGrowthMB int = COALESCE(TRY_CONVERT(int, NULLIF(@TempDataGrowthText, N'')), 1024);
DECLARE @ExpTempLogMB        int = COALESCE(TRY_CONVERT(int, NULLIF(@TempLogText, N'')), 4096);
DECLARE @ExpTempLogGrowthMB  int = COALESCE(TRY_CONVERT(int, NULLIF(@TempLogGrowthText, N'')), 1024);
-- Settings not passed in fall back to the defaults in SQLServerBuildConfig.psd1.
DECLARE @ExpCost     int = COALESCE(TRY_CONVERT(int, NULLIF(N'$(ExpectedCostThreshold)', N'')), 50);
DECLARE @ExpAdHoc    int = COALESCE(TRY_CONVERT(int, NULLIF(N'$(ExpectedOptimizeForAdHoc)', N'')), 1);
DECLARE @ExpCompress int = COALESCE(TRY_CONVERT(int, NULLIF(N'$(ExpectedBackupCompression)', N'')), 1);
DECLARE @ExpDac      int = COALESCE(TRY_CONVERT(int, NULLIF(N'$(ExpectedRemoteAdmin)', N'')), 1);
DECLARE @ExpBlocked  int = COALESCE(TRY_CONVERT(int, NULLIF(N'$(ExpectedBlockedProcess)', N'')), 20);
DECLARE @ExpectedBuild nvarchar(50) =
    CASE WHEN @BuildText LIKE N'[0-9]%.[0-9]%.[0-9]%.[0-9]%' THEN @BuildText END;

-- Calculate max memory and MAXDOP when they were not passed in.
-- Same formula as SQLServerOfflineInstall.ps1.
DECLARE @MemoryCalculated bit = 0;
DECLARE @TotalMemMB int;
DECLARE @LogicalCpu int;

SELECT
    @TotalMemMB = CONVERT(int, physical_memory_kb / 1024),
    @LogicalCpu = cpu_count
FROM sys.dm_os_sys_info;

IF @ExpectedMaxMemory IS NULL
BEGIN
    DECLARE @TenPercent int = CONVERT(int, ROUND(@TotalMemMB * 0.10, 0));

    SET @MemoryCalculated = 1;
    SET @ExpectedMaxMemory =
        CASE
            WHEN @TotalMemMB <= 16384
                THEN CASE WHEN @TotalMemMB - 4096 > 1024 THEN @TotalMemMB - 4096 ELSE 1024 END
            WHEN @TotalMemMB <= 65536
                THEN @TotalMemMB - 8192
            ELSE @TotalMemMB - CASE WHEN @TenPercent > 16384 THEN @TenPercent ELSE 16384 END
        END;
END;

IF @ExpectedMaxDop IS NULL
    SET @ExpectedMaxDop = CASE WHEN @LogicalCpu < 8 THEN @LogicalCpu ELSE 8 END;

IF OBJECT_ID(N'tempdb..#Results') IS NOT NULL
    DROP TABLE #Results;

CREATE TABLE #Results
(
    CheckName nvarchar(150),
    Status varchar(4),          -- PASS, FAIL, WARN, INFO
    Expected nvarchar(200),
    Actual nvarchar(400)
);

-- Version, build and edition
DECLARE @ActualBuild nvarchar(50) = CONVERT(nvarchar(50), SERVERPROPERTY('ProductVersion'));
DECLARE @ActualMajor int = TRY_CONVERT(int, PARSENAME(@ActualBuild, 4));
DECLARE @UpdateLevel nvarchar(50) = COALESCE(CONVERT(nvarchar(50), SERVERPROPERTY('ProductUpdateLevel')), N'RTM');
DECLARE @Edition nvarchar(128) = CONVERT(nvarchar(128), SERVERPROPERTY('Edition'));

-- Builds compared as major.minor.build.revision
DECLARE @ActualKey bigint =
      TRY_CONVERT(bigint, PARSENAME(@ActualBuild, 4)) * 10000000000
    + TRY_CONVERT(bigint, PARSENAME(@ActualBuild, 3)) * 100000000
    + TRY_CONVERT(bigint, PARSENAME(@ActualBuild, 2)) * 10000
    + TRY_CONVERT(bigint, PARSENAME(@ActualBuild, 1));

DECLARE @ExpectedKey bigint =
      TRY_CONVERT(bigint, PARSENAME(@ExpectedBuild, 4)) * 10000000000
    + TRY_CONVERT(bigint, PARSENAME(@ExpectedBuild, 3)) * 100000000
    + TRY_CONVERT(bigint, PARSENAME(@ExpectedBuild, 2)) * 10000
    + TRY_CONVERT(bigint, PARSENAME(@ExpectedBuild, 1));

INSERT #Results
VALUES
(
    N'SQL Server major version',
    CASE
        WHEN @ExpectedMajorVersion IS NULL THEN 'INFO'
        WHEN @ActualMajor = @ExpectedMajorVersion THEN 'PASS'
        ELSE 'FAIL'
    END,
    COALESCE(CONVERT(nvarchar(30), @ExpectedMajorVersion), N'<not specified>'),
    COALESCE(CONVERT(nvarchar(30), @ActualMajor), N'<unknown>')
);

INSERT #Results
VALUES
(
    N'SQL Server build',
    CASE
        WHEN @ExpectedKey IS NULL OR @ActualKey IS NULL THEN 'INFO'
        WHEN @ActualKey >= @ExpectedKey THEN 'PASS'
        ELSE 'FAIL'
    END,
    COALESCE(N'>= ' + @ExpectedBuild, N'<not specified>'),
    CONCAT(@ActualBuild, N' (', @UpdateLevel, N')')
);

INSERT #Results
VALUES
(
    N'SQL Server edition',
    CASE WHEN @Edition LIKE N'%Evaluation%' THEN 'WARN' ELSE 'INFO' END,
    N'Not Evaluation',
    @Edition
);

-- Server configuration
;WITH ExpectedConfig AS
(
    SELECT *
    FROM (VALUES
        ('show advanced options',             1),
        ('max server memory (MB)', @ExpectedMaxMemory),
        ('max degree of parallelism', @ExpectedMaxDop),
        ('cost threshold for parallelism', @ExpCost),
        ('optimize for ad hoc workloads', @ExpAdHoc),
        ('backup compression default', @ExpCompress),
        ('remote admin connections', @ExpDac),
        ('blocked process threshold (s)', @ExpBlocked),
        ('xp_cmdshell',                        0),
        ('Ole Automation Procedures',          0)
    ) v(ConfigurationName, ExpectedValue)
)
INSERT #Results
SELECT
    e.ConfigurationName,
    CASE
        -- A calculated memory figure can differ by a MB or two from the one
        -- PowerShell worked out, because the two round total RAM differently.
        WHEN e.ConfigurationName = 'max server memory (MB)'
         AND @MemoryCalculated = 1
         AND ABS(CONVERT(int, c.value_in_use) - e.ExpectedValue) <= 2
        THEN 'PASS'
        WHEN CONVERT(int, c.value_in_use) = e.ExpectedValue THEN 'PASS'
        ELSE 'FAIL'
    END,
    CONVERT(nvarchar(30), e.ExpectedValue)
        + CASE
              WHEN e.ConfigurationName = 'max server memory (MB)' AND @MemoryCalculated = 1
              THEN N' (calculated, +/- 2 MB)'
              ELSE N''
          END,
    COALESCE(CONVERT(nvarchar(30), c.value_in_use), N'<missing>')
FROM ExpectedConfig e
LEFT JOIN sys.configurations c
    ON c.name = e.ConfigurationName;

-- Tempdb files
INSERT #Results
SELECT
    CONCAT('tempdb ', type_desc, ' files'),
    CASE
        WHEN MIN(size * 8 / 1024) >= CASE WHEN type_desc = 'LOG' THEN @ExpTempLogMB ELSE @ExpTempDataMB END
         AND MIN(size) = MAX(size)
         AND MIN(growth * 8 / 1024) = CASE WHEN type_desc = 'LOG' THEN @ExpTempLogGrowthMB ELSE @ExpTempDataGrowthMB END
         AND MAX(growth * 8 / 1024) = CASE WHEN type_desc = 'LOG' THEN @ExpTempLogGrowthMB ELSE @ExpTempDataGrowthMB END
        THEN 'PASS'
        ELSE 'FAIL'
    END,
    CONCAT(
        'Size >= ', CASE WHEN type_desc = 'LOG' THEN @ExpTempLogMB ELSE @ExpTempDataMB END,
        ' MB, all files equal; growth = ',
        CASE WHEN type_desc = 'LOG' THEN @ExpTempLogGrowthMB ELSE @ExpTempDataGrowthMB END, ' MB'
    ),
    CONCAT(
        'Files=', COUNT(*),
        '; MinSizeMB=', MIN(size * 8 / 1024),
        '; MaxSizeMB=', MAX(size * 8 / 1024),
        '; GrowthMB=', MIN(growth * 8 / 1024)
    )
FROM tempdb.sys.database_files
WHERE type_desc IN ('ROWS', 'LOG')
GROUP BY type_desc;

-- >>> ADD YOUR OWN CHECKS HERE. Example:
-- INSERT #Results SELECT N'DBA database', CASE WHEN DB_ID(N'DBA') IS NULL THEN 'FAIL' ELSE 'PASS' END, N'Exists', ISNULL(DB_NAME(DB_ID(N'DBA')), N'<missing>');

SELECT CheckName, Status, Expected, Actual
FROM #Results
ORDER BY
    CASE Status WHEN 'FAIL' THEN 0 WHEN 'WARN' THEN 1 WHEN 'PASS' THEN 2 ELSE 3 END,
    CheckName;

SELECT
    name,
    type_desc,
    size * 8 / 1024 AS SizeMB,
    CASE WHEN is_percent_growth = 1
         THEN CONCAT(growth, '%')
         ELSE CONCAT(growth * 8 / 1024, ' MB')
    END AS FileGrowth,
    physical_name
FROM tempdb.sys.database_files
ORDER BY type, file_id;