# SQLServerBuildConfig.psd1
@{
    Server = @{
        InstanceName        = 'MSSQLSERVER'       # or named instance

        # Which entry under Versions to use when -SqlVersion is not given.
        # Normal use is to name it every time:
        #   .\Expand-SQL-Media.ps1        -SqlVersion 2022
        #   .\SQLServerOfflineInstall.ps1 -SqlVersion 2022
        SqlVersion          = '2022'

        EditionCoveredBySA  = $false

        # SSMS is optional.
        # When $true, the installer below must exist or the script stops
        # before SQL Server setup starts.
        InstallSSMS         = $false
        SsmsLayoutRoot      = 'C:\SQL_Offline_Install\SSMS_Layout'
        SsmsInstaller       = 'vs_SSMS.exe'       # relative to SsmsLayoutRoot
        SsmsInstallArgs     = @('--noWeb', '--noUpdateInstaller', '--quiet', '--wait', '--norestart')
    }

    # One block per SQL Server version. Everything version-specific lives here.
    #
    # SourceFolder     = Share holding the ISO and CU. Expand-SQL-Media.ps1 copies
    #                    both from here to the SqlIso and CumulativeUpdateExe paths
    #                    before it extracts. Blank = copy them by hand as before.
    # SqlIso           = ISO that Expand-SQL-Media.ps1 extracts into SqlMediaRoot.
    # AllowEmbeddedKey = $false stops the build when ProductKey is blank but the
    #                    media carries its own key (volume license ISOs do, and
    #                    would install that edition instead of Evaluation).
    #                    Set $true only to install the edition the media is keyed for.
    Versions = @{
        '2022' = @{
            MajorVersion        = 16
            MinOsBuild          = 14393           # Windows Server 2016
            SourceFolder        = '\\FILESERVER01\Software\SQL Server 2022 Standard Install'
            SqlIso              = 'C:\SQL_Offline_Install\SQLServer2022-x64-ENU.iso'
            SqlMediaRoot        = 'C:\SQL_Offline_Install\SQLMedia2022'

            # Blank = install RTM with no CU (a warning is shown).
            # If a path is set and the file is missing, the script stops.
            # CU28 + GDR (KB5133578), build 16.0.4335.5.
            CumulativeUpdateExe = 'C:\SQL_Offline_Install\CU\SQLServer2022-KB5133578-x64.exe'

            # Optional. Lowest acceptable build after patching.
            # Blank = report the build without checking it.
            ExpectedBuild       = '16.0.4335.5'

            # Blank = Evaluation edition (180 days).
            ProductKey          = ''
            AllowEmbeddedKey    = $false
        }

        '2025' = @{
            MajorVersion        = 17
            MinOsBuild          = 17763           # Windows Server 2019
            SourceFolder        = '\\FILESERVER01\Software\SQL Server 2025 Standard Install'
            SqlIso              = 'C:\SQL_Offline_Install\SQLServer2025-x64-ENU.iso'
            SqlMediaRoot        = 'C:\SQL_Offline_Install\SQLMedia2025'

            # CU7 (KB5096981, 16 Jul 2026), build 17.0.4065.4.
            CumulativeUpdateExe = 'C:\SQL_Offline_Install\CU\SQLServer2025-KB5096981-x64.exe'
            ExpectedBuild       = '17.0.4065.4'

            # Blank = Evaluation edition (180 days).
            # A SQL Server 2022 key does not license 2025.
            ProductKey          = ''
            AllowEmbeddedKey    = $false
        }
    }

    Paths = @{
        Data              = 'H:\MSSQL'
        Log               = 'L:\MSSQL'
        TempDbData        = 'T:\MSSQL'
        TempDbLog         = 'T:\MSSQL'

        # Used by SQL Server Setup
        Backup            = 'H:\MSSQL\Backup'

        # The two scripts run after setup. Paths are on the new server.
        CustomScript      = 'C:\SQL_Offline_Install\Scripts\Custom-PostInstall.sql'   # your own code
        VerifyScript      = 'C:\SQL_Offline_Install\Scripts\Verify-PostInstall.sql'
    }

    # Oracle Database Client 19c (64-bit), installed unattended before SQL
    # Server setup.
    OracleClient = @{
        Install       = $false
        SourceFolder  = '\\FILESERVER01\Software\Oracle\Client'
        ZipName       = 'WINDOWS.X64_193000_client.zip'
        StagingFolder = 'C:\SQL_Offline_Install\OracleClient'     # zip copy and response file; no spaces
        ExtractFolder = 'C:\temp'                                 # unzip here (short path, else "path too long"); setup.exe ends up in C:\temp\client
        OracleBase    = 'C:\oracle'
        OracleHome    = 'C:\oracle\product\19.0.0\client_1'

        # Blank = build the response file from the template in the zip.
        # Or the path of a file saved with "Save Response File" on the Summary page.
        ResponseFile  = ''

        # Components of the Custom install.
        Components    = @(
            'oracle.rdbms.util',          # Oracle Database Utilities
            'oracle.sqlplus',             # SQL*Plus
            'oracle.dbjava.jdbc',         # Oracle JDBC/THIN Interfaces
            'oracle.rdbms.oci',           # Oracle Call Interface (OCI)
            'oracle.network.client',      # Oracle Net
            'oracle.odbc',                # Oracle ODBC Driver
            'oracle.ntoledb',             # Oracle Provider for OLE DB
            'oracle.ntoledb.odp_net_2',   # Oracle Data Provider for .NET
            'oracle.aspnet_2'             # Oracle Providers for ASP.NET
        )

        # Copied from SourceFolder to network\admin. No tnsnames.ora: these
        # servers do not use it (linked servers name host:port/service directly).
        NetworkFiles  = @('sqlnet.ora')
        TnsPingAlias  = ''                                # blank = skip the tnsping check
    }

    PostBuild = @{
        RunCustomScript = $true    # run Custom-PostInstall.sql; an error stops the build
        RunVerify       = $true    # run Verify-PostInstall.sql and report FAIL rows
    }

    Accounts = @{
        SqlServiceAccount   = 'CONTOSO\svc_sqlengine'

        # Virtual account: no password needed. This name is for the default
        # instance; a named instance uses 'NT Service\SQLAgent$<InstanceName>'.
        AgentServiceAccount  = 'NT Service\SQLSERVERAGENT'
        AgentServicePassword = ''

        # Blank = prompt at run time. Anything entered here is plain text.
        # A password passed as a script parameter overrides these.
        # Use single quotes. If a password contains a single quote, double it ('').
        # A password containing a double quote will break the setup command line.
        SqlServicePassword   = ''

        SysadminWindowsLogins = @(
            'CONTOSO\SQL_DBAs'
        )

    }

    SqlSetup = @{
        Features = 'SQLEngine,FullText'
        TcpPort = 1433
        SqlcmdTrustServerCertificate = $true

        # Initial sizes that setup creates the files with
        TempDbFileCount      = 8
        TempDbFileSizeMB     = 1024
        TempDbFileGrowthMB   = 512
        TempDbLogSizeMB      = 1024
        TempDbLogGrowthMB    = 512
    }

    SqlSettings = @{
        MaxServerMemoryMB       = 0      # 0 = calculate
        MaxDop                  = 0      # 0 = calculate
        CostThreshold           = 50
        OptimizeForAdHoc        = 1
        BackupCompression       = 1
        RemoteAdminConnections  = 1
        BlockedProcessThreshold = 20

        # Final tempdb sizes applied after install
        TempDbDataSizeMB   = 4096     # per data file
        TempDbDataGrowthMB = 1024
        TempDbLogSizeMB    = 4096
        TempDbLogGrowthMB  = 1024
    }
}
