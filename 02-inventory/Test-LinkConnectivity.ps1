<#
.SYNOPSIS
    The real linked-server connection test. Creates a temporary linked server on -FromInstance
    for each target, runs sp_testlinkedserver, records the result in
    SQLMigrationInventory.dbo.ConnectionTests, and drops the temporary link.

.DESCRIPTION
    Uses the same mechanism production will use (a linked server with the chosen OLE DB provider
    and provider string), so the result reflects the provider, encryption setting and SCHANNEL
    configuration of the FromInstance host.

    Typical runs:
      New -> old  (run against a new 2022/2025 build, targets = old servers):
        .\Test-LinkConnectivity.ps1 -CentralServer INVENTORY01 -FromInstance NEWSQL01 -Direction NewToOld
      Old -> new  (run against an old caller, target = a new build):
        .\Test-LinkConnectivity.ps1 -CentralServer INVENTORY01 -FromInstance OLDSQL01 -ToInstance NEWSQL01 `
            -Direction OldToNew -Provider SQLNCLI10

    RESULT CLASSES
      Pass                      - connected and authenticated.
      Handshake OK, auth failed - the provider and encryption negotiation completed, but login failed.
                                  Usually Kerberos double-hop (ANONYMOUS LOGON) when you run this from
                                  your jump box with self-mapping. This still answers the TLS/provider
                                  question; use -RemoteCredential (a SQL login) to get a full Pass.
      Fail - encryption/TLS     - SSL/TLS/certificate errors: the case this test exists to find.
      Fail - provider missing   - the provider isn't installed on FromInstance (Msg 7403).
      Fail - network/name       - name resolution, firewall, port, Browser.
      Fail - other              - read ErrorText.

    TLS 1.2 PROVEN only when the result is Pass or Handshake OK AND the FromInstance host has
    TLS 1.0 and 1.1 client explicitly disabled in SCHANNEL. Otherwise the session may have
    negotiated TLS 1.0, so a pass doesn't prove TLS 1.2.

.NOTES
    Needs sysadmin (or ALTER ANY LINKED SERVER + ALTER ANY LOGIN) on FromInstance.
    Temporary links are named ZZ_LINKTEST_<target> and are always dropped.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $FromInstance,
    [string[]] $ToInstance,                               # default: every server in dbo.Instances
    [string]   $LinkEdgesCsv,                             # optional: LinkEdges_*.csv from Get-LinkedServerMap.ps1 -
                                                          # adds every resolvable SQL link target (incl. servers outside the project)
    [ValidateSet('NewToOld','OldToNew','Other')] [string] $Direction = 'NewToOld',
    [string] $Provider       = 'MSOLEDBSQL19',            # MSOLEDBSQL (v18), MSOLEDBSQL19, SQLNCLI10, SQLNCLI11
    [string] $ProviderString = '',                        # use the exact string production links will use,
                                                          # e.g. 'Encrypt=Optional' or 'Encrypt=Mandatory;TrustServerCertificate=Yes'
    [pscredential] $RemoteCredential,                     # optional SQL login on the target(s) for a full Pass
    [string] $RemoteSqlUser,                              # alternative to -RemoteCredential: SQL login on the target(s)
    [string] $RemoteSqlPassword,                          # omit to be prompted (keeps the password out of command history)
    [Parameter(Mandatory)] [string] $CentralServer,       # hosts SQLMigrationInventory
    [string] $CentralDatabase = 'SQLMigrationInventory',
    [switch] $NoRecord,
    [int]    $Timeout = 30
)

# SQL-auth login for the test link's remote side (-RemoteSqlUser / -RemoteSqlPassword)
if ($RemoteSqlUser) {
    if ($RemoteCredential) { throw 'Use either -RemoteCredential or -RemoteSqlUser/-RemoteSqlPassword, not both.' }
    $secure = if ($RemoteSqlPassword) { ConvertTo-SecureString $RemoteSqlPassword -AsPlainText -Force }
              else { Read-Host "Password for SQL login '$RemoteSqlUser' on the target(s)" -AsSecureString }
    $RemoteCredential = New-Object System.Management.Automation.PSCredential ($RemoteSqlUser, $secure)
    Remove-Variable RemoteSqlPassword -ErrorAction SilentlyContinue
}

function Open-Conn([string]$inst, [string]$db = 'master') {
    $cs = "Data Source=$inst;Initial Catalog=$db;Integrated Security=SSPI;Connect Timeout=$Timeout;" +
          "Application Name=MigrationLinkTest;TrustServerCertificate=True"
    $c = New-Object System.Data.SqlClient.SqlConnection $cs
    $c.Open()
    return $c
}
function Invoke-Sql($conn, [string]$sql, [hashtable]$p = @{}) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.CommandTimeout = $Timeout + 60
    foreach ($k in $p.Keys) {
        $v = $p[$k]; if ($null -eq $v -or ($v -is [string] -and $v -eq '')) { $v = [DBNull]::Value }
        [void]$cmd.Parameters.AddWithValue($k, $v)
    }
    [void]$cmd.ExecuteNonQuery()
}
function Get-SqlErrorText($err) {
    $ex = $err.Exception
    while ($ex -and -not ($ex -is [System.Data.SqlClient.SqlException])) { $ex = $ex.InnerException }
    if ($ex) { return (($ex.Errors | ForEach-Object { "Msg $($_.Number): $($_.Message)" }) -join ' | ') }
    return $err.Exception.Message
}
function Get-ResultClass([string]$text) {
    if (-not $text)                                                      { return 'Pass' }
    if ($text -match 'Login failed|ANONYMOUS LOGON|Msg 18456|Msg 18452') { return 'Handshake OK, auth failed' }
    if ($text -match 'SSL|TLS|encrypt|certificate|SEC_E_|handshake|forcibly closed|0x80090')
                                                                         { return 'Fail - encryption/TLS' }
    if ($text -match 'Msg 7403|has not been registered')                 { return 'Fail - provider missing' }
    if ($text -match 'network-related|No such host|not found or was not accessible|timeout|Named Pipes|TCP Provider|Browser')
                                                                         { return 'Fail - network/name' }
    return 'Fail - other'
}

# ---------------------------------------------------------------- SCHANNEL proof check
# NewToOld: the NEW host is the client  -> TLS 1.0/1.1 CLIENT must be disabled on the FromInstance host.
# OldToNew: the NEW host is the server  -> TLS 1.0/1.1 SERVER must be disabled on the ToInstance host.
function Get-HostName([string]$inst) { (($inst -replace '^tcp:','') -split '[,\\]')[0] }
$legacyCache = @{}
function Test-LegacyDisabled([string]$computer, [string]$side) {
    $key = "$computer|$side"
    if ($legacyCache.ContainsKey($key)) { return $legacyCache[$key] }
    $r = $null
    try {
        $r = Invoke-Command -ComputerName $computer -ErrorAction Stop -ArgumentList $side -ScriptBlock {
            param($side)
            $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols'
            $off = $true
            foreach ($p in 'TLS 1.0','TLS 1.1') {
                $v = Get-ItemProperty (Join-Path $base "$p\$side") -ErrorAction SilentlyContinue
                if (-not $v -or $v.Enabled -ne 0) { $off = $false }
            }
            $off
        }
    } catch { Write-Warning "Could not read SCHANNEL on $computer ($($_.Exception.Message)); TLS 1.2 can't be marked proven." }
    $legacyCache[$key] = $r
    return $r
}

if ($Direction -eq 'OldToNew' -and -not $ToInstance) {
    throw 'OldToNew needs -ToInstance: the new build (or stand-in) whose TLS 1.0/1.1 SERVER protocols are disabled.'
}
$fromLegacyClientOff = $null
if ($Direction -ne 'OldToNew') {
    $fromLegacyClientOff = Test-LegacyDisabled (Get-HostName $FromInstance) 'Client'
    if ($fromLegacyClientOff -ne $true) {
        Write-Warning "$(Get-HostName $FromInstance) does not have TLS 1.0/1.1 CLIENT disabled. Passes prove provider/encryption compatibility, not TLS 1.2."
    }
}

# ---------------------------------------------------------------- targets
if (-not $ToInstance) {
    $c = Open-Conn $CentralServer $CentralDatabase
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandText = 'SELECT ServerName FROM dbo.Instances ORDER BY ServerName;'
        $r = $cmd.ExecuteReader(); $ToInstance = @(); while ($r.Read()) { $ToInstance += [string]$r[0] }; $r.Close()
    } finally { $c.Close() }
}
if ($LinkEdgesCsv) {
    $ToInstance += @(Import-Csv $LinkEdgesCsv |
        Where-Object { $_.TargetKind -eq 'SQL' -and $_.TargetClass -notin 'Loopback','Unresolved' } |
        ForEach-Object { if ($_.TargetInstanceName -and $_.TargetInstanceName -ne 'MSSQLSERVER') { "$($_.TargetHost)\$($_.TargetInstanceName)" } else { $_.TargetHost } })
}
$ToInstance = @($ToInstance | Where-Object { $_ -and $_ -ine $FromInstance } | Sort-Object -Unique)

# ---------------------------------------------------------------- run
$from = Open-Conn $FromInstance

# Provider pre-check: stop before creating 18 links if the provider isn't registered on FromInstance
$cmd = $from.CreateCommand(); $cmd.CommandText = 'EXEC master.dbo.sp_enum_oledb_providers;'
$rdr = $cmd.ExecuteReader(); $providers = @(); while ($rdr.Read()) { $providers += [string]$rdr[0] }; $rdr.Close()
if ($Provider -notin $providers) {
    $from.Close()
    $sqlish = $providers | Where-Object { $_ -match 'SQL' }
    throw "Provider '$Provider' is not registered on $FromInstance. SQL-related providers there: $($sqlish -join ', '). Re-run with -Provider <one of these> or install the OLE DB driver."
}
$results = foreach ($t in $ToInstance) {
    $link = 'ZZ_LINKTEST_' + ($t -replace '[^A-Za-z0-9]', '_')
    $errText = $null
    try {
        Invoke-Sql $from @"
IF EXISTS (SELECT 1 FROM sys.servers WHERE name = @n) EXEC sp_dropserver @server = @n, @droplogins = 'droplogins';
EXEC sp_addlinkedserver @server = @n, @srvproduct = N'', @provider = @p, @datasrc = @d, @provstr = @ps;
"@ @{ '@n' = $link; '@p' = $Provider; '@d' = $t; '@ps' = $ProviderString }

        if ($RemoteCredential) {
            Invoke-Sql $from "EXEC sp_addlinkedsrvlogin @rmtsrvname = @n, @useself = 'FALSE', @locallogin = NULL, @rmtuser = @u, @rmtpassword = @pw;" `
                @{ '@n' = $link; '@u' = $RemoteCredential.UserName; '@pw' = $RemoteCredential.GetNetworkCredential().Password }
        }
        try   { Invoke-Sql $from 'EXEC sp_testlinkedserver @servername = @n;' @{ '@n' = $link } }
        catch { $errText = Get-SqlErrorText $_ }
    } catch {
        $errText = 'Setup failed: ' + (Get-SqlErrorText $_)
    } finally {
        try { Invoke-Sql $from "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = @n) EXEC sp_dropserver @server = @n, @droplogins = 'droplogins';" @{ '@n' = $link } }
        catch { Write-Warning "Could not drop $link on $FromInstance - drop it manually." }
    }

    $class  = if ($errText -like 'Setup failed:*' -and $errText -notmatch 'Msg 7403') { 'Fail - other' } else { Get-ResultClass $errText }

    $toLegacyServerOff = $null
    if ($Direction -eq 'OldToNew') {
        $toLegacyServerOff = Test-LegacyDisabled (Get-HostName $t) 'Server'
        if ($toLegacyServerOff -ne $true) {
            Write-Warning "$(Get-HostName $t) does not have TLS 1.0/1.1 SERVER disabled. A pass to it does not prove TLS 1.2."
        }
        $proofOk = ($toLegacyServerOff -eq $true)
    } else {
        $proofOk = ($fromLegacyClientOff -eq $true)
    }
    $proven = ($class -in 'Pass','Handshake OK, auth failed') -and $proofOk

    # Handshake / authentication flags (NULL when the outcome doesn't tell us)
    $hs = $null; $authOk = $null; $authFail = $null
    switch ($class) {
        'Pass'                      { $hs = $true;  $authOk = $true;  $authFail = $false }
        'Handshake OK, auth failed' { $hs = $true;  $authOk = $false; $authFail = $true }
        'Fail - encryption/TLS'     { $hs = $false }
    }

    [pscustomobject]@{ FromInstance = $FromInstance; ToInstance = $t; Direction = $Direction; Provider = $Provider
                       ProviderString = $ProviderString; Result = $class; Tls12Proven = $proven
                       FromLegacyClientOff = $fromLegacyClientOff; ToLegacyServerOff = $toLegacyServerOff
                       HandshakeSucceeded = $hs; AuthenticationSucceeded = $authOk; AuthenticationFailed = $authFail
                       ErrorText = $errText }
}
$from.Close()
$results = @($results)

# ---------------------------------------------------------------- record
if (-not $NoRecord -and $results.Count) {
    $c = Open-Conn $CentralServer $CentralDatabase
    try {
        foreach ($r in $results) {
            Invoke-Sql $c @"
INSERT dbo.ConnectionTests (FromInstance, FromInstanceID, ToInstance, ToInstanceID, Direction, Provider, ProviderString,
                            Result, Tls12Proven, FromHostLegacyTlsClientDisabled, ToHostLegacyTlsServerDisabled,
                            HandshakeSucceeded, AuthenticationSucceeded, AuthenticationFailed, ErrorText)
VALUES (@f, (SELECT InstanceID FROM dbo.Instances WHERE ServerName = @f), @t,
        (SELECT InstanceID FROM dbo.Instances WHERE ServerName = @t), @dir, @p, @ps, @res, @tp, @ld, @sd,
        @hs, @ao, @af, @err);
"@ @{ '@f' = $r.FromInstance; '@t' = $r.ToInstance; '@dir' = $r.Direction; '@p' = $r.Provider
      '@ps' = $r.ProviderString; '@res' = $r.Result; '@tp' = [bool]$r.Tls12Proven
      '@ld' = $(if ($null -eq $r.FromLegacyClientOff) { $null } else { [bool]$r.FromLegacyClientOff })
      '@sd' = $(if ($null -eq $r.ToLegacyServerOff)   { $null } else { [bool]$r.ToLegacyServerOff })
      '@hs' = $(if ($null -eq $r.HandshakeSucceeded)      { $null } else { [bool]$r.HandshakeSucceeded })
      '@ao' = $(if ($null -eq $r.AuthenticationSucceeded) { $null } else { [bool]$r.AuthenticationSucceeded })
      '@af' = $(if ($null -eq $r.AuthenticationFailed)    { $null } else { [bool]$r.AuthenticationFailed })
      '@err' = $r.ErrorText }
        }
    } finally { $c.Close() }
}

$results | Sort-Object Result, ToInstance | Format-Table ToInstance, Result, Tls12Proven, ErrorText -AutoSize -Wrap
