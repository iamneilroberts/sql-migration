# =====================================================================
#  ServerSettings.example.psd1  -  settings for Build-SQL2025Server.ps1
#  Server: NEWSQL02 (new UAT destination) | Source: OLDSQL02 (PRODUCTION, read-only)
#  Instance settings (accounts, folders, sysadmins, tempdb) come from
#  the kit's SQLServerBuildConfig.psd1 in InstallerFolder, not from here.
#  For the next server copy this file and change the top four values.
# =====================================================================
@{
    TargetServer      = 'NEWSQL02'
    SourceServer      = 'OLDSQL02'        # also the folder name under BackupRoot
    Environment       = 'UAT'                  # UAT or PRODUCTION
    BackupRoot        = '\\BACKUP01\backup'

    # The build kit: SQLServerOfflineInstall.ps1 + SQLServerBuildConfig.psd1 + Scripts
    InstallerFolder   = 'C:\SQL_Offline_Install'
    SqlVersion        = '2025'
    InstanceName      = 'MSSQLSERVER'          # must match Server.InstanceName in SQLServerBuildConfig.psd1

    # Log shipping
    LogShipExclude    = ''                     # comma-separated source databases to leave out
    LogShipIncludeSimple = $true               # also keep SIMPLE databases in step from their FULLs
    LogShipHeadroomMB = 2048

    # Where this script's files are
    ScriptsFolder     = ''                     # blank = this script's folder (LogShip-Install.sql etc.)
    LogFolder         = 'C:\SQL_Offline_Install\Logs\Build'
    ServerObjectsRoot = 'C:\SQL_Offline_Install\Logs\ServerObjects'
}
