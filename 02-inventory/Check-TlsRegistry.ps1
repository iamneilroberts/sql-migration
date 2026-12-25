<#
  SCHANNEL / OS / native-client check. Compatible with PowerShell 2.0 remote endpoints
  (Windows Server 2008 R2): uses Get-WmiObject and New-Object PSObject instead of
  Get-CimInstance and [pscustomobject].

  "(no key)" means the OS default applies:
    Windows Server 2008 R2   : TLS 1.2 is OFF unless the keys exist with Enabled=1 / DisabledByDefault=0
    Windows Server 2012+     : TLS 1.2 is ON by default
#>
param(
    [Parameter(Mandatory=$true)][string[]]$ComputerName     # e.g. OLDSQL01, OLDSQL02 (needs WinRM)
)

Invoke-Command -ComputerName $ComputerName -ErrorAction Continue -ScriptBlock {
    $os   = (Get-WmiObject Win32_OperatingSystem).Caption
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols'

    # Native client / OLE DB driver versions present (what old-server links use)
    $drivers = @()
    foreach ($dll in 'sqlncli10.dll','sqlncli11.dll','msoledbsql.dll','msoledbsql19.dll') {
        $f = Join-Path $env:windir "System32\$dll"
        if (Test-Path $f) { $drivers += "$dll=" + (Get-Item $f).VersionInfo.FileVersion }
    }
    $driverText = if ($drivers.Count) { $drivers -join '; ' } else { '(none found)' }

    foreach ($p in 'TLS 1.0','TLS 1.1','TLS 1.2') {
        foreach ($side in 'Server','Client') {
            $v = Get-ItemProperty (Join-Path $base "$p\$side") -ErrorAction SilentlyContinue
            $state = if (-not $v) { '(no key)' }
                     elseif ($v.Enabled -eq 0) { 'Disabled' }
                     elseif ($v.DisabledByDefault -eq 1) { 'DisabledByDefault' }
                     else { 'Enabled' }
            New-Object PSObject -Property @{
                Host     = $env:COMPUTERNAME
                OS       = $os
                Protocol = $p
                Side     = $side
                State    = $state
                Drivers  = $driverText
            }
        }
    }
} | Sort-Object Host, Protocol, Side |
    Format-Table Host, OS, Protocol, Side, State -AutoSize

# Driver versions once per host
Invoke-Command -ComputerName $ComputerName -ErrorAction SilentlyContinue -ScriptBlock {
    $d = @()
    foreach ($dll in 'sqlncli.dll','sqlncli10.dll','sqlncli11.dll','msoledbsql.dll','msoledbsql19.dll') {
        $f = Join-Path $env:windir "System32\$dll"
        if (Test-Path $f) { $d += "$dll=" + (Get-Item $f).VersionInfo.FileVersion }
    }
    New-Object PSObject -Property @{ Host = $env:COMPUTERNAME; Drivers = ($d -join '; ') }
} | Format-Table Host, Drivers -AutoSize -Wrap
