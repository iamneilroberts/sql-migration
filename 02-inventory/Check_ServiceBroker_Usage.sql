/* =====================================================================
   Service Broker usage check - run ON EACH SOURCE SERVER (SQL 2005+)
   is_broker_enabled is on by default in many databases and proves
   nothing. This looks for actual use:
     UserQueues          queues created by an application
     NotificationQueues  SqlDependency / query notification queues
                         (only exist while the client app is connected)
     UserServices        Broker services other than Microsoft's built-ins
     EventNotifications  event notifications (database or server level)
     TransmissionQueue   messages waiting to be sent
     BrokerEndpoints     Service Broker endpoints (server level)
   master, model, tempdb and msdb are skipped (msdb uses Broker for
   Database Mail, which Copy-DbaDbMail handles).
   Returns only rows that show use, so no rows = Broker not used.

   Run against all servers from PowerShell:
     $Servers = Invoke-DbaQuery -SqlInstance INVENTORY01 -Database SQLMigrationInventory `
                -Query "SELECT ServerName FROM dbo.Instances WHERE InScope = 1" |
                Select-Object -ExpandProperty ServerName
     Invoke-DbaQuery -SqlInstance $Servers -File .\Check_ServiceBroker_Usage.sql |
         Export-Csv .\BrokerUsage.csv -NoTypeInformation
   ===================================================================== */
SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#b') IS NOT NULL DROP TABLE #b;
CREATE TABLE #b (
    ServerName          sysname,
    DatabaseName        sysname,
    BrokerEnabled       bit,
    UserQueues          int,
    NotificationQueues  int,
    UserServices        int,
    EventNotifications  int,
    TransmissionQueue   int,
    BrokerEndpoints     int
);

EXEC sp_MSforeachdb N'
IF DATABASEPROPERTYEX(''?'', ''Status'') = ''ONLINE''
   AND ''?'' NOT IN (''master'', ''model'', ''tempdb'', ''msdb'')
BEGIN
    USE [?];
    INSERT #b
    SELECT @@SERVERNAME,
           DB_NAME(),
           (SELECT is_broker_enabled FROM sys.databases WHERE database_id = DB_ID()),
           (SELECT COUNT(*) FROM sys.service_queues
             WHERE is_ms_shipped = 0 AND name NOT LIKE ''SqlQueryNotificationService-%''),
           (SELECT COUNT(*) FROM sys.service_queues
             WHERE name LIKE ''SqlQueryNotificationService-%''),
           (SELECT COUNT(*) FROM sys.services
             WHERE name NOT LIKE ''http://schemas.microsoft.com/SQL/%''),
           (SELECT COUNT(*) FROM sys.event_notifications),
           (SELECT COUNT(*) FROM sys.transmission_queue),
           0;
END';

INSERT #b
SELECT @@SERVERNAME, N'(server)', NULL, 0, 0, 0,
       (SELECT COUNT(*) FROM sys.server_event_notifications),
       0,
       (SELECT COUNT(*) FROM sys.service_broker_endpoints);

SELECT *
FROM #b
WHERE UserQueues > 0 OR NotificationQueues > 0 OR UserServices > 0
   OR EventNotifications > 0 OR TransmissionQueue > 0 OR BrokerEndpoints > 0
ORDER BY DatabaseName;
