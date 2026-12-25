<#
.SYNOPSIS
    Builds a cross-server linked-server map, including servers outside the Migration CMS group.

.DESCRIPTION
    1. Builds the list of instances to scan: the Migration group, plus (optionally) every server
       registered on the CMS, servers found through AD discovery, and any instances you name.
    2. Reads sys.servers on each one (works on SQL 2005+).
    3. Resolves each SQL-type link's data source to an IP address (DNS, handling CNAMEs) and
       matches it to a scanned instance by IP + instance name.
    4. Classifies each link target:
         Migration group | Other scanned instance | SQL - not scanned | Unresolved | Loopback | Non-SQL
    5. Optionally looks up client aliases (registry ConnectTo) on callers whose targets are unresolved.
    6. Writes CSVs and prints: links to and from -FocusServer (if given), targets outside the
       Migration group, and a hub ranking.

.NOTES
    Read-only: it only reads sys.servers, DNS and (with -CheckClientAliases) the caller's registry.
    -CheckClientAliases needs WinRM (Invoke-Command) to the caller hosts.
    -DiscoverDomain uses Find-DbaInstance -DiscoveryType Domain (AD SPN lookup); it only finds
    instances that have SPNs registered, so it is not a complete inventory.
#>
[CmdletBinding()]
param(
    # Where the project's server list comes from:
    #   Inventory = SQLMigrationInventory.dbo.Instances (InScope=1 = "Migration group"; other rows are still scanned)
    #   CMS       = a group on the Central Management Server
    #   Local     = an SSMS "Local Server Groups" group on this machine
    [ValidateSet('Inventory','CMS','Local')]
    [string]  $ServerSource     = 'Inventory',
    [Parameter(Mandatory)]
    [string]  $CmsServer,                                # the inventory server (or the CMS, for -ServerSource CMS)
    [string]  $CentralDatabase  = 'SQLMigrationInventory',
    [string]  $MigrationGroup   = 'Migration',
    [string[]]$ExtraInstances   = @(),
    [switch]  $IncludeAllRegisteredServers,
    [switch]  $DiscoverDomain,
    [switch]  $CheckClientAliases,
    [string]  $FocusServer,                              # optional: also list links to and from this server
    [string]  $OutputFolder     = (Join-Path (Get-Location) 'LinkMap'),
    [switch]  $RecordToInventory,                        # also load the edges into dbo.LinkedServerEdges (one snapshot per run)
    [int]     $QueryTimeout     = 60
)

Import-Module dbatools -ErrorAction Stop
# Old servers (SQL 2005/2008) cannot negotiate modern encryption; this script reads metadata only.
Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true  | Out-Null
Set-DbatoolsConfig -FullName sql.connection.encrypt   -Value $false | Out-Null

if (-not (Test-Path $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder | Out-Null }
$stamp = Get-Date -Format 'yyyyMMdd_HHmm'

# ---------------------------------------------------------------- helpers
function Get-HostPart([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    $h = $s.Trim() -replace '^(tcp|np|lpc|admin):', ''
    $h = ($h -split '[,\\]')[0].Trim()
    if ($h -in '.', '(local)', 'localhost', '127.0.0.1') { return '.' }
    return $h
}
function Get-InstancePart([string]$s) {
    if ($s -match '\\([^,\\]+)') { return $Matches[1].Trim().ToUpper() }
    return 'MSSQLSERVER'
}
$dnsCache = @{}
function Resolve-HostIp([string]$h) {
    if (-not $h -or $h -eq '.') { return @() }
    if ($dnsCache.ContainsKey($h)) { return $dnsCache[$h] }
    if ($h -match '^\d{1,3}(\.\d{1,3}){3}$') { $r = @($h) }
    else {
        try   { $r = @(Resolve-DnsName -Name $h -Type A -ErrorAction Stop |
                       Where-Object { $_.Type -eq 'A' } | Select-Object -ExpandProperty IPAddress -Unique) }
        catch { $r = @() }
    }
    $dnsCache[$h] = $r
    return $r
}

# ---------------------------------------------------------------- 1. instances to scan
$scan = [System.Collections.Generic.List[string]]::new()
switch ($ServerSource) {
    'Inventory' {
        $inv = @(Invoke-DbaQuery -SqlInstance $CmsServer -Database $CentralDatabase -EnableException -Query `
                 'SELECT ServerName, CAST(ISNULL(InScope,1) AS int) AS InScope FROM dbo.Instances;')
        $migration = @($inv | Where-Object { $_.InScope -eq 1 } | ForEach-Object { [string]$_.ServerName })
        $inv | ForEach-Object { $scan.Add([string]$_.ServerName) }   # out-of-scope rows are scanned too
    }
    'CMS'   { $migration = @(Get-DbaRegServer -SqlInstance $CmsServer -Group $MigrationGroup | Select-Object -ExpandProperty ServerName) }
    'Local' { $migration = @(Get-DbaRegServer -Group $MigrationGroup | Select-Object -ExpandProperty ServerName) }
}
if (-not $migration) {
    throw "No project servers found (source: $ServerSource). For CMS/Local, check the group path, e.g. 'Production\Migration'."
}
$migration | ForEach-Object { $scan.Add($_) }
if ($IncludeAllRegisteredServers) {
    Get-DbaRegServer -SqlInstance $CmsServer | ForEach-Object { $scan.Add($_.ServerName) }
}
if ($DiscoverDomain) {
    Write-Host 'Discovering instances from AD SPNs (can take a few minutes)...'
    try {
        Find-DbaInstance -DiscoveryType Domain -ErrorAction Stop |
            ForEach-Object { if ($_.SqlInstance) { $scan.Add([string]$_.SqlInstance) } }
    } catch { Write-Warning "Domain discovery failed: $($_.Exception.Message)" }
}
$ExtraInstances | ForEach-Object { $scan.Add($_) }
$scan = @($scan | Where-Object { $_ } | Sort-Object -Unique)
$migrationSet = @($migration | ForEach-Object { $_.ToUpper() })
Write-Host ("Scanning {0} instances ({1} in '{2}')." -f $scan.Count, $migration.Count, $MigrationGroup)

# ---------------------------------------------------------------- 2. map IP|instance -> scanned instance
$ipMap = @{}
foreach ($i in $scan) {
    $inst = Get-InstancePart $i
    foreach ($ip in (Resolve-HostIp (Get-HostPart $i))) { $ipMap["$ip|$inst"] = $i }
}

# ---------------------------------------------------------------- 3. read sys.servers everywhere
$linkQuery = @"
SELECT  @@SERVERNAME                                         AS CallerServerName,
        CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS CallerVersion,
        s.name, s.product, s.provider, s.data_source, s.provider_string, s.catalog,
        s.is_rpc_out_enabled, s.is_data_access_enabled, s.modify_date
FROM    sys.servers AS s
WHERE   s.server_id <> 0;
"@
$status = [System.Collections.Generic.List[object]]::new()
$raw    = [System.Collections.Generic.List[object]]::new()

foreach ($i in $scan) {
    try {
        $rows = @(Invoke-DbaQuery -SqlInstance $i -Query $linkQuery -QueryTimeout $QueryTimeout -EnableException)
        foreach ($r in $rows) { $raw.Add([pscustomobject]@{ ScannedAs = $i; Row = $r }) }
        $status.Add([pscustomobject]@{ Instance = $i; InMigrationGroup = ($i.ToUpper() -in $migrationSet)
                                       Status = 'OK'; Links = $rows.Count; Error = $null })
    } catch {
        $status.Add([pscustomobject]@{ Instance = $i; InMigrationGroup = ($i.ToUpper() -in $migrationSet)
                                       Status = 'FAILED'; Links = $null; Error = $_.Exception.Message })
        Write-Warning "$i : $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------- 4. classify each link
$edges = foreach ($x in $raw) {
    $r          = $x.Row
    $caller     = $x.ScannedAs
    $callerIps  = Resolve-HostIp (Get-HostPart $caller)
    $provider   = [string]$r.provider
    $product    = [string]$r.product
    $ds         = [string]$r.data_source
    if ([string]::IsNullOrWhiteSpace($ds)) { $ds = [string]$r.name }   # product 'SQL Server' links keep the target in the name

    $kind = switch -Regex ($provider) {
        '^(SQLNCLI|SQLOLEDB|MSOLEDBSQL)' { 'SQL'; break }
        'OraOLEDB|MSDAORA'               { 'Oracle'; break }
        'Jet|ACE'                        { 'File (Jet/ACE)'; break }
        'MSDASQL'                        { 'ODBC DSN'; break }
        default                          { if ($product -eq 'SQL Server') { 'SQL' } else { 'Other' } }
    }

    $tHost = $null; $tInst = $null; $tIps = @(); $match = $null; $class = 'Non-SQL'
    if ($kind -eq 'SQL') {
        $tHost = Get-HostPart $ds
        $tInst = Get-InstancePart $ds
        if ($tHost -eq '.' -or $ds -ieq [string]$r.CallerServerName) {
            $class = 'Loopback'
        } else {
            $tIps = Resolve-HostIp $tHost
            if (-not $tIps) { $class = 'Unresolved' }
            elseif (@($tIps | Where-Object { $_ -in $callerIps }).Count -and $tInst -eq (Get-InstancePart $caller)) {
                $class = 'Loopback'
            } else {
                foreach ($ip in $tIps) { if ($ipMap.ContainsKey("$ip|$tInst")) { $match = $ipMap["$ip|$tInst"]; break } }
                $class = if (-not $match) { 'SQL - not scanned' }
                         elseif ($match.ToUpper() -in $migrationSet) { 'Migration group' }
                         else { 'Other scanned instance' }
            }
        }
    }

    [pscustomobject]@{
        Caller                = $caller
        CallerServerName      = $r.CallerServerName
        CallerVersion         = $r.CallerVersion
        CallerInMigration     = ($caller.ToUpper() -in $migrationSet)
        LinkName              = $r.name
        Provider              = $provider
        Product               = $product
        DataSource            = $r.data_source
        ProviderString        = $r.provider_string
        TargetKind            = $kind
        TargetHost            = $tHost
        TargetInstanceName    = $tInst
        TargetIP              = ($tIps -join ',')
        TargetMatchedInstance = $match
        TargetClass           = $class
        ViaClientAlias        = $null
        RpcOut                = $r.is_rpc_out_enabled
        DataAccess            = $r.is_data_access_enabled
        Modified              = $r.modify_date
    }
}
$edges = @($edges)

# ---------------------------------------------------------------- 5. optional: client aliases for unresolved targets
if ($CheckClientAliases) {
    $unresolved = @($edges | Where-Object TargetClass -eq 'Unresolved')
    foreach ($callerHost in ($unresolved | ForEach-Object { Get-HostPart $_.Caller } | Sort-Object -Unique)) {
        try {
            $aliases = Invoke-Command -ComputerName $callerHost -ErrorAction Stop -ScriptBlock {
                foreach ($k in 'HKLM:\SOFTWARE\Microsoft\MSSQLServer\Client\ConnectTo',
                               'HKLM:\SOFTWARE\Wow6432Node\Microsoft\MSSQLServer\Client\ConnectTo') {
                    $p = Get-ItemProperty $k -ErrorAction SilentlyContinue
                    if ($p) { $p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } |
                              ForEach-Object { [pscustomobject]@{ Alias = $_.Name; Value = [string]$_.Value } } }
                }
            }
        } catch { Write-Warning "Alias check failed on $callerHost : $($_.Exception.Message)"; continue }

        foreach ($e in ($unresolved | Where-Object { (Get-HostPart $_.Caller) -eq $callerHost })) {
            $a = $aliases | Where-Object { $_.Alias -ieq $e.TargetHost -or $_.Alias -ieq $e.DataSource } | Select-Object -First 1
            if (-not $a) { continue }
            # Value format: DBMSSOCN,server[\instance],port   (DBNMPNTW = named pipes)
            $real  = ($a.Value -split ',')[1]
            $tInst = Get-InstancePart $real
            $tIps  = Resolve-HostIp (Get-HostPart $real)
            $match = $null
            foreach ($ip in $tIps) { if ($ipMap.ContainsKey("$ip|$tInst")) { $match = $ipMap["$ip|$tInst"]; break } }
            $e.ViaClientAlias        = "$($a.Alias) -> $($a.Value)"
            $e.TargetInstanceName    = $tInst
            $e.TargetIP              = ($tIps -join ',')
            $e.TargetMatchedInstance = $match
            $e.TargetClass = if (-not $tIps) { 'Unresolved' }
                             elseif (-not $match) { 'SQL - not scanned' }
                             elseif ($match.ToUpper() -in $migrationSet) { 'Migration group' }
                             else { 'Other scanned instance' }
        }
    }
}

# ---------------------------------------------------------------- 6. output
$edgeFile   = Join-Path $OutputFolder "LinkEdges_$stamp.csv"
$statusFile = Join-Path $OutputFolder "LinkScanStatus_$stamp.csv"
$edges  | Export-Csv $edgeFile   -NoTypeInformation
$status | Export-Csv $statusFile -NoTypeInformation

Write-Host "`n=== Scan status ===" -ForegroundColor Cyan
$status | Group-Object Status | Format-Table Name, Count -AutoSize
$status | Where-Object Status -eq 'FAILED' | Format-Table Instance, InMigrationGroup, Error -AutoSize -Wrap

Write-Host "=== Links by target class ===" -ForegroundColor Cyan
$edges | Group-Object TargetClass | Sort-Object Count -Descending | Format-Table Name, Count -AutoSize

# Links to the focus server (by IP + instance, so CNAMEs and IP-based links are caught)
if ($FocusServer) {
$focusIps  = Resolve-HostIp (Get-HostPart $FocusServer)
$focusInst = Get-InstancePart $FocusServer
Write-Host "=== Links TO $FocusServer ($($focusIps -join ', ')) ===" -ForegroundColor Cyan
$edges | Where-Object { $_.TargetKind -eq 'SQL' -and $_.TargetInstanceName -eq $focusInst -and
                        @(($_.TargetIP -split ',') | Where-Object { $_ -and $_ -in $focusIps }).Count } |
    Format-Table Caller, CallerInMigration, LinkName, Provider, DataSource, ViaClientAlias, RpcOut -AutoSize
Write-Host "=== Links FROM $FocusServer ===" -ForegroundColor Cyan
$edges | Where-Object { @((Resolve-HostIp (Get-HostPart $_.Caller)) | Where-Object { $_ -in $focusIps }).Count -and
                        (Get-InstancePart $_.Caller) -eq $focusInst } |
    Format-Table LinkName, Provider, DataSource, TargetClass, TargetMatchedInstance -AutoSize
}

Write-Host "=== Migration-group callers whose SQL targets are OUTSIDE the group ===" -ForegroundColor Cyan
$edges | Where-Object { $_.CallerInMigration -and $_.TargetKind -eq 'SQL' -and
                        $_.TargetClass -in 'Other scanned instance','SQL - not scanned','Unresolved' } |
    Sort-Object Caller, LinkName |
    Format-Table Caller, LinkName, DataSource, TargetClass, TargetMatchedInstance, ViaClientAlias -AutoSize

Write-Host "=== Callers OUTSIDE the group that link INTO it ===" -ForegroundColor Cyan
$edges | Where-Object { -not $_.CallerInMigration -and $_.TargetClass -eq 'Migration group' } |
    Sort-Object TargetMatchedInstance, Caller |
    Format-Table TargetMatchedInstance, Caller, LinkName, Provider, DataSource -AutoSize

Write-Host "=== Hub ranking (distinct callers per SQL target) ===" -ForegroundColor Cyan
$edges | Where-Object { $_.TargetMatchedInstance -and $_.TargetClass -ne 'Loopback' } |
    Group-Object TargetMatchedInstance |
    ForEach-Object { [pscustomobject]@{
        Target          = $_.Name
        InMigration     = ($_.Name.ToUpper() -in $migrationSet)
        DistinctCallers = @($_.Group.Caller | Sort-Object -Unique).Count
        Links           = $_.Count
        Callers         = (@($_.Group.Caller | Sort-Object -Unique) -join ', ') } } |
    Sort-Object DistinctCallers -Descending | Format-Table -AutoSize -Wrap

if ($RecordToInventory -and $edges.Count) {
    $scanTime = Get-Date
    $cn = New-Object System.Data.SqlClient.SqlConnection ("Data Source=$CmsServer;Initial Catalog=$CentralDatabase;" +
          "Integrated Security=SSPI;TrustServerCertificate=True;Application Name=LinkedServerMap")
    $cn.Open()
    $tx = $cn.BeginTransaction()
    try {
        foreach ($e in $edges) {
            $cmd = $cn.CreateCommand(); $cmd.Transaction = $tx
            $cmd.CommandText = @"
INSERT dbo.LinkedServerEdges (ScanTime, Caller, CallerServerName, CallerVersion, CallerInMigration, LinkName, Provider, Product,
    DataSource, ProviderString, TargetKind, TargetHost, TargetInstanceName, TargetIP, TargetMatchedInstance, TargetClass,
    ViaClientAlias, RpcOut, DataAccess, Modified)
VALUES (@st, @c, @csn, @cv, @cim, @ln, @p, @pr, @ds, @ps, @tk, @th, @ti, @tip, @tm, @tc, @via, @rpc, @da, @mod);
"@
            $vals = [ordered]@{ '@st'=$scanTime; '@c'=$e.Caller; '@csn'=$e.CallerServerName; '@cv'=$e.CallerVersion
                '@cim'=[bool]$e.CallerInMigration; '@ln'=$e.LinkName; '@p'=$e.Provider; '@pr'=$e.Product; '@ds'=$e.DataSource
                '@ps'=$e.ProviderString; '@tk'=$e.TargetKind; '@th'=$e.TargetHost; '@ti'=$e.TargetInstanceName; '@tip'=$e.TargetIP
                '@tm'=$e.TargetMatchedInstance; '@tc'=$e.TargetClass; '@via'=$e.ViaClientAlias; '@rpc'=$e.RpcOut
                '@da'=$e.DataAccess; '@mod'=$e.Modified }
            foreach ($k in $vals.Keys) {
                $v = $vals[$k]
                if ($null -eq $v -or $v -is [DBNull] -or ($v -is [string] -and $v -eq '')) { $v = [DBNull]::Value }
                [void]$cmd.Parameters.AddWithValue($k, $v)
            }
            [void]$cmd.ExecuteNonQuery()
        }
        $tx.Commit()
        Write-Host "Recorded $($edges.Count) edges in $CentralDatabase.dbo.LinkedServerEdges (ScanTime $scanTime)."
    } catch { $tx.Rollback(); Write-Warning "Recording failed, rolled back: $($_.Exception.Message)" }
    finally { $cn.Close() }
}

Write-Host "Edges : $edgeFile"
Write-Host "Status: $statusFile"
