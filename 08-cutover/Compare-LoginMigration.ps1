<#
.SYNOPSIS
  Compare-LoginMigration.ps1
  Servers:     SOURCE (e.g. OLDSQL01) - PRODUCTION, READ-ONLY
               TARGET (e.g. NEWSQL01)    - UAT, READ-ONLY
  Runs from:   an admin workstation, with a Windows login that can read both servers.
  Changes:     nothing on either server. Writes a CSV only if -OutputPath is given.

.DESCRIPTION
  Checks that the logins copied with sp_help_revlogin (or the Export-ServerObjects file)
  match the source. For every login on the source (SQL logins, Windows logins and groups;
  not sa (principal_id 1, renamed or not), ##...##, NT SERVICE, NT AUTHORITY or BUILTIN) it compares, on the target:
    - exists, and has the same SID           (database users map to it only if the SID matches)
    - SQL logins: same password hash          (same bytes = the password copied unchanged)
    - CHECK_POLICY, CHECK_EXPIRATION, disabled, default database
    - fixed server role membership
  Then, in each ONLINE user database on the target, lists users whose SID matches no
  login (orphans). Users already orphaned on the source (-KnownOrphans) are reported as
  "Known", not as failures.

  It reads each server separately; no linked server is used.

.PARAMETER SourceInstance / TargetInstance
  Server names.

.PARAMETER KnownOrphans
  'Database|User' pairs already orphaned on the source. Default: none.

.EXAMPLE
  .\Compare-LoginMigration.ps1 -SourceInstance OLDSQL01 -TargetInstance NEWSQL01
  .\Compare-LoginMigration.ps1 -SourceInstance OLDSQL01 -TargetInstance NEWSQL01 -OutputPath C:\temp\login-compare.csv

.NOTES
  VERIFY (the copy passes when)
    - No row has Result MISSING, SID DIFFERS or PASSWORD DIFFERS.
    - DEFAULT DB LATER rows are expected: the database is not online on the target yet, and the
      server objects file sets the default database at cutover. DEFAULT DB DIFFERS (database is
      online) needs fixing.
    - LOCAL ACCOUNT rows are machine accounts of the old server; they cannot move and are expected.
    - The orphan list holds only "Known" rows. A database still RESTORING is not checked:
      recover it in a rehearsal (LogShipCutover @Rehearsal = 1), run this again, then RESET it.
  ROLLBACK
    Nothing to roll back: the script reads only. Delete the CSV if not wanted.
  TESTED
    SQL Server 2022 containers, and one real server pair. Test on your own versions first.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SourceInstance,
    [Parameter(Mandatory)][string] $TargetInstance,
    [string[]] $KnownOrphans = @(),                         # e.g. 'SalesDB|olduser'
    [string]   $OutputPath,
    [switch]   $ShowAll,                                            # also list DEFAULT DB LATER rows
    [System.Management.Automation.PSCredential] $SqlCredential   # optional SQL login (tests only)
)
$ErrorActionPreference = 'Stop'

function Invoke-Query {
    param([string]$Instance, [string]$Query, [string]$Database = 'master')
    $cs = "Server=$Instance;Database=$Database;Application Name=Compare-LoginMigration;Connect Timeout=15"
    if ($SqlCredential) { $cs += ";User ID=$($SqlCredential.UserName);Password=$($SqlCredential.GetNetworkCredential().Password)" }
    else { $cs += ';Integrated Security=SSPI' }
    $cn = New-Object System.Data.SqlClient.SqlConnection $cs
    try {
        $cn.Open()
        $cmd = $cn.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 120
        $t = New-Object System.Data.DataTable
        [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($t)
        return ,$t
    } finally { $cn.Dispose() }
}

function ConvertTo-Hex { param($Bytes) if ($Bytes -is [byte[]]) { return '0x' + [BitConverter]::ToString($Bytes).Replace('-', '') } return '' }

# Works on 2008 R2 and later: no STRING_AGG, CONCAT or IIF.
$loginQuery = @'
SET NOCOUNT ON;
SELECT p.name, p.type, p.sid, p.is_disabled, p.default_database_name,
       l.password_hash, l.is_policy_checked, l.is_expiration_checked,
       ISNULL(STUFF((SELECT N',' + r.name
                     FROM sys.server_role_members AS rm
                     JOIN sys.server_principals AS r ON r.principal_id = rm.role_principal_id
                     WHERE rm.member_principal_id = p.principal_id AND r.name NOT LIKE N'##%'
                     ORDER BY r.name FOR XML PATH('')), 1, 1, N''), N'') AS roles,
       CAST(SERVERPROPERTY('MachineName') AS nvarchar(128)) AS machine
FROM sys.server_principals AS p
LEFT JOIN sys.sql_logins AS l ON l.principal_id = p.principal_id
WHERE p.type IN ('S', 'U', 'G')
  AND p.principal_id > 1                    -- not sa, even when renamed
  AND p.name NOT LIKE N'##%'
  AND p.name NOT LIKE N'NT SERVICE\%' AND p.name NOT LIKE N'NT AUTHORITY\%' AND p.name NOT LIKE N'BUILTIN\%';
'@

Write-Host "Reading logins from $SourceInstance (read-only)..."
$src = Invoke-Query $SourceInstance $loginQuery
Write-Host "Reading logins from $TargetInstance (read-only)..."
$tgt = Invoke-Query $TargetInstance $loginQuery
$tgtDbs = @((Invoke-Query $TargetInstance "SELECT name FROM sys.databases WHERE state_desc = N'ONLINE'").Rows | ForEach-Object { $_.name })

$tgtByName = @{}; foreach ($r in $tgt.Rows) { $tgtByName[$r.name.ToUpperInvariant()] = $r }
$srcMachine = if ($src.Rows.Count) { [string]$src.Rows[0].machine } else { '' }

$results = New-Object System.Collections.Generic.List[object]
function Add-Result { param($Login, $Type, $Result, $Detail) $results.Add([pscustomobject]@{ Login = $Login; Type = $Type; Result = $Result; Detail = $Detail }) }

foreach ($s in $src.Rows) {
    $type = switch ($s.type) { 'S' { 'SQL login' } 'U' { 'Windows login' } 'G' { 'Windows group' } }
    if ($srcMachine -and $s.name -like "$srcMachine\*") {
        Add-Result $s.name $type 'LOCAL ACCOUNT' "Local to $srcMachine; cannot exist on the new server. Expected."; continue
    }
    $t = $tgtByName[$s.name.ToUpperInvariant()]
    if (-not $t) { Add-Result $s.name $type 'MISSING' 'Not on the target.'; continue }

    $problems = @()
    if ((ConvertTo-Hex $s.sid) -ne (ConvertTo-Hex $t.sid)) { $problems += ,@('SID DIFFERS', "source $(ConvertTo-Hex $s.sid), target $(ConvertTo-Hex $t.sid)") }
    if ($s.type -eq 'S') {
        $sh = ConvertTo-Hex $s.password_hash; $th = ConvertTo-Hex $t.password_hash
        if ($sh -ne $th) {
            if ($sh.StartsWith('0x0100') -and $th.StartsWith('0x0200')) {
                $problems += ,@('PASSWORD REHASHED', 'Source hash is SHA-1 (0x0100), target is SHA-512 (0x0200). Expected only if this login has already signed in on the target; prove it by signing in.')
            } else { $problems += ,@('PASSWORD DIFFERS', 'Hashes differ: the password on the target is not the source password.') }
        }
        if ([bool]$s.is_policy_checked -ne [bool]$t.is_policy_checked) { $problems += ,@('POLICY DIFFERS', "CHECK_POLICY source $($s.is_policy_checked), target $($t.is_policy_checked)") }
        if ([bool]$s.is_expiration_checked -ne [bool]$t.is_expiration_checked) { $problems += ,@('POLICY DIFFERS', "CHECK_EXPIRATION source $($s.is_expiration_checked), target $($t.is_expiration_checked)") }
    }
    if ([bool]$s.is_disabled -ne [bool]$t.is_disabled) { $problems += ,@('DISABLED DIFFERS', "source disabled=$($s.is_disabled), target disabled=$($t.is_disabled)") }
    if ([string]$s.default_database_name -ne [string]$t.default_database_name) {
        $note = ''; if ($tgtDbs -notcontains [string]$s.default_database_name) { $note = ' (database not online on the target yet: set it at cutover)' }
        if ($note) { $problems += ,@('DEFAULT DB LATER', "source $($s.default_database_name), target $($t.default_database_name)$note") }
        else       { $problems += ,@('DEFAULT DB DIFFERS', "source $($s.default_database_name), target $($t.default_database_name)") }
    }
    if ([string]$s.roles -ne [string]$t.roles) { $problems += ,@('ROLES DIFFER', "source [$($s.roles)], target [$($t.roles)]") }

    if ($problems.Count -eq 0) { Add-Result $s.name $type 'OK' '' }
    else { foreach ($p in $problems) { Add-Result $s.name $type $p[0] $p[1] } }
}
$srcNames = @{}; foreach ($s in $src.Rows) { $srcNames[$s.name.ToUpperInvariant()] = 1 }
foreach ($t in $tgt.Rows) {
    if (-not $srcNames.ContainsKey($t.name.ToUpperInvariant())) { Add-Result $t.name ([string]$t.type) 'EXTRA ON TARGET' 'Not on the source (information only).' }
}

# ---- orphaned users in each ONLINE user database on the target ----
$known = @{}; foreach ($k in $KnownOrphans) { $known[$k.ToUpperInvariant()] = 1 }
$orphans = New-Object System.Collections.Generic.List[object]
$orphanQuery = @'
SET NOCOUNT ON;
SELECT DB_NAME() AS db, dp.name, dp.type_desc
FROM sys.database_principals AS dp
WHERE dp.type IN ('S', 'U', 'G')
  AND dp.principal_id > 4                         -- not dbo, guest, INFORMATION_SCHEMA, sys
  AND dp.authentication_type <> 0                 -- not users WITHOUT LOGIN
  AND NOT EXISTS (SELECT 1 FROM sys.server_principals AS sp WHERE sp.sid = dp.sid);
'@
$userDbs = @((Invoke-Query $TargetInstance "SELECT name FROM sys.databases WHERE database_id > 4 AND state_desc = N'ONLINE' ORDER BY name").Rows | ForEach-Object { $_.name })
foreach ($db in $userDbs) {
    try {
        foreach ($o in (Invoke-Query $TargetInstance $orphanQuery $db).Rows) {
            $isKnown = $known.ContainsKey("$($o.db)|$($o.name)".ToUpperInvariant())
            $orphans.Add([pscustomobject]@{ Database = $o.db; User = $o.name; Type = $o.type_desc
                                            Result = $(if ($isKnown) { 'Known' } else { 'ORPHANED' }) })
        }
    } catch { $orphans.Add([pscustomobject]@{ Database = $db; User = ''; Type = ''; Result = "Could not read: $($_.Exception.Message)" }) }
}
$notOnline = @((Invoke-Query $TargetInstance "SELECT name, state_desc FROM sys.databases WHERE database_id > 4 AND state_desc <> N'ONLINE' ORDER BY name").Rows)

# ---- report ----
$bad = @($results | Where-Object { $_.Result -in 'MISSING', 'SID DIFFERS', 'PASSWORD DIFFERS' })
"`nLogins: $($src.Rows.Count) on $SourceInstance, compared with $TargetInstance"
$results | Group-Object Result | Sort-Object Name | ForEach-Object { '  {0,-20} {1}' -f $_.Name, $_.Count }
if (-not $ShowAll) { "  (DEFAULT DB LATER rows are expected until the database is online on the target; add -ShowAll to list them)" }
$results | Where-Object { $_.Result -ne 'OK' -and ($ShowAll -or $_.Result -ne 'DEFAULT DB LATER') } | Sort-Object Result, Login | Format-Table -AutoSize -Wrap Login, Type, Result, Detail | Out-String -Width 220
"Orphaned users on $TargetInstance ($($userDbs.Count) online user databases checked)"
if ($orphans.Count) { $orphans | Sort-Object Result, Database, User | Format-Table -AutoSize | Out-String -Width 220 } else { '  none' }
if ($notOnline.Count) { "Not checked (not ONLINE): " + (($notOnline | ForEach-Object { "$($_.name) ($($_.state_desc))" }) -join ', ') }
if ($OutputPath) {
    $results | Export-Csv -LiteralPath $OutputPath -NoTypeInformation
    $orphans | Export-Csv -LiteralPath ([IO.Path]::ChangeExtension($OutputPath, '.orphans.csv')) -NoTypeInformation
    "Wrote $OutputPath and its .orphans.csv"
}
$newOrphans = @($orphans | Where-Object { $_.Result -eq 'ORPHANED' })
if ($bad.Count -eq 0 -and $newOrphans.Count -eq 0) { "`nPASS: no missing logins, no SID or password mismatches, no new orphaned users." }
else { "`nCHECK: $($bad.Count) login problem(s), $($newOrphans.Count) new orphaned user(s). See above." }
