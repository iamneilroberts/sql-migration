param(
    [string]$ConfigPath = ".\SQLServerBuildConfig.psd1",

    # Which entry under Versions in the config to build, for example 2022 or 2025.
    # Blank = use Server.SqlVersion from the config.
    [string]$SqlVersion = '',

    # Resume a build where SQL Server itself installed but a later step failed.
    # Skips directories, setup, the CU and the TCP port, and re-runs everything
    # the custom script onward.
    [switch]$SkipSetup,

    # Preferred if calling from another script.
    [securestring]$SqlServicePassword,
    [securestring]$AgentServicePassword,

    # Convenience option. Less secure because values may land in history.
    [string]$SqlServicePasswordPlain,
    [string]$AgentServicePasswordPlain
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$cfg = Import-PowerShellDataFile -Path $ConfigPath

function Get-ConfigValue {
    # Reads an optional key from a config hashtable without tripping StrictMode.
    param(
        [hashtable]$Table,
        [string]$Key,
        $Default = $null,
        [string]$Section = '',
        [switch]$Required
    )

    if ($Table -and $Table.ContainsKey($Key)) {
        return $Table[$Key]
    }

    if ($Required) {
        throw "Config value '$Section.$Key' is missing from $ConfigPath."
    }

    return $Default
}

function Resolve-Password {
    param(
        [securestring]$SecurePassword,
        [string]$PlainPassword,
        [string]$ConfigPassword,
        [string]$Prompt
    )

    # Order: secure parameter, plain parameter, config file, then prompt.
    if ($SecurePassword) {
        return $SecurePassword
    }

    if ($PlainPassword) {
        return ConvertTo-SecureString $PlainPassword -AsPlainText -Force
    }

    if ($ConfigPassword) {
        Write-Host "Using the password from the config file: $Prompt"
        return ConvertTo-SecureString $ConfigPassword -AsPlainText -Force
    }

    return Read-Host $Prompt -AsSecureString
}

function ConvertFrom-SecureStringPlain {
    param([securestring]$SecureString)

    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
}

function New-CryptoRandomBytes {
    param([int]$Length)

    $bytes = New-Object byte[] ($Length)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()

    try {
        $rng.GetBytes($bytes)
    }
    finally {
        $rng.Dispose()
    }

    return $bytes
}

function New-StrongPassword {
    param([int]$Length = 40)

    # Avoid quotes, backticks, semicolons, and dollar signs to simplify setup/sqlcmd handling.
    $chars = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!#%*+-=?@_'
    $bytes = New-CryptoRandomBytes -Length $Length

    -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)

    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "Run this PowerShell session as Administrator."
    }
}

function New-SqlDirectory {
    param(
        [string]$Path,
        [string[]]$Accounts
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "SQL directory path is blank."
    }

    # UNC paths must already exist. Share and NTFS permissions are
    # managed on the remote file server.
    if ($Path.StartsWith('\\')) {
        Write-Host "Validating UNC path $Path..."

        if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
            throw "UNC path is unavailable: $Path"
        }

        return
    }

    New-Item -Path $Path -ItemType Directory -Force | Out-Null

    foreach ($account in $Accounts) {
        $grant = '{0}:(OI)(CI)F' -f $account
        & icacls.exe $Path /grant $grant /T | Out-Null

        if ($LASTEXITCODE -ne 0) {
            throw "Failed to grant $account access to $Path."
        }
    }
}

function Get-InstanceSqlName {
    param([string]$InstanceName)

    if ($InstanceName -eq 'MSSQLSERVER') {
        return $env:COMPUTERNAME
    }

    return "$env:COMPUTERNAME\$InstanceName"
}

function Get-InstanceServiceName {
    param(
        [string]$InstanceName,
        [ValidateSet('SQL','Agent')]
        [string]$ServiceType
    )

    if ($InstanceName -eq 'MSSQLSERVER') {
        if ($ServiceType -eq 'SQL')   { return 'MSSQLSERVER' }
        if ($ServiceType -eq 'Agent') { return 'SQLSERVERAGENT' }
    }

    if ($ServiceType -eq 'SQL')   { return "MSSQL`$$InstanceName" }
    if ($ServiceType -eq 'Agent') { return "SQLAgent`$$InstanceName" }
}

function Set-SqlTcpPort {
    param(
        [string]$InstanceName,
        [int]$TcpPort
    )

    $instanceMapPath = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
    $instanceMap = Get-ItemProperty -Path $instanceMapPath
    $instanceId = $instanceMap.$InstanceName

    if (-not $instanceId) {
        throw "Could not find SQL instance ID for $InstanceName in registry."
    }

    $ipAllPath = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$instanceId\MSSQLServer\SuperSocketNetLib\Tcp\IPAll"

    Set-ItemProperty -Path $ipAllPath -Name TcpDynamicPorts -Value ''
    Set-ItemProperty -Path $ipAllPath -Name TcpPort -Value $TcpPort

    $sqlService = Get-InstanceServiceName -InstanceName $InstanceName -ServiceType SQL
    Restart-Service -Name $sqlService -Force
}

function Test-BuiltInServiceAccount {
    # True for accounts that have no password to supply: virtual accounts
    # (NT Service\...) and built-in accounts (NT AUTHORITY\...).
    param([string]$Account)

    return ($Account -match '^(NT SERVICE|NT AUTHORITY)\\')
}

function Get-MediaSqlVersion {
    # Works out which configured version a setup.exe belongs to, from its
    # file/product version (16 or 2022 = SQL Server 2022, 17 or 2025 = 2025).
    # Returns $null if it cannot tell.
    param(
        [string]$SetupExe,
        [hashtable]$Versions
    )

    $info = (Get-Item -LiteralPath $SetupExe).VersionInfo
    $candidates = @($info.ProductMajorPart, $info.FileMajorPart)

    foreach ($key in $Versions.Keys) {
        $major = [int](Get-ConfigValue -Table $Versions[$key] -Key 'MajorVersion' -Section "Versions.$key" -Required)
        $year = 0
        [void][int]::TryParse([string]$key, [ref]$year)

        foreach ($candidate in $candidates) {
            if ($candidate -eq $major -or ($year -gt 0 -and $candidate -eq $year)) {
                return [string]$key
            }
        }
    }

    return $null
}

function Test-MediaHasEmbeddedKey {
    # True if x64\DefaultSetup.ini carries a real product key. Setup uses that
    # key when no /PID is passed, so the media would not install Evaluation.
    # The all-zero key is the Evaluation key and does not count.
    # The same function is in Expand-SQL-Media.ps1; keep them in step.
    param([string]$MediaRoot)

    $ini = Join-Path $MediaRoot 'x64\DefaultSetup.ini'
    if (-not (Test-Path -LiteralPath $ini -PathType Leaf)) { return $false }

    foreach ($line in @(Get-Content -LiteralPath $ini)) {
        if ($line -match '^\s*PID\s*=\s*"?([A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4})' -and
            $Matches[1] -ne '00000-00000-00000-00000-00000') {
            return $true
        }
    }

    return $false
}

function Set-RspValue {
    # Sets key=value in Oracle response file text: replaces an existing
    # (uncommented) line for the key, or appends one.
    param([string[]]$Lines, [string]$Key, [string]$Value)

    $pattern = '^\s*' + [regex]::Escape($Key) + '\s*='
    $done = $false
    $out = foreach ($line in $Lines) {
        if (-not $done -and $line -match $pattern) { "$Key=$Value"; $done = $true }
        else { $line }
    }
    if (-not $done) { $out = @($out) + "$Key=$Value" }
    return ,@($out)
}

function Install-OracleClient {
    # Unattended Oracle Database Client install from the 64-bit zip, the same
    # choices as oracle_19c_client_install_DOC (Custom, built-in account,
    # Oracle base/home, the ticked components), then tnsnames.ora/sqlnet.ora.
    # Skips the install when sqlplus.exe is already in the Oracle home.
    # Returns a list of warning messages.
    param([hashtable]$Ora)

    $msgs = New-Object 'System.Collections.Generic.List[string]'

    $home_   = [string]$Ora['OracleHome']
    $base    = [string]$Ora['OracleBase']
    $share   = [string]$Ora['SourceFolder']
    $zipName = [string]$Ora['ZipName']
    $stage   = ([string]$Ora['StagingFolder']).TrimEnd('\')
    $rspOver = [string](Get-ConfigValue -Table $Ora -Key 'ResponseFile' -Default '')
    $sqlplus = Join-Path $home_ 'bin\sqlplus.exe'

    if (Test-Path -LiteralPath $sqlplus -PathType Leaf) {
        Write-Host "Oracle client already installed in $home_. Skipping the install."
    }
    else {
        # 1. Copy the zip locally (robocopy skips it if it is already there).
        if (-not (Test-Path -LiteralPath $stage)) { New-Item -ItemType Directory -Path $stage -Force | Out-Null }
        Write-Host "Copying $zipName from $share..."
        robocopy $share.TrimEnd('\') $stage $zipName /J /R:2 /W:5 /NDL /NJH | Out-Host
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE copying $zipName." }
        $zip = Join-Path $stage $zipName

        # 2. Unzip to a short path (default C:\temp): deeper folders hit the
        #    Windows path length limit in the Oracle files. The zip holds a
        #    top folder "client", so setup.exe lands in C:\temp\client.
        $unzipTo  = ([string]$Ora['ExtractFolder']).TrimEnd('\')
        $setupExe = Join-Path $unzipTo 'client\setup.exe'
        if (-not (Test-Path -LiteralPath $setupExe -PathType Leaf)) {
            if (Test-Path -LiteralPath (Join-Path $unzipTo 'client')) {
                throw "$unzipTo\client exists but has no setup.exe (a partial unzip?). Delete $unzipTo\client and run again."
            }
            if (-not (Test-Path -LiteralPath $unzipTo)) { New-Item -ItemType Directory -Path $unzipTo -Force | Out-Null }
            Write-Host "Unzipping $zipName to $unzipTo..."
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $unzipTo)
        }
        if (-not (Test-Path -LiteralPath $setupExe -PathType Leaf)) { throw "No setup.exe at $setupExe after unzipping $zipName." }
        $setup     = Get-Item -LiteralPath $setupExe
        $clientDir = $setup.DirectoryName

        # 3. Response file: a saved one if configured, else built from the
        #    template that ships in the zip (client\response\client_install.rsp).
        if ($rspOver) {
            if (-not (Test-Path -LiteralPath $rspOver -PathType Leaf)) { throw "OracleClient.ResponseFile not found: $rspOver" }
            $rsp = $rspOver
            Write-Host "Using saved response file $rsp"
        }
        else {
            $template = Join-Path $clientDir 'response\client_install.rsp'
            if (-not (Test-Path -LiteralPath $template -PathType Leaf)) {
                throw "Response file template not found: $template. Set OracleClient.ResponseFile to a file saved from the installer's Summary page."
            }
            $tLines = @(Get-Content -LiteralPath $template)
            $tText  = $tLines -join "`n"

            # Each component must be one the template lists, so a wrong name
            # stops here instead of being silently left out.
            $components = @($Ora['Components'])
            $missing = @($components | Where-Object { $tText -notmatch ('\b' + [regex]::Escape($_) + '\b') })
            if ($missing.Count -gt 0) {
                throw "These OracleClient.Components are not in $template : $($missing -join ', '). Check the names listed in that file."
            }
            # Use the template's own form: name:19.0.0.0.0 when it lists versions.
            $versioned = @($components | ForEach-Object {
                $m = [regex]::Match($tText, [regex]::Escape($_) + ':(\d+(\.\d+)+)')
                if ($m.Success) { "${_}:$($m.Groups[1].Value)" } else { $_ }
            })

            $lines = $tLines
            $lines = Set-RspValue $lines 'ORACLE_HOME' $home_
            $lines = Set-RspValue $lines 'ORACLE_BASE' $base
            $lines = Set-RspValue $lines 'oracle.install.IsBuiltInAccount' 'true'
            $lines = Set-RspValue $lines 'oracle.install.client.installType' 'Custom'
            $lines = Set-RspValue $lines 'oracle.install.client.customComponents' ($versioned -join ',')

            $rsp = Join-Path $stage 'client_install_build.rsp'
            Set-Content -LiteralPath $rsp -Value $lines -Encoding ASCII
            Write-Host "Response file written to $rsp"
        }

        # 4. Silent install. -waitForCompletion keeps setup.exe from returning
        #    before the install ends. -ignorePrereqFailure covers INS-13001
        #    ("not supported on this operating system"), which the base 19.3
        #    media raises on newer Windows Server versions.
        $oraArgs = @('-silent', '-nowait', '-waitForCompletion', '-noconsole', '-ignorePrereqFailure', '-responseFile', "`"$rsp`"")
        Write-Host "Installing the Oracle client into $home_ (takes several minutes)..."
        $p = Start-Process -FilePath $setup.FullName -ArgumentList $oraArgs -WorkingDirectory $clientDir -Wait -PassThru

        $oraLogs = Join-Path ${env:ProgramFiles} 'Oracle\Inventory\logs'
        if (-not (Test-Path -LiteralPath $sqlplus -PathType Leaf)) {
            throw "Oracle client install failed (exit code $($p.ExitCode)); $sqlplus is missing. Logs: $oraLogs"
        }
        if ($p.ExitCode -ne 0) {
            $msgs.Add("Oracle client setup exit code $($p.ExitCode), but sqlplus.exe is in place. Check the newest log in $oraLogs.")
        }
    }

    # 5. Network files into network\admin (overwritten, so a re-run refreshes them).
    $admin = Join-Path $home_ 'network\admin'
    if (-not (Test-Path -LiteralPath $admin)) { New-Item -ItemType Directory -Path $admin -Force | Out-Null }
    foreach ($f in @($Ora['NetworkFiles'])) {
        $src = Join-Path $share $f
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            Copy-Item -LiteralPath $src -Destination $admin -Force
            Write-Host "Copied $f to $admin"
        }
        else {
            $msgs.Add("Oracle network file not found, not copied: $src")
        }
    }

    # 6. Checks: Oracle bin on the machine PATH (the SQL Server service reads
    #    PATH when it starts, and OraOLEDB needs it), the OLE DB provider
    #    registered, and tnsping to one alias.
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $oraBin = Join-Path $home_ 'bin'
    if (@($machinePath -split ';') -notcontains $oraBin) {
        $msgs.Add("$oraBin is not on the machine PATH. Linked servers using OraOLEDB.Oracle may fail to load the provider.")
    }
    $env:Path = "$oraBin;$env:Path"

    if (-not (Test-Path -LiteralPath 'Registry::HKEY_CLASSES_ROOT\OraOLEDB.Oracle')) {
        $msgs.Add("The OraOLEDB.Oracle provider is not registered. Check that 'oracle.ntoledb' is in OracleClient.Components.")
    }

    $alias = [string](Get-ConfigValue -Table $Ora -Key 'TnsPingAlias' -Default '')
    if ($alias) {
        $tnsping = Join-Path $oraBin 'tnsping.exe'
        $out = (& $tnsping $alias 2>&1 | Out-String)
        if ($out -match '(?m)^OK \(') { Write-Host "tnsping $alias : OK" }
        else { $msgs.Add("tnsping $alias did not return OK:`n$($out.Trim())") }
    }

    return ,$msgs
}

function Invoke-SqlcmdFile {
    # Runs a .sql file through sqlcmd. Variables are passed through the
    # process environment (sqlcmd reads scripting variables from there) and
    # removed again afterwards.
    param(
        [string]$SqlcmdExe,
        [string[]]$BaseArgs,
        [string]$ScriptPath,
        [hashtable]$Variables = @{},
        [string[]]$ExtraArgs = @(),
        [string]$Description,
        [switch]$Capture
    )

    $cmdArgs = @($BaseArgs) + @($ExtraArgs) + @('-i', $ScriptPath)

    try {
        foreach ($item in $Variables.GetEnumerator()) {
            Set-Item -Path "Env:$($item.Key)" -Value $item.Value
        }

        if ($Capture) {
            $output = & $SqlcmdExe @cmdArgs
            $exitCode = $LASTEXITCODE
        }
        else {
            & $SqlcmdExe @cmdArgs | Out-Host
            $exitCode = $LASTEXITCODE
        }
    }
    finally {
        foreach ($name in $Variables.Keys) {
            Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
        }
    }

    if ($Capture) {
        # Show what was captured before deciding whether it failed.
        $output | ForEach-Object { Write-Host $_ }
    }

    if ($exitCode -ne 0) {
        throw "$Description failed with exit code $exitCode."
    }

    if ($Capture) {
        return $output
    }
}

function Invoke-SqlcmdScalar {
    # Returns the first non-blank line of a single-value query.
    param(
        [string]$SqlcmdExe,
        [string[]]$BaseArgs,
        [string]$Query
    )

    $cmdArgs = @($BaseArgs) + @('-h', '-1', '-W', '-Q', "SET NOCOUNT ON; $Query")
    $output = & $SqlcmdExe @cmdArgs

    if ($LASTEXITCODE -ne 0) {
        throw "sqlcmd query failed with exit code $LASTEXITCODE. Output: $($output -join ' ')"
    }

    $line = @($output | Where-Object { $_ -and ([string]$_).Trim() }) | Select-Object -First 1

    if ($null -eq $line) {
        return ''
    }

    return ([string]$line).Trim()
}

Assert-Admin

$warnings = New-Object 'System.Collections.Generic.List[string]'

###############################################################################
# Resolve the SQL Server version to build.
###############################################################################
if (-not $cfg.ContainsKey('Versions')) {
    throw "Config is missing the Versions section. Use the updated SQLServerBuildConfig.psd1."
}

if (-not $SqlVersion) {
    $SqlVersion = [string](Get-ConfigValue -Table $cfg.Server -Key 'SqlVersion' -Section 'Server' -Required)
}

if (-not $cfg.Versions.ContainsKey($SqlVersion)) {
    $valid = ($cfg.Versions.Keys | Sort-Object) -join ', '
    throw "SQL version '$SqlVersion' is not defined in the config. Valid values: $valid."
}

$ver = $cfg.Versions[$SqlVersion]
$verSection = "Versions.$SqlVersion"

$expectedMajor = [int](Get-ConfigValue -Table $ver -Key 'MajorVersion' -Section $verSection -Required)
$sqlMediaRoot  = [string](Get-ConfigValue -Table $ver -Key 'SqlMediaRoot' -Section $verSection -Required)
$cuExe         = [string](Get-ConfigValue -Table $ver -Key 'CumulativeUpdateExe' -Default '')
$expectedBuild = [string](Get-ConfigValue -Table $ver -Key 'ExpectedBuild' -Default '')
$productKey    = [string](Get-ConfigValue -Table $ver -Key 'ProductKey' -Default '')
$allowEmbeddedKey = [bool](Get-ConfigValue -Table $ver -Key 'AllowEmbeddedKey' -Default $false)
$minOsBuild    = [int](Get-ConfigValue -Table $ver -Key 'MinOsBuild' -Default 0)

$instanceName = $cfg.Server.InstanceName
$sqlInstance  = Get-InstanceSqlName -InstanceName $instanceName

Write-Host "Building SQL Server $SqlVersion (major version $expectedMajor), instance $instanceName."

###############################################################################
# Prechecks. Everything here runs before setup starts, so a missing file or
# the wrong media stops the build while the server is still clean.
###############################################################################
$osBuild = [Environment]::OSVersion.Version.Build
if ($minOsBuild -gt 0 -and $osBuild -lt $minOsBuild) {
    throw "SQL Server $SqlVersion needs Windows build $minOsBuild or later. This server is build $osBuild."
}

$setupExe = Join-Path $sqlMediaRoot "setup.exe"
if (-not (Test-Path -LiteralPath $setupExe -PathType Leaf)) {
    throw "setup.exe not found at $setupExe"
}

$mediaVersion = Get-MediaSqlVersion -SetupExe $setupExe -Versions $cfg.Versions
if ($mediaVersion -and $mediaVersion -ne $SqlVersion) {
    throw "Media at $sqlMediaRoot is SQL Server $mediaVersion, but SQL Server $SqlVersion was requested."
}
if (-not $mediaVersion) {
    $msg = "Could not confirm the media version from $setupExe. The installed version is checked after setup."
    Write-Warning $msg
    $warnings.Add($msg)
}

if ($cuExe) {
    if (-not (Test-Path -LiteralPath $cuExe -PathType Leaf)) {
        throw "Cumulative update not found: $cuExe. Fix $verSection.CumulativeUpdateExe, or blank it to install without a CU."
    }

    if ((Split-Path -Path $cuExe -Leaf) -notlike "*$SqlVersion*") {
        $msg = "CU file name '$(Split-Path -Path $cuExe -Leaf)' does not mention $SqlVersion. Check it is the right package."
        Write-Warning $msg
        $warnings.Add($msg)
    }
}
else {
    $msg = "No cumulative update configured for SQL Server $SqlVersion. The instance will be left at the media build."
    Write-Warning $msg
    $warnings.Add($msg)
}

if (-not $productKey) {
    if (Test-MediaHasEmbeddedKey -MediaRoot $sqlMediaRoot) {
        $msg = "Media at $sqlMediaRoot has a product key embedded (x64\DefaultSetup.ini), so setup would install that edition, not Evaluation."
        if (-not $allowEmbeddedKey -and -not $SkipSetup) {
            throw "$msg Use the Evaluation ISO, or set $verSection.AllowEmbeddedKey = `$true if that edition is intended."
        }
        Write-Warning $msg
    }
    else {
        Write-Host "No product key configured and none embedded in the media. Setup installs Evaluation edition."
    }
}

# The two post-install scripts: your own code, then the checks.
$customSql = [string](Get-ConfigValue -Table $cfg.Paths -Key 'CustomScript' -Default '')
$verifySql = [string](Get-ConfigValue -Table $cfg.Paths -Key 'VerifyScript' -Default '')
$postBuild = Get-ConfigValue -Table $cfg -Key 'PostBuild' -Default @{}
$runCustom = [bool](Get-ConfigValue -Table $postBuild -Key 'RunCustomScript' -Default $true)
$runVerify = [bool](Get-ConfigValue -Table $postBuild -Key 'RunVerify' -Default $true)

if ($runCustom -and -not ($customSql -and (Test-Path -LiteralPath $customSql -PathType Leaf))) {
    throw "PostBuild.RunCustomScript is on, but Paths.CustomScript was not found: $customSql"
}
if ($runVerify -and -not ($verifySql -and (Test-Path -LiteralPath $verifySql -PathType Leaf))) {
    throw "PostBuild.RunVerify is on, but Paths.VerifyScript was not found: $verifySql"
}

# tempdb: final sizes applied by the custom script, and a check that the
# drive can hold them. Setup creates the files small; post-install grows them.
$tempDataMB       = [int](Get-ConfigValue -Table $cfg.SqlSettings -Key 'TempDbDataSizeMB' -Default 8192)
$tempDataGrowthMB = [int](Get-ConfigValue -Table $cfg.SqlSettings -Key 'TempDbDataGrowthMB' -Default 1024)
$tempLogMB        = [int](Get-ConfigValue -Table $cfg.SqlSettings -Key 'TempDbLogSizeMB' -Default 8192)
$tempLogGrowthMB  = [int](Get-ConfigValue -Table $cfg.SqlSettings -Key 'TempDbLogGrowthMB' -Default 1024)
$tempFileCount    = [int]$cfg.SqlSetup.TempDbFileCount

$tempNeedMB = @{}
foreach ($entry in @(
    @{ Path = [string]$cfg.Paths.TempDbData; MB = ($tempFileCount * $tempDataMB) },
    @{ Path = [string]$cfg.Paths.TempDbLog;  MB = $tempLogMB }
)) {
    if ($entry.Path -match '^([A-Za-z]):') {
        $letter = $Matches[1].ToUpper()
        if (-not $tempNeedMB.ContainsKey($letter)) { $tempNeedMB[$letter] = [long]0 }
        $tempNeedMB[$letter] += [long]$entry.MB
    }
}

foreach ($letter in @($tempNeedMB.Keys)) {
    $drive = New-Object System.IO.DriveInfo($letter)
    if (-not $drive.IsReady) {
        throw "Drive ${letter}: (tempdb) is not available."
    }

    # tempdb files that already exist are reused, so their space counts as available.
    $existingBytes = [long]0
    foreach ($folder in (@([string]$cfg.Paths.TempDbData, [string]$cfg.Paths.TempDbLog) | Select-Object -Unique)) {
        if ($folder -like "${letter}:*" -and (Test-Path -LiteralPath $folder -PathType Container)) {
            foreach ($file in @(Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue)) {
                if ($file.Name -like 'temp*') { $existingBytes += [long]$file.Length }
            }
        }
    }

    $availableMB = [long](($drive.AvailableFreeSpace + $existingBytes) / 1MB)
    $needMB      = [long]$tempNeedMB[$letter]
    Write-Host ("tempdb on {0}: needs {1:N0} MB, {2:N0} MB available (drive is {3:N0} MB)." -f $letter, $needMB, $availableMB, ($drive.TotalSize / 1MB))

    if ($needMB -gt $availableMB) {
        throw ("Not enough space on {0}: for tempdb. Needs {1:N0} MB ({2} data files x {3:N0} MB, plus the log if it is on this drive), only {4:N0} MB available. Extend the drive, or lower SqlSettings.TempDbDataSizeMB / TempDbLogSizeMB in the config." -f $letter, $needMB, $tempFileCount, $tempDataMB, $availableMB)
    }
}

$installSsms = [bool](Get-ConfigValue -Table $cfg.Server -Key 'InstallSSMS' -Default $false)
$ssmsExe     = ''
$ssmsArgs    = @()

if ($installSsms) {
    $ssmsRoot      = [string](Get-ConfigValue -Table $cfg.Server -Key 'SsmsLayoutRoot' -Section 'Server' -Required)
    $ssmsInstaller = [string](Get-ConfigValue -Table $cfg.Server -Key 'SsmsInstaller' -Default 'vs_SSMS.exe')
    $ssmsArgs      = @(Get-ConfigValue -Table $cfg.Server -Key 'SsmsInstallArgs' -Default @('--noWeb', '--noUpdateInstaller', '--quiet', '--wait', '--norestart'))
    $ssmsExe       = Join-Path $ssmsRoot $ssmsInstaller

    if (-not (Test-Path -LiteralPath $ssmsExe -PathType Leaf)) {
        throw "Server.InstallSSMS is on, but the SSMS installer was not found: $ssmsExe"
    }
}
else {
    Write-Host "SSMS install skipped (Server.InstallSSMS is off)."
}

# Oracle client (64-bit), needed for the Oracle linked servers.
$oraCfg        = Get-ConfigValue -Table $cfg -Key 'OracleClient' -Default @{}
$installOracle = [bool](Get-ConfigValue -Table $oraCfg -Key 'Install' -Default $false)

if ($installOracle) {
    foreach ($k in @('SourceFolder', 'ZipName', 'StagingFolder', 'ExtractFolder', 'OracleBase', 'OracleHome')) {
        if (-not [string](Get-ConfigValue -Table $oraCfg -Key $k -Default '')) { throw "OracleClient.$k is blank in $ConfigPath." }
    }
    if ([string]$oraCfg.StagingFolder -match '\s') { throw "OracleClient.StagingFolder must not contain spaces (Oracle installer limit): $($oraCfg.StagingFolder)" }
    if ([string]$oraCfg.ExtractFolder -match '\s') { throw "OracleClient.ExtractFolder must not contain spaces: $($oraCfg.ExtractFolder)" }
    if ([string]$oraCfg.OracleHome -match '\s') { throw "OracleClient.OracleHome must not contain spaces: $($oraCfg.OracleHome)" }

    $oraDrive = ([string]$oraCfg.OracleBase).Substring(0, 1)
    if (-not (Get-PSDrive -Name $oraDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        throw "Drive ${oraDrive}: for OracleClient.OracleBase ($($oraCfg.OracleBase)) does not exist on this server. Change OracleBase and OracleHome in the config."
    }

    if (-not (Test-Path -LiteralPath (Join-Path $oraCfg.OracleHome 'bin\sqlplus.exe') -PathType Leaf)) {
        $oraZip = Join-Path $oraCfg.SourceFolder $oraCfg.ZipName
        $oraLocal = Join-Path $oraCfg.StagingFolder $oraCfg.ZipName
        if (-not (Test-Path -LiteralPath $oraZip -PathType Leaf) -and -not (Test-Path -LiteralPath $oraLocal -PathType Leaf)) {
            throw "Oracle client zip not found at $oraZip (or $oraLocal). Check OracleClient.SourceFolder and ZipName, or set OracleClient.Install = `$false."
        }
    }
    Write-Host "Oracle client will be installed into $($oraCfg.OracleHome) before SQL Server setup."
}
else {
    Write-Host "Oracle client install skipped (OracleClient.Install is off)."
}

###############################################################################
# Passwords.
###############################################################################
$sqlSvcAcct   = $cfg.Accounts.SqlServiceAccount
$agentSvcAcct = $cfg.Accounts.AgentServiceAccount

$sqlSvcBuiltIn   = Test-BuiltInServiceAccount -Account $sqlSvcAcct
$agentSvcBuiltIn = Test-BuiltInServiceAccount -Account $agentSvcAcct

$sqlSvcPwdSecure   = $null
$agentSvcPwdSecure = $null

if ($sqlSvcBuiltIn) {
    Write-Host "$sqlSvcAcct is a built-in/virtual account. No password needed."
}
else {
$sqlSvcPwdSecure = Resolve-Password `
    -SecurePassword $SqlServicePassword `
    -PlainPassword $SqlServicePasswordPlain `
    -ConfigPassword ([string](Get-ConfigValue -Table $cfg.Accounts -Key 'SqlServicePassword' -Default '')) `
    -Prompt "SQL Server service account password for $sqlSvcAcct"
}

if ($agentSvcBuiltIn) {
    Write-Host "$agentSvcAcct is a built-in/virtual account. No password needed."
}
else {
$agentSvcPwdSecure = Resolve-Password `
    -SecurePassword $AgentServicePassword `
    -PlainPassword $AgentServicePasswordPlain `
    -ConfigPassword ([string](Get-ConfigValue -Table $cfg.Accounts -Key 'AgentServicePassword' -Default '')) `
    -Prompt "SQL Agent service account password for $agentSvcAcct"
}

$sqlSvcPwd   = ''
$agentSvcPwd = ''
if ($sqlSvcPwdSecure)   { $sqlSvcPwd   = ConvertFrom-SecureStringPlain $sqlSvcPwdSecure }
if ($agentSvcPwdSecure) { $agentSvcPwd = ConvertFrom-SecureStringPlain $agentSvcPwdSecure }

Write-Host "SqlServicePasswordPlain supplied: $([bool]$SqlServicePasswordPlain)"
Write-Host "AgentServicePasswordPlain supplied: $([bool]$AgentServicePasswordPlain)"

$saInstallPwd  = New-StrongPassword 40

$rebootRequired = $false

###############################################################################
# Oracle client. Installed before SQL Server so that the SQL Server service
# starts with the Oracle bin folder already on PATH (OraOLEDB needs it).
# A failure stops the build here, before SQL Server setup.
###############################################################################
if ($installOracle) {
    foreach ($m in (Install-OracleClient -Ora $oraCfg)) {
        Write-Warning $m
        $warnings.Add($m)
    }
    if ($SkipSetup) {
        $m = "Oracle client handled with -SkipSetup: restart the SQL Server service so it picks up the new PATH before using Oracle linked servers."
        Write-Warning $m
        $warnings.Add($m)
    }
}

if ($SkipSetup) {
    Write-Host "-SkipSetup: skipping directories, SQL Server setup, the CU and the TCP port."
}
else {
###############################################################################
# Directories, power plan, firewall.
###############################################################################
# Virtual accounts (NT Service\...) do not exist until setup creates the
# services, so they cannot be granted access here. Setup grants the service
# accounts what they need on the data, log, tempdb and backup directories.
$allFolderAccounts = @(@($sqlSvcAcct, $agentSvcAcct) | Where-Object { $_ -notmatch '^NT SERVICE\\' })

foreach ($p in @(
    $cfg.Paths.Data,
    $cfg.Paths.Log,
    $cfg.Paths.TempDbData,
    $cfg.Paths.TempDbLog,
    $cfg.Paths.Backup
)) {
    New-SqlDirectory -Path $p -Accounts $allFolderAccounts
}

# Server power plan. Usually valid on Windows Server.
& powercfg.exe /SETACTIVE SCHEME_MIN | Out-Null

# Optional firewall rule for default/static port.
if ($cfg.SqlSetup.TcpPort -gt 0) {
    if (-not (Get-NetFirewallRule -DisplayName "SQL Server TCP $($cfg.SqlSetup.TcpPort)" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule `
            -DisplayName "SQL Server TCP $($cfg.SqlSetup.TcpPort)" `
            -Direction Inbound `
            -Protocol TCP `
            -LocalPort $cfg.SqlSetup.TcpPort `
            -Action Allow | Out-Null
    }
}

###############################################################################
# SQL Server setup. The same arguments are valid for 2022 and 2025.
###############################################################################
$sysadminsForSetup = $cfg.Accounts.SysadminWindowsLogins -join '" "'

$setupArgs = @(
    "/Q",
    "/ACTION=Install",
    "/IACCEPTSQLSERVERLICENSETERMS",
    "/FEATURES=$($cfg.SqlSetup.Features)",
    "/INSTANCENAME=$instanceName",
    "/SQLSVCACCOUNT=`"$sqlSvcAcct`"",
    "/AGTSVCACCOUNT=`"$agentSvcAcct`"",
    "/SQLSVCSTARTUPTYPE=Automatic",
    "/AGTSVCSTARTUPTYPE=Automatic",
    "/SECURITYMODE=SQL",
    "/SAPWD=`"$saInstallPwd`"",
    "/SQLSYSADMINACCOUNTS=`"$sysadminsForSetup`"",
    "/SQLSVCINSTANTFILEINIT=True",
    "/SQLUSERDBDIR=`"$($cfg.Paths.Data)`"",
    "/SQLUSERDBLOGDIR=`"$($cfg.Paths.Log)`"",
    "/SQLBACKUPDIR=`"$($cfg.Paths.Backup)`"",
    "/SQLTEMPDBDIR=`"$($cfg.Paths.TempDbData)`"",
    "/SQLTEMPDBLOGDIR=`"$($cfg.Paths.TempDbLog)`"",
    "/SQLTEMPDBFILECOUNT=$($cfg.SqlSetup.TempDbFileCount)",
    "/SQLTEMPDBFILESIZE=$($cfg.SqlSetup.TempDbFileSizeMB)",
    "/SQLTEMPDBFILEGROWTH=$($cfg.SqlSetup.TempDbFileGrowthMB)",
    "/SQLTEMPDBLOGFILESIZE=$($cfg.SqlSetup.TempDbLogSizeMB)",
    "/SQLTEMPDBLOGFILEGROWTH=$($cfg.SqlSetup.TempDbLogGrowthMB)",
    "/UpdateEnabled=False",
    "/INDICATEPROGRESS"
)

if ($productKey) {
    $setupArgs += "/PID=`"$productKey`""
}

# Built-in and virtual accounts take no password argument.
if (-not $sqlSvcBuiltIn) {
    $setupArgs += "/SQLSVCPASSWORD=`"$sqlSvcPwd`""
}
if (-not $agentSvcBuiltIn) {
    $setupArgs += "/AGTSVCPASSWORD=`"$agentSvcPwd`""
}

Write-Host "Installing SQL Server $SqlVersion instance $instanceName..."
$setup = Start-Process -FilePath $setupExe -ArgumentList $setupArgs -Verb RunAs -Wait -PassThru

if ($setup.ExitCode -ne 0 -and $setup.ExitCode -ne 3010) {
    throw "SQL Server setup failed with exit code $($setup.ExitCode). Check SQL setup logs."
}
if ($setup.ExitCode -eq 3010) { $rebootRequired = $true }

if ($cuExe) {
    Write-Host "Applying SQL Server cumulative update $(Split-Path -Path $cuExe -Leaf)..."
    $cuArgs = @(
        "/quiet",
        "/IAcceptSQLServerLicenseTerms",
        "/Action=Patch",
        "/InstanceName=$instanceName"
    )

    $cu = Start-Process -FilePath $cuExe -ArgumentList $cuArgs -Wait -PassThru

    if ($cu.ExitCode -ne 0 -and $cu.ExitCode -ne 3010) {
        throw "SQL Server CU failed with exit code $($cu.ExitCode)."
    }
    if ($cu.ExitCode -eq 3010) { $rebootRequired = $true }
}

if ($cfg.SqlSetup.TcpPort -gt 0) {
    Write-Host "Setting static TCP port $($cfg.SqlSetup.TcpPort)..."
    Set-SqlTcpPort -InstanceName $instanceName -TcpPort $cfg.SqlSetup.TcpPort
}

}   # end of the steps skipped by -SkipSetup

###############################################################################
# Locate sqlcmd and confirm what was installed.
###############################################################################
$sqlcmdExe = Get-Command sqlcmd.exe -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty Source -First 1

if (-not $sqlcmdExe) {
    $sqlcmdExe = Get-ChildItem "C:\Program Files\Microsoft SQL Server" `
        -Recurse `
        -Filter sqlcmd.exe `
        -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty FullName -First 1
}

if (-not $sqlcmdExe) {
    throw "sqlcmd.exe was not found."
}

$sqlcmdBaseArgs = @('-S', $sqlInstance, '-E', '-b')

# The sqlcmd that ships with SQL Server 2025 encrypts by default and rejects
# the instance's self-signed certificate unless -C is passed.
if ([bool](Get-ConfigValue -Table $cfg.SqlSetup -Key 'SqlcmdTrustServerCertificate' -Default $true)) {
    $sqlcmdBaseArgs += '-C'
}

$actualBuild = Invoke-SqlcmdScalar -SqlcmdExe $sqlcmdExe -BaseArgs $sqlcmdBaseArgs `
    -Query "SELECT CONVERT(nvarchar(50), SERVERPROPERTY('ProductVersion'));"
$actualEdition = Invoke-SqlcmdScalar -SqlcmdExe $sqlcmdExe -BaseArgs $sqlcmdBaseArgs `
    -Query "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('Edition'));"

Write-Host "Installed build: $actualBuild ($actualEdition)"

$actualVersion = [version]$actualBuild
if ($actualVersion.Major -ne $expectedMajor) {
    throw "Installed instance is major version $($actualVersion.Major), expected $expectedMajor for SQL Server $SqlVersion."
}

if ($expectedBuild -and $actualVersion -lt [version]$expectedBuild) {
    $msg = "Installed build $actualBuild is lower than the expected build $expectedBuild. Check the CU applied."
    Write-Warning $msg
    $warnings.Add($msg)
}

if ($actualEdition -like '*Evaluation*') {
    $msg = "Instance is running Evaluation edition (expires 180 days after install). Set $verSection.ProductKey if this is not intended."
    Write-Warning $msg
    $warnings.Add($msg)
}
elseif (-not $productKey -and -not $allowEmbeddedKey) {
    $msg = "Expected Evaluation edition (no product key configured), but the instance is $actualEdition."
    Write-Warning $msg
    $warnings.Add($msg)
}

###############################################################################
# Calculate memory and MAXDOP if left as 0.
###############################################################################
$totalMemMB = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
$logicalCpu = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors

$maxMemMB = [int]$cfg.SqlSettings.MaxServerMemoryMB
if ($maxMemMB -le 0) {
    if ($totalMemMB -le 16384) {
        $maxMemMB = [Math]::Max(1024, $totalMemMB - 4096)
    }
    elseif ($totalMemMB -le 65536) {
        $maxMemMB = $totalMemMB - 8192
    }
    else {
        $maxMemMB = $totalMemMB - [Math]::Max(16384, [int]($totalMemMB * 0.10))
    }
}

$maxDop = [int]$cfg.SqlSettings.MaxDop
if ($maxDop -le 0) {
    $maxDop = [Math]::Min(8, $logicalCpu)
}

###############################################################################
# Custom post-install script. A failure here fails the build.
###############################################################################
$sqlcmdVariables = @{
    MaxServerMemoryMB       = [string]$maxMemMB
    MaxDop                  = [string]$maxDop
    CostThreshold           = [string]$cfg.SqlSettings.CostThreshold
    OptimizeForAdHoc        = [string]$cfg.SqlSettings.OptimizeForAdHoc
    BackupCompression       = [string]$cfg.SqlSettings.BackupCompression
    RemoteAdminConnections  = [string]$cfg.SqlSettings.RemoteAdminConnections
    BlockedProcessThreshold = [string]$cfg.SqlSettings.BlockedProcessThreshold
    TempDbDataSizeMB        = [string]$tempDataMB
    TempDbDataGrowthMB      = [string]$tempDataGrowthMB
    TempDbLogSizeMB         = [string]$tempLogMB
    TempDbLogGrowthMB       = [string]$tempLogGrowthMB
}

if ($runCustom) {
    Write-Host "Running the custom post-install script..."
    Invoke-SqlcmdFile -SqlcmdExe $sqlcmdExe -BaseArgs $sqlcmdBaseArgs `
        -ScriptPath $customSql -Variables $sqlcmdVariables `
        -Description "Custom post-install SQL"
}
else {
    Write-Host "Custom post-install script skipped (PostBuild.RunCustomScript is off)."
}

###############################################################################
# Verification. A failure is reported as a warning.
###############################################################################
if ($runVerify) {
    try {
        Write-Host "Running verification..."

        $verifyBuild = $expectedBuild
        if (-not $verifyBuild) {
            # An empty value would delete the environment variable, so pass a placeholder.
            $verifyBuild = 'NONE'
        }

        $verifyVariables = @{
            ExpectedMajorVersion = [string]$expectedMajor
            ExpectedBuild        = [string]$verifyBuild
            ExpectedMaxMemory    = [string]$maxMemMB
            ExpectedMaxDop       = [string]$maxDop
            ExpectedTempDbDataMB       = [string]$tempDataMB
            ExpectedTempDbDataGrowthMB = [string]$tempDataGrowthMB
            ExpectedTempDbLogMB        = [string]$tempLogMB
            ExpectedTempDbLogGrowthMB  = [string]$tempLogGrowthMB
            ExpectedCostThreshold      = [string]$cfg.SqlSettings.CostThreshold
            ExpectedOptimizeForAdHoc   = [string]$cfg.SqlSettings.OptimizeForAdHoc
            ExpectedBackupCompression  = [string]$cfg.SqlSettings.BackupCompression
            ExpectedRemoteAdmin        = [string]$cfg.SqlSettings.RemoteAdminConnections
            ExpectedBlockedProcess     = [string]$cfg.SqlSettings.BlockedProcessThreshold
        }

        $verifyOutput = @(Invoke-SqlcmdFile -SqlcmdExe $sqlcmdExe -BaseArgs $sqlcmdBaseArgs `
            -ScriptPath $verifySql -Variables $verifyVariables `
            -ExtraArgs @('-W', '-s', '|') `
            -Description "Verification SQL" -Capture)

        $failedChecks = @($verifyOutput | Where-Object { [string]$_ -match '\|FAIL\|' })
        if ($failedChecks.Count -gt 0) {
            $msg = "Verification reported $($failedChecks.Count) failed check(s). See the output above."
            Write-Warning $msg
            $warnings.Add($msg)
        }
        else {
            Write-Host "Verification: no failed checks."
        }
    }
    catch {
        $msg = "Verification step failed: $($_.Exception.Message)"
        Write-Warning $msg
        $warnings.Add($msg)
    }
}

if ($installSsms) {
    try {
        Write-Host "Installing SSMS from $ssmsExe..."
        $ssms = Start-Process -FilePath $ssmsExe -ArgumentList $ssmsArgs -Wait -PassThru

        if ($ssms.ExitCode -ne 0 -and $ssms.ExitCode -ne 3010) {
            throw "SSMS installer exit code $($ssms.ExitCode)."
        }
        if ($ssms.ExitCode -eq 3010) { $rebootRequired = $true }
    }
    catch {
        $msg = "SSMS install failed: $($_.Exception.Message)"
        Write-Warning $msg
        $warnings.Add($msg)
    }
}

if ($rebootRequired) {
    $warnings.Add("A reboot is required to finish the installation.")
}

Write-Host ""
Write-Host "SQL Server $SqlVersion build completed. Build $actualBuild, $actualEdition."
if (-not $SkipSetup) {
    Write-Host "Generated sa password: $saInstallPwd"
    Write-Host "Store that in the password vault now, unless your custom script changed it."
}

if ($warnings.Count -gt 0) {
    Write-Host ""
    Write-Host "Warnings ($($warnings.Count)):"
    foreach ($w in $warnings) {
        Write-Warning $w
    }
}
