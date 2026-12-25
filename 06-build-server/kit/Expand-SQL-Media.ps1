# Extracts the SQL Server ISO for one version into its media folder.
# Paths come from SQLServerBuildConfig.psd1 (SourceFolder, SqlIso,
# CumulativeUpdateExe and SqlMediaRoot).
#
# When Versions.<ver>.SourceFolder is set, the ISO and the CU are first copied
# from that share to the local SqlIso and CumulativeUpdateExe folders.
# The copy is skipped for a file that is already there with the same size and
# time stamp, so a re-run does not copy them again.
#
#   .\Expand-SQL-Media.ps1 -SqlVersion 2022
#   .\Expand-SQL-Media.ps1 -SqlVersion 2025
param(
    [Parameter(Mandatory = $true)]
    [string]$SqlVersion,

    [string]$ConfigPath = ".\SQLServerBuildConfig.psd1",

    # Use a different ISO file name without editing the config.
    # A local path skips the copy; a path on a share is copied first.
    [string]$IsoPath = '',

    # Use the local ISO and CU as they are, without copying from SourceFolder.
    [switch]$SkipCopy
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Test-MediaHasEmbeddedKey {
    # True if x64\DefaultSetup.ini carries a real product key. Setup uses that
    # key when no /PID is passed, so the media would not install Evaluation.
    # The all-zero key is the Evaluation key and does not count.
    # The same function is in SQLServerOfflineInstall.ps1; keep them in step.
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

function Copy-FromShare {
    # Copies one file to a local folder with robocopy, keeping its name.
    # robocopy skips a file whose size and time stamp already match, so a
    # re-run is quick. /J = unbuffered I/O, recommended for large files.
    param([string]$SourceFile, [string]$DestFolder)

    $srcDir = (Split-Path -Path $SourceFile -Parent).TrimEnd('\')
    $name   = Split-Path -Path $SourceFile -Leaf
    $dstDir = $DestFolder.TrimEnd('\')

    if (-not (Test-Path -LiteralPath $dstDir)) {
        New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
    }

    Write-Host "Copying $name from $srcDir to $dstDir..."
    # Out-Host: otherwise robocopy's output becomes part of the return value.
    robocopy $srcDir $dstDir $name /J /R:2 /W:5 /NDL /NJH | Out-Host
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy failed with exit code $LASTEXITCODE copying $SourceFile."
    }

    return (Join-Path $dstDir $name)
}

function Find-ShareFile {
    # Looks in $Folder (and two levels of subfolders) for a file.
    # 1. A file named exactly $PreferredName wins.
    # 2. Otherwise exactly one file matching $Filter is used.
    # 3. Otherwise it stops and lists what it found, because guessing between
    #    several ISOs or CUs could install the wrong edition or build.
    param([string]$Folder, [string]$Filter, [string]$PreferredName, [string]$What, [string]$Setting)

    $found = @(Get-ChildItem -LiteralPath $Folder -Recurse -Depth 2 -File -Filter $Filter -ErrorAction Stop)

    if ($PreferredName) {
        $exact = @($found | Where-Object { $_.Name -eq $PreferredName })
        if ($exact.Count -ge 1) { return $exact[0].FullName }
    }

    if ($found.Count -eq 1) { return $found[0].FullName }

    if ($found.Count -eq 0) {
        throw "No $What ($Filter) found in $Folder."
    }

    $list = ($found | ForEach-Object { "  $($_.FullName)" }) -join "`n"
    throw "Several $What files in $Folder and none is named '$PreferredName' (from $Setting):`n$list`nSet $Setting to the one you want, or pass its path."
}

$cfg = Import-PowerShellDataFile -Path $ConfigPath

if (-not $cfg.Versions.ContainsKey($SqlVersion)) {
    $valid = ($cfg.Versions.Keys | Sort-Object) -join ', '
    throw "SQL version '$SqlVersion' is not defined in the config. Valid values: $valid."
}

$ver       = $cfg.Versions[$SqlVersion]
$dest      = [string]$ver['SqlMediaRoot']
$localIso  = [string]$ver['SqlIso']
$localCu   = if ($ver.ContainsKey('CumulativeUpdateExe')) { [string]$ver['CumulativeUpdateExe'] } else { '' }
$shareDir  = if ($ver.ContainsKey('SourceFolder')) { [string]$ver['SourceFolder'] } else { '' }

if (-not $dest)     { throw "Versions.$SqlVersion.SqlMediaRoot is blank in $ConfigPath." }
if (-not $localIso) { throw "Versions.$SqlVersion.SqlIso is blank in $ConfigPath. It is also where the ISO is copied to." }

# Extracting over old media can leave files behind, such as a DefaultSetup.ini
# holding another edition's key, so insist on an empty folder. Checked before
# the copy so a full folder does not cost a multi-GB copy first.
if ((Test-Path -LiteralPath $dest) -and @(Get-ChildItem -LiteralPath $dest -Force).Count -gt 0) {
    throw "$dest already has files in it. Delete or rename that folder first, then run this again."
}

$localIsoDir = Split-Path -Path $localIso -Parent
$iso = $IsoPath

if ($iso -and $iso.StartsWith('\\') -and -not $SkipCopy) {
    # -IsoPath on a share: copy that file locally.
    if (-not (Test-Path -LiteralPath $iso -PathType Leaf)) { throw "ISO not found: $iso" }
    $iso = Copy-FromShare -SourceFile $iso -DestFolder $localIsoDir
}
elseif (-not $iso -and $shareDir -and -not $SkipCopy) {
    if (-not (Test-Path -LiteralPath $shareDir -PathType Container)) {
        throw "Versions.$SqlVersion.SourceFolder not reachable: $shareDir. Check the share and your access, or use -SkipCopy with a local ISO."
    }
    $shareIso = Find-ShareFile -Folder $shareDir -Filter '*.iso' -PreferredName (Split-Path -Path $localIso -Leaf) `
                               -What 'ISO' -Setting "Versions.$SqlVersion.SqlIso"
    $iso = Copy-FromShare -SourceFile $shareIso -DestFolder $localIsoDir
}
elseif (-not $iso) {
    $iso = $localIso
}

# The CU is copied here too, so SQLServerOfflineInstall.ps1 finds it locally.
# Only the file named in CumulativeUpdateExe is taken: ExpectedBuild is tied
# to that CU, so the script does not pick a different one by itself.
if ($localCu -and $shareDir -and -not $SkipCopy) {
    $cuName = Split-Path -Path $localCu -Leaf
    if (-not (Test-Path -LiteralPath $shareDir -PathType Container)) {
        throw "Versions.$SqlVersion.SourceFolder not reachable: $shareDir."
    }
    $shareCu = @(Get-ChildItem -LiteralPath $shareDir -Recurse -Depth 2 -File -Filter $cuName -ErrorAction Stop)
    if ($shareCu.Count -ge 1) {
        $copied = Copy-FromShare -SourceFile $shareCu[0].FullName -DestFolder (Split-Path -Path $localCu -Parent)
        Unblock-File -LiteralPath $copied
    }
    elseif (Test-Path -LiteralPath $localCu -PathType Leaf) {
        Write-Warning "$cuName is not in $shareDir; using the local copy $localCu."
    }
    else {
        $other = @(Get-ChildItem -LiteralPath $shareDir -Recurse -Depth 2 -File -Filter '*KB*.exe' -ErrorAction SilentlyContinue |
                   ForEach-Object { "  $($_.FullName)" }) -join "`n"
        if (-not $other) { $other = '  (none)' }
        throw "CU $cuName (Versions.$SqlVersion.CumulativeUpdateExe) is not in $shareDir or at $localCu. CU files on the share:`n$other`nSet CumulativeUpdateExe and ExpectedBuild to the one you want, or blank CumulativeUpdateExe to install without a CU."
    }
}

if (-not (Test-Path -LiteralPath $iso -PathType Leaf)) { throw "ISO not found: $iso" }

# Mount-DiskImage needs a full path.
$iso = (Resolve-Path -LiteralPath $iso).ProviderPath

Write-Host "Mounting $iso..."
$image = Mount-DiskImage -ImagePath $iso -PassThru
try {
    $drive = ($image | Get-Volume).DriveLetter
    if (-not $drive) { throw "The ISO mounted without a drive letter." }
    $source = "${drive}:\"

    $setupExe = Join-Path $source 'setup.exe'
    if (-not (Test-Path -LiteralPath $setupExe -PathType Leaf)) {
        throw "No setup.exe at the root of $iso. Is it a SQL Server ISO?"
    }

    # Check the ISO is the requested version (16 or 2022, 17 or 2025).
    $info = (Get-Item -LiteralPath $setupExe).VersionInfo
    $found = @($info.ProductMajorPart, $info.FileMajorPart)
    if ($found -notcontains [int]$ver['MajorVersion'] -and $found -notcontains [int]$SqlVersion) {
        throw "$iso does not look like SQL Server $SqlVersion (setup.exe version $($info.ProductVersion))."
    }

    if (-not $ver['ProductKey'] -and -not $ver['AllowEmbeddedKey'] -and (Test-MediaHasEmbeddedKey -MediaRoot $source)) {
        throw "$iso has a product key embedded (volume license media), so it would not install Evaluation. Use the Evaluation ISO, or set Versions.$SqlVersion.AllowEmbeddedKey = `$true if that edition is intended."
    }

    Write-Host "Copying SQL Server $SqlVersion media to $dest..."
    # /E = all subfolders, /A-:R = clear the read-only flag that ISO files carry
    robocopy $source $dest /E /A-:R /R:1 /W:1 /NFL /NDL
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy failed with exit code $LASTEXITCODE. Delete $dest before trying again."
    }
}
finally {
    Dismount-DiskImage -ImagePath $iso | Out-Null
}

# Clear the "came from the internet" mark that can stop a silent install.
Get-ChildItem -LiteralPath $dest -Recurse -File | Unblock-File

Write-Host ""
Write-Host "SQL Server $SqlVersion media is ready in $dest."
Write-Host "Next: .\SQLServerOfflineInstall.ps1 -SqlVersion $SqlVersion"

# robocopy returns 1 for success; do not pass that on as this script's exit code.
exit 0
