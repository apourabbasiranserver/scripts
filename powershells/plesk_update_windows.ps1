#Requires -Version 5.1
# ==========================================================
# Script      : plesk_update_windows.ps1
# Description : Reads the installed Plesk for Windows version from this server,
#               compares it with the target release and, only with -Apply, runs the
#               Plesk updater. Default mode is check-only.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.1.0
# Usage       : plesk_update_windows.ps1 [-Apply] [-DryRun] [-TargetVersion <ver>]
#               [-UpdaterArgs <args>] [-MetricsUrl <url>] [-ShowHelp] [-ShowVersion]
# Options     : -Apply          run the update when the local version is older than the target
#               -DryRun         with -Apply, log the update command without running it
#               -TargetVersion  build version to reach (default 18.0.83.1)
#               -UpdaterArgs    arguments for the Plesk updater (VERIFY on a test server)
#               -MetricsUrl     optional metrics URL; its plesk_version_info value is logged for comparison only
#               -ShowHelp       print usage and options
#               -ShowVersion    print script version
# Requires    : Windows PowerShell 5.1+, administrator rights, Plesk for Windows
# Exit codes  : 0 OK (up to date, or update applied), 1 error, 2 usage,
#               3 dependency (Plesk not found), 4 permission (not administrator)
# Files       : none
# ==========================================================

[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$DryRun,
    [string]$TargetVersion = '18.0.83.1',
    [string]$UpdaterArgs = '--select-release-current --install-component plesk',
    [string]$MetricsUrl = '',
    [switch]$ShowHelp,
    [switch]$ShowVersion
)

$SCRIPT_VERSION = '1.1.0'
$SCRIPT_NAME    = 'plesk_update_windows'

# Loader: same bootstrap style as the other TSL3 PowerShell scripts.
try { iex (irm 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1') } catch { }
if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { param([string]$Name, [string[]]$Arguments = @()) }
    function Stop-Tsl3Run  { param([int]$ExitCode = 0) }
    function Write-Tsl3Info    { param([string]$Message) Write-Host "[INFO] $Message" }
    function Write-Tsl3Success { param([string]$Message) Write-Host "[SUCCESS] $Message" -ForegroundColor Green }
    function Write-Tsl3Warning { param([string]$Message) Write-Host "[WARNING] $Message" -ForegroundColor Yellow }
    function Write-Tsl3Error   { param([string]$Message) Write-Host "[ERROR] $Message" -ForegroundColor Red }
}

# Function    : Show-Usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : none
function Show-Usage {
    @"
Usage: plesk_update_windows.ps1 [-Apply] [-DryRun] [-TargetVersion <ver>] [-UpdaterArgs <args>] [-MetricsUrl <url>]
Options:
  -Apply           Run the update if the local version is older than the target
  -DryRun          With -Apply: log the update command without running it
  -TargetVersion   Target build version (default 18.0.83.1)
  -UpdaterArgs     Arguments for the Plesk updater (verify on a test server first)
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

# Function    : Get-PleskRoot
# Description : Finds the Plesk installation folder on this server.
# Arguments   : none
# Returns     : folder path or $null
function Get-PleskRoot {
    $keys = @('HKLM:\SOFTWARE\WOW6432Node\PLESK\PSA Config\Config', 'HKLM:\SOFTWARE\PLESK\PSA Config\Config')
    foreach ($key in $keys) {
        $root = (Get-ItemProperty -Path $key -Name 'PRODUCT_ROOT_D' -ErrorAction SilentlyContinue).PRODUCT_ROOT_D
        if ($root -and (Test-Path -LiteralPath $root)) { return $root }
    }
    foreach ($candidate in @("${env:ProgramFiles(x86)}\Plesk", "$env:ProgramFiles\Plesk")) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

# Function    : Get-LocalPleskVersion
# Description : Reads the installed Plesk version from this server. Tries the registry,
#               then the plesk.exe file version. Keeps only the numeric part (18.0.83.0).
# Arguments   : $1 - Plesk root folder
# Returns     : [version] or $null
function Get-LocalPleskVersion {
    param([string]$Root)
    $raw = $null
    foreach ($key in @('HKLM:\SOFTWARE\WOW6432Node\PLESK\PSA Config\Config', 'HKLM:\SOFTWARE\PLESK\PSA Config\Config')) {
        $raw = (Get-ItemProperty -Path $key -Name 'PRODUCT_VERSION' -ErrorAction SilentlyContinue).PRODUCT_VERSION
        if ($raw) { break }
    }
    if (-not $raw) {
        $exe = Join-Path $Root 'admin\bin\plesk.exe'
        if (Test-Path -LiteralPath $exe) { $raw = (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion }
    }
    if ($raw -and "$raw" -match '(\d+\.\d+\.\d+(\.\d+)?)') { return [version]$Matches[1] }
    return $null
}

# Function    : Get-MetricsVersion
# Description : Reads the version from a plesk_version_info metric (for logging/comparison only).
# Arguments   : $1 - metrics URL
# Returns     : [version] or $null; never throws
function Get-MetricsVersion {
    param([string]$Url)
    try {
        $text = (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop).Content
        $line = ($text -split "`n" | Where-Object { $_ -like 'plesk_version_info*' } | Select-Object -First 1)
        if ($line -match 'Plesk Obsidian (\d+\.\d+\.\d+(\.\d+)?)') { return [version]$Matches[1] }
    } catch {
        Write-Tsl3Warning "Metrics URL not readable: $($_.Exception.Message)"
    }
    return $null
}

# Function    : Invoke-PleskUpdate
# Description : Runs the Plesk updater and returns its exit code. Honors -DryRun.
# Arguments   : $1 - Plesk root folder
# Returns     : updater exit code (0 when dry run)
# Note        : Updater path and arguments are NOT verified against vendor docs.
function Invoke-PleskUpdate {
    param([string]$Root)
    $updater = Join-Path $Root 'admin\bin\autoinstaller.exe'
    if (-not (Test-Path -LiteralPath $updater)) {
        Write-Tsl3Error "Plesk updater not found: $updater"
        return 3
    }
    if ($DryRun) {
        Write-Tsl3Info "[DRY RUN] would run: `"$updater`" $UpdaterArgs"
        return 0
    }
    Write-Tsl3Info "Running Plesk updater: `"$updater`" $UpdaterArgs"
    $proc = Start-Process -FilePath $updater -ArgumentList $UpdaterArgs -Wait -PassThru -NoNewWindow
    return $proc.ExitCode
}

# Function    : Invoke-Main
# Description : Reads the local version, compares it with the target and updates when requested.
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

    $root = Get-PleskRoot
    if (-not $root) {
        Write-Tsl3Error 'Plesk for Windows was not found on this server.'
        return 3
    }
    Write-Tsl3Info "Plesk root: $root"

    $current = Get-LocalPleskVersion -Root $root
    if (-not $current) {
        Write-Tsl3Error 'Could not read the installed Plesk version from this server.'
        return 1
    }
    Write-Tsl3Info "Local version: $current  |  Target: $target"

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

    $code = Invoke-PleskUpdate -Root $root
    if ($code -ne 0) {
        Write-Tsl3Error "Plesk updater finished with exit code $code."
        return 1
    }
    if ($DryRun) { Write-Tsl3Info 'Dry run finished. No changes were made.'; return 0 }

    $after = Get-LocalPleskVersion -Root $root
    if ($after -and $after -ge $target) {
        Write-Tsl3Success "Plesk updated to $after."
        return 0
    }
    Write-Tsl3Error "Updater returned success, but the version is still $after. Check the Plesk logs."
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