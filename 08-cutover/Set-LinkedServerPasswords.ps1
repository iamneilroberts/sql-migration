<#
  Set-LinkedServerPasswords.ps1
  Server: none (edits a file on your PC) | Environment: UAT or PRODUCTION target files | Changes: writes ONE new file, never the original

  What it does
    Export-ServerObjects.sql cannot read linked server remote passwords, so it
    writes each mapping with a password as two commented lines:

      -- WARNING: remote password for <login> must be entered by hand.
      -- EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = N'SRV', @useself = N'False',
         @locallogin = ..., @rmtuser = N'user', @rmtpassword = N'<password>';

    This script reads a credentials text file, puts the password in for every
    linked server + remote user it finds there, and un-comments that line.
    Mappings with no matching row stay commented out and are listed at the end.

    Output: "<export name> - WithPasswords.sql" next to the export (the original
    is not changed). It holds PLAIN-TEXT passwords: the script limits the file
    to you and Administrators on Windows. Delete it and the credentials file
    once the target is built.

  Credentials file (CSV, header row required; # lines are ignored):
      LinkedServer,RemoteUser,Password
      ORACLE_PROD,app_reader,<password>
      *,svc_linkread,<password>   <- * = this remote user on any linked server
    A row for a specific linked server wins over a * row. Quote a password that
    contains a comma: "pa,ss".  Matching ignores case.

  Example
    .\Set-LinkedServerPasswords.ps1 -ExportFile 'C:\Migration\ServerObjects\OLDSQL02\OLDSQL02 - ServerObjects.sql' `
                                    -CredentialFile 'C:\Migration\linkcreds.csv'
    Add -PromptForMissing to type any missing password at the console instead.
    Add -WhatIf for a dry run: lists what would be filled, writes nothing.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $ExportFile,
    [string] $CredentialFile = '',
    [string] $OutputFile = '',
    [switch] $PromptForMissing
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ExportFile -PathType Leaf)) { throw "Export file not found: $ExportFile" }
if (-not $CredentialFile -and -not $PromptForMissing) { throw "Give -CredentialFile, -PromptForMissing, or both." }

if (-not $OutputFile) {
    $dir  = Split-Path -Path (Resolve-Path -LiteralPath $ExportFile).ProviderPath -Parent
    $base = [IO.Path]::GetFileNameWithoutExtension($ExportFile)
    $OutputFile = Join-Path $dir "$base - WithPasswords.sql"
}
if ((Resolve-Path -LiteralPath $ExportFile).ProviderPath -eq [IO.Path]::GetFullPath($OutputFile)) {
    throw "OutputFile must not be the export file itself."
}

# --- credentials -------------------------------------------------------------
$creds = @{}   # key "SERVER|USER" (or "*|USER") -> password
if ($CredentialFile) {
    if (-not (Test-Path -LiteralPath $CredentialFile -PathType Leaf)) { throw "Credentials file not found: $CredentialFile" }
    $rows = @(Get-Content -LiteralPath $CredentialFile | Where-Object { $_.Trim() -and $_.TrimStart() -notmatch '^#' } | ConvertFrom-Csv)
    if ($rows.Count -gt 0) {
        $cols = @($rows[0].PSObject.Properties.Name)
        foreach ($c in 'LinkedServer', 'RemoteUser', 'Password') {
            if ($cols -notcontains $c) { throw "Credentials file needs the header LinkedServer,RemoteUser,Password (missing $c)." }
        }
    }
    $n = 0
    foreach ($r in $rows) {
        $n++
        $srv = ([string]$r.LinkedServer).Trim(); if (-not $srv) { $srv = '*' }
        $usr = ([string]$r.RemoteUser).Trim()
        if (-not $usr) { throw "Credentials file row $n has no RemoteUser." }
        if ([string]::IsNullOrEmpty([string]$r.Password)) { throw "Credentials file row $n ($srv / $usr) has no Password." }
        $key = ($srv + '|' + $usr).ToUpperInvariant()
        if ($creds.ContainsKey($key)) { throw "Credentials file lists $srv / $usr twice." }
        $creds[$key] = [string]$r.Password
    }
}

function Get-Unquoted([string]$s) { return $s.Replace("''", "'") }

# --- rewrite -----------------------------------------------------------------
# The EXEC line the export writes; server and user are N'...' literals with '' escapes.
$execRx = [regex]"^--\s*(EXEC master\.dbo\.sp_addlinkedsrvlogin @rmtsrvname = N'((?:[^']|'')*)'.*@rmtuser = N'((?:[^']|'')*)', @rmtpassword = N')<password>(';\s*)$"
$warnRx = [regex]'^-- WARNING: remote password for (.*) must be entered by hand\.\s*$'

$lines  = [IO.File]::ReadAllLines((Resolve-Path -LiteralPath $ExportFile).ProviderPath)
$out    = New-Object 'System.Collections.Generic.List[string]'
$report = New-Object 'System.Collections.Generic.List[object]'

for ($i = 0; $i -lt $lines.Length; $i++) {
    $line = $lines[$i]
    $m = $execRx.Match($line)
    if (-not $m.Success) { $out.Add($line); continue }

    $srv = Get-Unquoted $m.Groups[2].Value
    $usr = Get-Unquoted $m.Groups[3].Value
    $pass = $null; $source = ''

    $k1 = ($srv + '|' + $usr).ToUpperInvariant(); $k2 = ('*|' + $usr).ToUpperInvariant()
    if ($creds.ContainsKey($k1))     { $pass = $creds[$k1]; $source = 'file' }
    elseif ($creds.ContainsKey($k2)) { $pass = $creds[$k2]; $source = 'file (*)' }
    elseif ($PromptForMissing -and -not $WhatIfPreference) {
        $sec = Read-Host -AsSecureString "Password for remote user '$usr' on linked server '$srv' (Enter = leave commented)"
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        if ($plain) { $pass = $plain; $source = 'prompt' }
    }

    # Which local login, from the WARNING line just above (already in $out).
    $local = ''
    if ($out.Count -gt 0) {
        $w = $warnRx.Match($out[$out.Count - 1])
        if ($w.Success) { $local = $w.Groups[1].Value }
    }

    if ($null -ne $pass) {
        if ($out.Count -gt 0 -and $warnRx.IsMatch($out[$out.Count - 1])) {
            $out[$out.Count - 1] = "-- Remote password for $local filled in by Set-LinkedServerPasswords.ps1."
        }
        $out.Add($m.Groups[1].Value + $pass.Replace("'", "''") + $m.Groups[4].Value)
        $status = 'FILLED'
    }
    else {
        $out.Add($line)
        $status = 'MISSING (left commented out)'
    }
    $report.Add([pscustomobject]@{ LinkedServer = $srv; RemoteUser = $usr; LocalLogin = $local; Status = $status; Source = $source })
}

# --- write + report ----------------------------------------------------------
if ($report.Count -eq 0) {
    Write-Warning "No commented linked server logins with <password> found in $ExportFile. Nothing to do."
    return
}

$report.ToArray() | Format-Table LinkedServer, RemoteUser, LocalLogin, Status, Source -AutoSize | Out-String -Width 250 | Write-Host

# Remote logins with no password in the credentials file, one line each
# (the table above has every linked server), plus rows ready to paste.
$stillRedacted = @($report | Where-Object { $_.Status -ne 'FILLED' })
if ($stillRedacted.Count -gt 0) {
    $byUser = @($stillRedacted | Group-Object { $_.RemoteUser.ToUpperInvariant() } | Sort-Object Name)
    $lines2 = foreach ($g in $byUser) {
        $links = @($g.Group | ForEach-Object { $_.LinkedServer } | Sort-Object -Unique)
        $shown = if ($links.Count -le 3) { $links -join ', ' } else { ($links[0..2] -join ', ') + ", ... (+$($links.Count - 3) more)" }
        "  {0,-30} {1,3} linked server(s): {2}" -f $g.Group[0].RemoteUser, $links.Count, $shown
    }
    Write-Warning "Remote logins missing from the credentials file ($($byUser.Count)):"
    $lines2 | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    Write-Host ""
    Write-Host "Rows to add to the credentials file (fill in the password):" -ForegroundColor Yellow
    foreach ($g in $byUser) { Write-Host ("  *,{0}," -f $g.Group[0].RemoteUser) -ForegroundColor Yellow }
    Write-Host ""
}

# Rows in the credentials file that matched nothing (typo check).
$used = @{}
foreach ($r in $report) { if ($r.Status -eq 'FILLED') { $used[($r.LinkedServer + '|' + $r.RemoteUser).ToUpperInvariant()] = 1; $used[('*|' + $r.RemoteUser).ToUpperInvariant()] = 1 } }
foreach ($k in $creds.Keys) { if (-not $used.ContainsKey($k)) { Write-Warning "Credentials row not used (no matching linked server login): $($k.Replace('|', ' / '))" } }

if ($PSCmdlet.ShouldProcess($OutputFile, 'Write export with linked server passwords')) {
    # Create empty, lock down, then write, so the passwords never sit in a readable file.
    [IO.File]::WriteAllText($OutputFile, '')
    if ($env:OS -eq 'Windows_NT') {
        # Only the access list (DACL) is written. Set-Acl also tries to write
        # the owner, which a network share (e.g. H:) refuses with
        # "Attempted to perform an unauthorized operation".
        try {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($who in @([Security.Principal.WindowsIdentity]::GetCurrent().Name, 'BUILTIN\Administrators')) {
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($who, 'FullControl', 'Allow')))
            }
            (Get-Item -LiteralPath $OutputFile).SetAccessControl($acl)
            Write-Host "Access to $OutputFile limited to you and Administrators."
        }
        catch {
            Write-Warning "Could not limit access to $OutputFile ($($_.Exception.Message)). It keeps the folder's permissions: make sure only you can read that folder."
        }
    }
    [IO.File]::WriteAllLines($OutputFile, $out.ToArray(), (New-Object System.Text.UTF8Encoding($true)))

    $filled  = @($report | Where-Object Status -eq 'FILLED').Count
    $missing = $report.Count - $filled
    Write-Host "Wrote $OutputFile : $filled filled, $missing left commented out."
    Write-Host "It holds plain-text passwords. Delete it (and the credentials file) after the target is built."
    if ($missing -gt 0) {
        Write-Warning "$missing linked server login(s) still have redacted passwords and stay commented out. See 'Remote logins missing from the credentials file' above."
    }
}

<# Verify
     1. The table shows FILLED for every mapping you expected; no unused-row warnings.
     2. Select-String -LiteralPath '<output>' -Pattern '<password>' | Measure-Object
        -> Count = number of MISSING rows (0 when all filled).
     3. After running the output on the target:
        SELECT s.name, ll.remote_name FROM sys.linked_logins ll JOIN sys.servers s ON s.server_id = ll.server_id;
        then test each link, e.g. EXEC sp_testlinkedserver N'<link>';
   Rollback
     The original export is unchanged. Delete the - WithPasswords.sql file.
     On the target, a wrong password is fixed by re-running the corrected file
     (sp_addlinkedsrvlogin overwrites an existing mapping for the same local login). #>
