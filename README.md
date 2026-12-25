# SQL Server migration toolkit

Scripts to plan and run a move from old SQL Servers to SQL Server 2025 (or 2022): take an inventory, load the migration assessments, find deprecated SQL, and follow it all on one dashboard page. Optional parts build the new server, ship logs to it and help at cutover.

All names here are made up (`INVENTORY01`, `OLDSQL01`, `NEWSQL01`, `CONTOSO`). Replace them with yours.

## Read this first

- **Source servers are only read**, except by two kinds of script: the deprecated SQL capture (step 4) and the cutover scripts in `08-cutover`. Each says so at the top.
- **Most scripts that change something preview first.** PowerShell scripts need `-Execute`, SQL scripts need `@Execute = 1`. The header of each script says if it has no preview.
- **Do not commit what you collect.** Assessment reports, capture files, the dashboard and exports name real servers and logins. Captured SQL can contain passwords. `.gitignore` blocks the usual files, but check before you commit.
- **Try it on test servers first.** See [What has been tested](#what-has-been-tested).

## What you need

| Item | Detail |
|---|---|
| Inventory server | One SQL Server 2016 SP1 or later that is not being migrated. Any edition. It holds the database `SQLMigrationInventory`. |
| Workstation or jump box | Windows, with network access to all the SQL Servers. |
| PowerShell | Windows PowerShell 5.1 or PowerShell 7. |
| dbatools | `Install-Module dbatools -Scope CurrentUser`. Used by the inventory and the assessment import. |
| ImportExcel | Optional. `Install-Module ImportExcel -Scope CurrentUser`. Without it, the remediation report is CSV files. |
| SSMS | Version 21 or later, with the **Hybrid and Migration** workload, for the assessments. |
| Access | Your Windows login must be sysadmin on the sources for the assessment, and on the inventory server for the setup. |

## Get it

```powershell
git clone https://github.com/iamneilroberts/sql-migration.git C:\sql-migration
cd C:\sql-migration
```

If you downloaded a zip instead, unblock the files: `Get-ChildItem C:\sql-migration -Recurse | Unblock-File`.

Set these once in each PowerShell window. The commands below use them.

```powershell
$Inventory = 'INVENTORY01'                       # your inventory server
$Reports   = 'C:\MigrationReports'               # assessment .json files go here, outside the repository
$Dashboard = 'C:\MigrationDashboard\status.html' # the dashboard page
New-Item -ItemType Directory -Force $Reports, (Split-Path $Dashboard) | Out-Null
```

---

## Step 1. Set up the inventory database

1. In SSMS, connect to the **inventory server**, open `01-setup\Install-InventoryDatabase.sql` and run it.
   It creates `SQLMigrationInventory`. If that database exists, it stops and changes nothing.
2. Copy `01-setup\servers.example.csv` to `01-setup\servers.csv` and list your servers.
   Use `HOST` or `HOST\INSTANCE`, exactly as you connect. Set `InScope` to 1 for servers that will move.
3. Register them:

```powershell
.\01-setup\Register-Servers.ps1 -InventoryInstance $Inventory -CsvPath .\01-setup\servers.csv            # preview
.\01-setup\Register-Servers.ps1 -InventoryInstance $Inventory -CsvPath .\01-setup\servers.csv -Execute
```

**Verify:** the install ends with 56 tables, 30 views and 7 procedures. Run the preview again: every server says `No change`.

**Undo:** `DROP DATABASE SQLMigrationInventory;` deletes everything collected.

## Step 2. Inventory the servers

This reads each source and stores databases, sizes, features, logins, settings, linked servers and Agent jobs. It changes nothing on the sources.

```powershell
# One server first
.\02-inventory\Invoke-MigrationInventory.ps1 -CentralServer $Inventory -ServerName OLDSQL01

# Then all of them
.\02-inventory\Invoke-MigrationInventory.ps1 -CentralServer $Inventory

# Space really used in each database (preview, then record)
.\02-inventory\Update-InventorySpaceUsed.ps1 -InventoryInstance $Inventory
.\02-inventory\Update-InventorySpaceUsed.ps1 -InventoryInstance $Inventory -Execute
```

Then build the plans and the action list, on the inventory server:

```sql
USE SQLMigrationInventory;
EXEC dbo.usp_RefreshMigrationPlans;      -- target version defaults to SQL Server 2025
EXEC dbo.usp_RefreshReadinessActions;
```

**Verify:** the run ends with `Failed servers: 0`. For more detail, run `02-inventory\Validate-Inventory.sql`: every server should be `Collected`.

**If a server fails,** the reason is in `dbo.Instances.LastInventoryError` and in `02-inventory\Logs`. Fix it, then use `-OnlyUncollected` to run only the servers that are missing.

Optional, when you need them:

| Script | Use |
|---|---|
| `Set-TargetServers.sql` | Record which new server replaces which old one |
| `Get-LinkedServerMap.ps1`, `Test-LinkConnectivity.ps1` | See which servers depend on each other |
| `Check-TlsRegistry.ps1` | TLS 1.2 readiness |
| `Migration_Exclusion_Candidates.sql` | Databases that may not need to move |
| `Check_ServiceBroker_Usage.sql` | Service Broker use |
| `Update-InstanceDescriptions.ps1` | Copy descriptions from SSMS Registered Servers |

## Step 3. Run the assessments and load the reports

The assessment is run by hand in SSMS, once per server. ([Microsoft's instructions](https://learn.microsoft.com/en-us/ssms/migrate/upgrade-sql-server))

1. Install the workload if you do not have it: open **Visual Studio Installer**, choose **Modify** on SSMS, and tick **Hybrid and Migration**.
2. Make one folder per server, with the server's name as registered: `C:\MigrationReports\OLDSQL01`. For a named instance, use any folder name. The server name is read from the report.
3. In SSMS, connect to the source server. Right-click the server and choose **Migrate SQL Server**.
4. Under **Migrate to higher version of SQL Server**, choose **Upgrade Assessment**.
5. Enter a name, choose the target version, choose the **Compatibility** assessment type, and select the databases.
6. Run it. When it finishes, click **Save report** on that last page, and save the `.json` file in the server's folder. The history list may not offer the save button later.
7. **Close SSMS before you assess the next server.** We have seen it keep the first server's connection and assess that one again.

Load all the reports:

```powershell
.\03-assessment\Import-AssessmentJson.ps1 -SqlInstance $Inventory -SearchRoot $Reports
```

It skips files that are already loaded, so run it again whenever you add reports. It warns when the folder name and the server in the report differ, which usually means the wrong server was assessed.

Make the list for the developers:

```powershell
.\03-assessment\Export-RemediationReport.ps1 -CentralServer $Inventory -Servers OLDSQL01, OLDSQL02 -OutputFolder C:\MigrationReports\Remediation
```

**Verify:** the import ends with `Failed=0  FolderMismatches=0`.

**Which findings are shown:** reports and the dashboard count the findings for the compatibility level the database has now, or 100 if it is lower. That is the level it will have after the restore on SQL Server 2025. Findings for higher levels are stored in `dbo.AssessmentFindings`.

**To see the format without a real server,** open `03-assessment\sample\assessment_sample.json`. It is made up.

## Step 4. Capture deprecated ad hoc SQL

The assessment looks at code stored in the databases. SQL sent by applications, reports and jobs is not there, so record it while it runs.

**This step changes the source server:** it adds one Extended Events session and writes files. Agree on it with whoever owns the server.

1. On the source server, create a folder such as `D:\XE` that the SQL Server service account can write to. Limit who can read it, because captured SQL can contain passwords and personal data.
2. Open `04-deprecated-sql\Start-DeprecationCapture.sql` on the source. Set `@Folder`, run it to preview, then set `@Execute = 1` and run it again.
   It uses at most 1 GB of disk (10 files of 100 MB) and starts again after a restart.
   On SQL Server 2005, use `Start-DeprecationTrace-2005.sql` instead.
3. Watch CPU for the first hour. Leave it running through at least one month-end.

**Verify:** the script ends with `is_running = 1`.

**Query what was captured.** Run `04-deprecated-sql\Get-DeprecatedUsage.sql` on the source at any time. It is read-only and returns:

| Result | Shows |
|---|---|
| 1. Counters | Uses of each deprecated feature since SQL Server started, from `sys.dm_os_performance_counters`. Works without a capture. |
| 2. Summary | Feature by database, application, host and login |
| 3. Statements | The SQL text, to give to the developers |

A quick look at the counters alone:

```sql
SELECT RTRIM(instance_name) AS deprecated_feature, cntr_value AS uses_since_start
FROM sys.dm_os_performance_counters
WHERE object_name LIKE '%:Deprecated Features%' AND cntr_value > 0
ORDER BY cntr_value DESC;
```

**Undo:** run `Stop-DeprecationCapture.sql` with `@Execute = 1`, then delete the files by hand.

**Limits**
- "Deprecated" means it still works on this version. Not every entry blocks the migration.
- These results stay on the source server. They are not loaded into the inventory or shown on the dashboard. Record what matters as a finding (see [Record a finding](#record-a-finding)).
- The SSMS assessment can also read a folder of Extended Events or trace files. We have not tested whether it accepts the files from this capture.

## Step 5. Build and run the dashboard

```powershell
.\05-dashboard\Publish-MigrationDashboard.ps1 -InventoryInstance $Inventory -OutputPath $Dashboard
Start-Process $Dashboard
```

This writes one HTML page. It only reads from SQL Server. Run it again to refresh the page.

**Verify:** the page opens, and "In scope" equals the number of servers you registered with `InScope` = 1. A part that could not be read is named in a notice on the page.

**Refresh it on a schedule** (preview, then add `-Execute`). Use a UNC path or local path, not a mapped drive:

```powershell
.\05-dashboard\Register-DashboardRefreshTask.ps1 -InventoryInstance $Inventory -OutputPath \\FILESERVER01\DBA\status.html `
    -Mode Static -IntervalMinutes 15 -RunAs CONTOSO\you -WhenLoggedOn -HiddenLauncher
```

**Edit from the page.** This opens an editable copy on your own machine at `http://localhost:8765`. The shared page stays read-only.

```powershell
.\05-dashboard\Start-MigrationEditor.ps1 -InventoryInstance $Inventory
```

### Record a finding

Findings that change what must be done at cutover go in the deviations log, which the dashboard shows:

```sql
INSERT SQLMigrationInventory.dbo.MigrationDeviations
      (DeviationKey, Area, InstanceID, DatabaseNames, Finding, Evidence, PlanAction, Status, FoundDate)
SELECT 'D01', 'Source settings', InstanceID, N'SalesDB', N'What you found', N'Where you saw it', N'What to do', 'Open', GETDATE()
FROM SQLMigrationInventory.dbo.Instances WHERE ServerName = N'OLDSQL01';
```

---

## Optional: build a new server

`06-build-server\kit` installs SQL Server 2022 or 2025 without internet access.

1. Copy the contents of `06-build-server\kit` to `C:\SQL_Offline_Install` on the **new** server.
2. Edit `SQLServerBuildConfig.psd1`: media share, drives, service accounts, `SysadminWindowsLogins`. Check the cumulative update named there, because newer ones come out regularly.
3. Put your own logins, jobs and settings in Part 3 of `Scripts\Custom-PostInstall.sql`.
4. Run these from an elevated PowerShell window on the new server:

```powershell
cd C:\SQL_Offline_Install
.\Expand-SQL-Media.ps1 -SqlVersion 2025
.\SQLServerOfflineInstall.ps1 -SqlVersion 2025
```

There is no preview. It prints a generated `sa` password at the end, so store it in your password vault, and clear the window and any transcript.

There are two post-install scripts:

| Script | Purpose |
|---|---|
| `Custom-PostInstall.sql` | Applies the settings from the config file, creates an empty `DBA` database, then runs **your own code**. An error stops the build. |
| `Verify-PostInstall.sql` | Read-only checks. **Verify:** no row says `FAIL`. Add checks for your own code at the marked place. |

`Build-SQL2025Server.ps1` wraps the kit, log shipping and the copy of logins, jobs and linked servers. Its header lists the files it needs beside it.

## Optional: log shipping

`07-log-shipping\LogShip-Install.sql` runs on the **new** server, in the `DBA` database (`CREATE DATABASE DBA;` if you did not use the build kit). It restores the source's existing backups on a schedule and never connects to the source.

It expects backups in the folder layout of the [Ola Hallengren maintenance solution](https://ola.hallengren.com), which is not included here. The header of the script has the commands to configure it. `LogShipConfigure` makes changes unless you pass `@Execute = 0`.

## Optional: cutover

| Script in `08-cutover` | Runs on | Use |
|---|---|---|
| `Export-ServerObjects.ps1` | Source, read-only | Script logins, jobs and linked servers for the new server. The output holds password hashes. |
| `Set-LinkedServerPasswords.ps1` | Your workstation | Fill in linked server passwords in that export |
| `Compare-LoginMigration.ps1` | Both, read-only | Check that logins arrived with the same SID |
| `Fix-LoginSidMismatch.sql` | New server | Repair a login with the wrong SID |
| `Test-MsdbReferences.sql` | See header | Find code that depends on msdb |
| `Shrink-OversizedLogs.sql` | Source, **changes it** | Shrink very large logs before the move |
| `Cutover-Source-Lock.sql` | Source, **changes it** | Block writes at cutover. Prints its own undo script. |
| `CopyDatabases.ps1` | Your workstation | Window to copy databases to a test server. **Changes the destination.** |
| `linked-servers\` | See headers | Stop a test server from writing to production through linked servers |

## What has been tested

| Part | Tested | Not tested |
|---|---|---|
| Steps 1, 2, 3 and 5 | In this packaged form, from Linux with PowerShell 7 against SQL Server 2017, 2022 and 2025 containers, with made-up data. dbatools was replaced by a small stand-in. | This packaged copy on Windows, with PowerShell 5.1 and the real dbatools module |
| Step 3, assessment in SSMS | The import, with a made-up report | The menus, which come from Microsoft's documentation and can change between versions |
| Step 4, 2008 and later | Start, report and stop on 2017, 2022 and 2025 | 2008 to 2016. The 2008 and 2008 R2 code path differs and has never run. |
| Step 4, 2005 trace | On 2017 | 2005 itself |
| Post-install scripts | On a 2025 container | Inside a full Windows install |
| Build scripts | Syntax only | Any install with this packaged copy |
| Log shipping | Installs on 2022 and 2025 | Restores with this packaged copy |
| Cutover | SQL scripts start on 2022 with default settings. PowerShell: syntax only. | Any real run of this packaged copy |

Report what you find by opening an issue. Leave out server names.
