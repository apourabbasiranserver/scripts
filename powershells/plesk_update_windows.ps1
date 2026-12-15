#Requires -Version 5.1
# ==========================================================
# Script      : plesk_update_windows.ps1
# Description : Checks the installed Plesk for Windows version against the target
#               release (default 18.0.83 Update 1) and, only with -Apply, runs the
#               Plesk updater. Default mode is check-only.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : plesk_update_windows.ps1 [-Apply] [-DryRun] [-TargetVersion <ver>]
#               [-UpdaterArgs <args>] [-ShowHelp] [-ShowVersion]
# Options     : -Apply          run the update when the installed version is older than the target
#               -DryRun         with -Apply, log the update command without running it
#               -TargetVersion  build version to reach (default 18.0.83.1)
#               -UpdaterArgs    arguments passed to the Plesk updater (VERIFY before use)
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
    [switch]$ShowHelp,
    [switch]$ShowVersion
)

$SCRIPT_VERSION = '1.0.0'
$SCRIPT_NAME    = 'plesk_update_windows'

# Loader: same bootstrap style as the other TSL3 PowerShell scripts.
try { iex (irm 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1') } catch { }
if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { param([string]$Name, [string[]]$Arguments = @()) }
    function Stop-Tsl3Run  { param([int]$ExitCode = 0) }
}

# Function    : Show-Usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : none
function Show-Usage {
    @"
Usage: plesk_update_windows.ps1 [-Apply] [-DryRun] [-TargetVersion <ver>] [-UpdaterArgs <args>]
Options:
  -Apply           Run the update if the installed version is older than the target
  -DryRun          With -Apply: log the update command without running it
  -TargetVersion   Target build version (default 18.0.83.1)
  -UpdaterArgs     Arguments for the Plesk updater (verify on a test server first)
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
# Description : Finds the Plesk installation folder from the registry, then from the default paths.
# Arguments   : none
# Returns     : folder path or $null
# Note        : The registry value name is the expected one; confirm it on a test server.
function Get-PleskRoot {
    $key = 'HKLM:\SOFTWARE\WOW6432Node\PLESK\PSA Config\Config'
    $root = (Get-ItemProperty -Path $key -Name 'PRODUCT_ROOT_D' -ErrorAction SilentlyContinue).PRODUCT_ROOT_D
    if ($root -and (Test-Path -LiteralPath $root)) { return $root }
    foreach ($candidate in @("${env:ProgramFiles(x86)}\Plesk", "$env:ProgramFiles\Plesk")) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

# Function    : Get-PleskVersion
# Description : Reads the installed Plesk build version as [version].
# Arguments   : $1 - Plesk root folder
# Returns     : [version] or $null
function Get-PleskVersion {
    param([string]$Root)
    $key = 'HKLM:\SOFTWARE\WOW6432Node\PLESK\PSA Config\Config'
    $raw = (Get-ItemProperty -Path $key -Name 'PRODUCT_VERSION' -ErrorAction SilentlyContinue).PRODUCT_VERSION
    if (-not $raw) {
        $exe = Join-Path $Root 'admin\bin\plesk.exe'
        if (Test-Path -LiteralPath $exe) { $raw = (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion }
    }
    # Keep only the numeric part, e.g. "18.0.83.0 (build ...)" -> 18.0.83.0
    if ($raw -match '(\d+\.\d+\.\d+(\.\d+)?)') { return [version]$Matches[1] }
    return $null
}

# Function    : Invoke-PleskUpdate
# Description : Runs the Plesk updater and returns its exit code. Honors -DryRun.
# Arguments   : $1 - Plesk root folder
# Returns     : updater exit code (0 when dry run)
# Note        : The updater path and arguments are NOT verified against the vendor docs.
#               Confirm them on a test server before the first -Apply run.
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
# Description : Runs the check and, when requested, the update.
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

    $current = Get-PleskVersion -Root $root
    if (-not $current) {
        Write-Tsl3Error 'Could not read the installed Plesk version.'
        return 1
    }
    Write-Tsl3Info "Installed: $current  |  Target: $target"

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

    $after = Get-PleskVersion -Root $root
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