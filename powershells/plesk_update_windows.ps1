#Requires -Version 5.1
# ==========================================================
# Script      : plesk_update_windows.ps1
# Description : Checks the installed Plesk for Windows version (plesk.exe version) against
#               the target build and, only with -Apply, upgrades the installed components with
#               plesk-installer.exe (--select-release-id ... --upgrade-installed-components).
#               Default mode is check-only. An optional metrics URL is read for logging only.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.3.0
# Usage       : plesk_update_windows.ps1 [-Apply] [-DryRun] [-TargetVersion <ver>]
#               [-ReleaseId <id>] [-InstallerPath <path>] [-MetricsUrl <url>]
#               [-ShowHelp] [-ShowVersion]
# Options     : -Apply           run the upgrade when the local version is older than the target
#               -DryRun          with -Apply, log the installer command without running it
#               -TargetVersion   build version to reach (default 18.0.83.1)
#               -ReleaseId       Plesk release ID for the installer (default PANEL_18_0_83_WIN)
#               -InstallerPath   path of plesk-installer.exe (default C:\Temp\plesk-installer.exe;
#                                downloaded from installer-win.plesk.com when missing)
#               -MetricsUrl      optional metrics URL; logged for comparison only
#               -ShowHelp        print usage and options
#               -ShowVersion     print script version
# Requires    : Windows PowerShell 5.1+, administrator rights, Plesk for Windows, internet access
#               to installer-win.plesk.com (only when the installer is missing)
# Exit codes  : 0 OK (up to date, or upgrade applied), 1 error, 2 usage,
#               3 dependency (Plesk or installer not found), 4 permission (not administrator)
# Files       : C:\Temp\plesk-installer.exe (when downloaded)
# ==========================================================

[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$DryRun,
    [string]$TargetVersion = '18.0.83.1',
    [string]$ReleaseId = 'PANEL_18_0_83_WIN',
    [string]$InstallerPath = 'C:\Temp\plesk-installer.exe',
    [string]$MetricsUrl = '',
    [switch]$ShowHelp,
    [switch]$ShowVersion
)

$SCRIPT_VERSION = '1.3.0'
$SCRIPT_NAME    = 'plesk_update_windows'
$INSTALLER_URL  = 'https://installer-win.plesk.com/plesk-installer.exe'

# Loader: same bootstrap style as the other TSL3 PowerShell scripts.
try { iex (irm 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1') } catch { }
if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { param([string]$Name, [string[]]$Arguments = @()) }
    function Stop-Tsl3Run  { param([int]$ExitCode = 0) }
    function Write-Tsl3Info    { param([string]$Message) Write-Host "[INFO] $Message" }
    function Write-Tsl3Success { param([string]$Message) Write-Host "[SUCCESS] $Message" -ForegroundColor Green }
    function Write-Tsl3Warning { param([string]$Message) Write-Host "[WARNING] $Message" -ForegroundColor Yellow }
    function Write-Tsl3Error   { param([string]$Message) Write-Host "[ERROR] $Message" -ForegroundColor Red }
    function Write-Tsl3LogOnly { param([string]$Message) }
}

# Function    : Show-Usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : none
function Show-Usage {
    @"
Usage: plesk_update_windows.ps1 [-Apply] [-DryRun] [-TargetVersion <ver>] [-ReleaseId <id>] [-InstallerPath <path>] [-MetricsUrl <url>]
Options:
  -Apply           Upgrade installed components when the local version is older than the target
  -DryRun          With -Apply: log the installer command without running it
  -TargetVersion   Target build version (default 18.0.83.1)
  -ReleaseId       Plesk release ID (default PANEL_18_0_83_WIN)
  -InstallerPath   Path of plesk-installer.exe (downloaded when missing)
  -MetricsUrl      Optional metrics URL, logged for comparison only
  -ShowHelp        Show this help
  -ShowVersion     Show script version
"@
}

# Function    : Test-IsAdmin
# Description : Checks whether the current process runs elevated.
# Arguments   : none
# Returns     : $true or $false
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Function    : Find-PleskExe
# Description : Locates plesk.exe on this server.
# Arguments   : none
# Returns     : full path or $null
function Find-PleskExe {
    foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

# Function    : Get-LocalPleskVersion
# Description : Reads the installed version from the "Product version" line of "plesk.exe version".
#               Falls back to the file version of plesk.exe. Keeps only the numeric part.
# Arguments   : $1 - full path of plesk.exe
# Returns     : [version] or $null
function Get-LocalPleskVersion {
    param([string]$Exe)
    $global:PleskVersionTried = @()
    if (-not $Exe) { return $null }

    $global:PleskVersionTried += 'plesk.exe version (Product version line)'
    try {
        $text = (& $Exe version 2>&1 | Out-String)
        if ($text -match 'Product version:\s*Plesk Obsidian\s+(\d+\.\d+\.\d+(?:\.\d+)?)') { return [version]$Matches[1] }
        if ($text -match 'Product version:\s*\S*\s*(\d+\.\d+\.\d+(?:\.\d+)?)') { return [version]$Matches[1] }
    } catch { }

    $global:PleskVersionTried += "file ProductVersion of $Exe"
    $info = (Get-Item -LiteralPath $Exe).VersionInfo
    foreach ($raw in @($info.ProductVersion, $info.FileVersion)) {
        if ($raw -and "$raw" -match '(\d+\.\d+\.\d+(?:\.\d+)?)') { return [version]$Matches[1] }
    }
    return $null
}

# Function    : Get-MetricsVersion
# Description : Reads the version from a plesk_version_info metric (logging and comparison only).
# Arguments   : $1 - metrics URL
# Returns     : [version] or $null; never throws
function Get-MetricsVersion {
    param([string]$Url)
    try {
        $text = (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop).Content
        $line = ($text -split "`n" | Where-Object { $_ -like 'plesk_version_info*' } | Select-Object -First 1)
        if ($line -match 'version="[^"]*?(\d+\.\d+\.\d+(?:\.\d+)?)') { return [version]$Matches[1] }
    } catch {
        Write-Tsl3Warning "Metrics URL not readable: $($_.Exception.Message)"
    }
    return $null
}

# Function    : Get-InstallerPath
# Description : Returns the path of plesk-installer.exe, downloading it when it is missing.
# Arguments   : $1 - wanted path of the installer
# Returns     : full path or $null
function Get-InstallerPath {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) { return $Path }
    Write-Tsl3Info "Installer not found at $Path, downloading from $INSTALLER_URL"
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $INSTALLER_URL -OutFile $Path -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
        return $Path
    } catch {
        Write-Tsl3Error "Could not download the installer: $($_.Exception.Message)"
        return $null
    }
}

# Function    : Invoke-PleskUpgrade
# Description : Runs plesk-installer.exe to upgrade the installed components to the release.
#               Honors -DryRun.
# Arguments   : $1 - full path of plesk-installer.exe
# Returns     : installer exit code (0 when dry run)
function Invoke-PleskUpgrade {
    param([string]$Installer)
    $installerArgs = @('--select-release-id', $ReleaseId, '--upgrade-installed-components', '--enable-xml-output')
    if ($DryRun) {
        Write-Tsl3Info "[DRY RUN] would run: `"$Installer`" $($installerArgs -join ' ')"
        return 0
    }
    Write-Tsl3Info "Running Plesk installer: `"$Installer`" $($installerArgs -join ' ')"
    $proc = Start-Process -FilePath $Installer -ArgumentList $installerArgs -Wait -PassThru -NoNewWindow
    return $proc.ExitCode
}

# Function    : Invoke-Main
# Description : Reads the local version, compares it with the target and upgrades when requested.
# Arguments   : none
# Returns     : exit code
function Invoke-Main {
    if ($ShowHelp)    { Show-Usage; return 0 }
    if ($ShowVersion) { Write-Output "$SCRIPT_NAME $SCRIPT_VERSION"; return 0 }

    if (-not (Test-IsAdmin)) {
        Write-Tsl3Error 'Administrator rights are required.'
        return 4
    }
    $target = $null
    try { $target = [version]$TargetVersion } catch {
        Write-Tsl3Error "Invalid -TargetVersion: $TargetVersion"
        return 2
    }
    if ($ReleaseId -notmatch '^[A-Za-z0-9_]+$') {
        Write-Tsl3Error "Invalid -ReleaseId: $ReleaseId"
        return 2
    }

    $exe = Find-PleskExe
    if (-not $exe) {
        Write-Tsl3Error 'plesk.exe was not found on this server.'
        return 3
    }
    Write-Tsl3Info "plesk.exe: $exe"

    $current = Get-LocalPleskVersion -Exe $exe
    if (-not $current) {
        Write-Tsl3Error 'Could not read the installed Plesk version from this server. Sources checked:'
        foreach ($item in $global:PleskVersionTried) { Write-Tsl3Error "  - $item" }
        return 1
    }
    Write-Tsl3Info "Local version: $current  |  Target: $target  |  Release: $ReleaseId"

    if ($MetricsUrl) {
        $metric = Get-MetricsVersion -Url $MetricsUrl
        if ($metric) {
            if ($metric -eq $current) { Write-Tsl3Info "Metrics agree with local version ($metric)." }
            else { Write-Tsl3Warning "Metrics report $metric but local version is $current. Local value is used." }
        }
    }

    if ($current -ge $target) {
        Write-Tsl3Success 'Plesk is already at or above the target version. Nothing to do.'
        return 0
    }

    if (-not $Apply) {
        Write-Tsl3Warning "Update required ($current -> $target). Run again with -Apply to install it."
        return 0
    }

    $installer = Get-InstallerPath -Path $InstallerPath
    if (-not $installer) { return 3 }

    $code = Invoke-PleskUpgrade -Installer $installer
    if ($code -ne 0) {
        Write-Tsl3Error "Plesk installer finished with exit code $code. Check the installer XML output and the Plesk logs."
        return 1
    }
    if ($DryRun) { Write-Tsl3Info 'Dry run finished. No changes were made.'; return 0 }

    $after = Get-LocalPleskVersion -Exe $exe
    if ($after -and $after -ge $target) {
        Write-Tsl3Success "Plesk updated to $after."
        return 0
    }
    Write-Tsl3Error "Installer returned success, but the version is still $after (target $target). The release may not contain this build yet."
    return 1
}

# Main
Start-Tsl3Run -Name $SCRIPT_NAME -Arguments @($PSBoundParameters.Keys | ForEach-Object { "-$_" })
$exitCode = 1
try {
    Write-Tsl3Info "[$SCRIPT_NAME] version $SCRIPT_VERSION started."
    $exitCode = Invoke-Main
} catch {
    Write-Tsl3Error "Unexpected error: $($_.Exception.Message)"
    $exitCode = 1
} finally {
    Stop-Tsl3Run -ExitCode $exitCode
}
exit $exitCode