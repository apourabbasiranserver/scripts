
param(
    [switch]$Install,
    [string[]]$KB,
    [switch]$IncludePreview
)

# ==========================================================
# Script      : windows_update
# Description : Scan, download and install applicable Windows
#               software updates using the Windows Update Agent.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : .\windows_update.ps1 [-Install] [-KB KB5000001] [-IncludePreview]
# Options     : -Install         Download and install updates
#               -KB              Filter by one or more KB IDs
#               -IncludePreview  Include preview updates
# Requires    : Windows Server 2016/2019/2022/2025, PowerShell 5.1,
#               Administrator, Internet or configured WSUS access
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

$SCRIPT_VERSION = "1.0.0"
$SCRIPT_NAME = "windows_update"
$EXIT_CODE = 0

# ----------------------------------------------------------
# TSL3 Loader
# ----------------------------------------------------------

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $LOADER_URL = "https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1"

    $LOADER_CONTENT = Invoke-RestMethod -Uri $LOADER_URL -TimeoutSec 30 -ErrorAction Stop

    if (-not $LOADER_CONTENT) {
        throw "Empty loader response"
    }

    Invoke-Expression $LOADER_CONTENT
}
catch {
    Write-Warning "TSL3 loader unavailable: $($_.Exception.Message)"
}

# Loader fallback functions.
if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { }
}
if (-not (Get-Command Stop-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Stop-Tsl3Run { }
}

# Fallback logging when the central loader cannot be loaded.
foreach ($FUNCTION_NAME in @(
    "Write-Tsl3Info",
    "Write-Tsl3Success",
    "Write-Tsl3Warning",
    "Write-Tsl3Error",
    "Write-Tsl3LogOnly"
)) {
    if (-not (Get-Command $FUNCTION_NAME -ErrorAction SilentlyContinue)) {
        switch ($FUNCTION_NAME) {
            "Write-Tsl3Info" {
                function Write-Tsl3Info { param([string]$Message) Write-Host "[INFO] $Message" -ForegroundColor Cyan }
            }
            "Write-Tsl3Success" {
                function Write-Tsl3Success { param([string]$Message) Write-Host "[SUCCESS] $Message" -ForegroundColor Green }
            }
            "Write-Tsl3Warning" {
                function Write-Tsl3Warning { param([string]$Message) Write-Host "[WARNING] $Message" -ForegroundColor Yellow }
            }
            "Write-Tsl3Error" {
                function Write-Tsl3Error { param([string]$Message) Write-Host "[ERROR] $Message" -ForegroundColor Red }
            }
            "Write-Tsl3LogOnly" {
                function Write-Tsl3LogOnly { param([string]$Message) }
            }
        }
    }
}

Start-Tsl3Run -Name $SCRIPT_NAME -Arguments @($args)

# ----------------------------------------------------------
# Function: Test-Administrator
# Description: Verify elevated execution.
# Arguments: None
# Returns: Boolean
# ----------------------------------------------------------

function Test-Administrator {
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $Principal = New-Object Security.Principal.WindowsPrincipal($Identity)

    return $Principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

# ----------------------------------------------------------
# Function: Get-SystemInformation
# Description: Collect Windows operating system information.
# Arguments: None
# Returns: Operating system information object
# ----------------------------------------------------------

function Get-SystemInformation {
    $OS = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop

    return [PSCustomObject]@{
        ComputerName = $env:COMPUTERNAME
        OS           = $OS.Caption
        Version      = $OS.Version
        Build        = $OS.BuildNumber
        Architecture = $OS.OSArchitecture
        LastBoot     = $OS.LastBootUpTime
    }
}

# ----------------------------------------------------------
# Function: Get-UpdateKB
# Description: Return KB identifiers associated with an update.
# Arguments: $Update - Windows Update COM object
# Returns: KB identifier array
# ----------------------------------------------------------

function Get-UpdateKB {
    param($Update)

    $IDs = @()

    foreach ($ID in @($Update.KBArticleIDs)) {
        if ($ID) {
            $IDs += "KB$ID"
        }
    }

    return $IDs
}

# ----------------------------------------------------------
# Function: Get-ApplicableUpdates
# Description: Search and filter available software updates.
# Arguments: None
# Returns: Filtered update collection
# ----------------------------------------------------------

function Get-ApplicableUpdates {
    param(
        [string[]]$KBFilter,
        [switch]$AllowPreview
    )

    Write-Tsl3Info "Connecting to Windows Update Agent..."

    $Session = New-Object -ComObject Microsoft.Update.Session
    $Session.ClientApplicationID = "TSL3 Windows Update"

    $Searcher = $Session.CreateUpdateSearcher()

    # Use the configured update source (WSUS or Microsoft Update).
    $Searcher.Online = $true

    Write-Tsl3Info "Searching for applicable software updates..."

    $SearchResult = $Searcher.Search(
        "IsInstalled=0 and IsHidden=0 and Type='Software'"
    )

    $Updates = New-Object -ComObject Microsoft.Update.UpdateColl

    $TotalFound = $SearchResult.Updates.Count

    Write-Tsl3Info "Total updates discovered: $TotalFound"

    foreach ($Update in $SearchResult.Updates) {

        if (-not $AllowPreview -and $Update.Title -match '(?i)\bpreview\b') {
            Write-Tsl3LogOnly "Skipped preview: $($Update.Title)"
            continue
        }

        $UpdateKBs = @(Get-UpdateKB -Update $Update)

        if ($KBFilter.Count -gt 0) {
            $Matched = $false

            foreach ($FilterKB in $KBFilter) {
                if ($UpdateKBs -contains $FilterKB) {
                    $Matched = $true
                    break
                }
            }

            if (-not $Matched) {
                continue
            }
        }

        [void]$Updates.Add($Update)
    }

    return $Updates
}

# ----------------------------------------------------------
# Function: Show-UpdateList
# Description: Display update details.
# Arguments: $Updates - Update collection
# Returns: None
# ----------------------------------------------------------

function Show-UpdateList {
    param($Updates)

    $Index = 0

    foreach ($Update in $Updates) {
        $Index++

        $KBs = @(Get-UpdateKB -Update $Update)

        if ($KBs.Count -eq 0) {
            $KBText = "No KB ID"
        }
        else {
            $KBText = $KBs -join ", "
        }

        Write-Tsl3Info "[$Index/$($Updates.Count)] $($Update.Title)"
        Write-Tsl3Info "KB: $KBText"

        Write-Tsl3LogOnly "Update ID: $($Update.Identity.UpdateID)"
        Write-Tsl3LogOnly "Downloaded: $($Update.IsDownloaded)"
        Write-Tsl3LogOnly "Size: $($Update.MaxDownloadSize) bytes"
    }
}

# ----------------------------------------------------------
# Function: Install-WindowsUpdates
# Description: Download and install selected updates.
# Arguments: $Updates - Update collection
# Returns: Installation summary
# ----------------------------------------------------------

function Install-WindowsUpdates {
    param($Updates)

    $Summary = @{
        Total     = $Updates.Count
        Downloaded = 0
        Installed = 0
        Failed    = 0
        Reboot    = $false
    }

    if ($Updates.Count -eq 0) {
        Write-Tsl3Warning "No updates available for installation."
        return $Summary
    }

    Write-Tsl3Info "Accepting update EULAs..."

    foreach ($Update in $Updates) {
        if (-not $Update.EulaAccepted) {
            $Update.AcceptEula()
        }
    }

    Write-Tsl3Info "Preparing download collection..."

    $Downloader = $null
    $DownloadCollection = New-Object -ComObject Microsoft.Update.UpdateColl

    foreach ($Update in $Updates) {
        if (-not $Update.IsDownloaded) {
            [void]$DownloadCollection.Add($Update)
        }
        else {
            $Summary.Downloaded++
        }
    }

    if ($DownloadCollection.Count -gt 0) {

        Write-Tsl3Info "Downloading $($DownloadCollection.Count) updates..."

        $Downloader = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateDownloader()
        $Downloader.Updates = $DownloadCollection

        $DownloadResult = $Downloader.Download()

        Write-Tsl3Info "Download result code: $($DownloadResult.ResultCode)"

        if ($DownloadResult.ResultCode -notin 2, 3) {
            throw "Update download failed. ResultCode: $($DownloadResult.ResultCode)"
        }

        for ($I = 0; $I -lt $DownloadCollection.Count; $I++) {

            $Update = $DownloadCollection.Item($I)
            $Result = $DownloadResult.GetUpdateResult($I)

            if ($Result.ResultCode -in 2, 3) {
                $Summary.Downloaded++
            }
            else {
                Write-Tsl3Error "Download failed: $($Update.Title)"
                $Summary.Failed++
            }
        }
    }

    $InstallCollection = New-Object -ComObject Microsoft.Update.UpdateColl

    foreach ($Update in $Updates) {

        if ($Update.IsDownloaded) {
            [void]$InstallCollection.Add($Update)
        }
    }

    if ($InstallCollection.Count -eq 0) {
        throw "No successfully downloaded updates are available for installation."
    }

    Write-Tsl3Info "Installing $($InstallCollection.Count) updates..."
    Write-Tsl3Warning "Automatic reboot is disabled."

    $InstallerSession = New-Object -ComObject Microsoft.Update.Session
    $Installer = $InstallerSession.CreateUpdateInstaller()

    $Installer.Updates = $InstallCollection

    # Never restart the server automatically.
    $Installer.AllowSourcePrompts = $false
    $Installer.ForceQuiet = $true

    $InstallResult = $Installer.Install()

    $Summary.Reboot = [bool]$InstallResult.RebootRequired

    Write-Tsl3Info "Installation result code: $($InstallResult.ResultCode)"

    for ($I = 0; $I -lt $InstallCollection.Count; $I++) {

        $Update = $InstallCollection.Item($I)
        $Result = $InstallResult.GetUpdateResult($I)

        $KBs = @(Get-UpdateKB -Update $Update)
        $KBText = if ($KBs.Count) { $KBs -join "," } else { "N/A" }

        if ($Result.ResultCode -eq 2) {
            $Summary.Installed++
            Write-Tsl3Success "Installed: [$KBText] $($Update.Title)"
        }
        elseif ($Result.ResultCode -eq 3) {
            $Summary.Installed++
            Write-Tsl3Warning "Installed with errors: [$KBText] $($Update.Title)"
        }
        else {
            $Summary.Failed++
            Write-Tsl3Error "Installation failed: [$KBText] $($Update.Title)"
            Write-Tsl3LogOnly "Update result code: $($Result.ResultCode)"
            Write-Tsl3LogOnly "HResult: $($Result.HResult)"
        }
    }

    return $Summary
}

# ----------------------------------------------------------
# Main
# ----------------------------------------------------------

try {

    Write-Tsl3Info "=================================================="
    Write-Tsl3Info "Windows Update Manager v$SCRIPT_VERSION"
    Write-Tsl3Info "=================================================="

    if (-not (Test-Administrator)) {
        Write-Tsl3Error "Administrator privileges are required."
        $EXIT_CODE = 4
        throw "Permission denied."
    }

    $System = Get-SystemInformation

    Write-Tsl3Info "Server       : $($System.ComputerName)"
    Write-Tsl3Info "Operating OS : $($System.OS)"
    Write-Tsl3Info "Build        : $($System.Build)"
    Write-Tsl3Info "Architecture : $($System.Architecture)"
    Write-Tsl3Info "Last Boot    : $($System.LastBoot)"

    if ($KB.Count -gt 0) {
        $KB = @(
            foreach ($Item in $KB) {
                $Normalized = $Item.Trim().ToUpper()

                if ($Normalized -notmatch '^KB\d{6,10}$') {
                    throw "Invalid KB identifier: $Item"
                }

                $Normalized
            }
        )

        $KB = @($KB | Select-Object -Unique)

        Write-Tsl3Info "KB Filter: $($KB -join ', ')"
    }

    Write-Tsl3Info "Mode: $(if ($Install) { 'INSTALL' } else { 'SCAN ONLY' })"

    if ($IncludePreview) {
        Write-Tsl3Warning "Preview updates are included."
    }

    Write-Tsl3Info "Searching for updates..."

    $Updates = Get-ApplicableUpdates -KBFilter $KB -AllowPreview:$IncludePreview

    Write-Tsl3Info "Applicable updates: $($Updates.Count)"

    if ($Updates.Count -eq 0) {

        if ($KB.Count -gt 0) {
            throw "No applicable updates found for the requested KB identifiers."
        }

        Write-Tsl3Success "Windows is up to date."
    }
    else {

        Show-UpdateList -Updates $Updates

        if ($Install) {

            Write-Tsl3Warning "Starting Windows update installation..."

            $Summary = Install-WindowsUpdates -Updates $Updates

            Write-Tsl3Info "========== INSTALLATION SUMMARY =========="

            Write-Tsl3Info "Total Updates : $($Summary.Total)"
            Write-Tsl3Info "Downloaded    : $($Summary.Downloaded)"
            Write-Tsl3Info "Installed     : $($Summary.Installed)"
            Write-Tsl3Info "Failed        : $($Summary.Failed)"

            if ($Summary.Reboot) {
                Write-Tsl3Warning "Server reboot is required."
            }
            else {
                Write-Tsl3Success "No reboot is currently required."
            }

            if ($Summary.Failed -gt 0) {
                $EXIT_CODE = 1
                throw "One or more updates failed."
            }

            Write-Tsl3Success "Windows update installation completed."
        }
        else {
            Write-Tsl3Success "Scan completed. No changes were made."
            Write-Tsl3Info "Use -Install to download and install updates."
        }
    }

}
catch {

    Write-Tsl3Error $_.Exception.Message

    if ($EXIT_CODE -eq 0) {
        $EXIT_CODE = 1
    }

}
finally {

    Stop-Tsl3Run -ExitCode $EXIT_CODE

}

