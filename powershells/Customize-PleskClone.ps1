#requires -Version 5.1

[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Resume,
    [string]$ConfigPath,
    [switch]$Help,
    [switch]$Version
)

$ErrorActionPreference = 'Stop'
$SCRIPT_VERSION = '1.0.0'
$LoaderUrl = 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1'

try {
    # The loader is fetched from the official repository and is responsible for centralized run reporting.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $LoaderSource = (Invoke-WebRequest -Uri $LoaderUrl -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).Content
    if ([string]::IsNullOrWhiteSpace($LoaderSource)) {
        throw 'The TSL3 PowerShell loader response was empty.'
    }
    Invoke-Expression $LoaderSource
}
catch {
    Write-Error "Unable to load the official TSL3 PowerShell loader: $($_.Exception.Message)"
    throw
}

$RequiredLoaderFunctions = @(
    'Start-Tsl3Run',
    'Stop-Tsl3Run',
    'Write-Tsl3Info',
    'Write-Tsl3Success',
    'Write-Tsl3Warning',
    'Write-Tsl3Error',
    'Write-Tsl3LogOnly'
)
$MissingLoaderFunctions = @(
    $RequiredLoaderFunctions | Where-Object {
        -not (Get-Command $_ -ErrorAction SilentlyContinue)
    }
)
if ($MissingLoaderFunctions.Count -gt 0) {
    throw "The TSL3 PowerShell loader is missing required functions: $($MissingLoaderFunctions -join ', ')"
}

$Tsl3ReportedArguments = @(
    $PSBoundParameters.GetEnumerator() | ForEach-Object {
        if ($_.Value -is [System.Management.Automation.SwitchParameter]) {
            "-$($_.Key)"
        }
        else {
            "-$($_.Key)=$($_.Value)"
        }
    }
)
Start-Tsl3Run -Name 'Customize-PleskClone' -Arguments $Tsl3ReportedArguments

# ==========================================================
# Script      : Customize-PleskClone.ps1
# Description : Audits and customizes a cloned Windows/Plesk server with its
#               new IPv4 address and hostname. The default mode performs
#               pre-checks and creates a timestamped backup without changing
#               server configuration. -Apply updates Plesk IP references,
#               the Windows hostname and DNS suffix, IIS HTTPS certificates,
#               and the MailEnable default SSL certificate reference.
#               After the required manual reboot, -Resume verifies the new
#               hostname and Plesk configuration, checks certificate usage,
#               and removes the old certificate only when known references
#               are clear. No reboot, service restart, or scheduled task is
#               initiated automatically.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.0.0
# Usage       : .\Customize-PleskClone.ps1 [-Apply]
#               .\Customize-PleskClone.ps1 -Resume -ConfigPath <path>
#               .\Customize-PleskClone.ps1 [-Help] [-Version]
#               e.g. powershell -ExecutionPolicy Bypass -File
#                    .\Customize-PleskClone.ps1 -Apply
# Options     : (none)           Audit and create a timestamped backup only
#                                (default); no configuration changes are made
#               -Apply           Apply Phase 1 changes after typing APPLY
#               -Resume          Run post-reboot Phase 2 after typing RESUME
#               -ConfigPath      Path to clone_configuration.json created by
#                                Phase 1; required with -Resume
#               -Help            Show usage and options
#               -Version         Show script version
# Requires    : Administrator, Windows PowerShell 5.1, Plesk with ipmanage.exe,
#               server_pref.exe and certificate.exe, IIS with the
#               WebAdministration module, MailEnable Security registry key,
#               Windows networking cmdlets and reg.exe; appcmd.exe is used
#               for an IIS configuration backup when present. Runs locally
#               on the cloned Windows/Plesk server.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : C:\PleskCloneBackup\<timestamp>\*  configuration inventories,
#               registry exports, IIS backup metadata and resume JSON
# ==========================================================

# Function    : Show-ScriptHelp
# Description : Prints command usage and supported parameters.
# Arguments   : None.
# Returns     : None.
function Show-ScriptHelp {
    Write-Tsl3Info 'Usage: & ([scriptblock]::Create((irm ''https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Customize-PleskClone.ps1''))) [-Apply] [-Resume -ConfigPath <path>] [-Help] [-Version]'
    Write-Tsl3Info 'Options:'
    Write-Tsl3Info '  -Apply                 Apply Phase 1 changes after typing APPLY; without it, Phase 1 is audit/backup only.'
    Write-Tsl3Info '  -Resume                Run Phase 2 after reboot; requires -ConfigPath and typing RESUME.'
    Write-Tsl3Info '  -ConfigPath <path>     Path to the clone_configuration.json created during Phase 1.'
    Write-Tsl3Info '  -Help                  Show this help.'
    Write-Tsl3Info '  -Version               Show script version.'
}

if ($Help) {
    Show-ScriptHelp
    Stop-Tsl3Run -ExitCode 0
    return
}
if ($Version) {
    Write-Tsl3Info "Version: $SCRIPT_VERSION"
    Stop-Tsl3Run -ExitCode 0
    return
}
if ($Apply -and $Resume) {
    Write-Tsl3Error '-Apply and -Resume cannot be used together.'
    Stop-Tsl3Run -ExitCode 2
    throw 'Invalid arguments.'
}
if ($Resume -and [string]::IsNullOrWhiteSpace($ConfigPath)) {
    Write-Tsl3Error '-ConfigPath is required when -Resume is specified.'
    Stop-Tsl3Run -ExitCode 2
    throw 'Invalid arguments.'
}
if (-not $Resume -and $ConfigPath) {
    Write-Tsl3Error '-ConfigPath can only be used with -Resume.'
    Stop-Tsl3Run -ExitCode 2
    throw 'Invalid arguments.'
}

Write-Tsl3Info "Script version: $SCRIPT_VERSION"

# =========================================================
# CONFIGURATION
# =========================================================

$OldIP = "193.141.65.244"
$SubnetMask = "255.255.255.0"
$PrefixLength = 24
$InterfaceName = "Ethernet"
$DomainSuffix = "irandns.com"
$Gateway = "45.159.115.254"
$DnsServers = @("8.8.8.8", "4.2.2.4")

$PleskBin = "C:\Program Files (x86)\Plesk\bin"
$IpManage = Join-Path $PleskBin "ipmanage.exe"
$ServerPref = Join-Path $PleskBin "server_pref.exe"
$CertificateExe = Join-Path $PleskBin "certificate.exe"

$MailEnableSecurity = "HKLM:\SOFTWARE\WOW6432Node\Mail Enable\Mail Enable\Security"
$TcpipRegistryPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters"

$OldCertificateThumbprint = "8AA6BBC46102A972B86AA5E17E41367C4FE9757E"
$BackupRoot = "C:\PleskCloneBackup"


# =========================================================
# FUNCTIONS
# =========================================================

# Function    : Write-Log
# Description : Compatibility adapter that routes legacy status calls to the official TSL3 logger.
# Arguments   : $Message - message text, $Level - INFO, WARN or ERROR.
# Returns     : None.
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO"
    )

    switch ($Level) {
        'ERROR'   { Write-Tsl3Error $Message }
        'WARN'    { Write-Tsl3Warning $Message }
        default   { Write-Tsl3Info $Message }
    }
}

# Function    : Invoke-NativeCommand
# Description : Runs a Plesk or Windows executable and validates its exit code.
# Arguments   : $FilePath - executable path, $Arguments - argument list, $Description - operation label.
# Returns     : Command output.
function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,

        [string[]]$Arguments = @(),

        [string]$Description = "External command"
    )

    if (-not (Test-Path -LiteralPath $FilePath)) {
        $script:Tsl3ExitCode = 3
        throw "Executable not found: $FilePath"
    }

    Write-Log $Description
    Write-Log "Command: $FilePath $($Arguments -join ' ')"

    $PreviousPreference = $ErrorActionPreference

    try {
        $ErrorActionPreference = "Continue"
        $Output = & $FilePath @Arguments 2>&1
        $ExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $PreviousPreference
    }

    if ($null -ne $Output) {
        $Output | ForEach-Object {
            Write-Tsl3Info ([string]$_)
        }
    }

    if ($ExitCode -ne 0) {
        throw "$Description failed. Exit code: $ExitCode"
    }

    return $Output
}

# Function    : Test-IPv4Address
# Description : Validates an IPv4 address.
# Arguments   : $Address - candidate IPv4 address.
# Returns     : Boolean result.
function Test-IPv4Address {
    param([string]$Address)

    $Parsed = $null

    if (-not [System.Net.IPAddress]::TryParse($Address, [ref]$Parsed)) {
        return $false
    }

    return (
        $Parsed.AddressFamily -eq
        [System.Net.Sockets.AddressFamily]::InterNetwork
    )
}

# Function    : Save-TextFile
# Description : Writes inventory or diagnostic content to a text file.
# Arguments   : $Path - destination path, $Content - content to write.
# Returns     : None.
function Save-TextFile {
    param(
        [string]$Path,
        [object]$Content
    )

    $Content | Out-File -FilePath $Path -Encoding UTF8 -Force
}

# Function    : Get-PleskIPList
# Description : Reads the current Plesk IP inventory.
# Arguments   : None.
# Returns     : Plesk IP inventory text.
function Get-PleskIPList {
    $Output = & $IpManage --ip_list 2>&1

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to read Plesk IP inventory."
    }

    return ($Output | Out-String)
}

# Function    : Get-PleskCertificateList
# Description : Reads the current Plesk certificate inventory.
# Arguments   : None.
# Returns     : Plesk certificate inventory text.
function Get-PleskCertificateList {
    $Output = & $CertificateExe --list -admin 2>&1

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to read Plesk certificate inventory."
    }

    return ($Output | Out-String)
}

# Function    : Get-PleskCertificateUsage
# Description : Returns the usage count for a named Plesk certificate.
# Arguments   : $CertificateList - inventory text, $CertificateName - certificate name.
# Returns     : Usage count or null.
function Get-PleskCertificateUsage {
    param(
        [string]$CertificateList,
        [string]$CertificateName
    )

    foreach ($Line in ($CertificateList -split "`r?`n")) {
        if ($Line -match [regex]::Escape($CertificateName)) {
            if ($Line -match '\s+(\d+)\s*$') {
                return [int]$Matches[1]
            }
        }
    }

    return $null
}

# Function    : Get-PleskCertificate
# Description : Finds the newest matching local-machine certificate with a private key.
# Arguments   : $SubjectName - certificate subject common name.
# Returns     : Certificate object or null.
function Get-PleskCertificate {
    param([string]$SubjectName)

    $Certificate = Get-ChildItem Cert:\LocalMachine\My |
        Where-Object {
            $_.Subject -match "(?i)CN=$([regex]::Escape($SubjectName))(,|$)" -and
            $_.HasPrivateKey
        } |
        Sort-Object NotAfter -Descending |
        Select-Object -First 1

    return $Certificate
}

# Function    : Set-IISCertificate
# Description : Assigns a certificate to matching IIS HTTPS bindings.
# Arguments   : $Thumbprint - certificate thumbprint, $Ports - HTTPS ports.
# Returns     : None.
function Set-IISCertificate {
    param(
        [string]$Thumbprint,
        [string[]]$Ports
    )

    Import-Module WebAdministration -ErrorAction Stop

    $Certificate = Get-ChildItem "Cert:\LocalMachine\My\$Thumbprint" -ErrorAction Stop

    if (-not $Certificate.HasPrivateKey) {
        throw "Certificate $Thumbprint does not have a private key."
    }

    $WebHostingCertificate = Get-ChildItem "Cert:\LocalMachine\WebHosting" |
        Where-Object Thumbprint -eq $Thumbprint |
        Select-Object -First 1

    if (-not $WebHostingCertificate) {
        $Store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
            "WebHosting",
            "LocalMachine"
        )

        try {
            $Store.Open(
                [System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite
            )

            $Store.Add($Certificate)
        }
        finally {
            $Store.Close()
        }
    }

    foreach ($Port in $Ports) {

        $Pattern = [regex]::Escape(":" + $Port + ":")

        $Bindings = Get-WebBinding -Protocol https |
            Where-Object {
                $_.bindingInformation -match $Pattern
            }

        foreach ($Binding in $Bindings) {

            Write-Log "Assigning certificate to IIS binding: $($Binding.bindingInformation)"

            $Binding.AddSslCertificate($Thumbprint, "WebHosting")
        }

        if (-not $Bindings) {
            Write-Log "No IIS HTTPS binding found for port $Port." "WARN"
        }
    }
}

# Function    : Get-IISCertificateReferences
# Description : Lists certificate thumbprints referenced by IIS HTTPS bindings.
# Arguments   : None.
# Returns     : Array of binding references.
function Get-IISCertificateReferences {
    Import-Module WebAdministration -ErrorAction Stop

    $References = @()

    foreach ($Binding in (Get-WebBinding -Protocol https)) {
        $Hash = ([string]$Binding.certificateHash -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()

        if ($Hash) {
            $References += [PSCustomObject]@{
                Binding = $Binding.bindingInformation
                Thumbprint = $Hash
            }
        }
    }

    return $References
}

# Function    : Invoke-Main
# Description : Executes the audit/backup phase or the confirmed post-reboot customization phase.
# Arguments   : None; reads validated script parameters.
# Returns     : None.
function Invoke-Main {
# =========================================================
# PHASE 2 - POST REBOOT
# =========================================================

if ($Resume) {

    if (-not $ConfigPath -or -not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Resume configuration file was not found."
    }

    $Config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

    if (-not $Config.NewIP -or -not (Test-IPv4Address -Address ([string]$Config.NewIP))) {
        throw "Resume configuration contains an invalid NewIP value."
    }
    if ([string]$Config.ShortName -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,13}[A-Za-z0-9])?$') {
        throw "Resume configuration contains an invalid ShortName value."
    }
    if ([string]$Config.BackupDir -notmatch '^C:\\PleskCloneBackup\\[0-9]{8}_[0-9]{6}$') {
        throw "Resume configuration contains an unexpected BackupDir path."
    }
    if (-not (Test-Path -LiteralPath ([string]$Config.BackupDir) -PathType Container)) {
        throw "The backup directory referenced by the resume configuration does not exist."
    }


    $BackupDir = $Config.BackupDir

    $NewIP = $Config.NewIP
    $ShortName = $Config.ShortName
    $NewFQDN = "$ShortName.$DomainSuffix"

    Write-Tsl3Info ""
    Write-Tsl3Info "WARNING: PHASE 2 WILL UPDATE PLESK, IIS, MAILENABLE AND CERTIFICATE STORES."
    Write-Tsl3Info "Type RESUME to continue."
    Write-Tsl3Info ""
    $ResumeConfirmation = Read-Host "Confirmation"
    if ($ResumeConfirmation -cne "RESUME") {
        Write-Log "Post-reboot phase cancelled by user." "WARN"
        return
    }

    Write-Log "Starting post-reboot phase."
    Write-Log "Expected hostname: $ShortName"
    Write-Log "Expected FQDN: $NewFQDN"

    if ($env:COMPUTERNAME -ine $ShortName) {
        throw "Windows hostname does not match the requested hostname. Current: $env:COMPUTERNAME"
    }

    Write-Log "Windows hostname verified."

    # Verify Plesk hostname and panel certificate
    Invoke-NativeCommand `
        -FilePath $ServerPref `
        -Arguments @("--update", "-hostname", $NewFQDN, "-panel-certificate", "Default Certificate") `
        -Description "Verifying Plesk hostname and panel certificate"

    # Assign Default Certificate to the new Plesk IP
    Invoke-NativeCommand `
        -FilePath $CertificateExe `
        -Arguments @("--assign-cert", "Default Certificate", "-admin", "-ip", $NewIP) `
        -Description "Assigning Default Certificate to the new Plesk IP"

    # Verify Plesk certificate inventory
    $PleskCertificates = Get-PleskCertificateList
    Save-TextFile (Join-Path $BackupDir "plesk_certificates_before_cleanup.txt") $PleskCertificates

    Write-Tsl3Info ""
    Write-Tsl3Info "========== PLESK CERTIFICATES =========="
    Write-Tsl3Info $PleskCertificates
    Write-Tsl3Info "========================================"
    Write-Tsl3Info ""

    $OldPleskUsage = Get-PleskCertificateUsage `
        -CertificateList $PleskCertificates `
        -CertificateName "Lets Encrypt certificate"

    $PleskOldCertificateRemoved = $false

    if ($null -eq $OldPleskUsage) {
        Write-Log "Old Let's Encrypt certificate was not found in Plesk inventory."
        $PleskOldCertificateRemoved = $true
    }
    elseif ($OldPleskUsage -eq 0) {
        Invoke-NativeCommand `
            -FilePath $CertificateExe `
            -Arguments @("--remove", "Lets Encrypt certificate", "-admin") `
            -Description "Removing unused Let's Encrypt certificate from Plesk"

        $PleskOldCertificateRemoved = $true
    }
    else {
        Write-Log "Old Plesk certificate is still in use. Usage count: $OldPleskUsage" "WARN"
    }

    # Verify MailEnable certificate reference
    $MailEnableValue = $null

    if (Test-Path $MailEnableSecurity) {
        $MailEnableValue = (Get-ItemProperty `
            -Path $MailEnableSecurity `
            -Name "Default SSL Certificate" `
            -ErrorAction SilentlyContinue)."Default SSL Certificate"
    }

    Write-Log "MailEnable Default SSL Certificate: $MailEnableValue"

    # Verify IIS certificate references
    $IISReferences = Get-IISCertificateReferences

    Save-TextFile `
        (Join-Path $BackupDir "iis_certificate_references_after_reboot.txt") `
        ($IISReferences | Format-Table -AutoSize | Out-String)

    $OldIISReferences = @(
        $IISReferences |
            Where-Object Thumbprint -eq $OldCertificateThumbprint
    )

    # Delete old Windows certificate only when known references are clear
    $CanRemoveOldWindowsCertificate = (
        $PleskOldCertificateRemoved -and
        $MailEnableValue -ne "wh033.irandns.com" -and
        $OldIISReferences.Count -eq 0
    )

    if ($CanRemoveOldWindowsCertificate) {

        foreach ($StoreName in @("My", "WebHosting")) {
            $OldCertificate = Get-ChildItem "Cert:\LocalMachine\$StoreName" |
                Where-Object Thumbprint -eq $OldCertificateThumbprint

            if ($OldCertificate) {
                Write-Log "Removing old certificate from LocalMachine\$StoreName."

                Remove-Item `
                    -LiteralPath "Cert:\LocalMachine\$StoreName\$OldCertificateThumbprint" `
                    -Force
            }
        }

        Write-Log "Old Windows certificate cleanup completed."
    }
    else {
        Write-Log "Old Windows certificate was retained because one or more dependency checks did not pass." "WARN"

        if ($MailEnableValue -eq "wh033.irandns.com") {
            Write-Log "MailEnable still references the old certificate." "WARN"
        }

        if ($OldIISReferences.Count -gt 0) {
            Write-Log "IIS still references the old certificate." "WARN"
        }

        if (-not $PleskOldCertificateRemoved) {
            Write-Log "Plesk still reports the old certificate as in use." "WARN"
        }
    }

    # Final inventory
    $FinalPleskCertificates = Get-PleskCertificateList
    Save-TextFile (Join-Path $BackupDir "plesk_certificates_final.txt") $FinalPleskCertificates

    $FinalWindowsCertificates = foreach ($StoreName in @("My", "WebHosting")) {
        Get-ChildItem "Cert:\LocalMachine\$StoreName" |
            Select-Object @{N="Store";E={$StoreName}}, Subject, Thumbprint, NotAfter, HasPrivateKey
    }

    Save-TextFile `
        (Join-Path $BackupDir "windows_certificates_final.txt") `
        ($FinalWindowsCertificates | Format-Table -AutoSize | Out-String)

    Write-Log "Post-reboot phase completed."

    Write-Tsl3Info ""
    Write-Tsl3Info "==============================================="
    Write-Tsl3Info "       POST-REBOOT PHASE FINISHED"
    Write-Tsl3Info "==============================================="
    Write-Tsl3Info "Hostname       : $env:COMPUTERNAME"
    Write-Tsl3Info "FQDN           : $NewFQDN"
    Write-Tsl3Info "New IP         : $NewIP"
    Write-Tsl3Info "Backup         : $BackupDir"
    Write-Tsl3Info "Old cert clean : $CanRemoveOldWindowsCertificate"
    Write-Tsl3Info "==============================================="

    return
}

# =========================================================
# PHASE 1 - INITIAL CUSTOMIZATION
# =========================================================

if ($Resume) {
    throw "Invalid execution mode."
}

Write-Tsl3Info ""
Write-Tsl3Info "==============================================="
Write-Tsl3Info "          PLESK CLONE CUSTOMIZATION"
Write-Tsl3Info "==============================================="
Write-Tsl3Info ""

$NewIP = (Read-Host "Enter the new server IPv4 address").Trim()
$ShortName = (Read-Host "Enter the new short server hostname").Trim().ToLowerInvariant()

if (-not (Test-IPv4Address -Address $NewIP)) {
    throw "Invalid IPv4 address: $NewIP"
}

if ($NewIP -eq $OldIP) {
    throw "New IP cannot be the same as the old IP."
}

if (
    $ShortName.Length -gt 15 -or
    $ShortName -notmatch '^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,13}[a-zA-Z0-9])?$'
) {
    throw "Invalid hostname. Use 1-15 characters: letters, numbers and hyphens."
}

$NewFQDN = "$ShortName.$DomainSuffix"

Write-Tsl3Info ""
Write-Tsl3Info "========== TARGET CONFIGURATION =========="
Write-Tsl3Info "Old IP       : $OldIP"
Write-Tsl3Info "New IP       : $NewIP"
Write-Tsl3Info "Interface    : $InterfaceName"
Write-Tsl3Info "Short Name   : $ShortName"
Write-Tsl3Info "New FQDN     : $NewFQDN"
Write-Tsl3Info "Gateway      : $Gateway"
Write-Tsl3Info "DNS          : $($DnsServers -join ', ')"
Write-Tsl3Info "Apply Mode   : $Apply"
Write-Tsl3Info "=========================================="
Write-Tsl3Info ""

# =========================================================
# PRE-CHECKS
# =========================================================

Write-Log "Starting pre-checks."

foreach ($Executable in @($IpManage, $ServerPref, $CertificateExe)) {
    if (-not (Test-Path -LiteralPath $Executable)) {
        $script:Tsl3ExitCode = 3
        throw "Required Plesk executable not found: $Executable"
    }
}

$Adapter = Get-NetAdapter -Name $InterfaceName -ErrorAction Stop

if ($Adapter.Status -ne "Up") {
    throw "Network interface $InterfaceName is not UP."
}

$AssignedIP = Get-NetIPAddress `
    -InterfaceAlias $InterfaceName `
    -AddressFamily IPv4 `
    -ErrorAction Stop |
    Where-Object {
        $_.IPAddress -eq $NewIP -and
        $_.PrefixLength -eq $PrefixLength
    }

if (-not $AssignedIP) {
    throw "New IP $NewIP/$PrefixLength is not configured on $InterfaceName. No network changes will be attempted."
}

Write-Log "New IP is already configured on the selected interface."

$PleskIPList = Get-PleskIPList

$OldIPExists = $PleskIPList -match [regex]::Escape($OldIP)
$NewIPExists = $PleskIPList -match [regex]::Escape($NewIP)

# Do not invoke ipmanage --remap when the destination IP is already registered.
# The old Plesk IP record may have an empty interface, which makes remap fail
# by passing an empty interface name to ifmng/netsh.
if ($NewIPExists) {
    $RemapRequired = $false
    if ($OldIPExists) {
        Write-Log "New IP is already registered. Remap skipped; old IP entry also exists and requires separate inventory review." "WARN"
    }
    else {
        Write-Log "Old IP is absent and new IP already exists in Plesk. Remap skipped."
    }
}
elseif ($OldIPExists) {
    throw "New IP $NewIP is not registered in Plesk, and remapping the old IP is unsafe without verifying its Plesk interface mapping. Add/verify the new IP in Plesk first, then rerun."
}
else {
    throw "Neither old IP $OldIP nor new IP $NewIP was found in Plesk IP inventory."
}

$PleskCertificate = Get-PleskCertificate -SubjectName "Plesk"

if (-not $PleskCertificate) {
    throw "A certificate with subject CN=Plesk and a private key was not found in LocalMachine\My."
}

Write-Log "Plesk self-signed certificate found: $($PleskCertificate.Thumbprint)"

if (-not (Test-Path $MailEnableSecurity)) {
    $script:Tsl3ExitCode = 3
    throw "MailEnable Security registry key was not found."
}

$OldMailEnableValue = (Get-ItemProperty `
    -Path $MailEnableSecurity `
    -Name "Default SSL Certificate" `
    -ErrorAction Stop)."Default SSL Certificate"

Write-Log "Current MailEnable certificate reference: $OldMailEnableValue"

# =========================================================
# BACKUP
# =========================================================

$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$BackupDir = Join-Path $BackupRoot $Timestamp

New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null


Write-Log "Backup directory: $BackupDir"

Get-NetIPConfiguration |
    Format-List * |
    Out-File (Join-Path $BackupDir "network_configuration.txt") -Encoding UTF8

Get-NetIPAddress |
    Format-List * |
    Out-File (Join-Path $BackupDir "network_addresses.txt") -Encoding UTF8

Get-DnsClientGlobalSetting |
    Format-List * |
    Out-File (Join-Path $BackupDir "dns_global_settings.txt") -Encoding UTF8

Save-TextFile (Join-Path $BackupDir "plesk_ip_list.txt") $PleskIPList

$PleskXml = Invoke-NativeCommand `
    -FilePath $IpManage `
    -Arguments @("--xml-info") `
    -Description "Exporting Plesk IP XML inventory"
Save-TextFile (Join-Path $BackupDir "plesk_ip_xml.txt") $PleskXml

$ServerPreferences = Invoke-NativeCommand `
    -FilePath $ServerPref `
    -Arguments @("--show") `
    -Description "Exporting Plesk server preferences"
Save-TextFile (Join-Path $BackupDir "plesk_server_preferences.txt") $ServerPreferences

$RegExe = Join-Path $env:windir "System32\reg.exe"
Invoke-NativeCommand `
    -FilePath $RegExe `
    -Arguments @("export", "HKLM\SOFTWARE\WOW6432Node\Mail Enable", (Join-Path $BackupDir "mailenable_registry.reg"), "/y") `
    -Description "Exporting MailEnable registry configuration" | Out-Null

Invoke-NativeCommand `
    -FilePath $RegExe `
    -Arguments @("export", "HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters", (Join-Path $BackupDir "tcpip_parameters.reg"), "/y") `
    -Description "Exporting TCP/IP registry configuration" | Out-Null

if (-not (Get-Module -ListAvailable -Name WebAdministration)) {
    $script:Tsl3ExitCode = 3
    throw "Required PowerShell module WebAdministration is not available."
}
Import-Module WebAdministration -ErrorAction Stop

$AppCmd = "$env:windir\System32\inetsrv\appcmd.exe"

if (Test-Path $AppCmd) {
    $IISBackupName = "PleskClone_$Timestamp"

    Invoke-NativeCommand `
        -FilePath $AppCmd `
        -Arguments @("add", "backup", $IISBackupName) `
        -Description "Creating IIS configuration backup"

    Save-TextFile (Join-Path $BackupDir "iis_backup_name.txt") $IISBackupName
}

Get-Website |
    Format-List * |
    Out-File (Join-Path $BackupDir "iis_websites.txt") -Encoding UTF8

Get-WebBinding |
    Format-List * |
    Out-File (Join-Path $BackupDir "iis_bindings.txt") -Encoding UTF8

Get-Service |
    Where-Object {
        $_.Name -match "^ME" -or
        $_.DisplayName -match "MailEnable"
    } |
    Format-Table Name, DisplayName, Status, StartType -AutoSize |
    Out-File (Join-Path $BackupDir "mailenable_services.txt") -Encoding UTF8

# Save phase configuration for manual phase-2 resume
$SavedConfigPath = Join-Path $BackupDir "clone_configuration.json"

$SavedConfig = [PSCustomObject]@{
    OldIP = $OldIP
    NewIP = $NewIP
    ShortName = $ShortName
    NewFQDN = $NewFQDN
    BackupDir = $BackupDir
    Timestamp = $Timestamp
}

$SavedConfig |
    ConvertTo-Json |
    Set-Content -Path $SavedConfigPath -Encoding UTF8

# =========================================================
# PLESK MAPPING FILE
# =========================================================

$MappingFile = Join-Path $BackupDir "ip_mapping.txt"

$MappingLine = '"{0}" {1} {2} -> "{0}" {3} {2}' -f `
    $InterfaceName,
    $OldIP,
    $SubnetMask,
    $NewIP

[System.IO.File]::WriteAllText(
    $MappingFile,
    $MappingLine,
    [System.Text.Encoding]::ASCII
)

Write-Log "Plesk mapping file created for reference; remap is skipped when destination IP already exists."

# =========================================================
# EXECUTION PLAN
# =========================================================

Write-Tsl3Info ""
Write-Tsl3Info "========== EXECUTION PLAN =========="
Write-Tsl3Info "1. Remap Plesk IP references."
Write-Tsl3Info "2. Rename Windows computer."
Write-Tsl3Info "3. Update Windows DNS suffix."
Write-Tsl3Info "4. Update Plesk hostname."
Write-Tsl3Info "5. Set Plesk panel certificate to Default Certificate."
Write-Tsl3Info "6. Set IIS HTTPS bindings on ports 443 and 8443."
Write-Tsl3Info "7. Change MailEnable Default SSL Certificate to Plesk."
Write-Tsl3Info "8. Save phase-2 configuration for manual resume after reboot."
Write-Tsl3Info "9. No scheduled task, automatic restart, or service restart."
Write-Tsl3Info "===================================="
Write-Tsl3Info ""

if (-not $Apply) {
    Write-Log "DRY RUN completed. No configuration changes were made."
    Write-Log "Backup directory: $BackupDir"
    Write-Log "Run with -Apply to perform the changes."
    return
}

Write-Tsl3Info ""
Write-Tsl3Info "WARNING: REAL CONFIGURATION CHANGES WILL BE MADE."
Write-Tsl3Info "Type APPLY to continue."
Write-Tsl3Info ""

$Confirmation = Read-Host "Confirmation"

if ($Confirmation -cne "APPLY") {
    Write-Log "Operation cancelled by user." "WARN"
    return
}

Write-Log "Phase 2 remains a manual post-reboot operation."

# =========================================================
# STEP 1 - PLESK IP REMAPPING
# =========================================================

if ($RemapRequired) {
    Invoke-NativeCommand `
        -FilePath $IpManage `
        -Arguments @("--remap", $MappingFile, "-drop-if-exists") `
        -Description "Plesk IP remapping"
}
else {
    Write-Log "Plesk IP remapping skipped because destination IP is already registered."
}

$PostRemapIPList = Get-PleskIPList
Save-TextFile (Join-Path $BackupDir "plesk_ip_list_after_remap.txt") $PostRemapIPList

# =========================================================
# STEP 2 - WINDOWS HOSTNAME
# =========================================================

if ($env:COMPUTERNAME -ine $ShortName) {
    Write-Log "Renaming Windows computer to $ShortName."
    Rename-Computer -NewName $ShortName -Force -ErrorAction Stop
}
else {
    Write-Log "Windows hostname already matches target."
}

# =========================================================
# STEP 3 - WINDOWS DNS SUFFIX
# =========================================================

New-ItemProperty `
    -Path $TcpipRegistryPath `
    -Name "Domain" `
    -Value $DomainSuffix `
    -PropertyType String `
    -Force | Out-Null

New-ItemProperty `
    -Path $TcpipRegistryPath `
    -Name "NV Domain" `
    -Value $DomainSuffix `
    -PropertyType String `
    -Force | Out-Null

Write-Log "Windows DNS suffix updated."

# =========================================================
# STEP 4 - PLESK HOSTNAME AND PANEL CERTIFICATE
# =========================================================

Invoke-NativeCommand `
    -FilePath $ServerPref `
    -Arguments @("--update", "-hostname", $NewFQDN, "-panel-certificate", "Default Certificate") `
    -Description "Updating Plesk hostname and panel certificate"

# =========================================================
# STEP 5 - IIS CERTIFICATE
# =========================================================

Set-IISCertificate `
    -Thumbprint $PleskCertificate.Thumbprint `
    -Ports @("443", "8443")

# =========================================================
# STEP 6 - MAILENABLE CERTIFICATE REFERENCE
# =========================================================

Set-ItemProperty `
    -Path $MailEnableSecurity `
    -Name "Default SSL Certificate" `
    -Value "Plesk"

$UpdatedMailEnableValue = (Get-ItemProperty `
    -Path $MailEnableSecurity `
    -Name "Default SSL Certificate")."Default SSL Certificate"

if ($UpdatedMailEnableValue -ne "Plesk") {
    throw "MailEnable certificate registry update could not be verified."
}

Write-Log "MailEnable Default SSL Certificate updated to Plesk."

# =========================================================
# STEP 7 - FINAL PHASE 1 INVENTORY
# =========================================================

Get-NetIPConfiguration |
    Format-List * |
    Out-File (Join-Path $BackupDir "network_configuration_after.txt") -Encoding UTF8

Get-WebBinding |
    Format-List * |
    Out-File (Join-Path $BackupDir "iis_bindings_after.txt") -Encoding UTF8

$FinalIPList = Get-PleskIPList
Save-TextFile (Join-Path $BackupDir "plesk_ip_list_after.txt") $FinalIPList

Write-Log "Phase 1 completed successfully."

Write-Tsl3Info ""
Write-Tsl3Info "==============================================="
Write-Tsl3Info "       PHASE 1 COMPLETED"
Write-Tsl3Info "==============================================="
Write-Tsl3Info "New IP       : $NewIP"
Write-Tsl3Info "New Hostname : $ShortName"
Write-Tsl3Info "New FQDN     : $NewFQDN"
Write-Tsl3Info "Backup       : $BackupDir"
Write-Tsl3Info ""
Write-Tsl3Info "No scheduled task was registered."
Write-Tsl3Info "Restart Windows manually, then run Phase 2 with -Resume and the saved ConfigPath."
Write-Tsl3Info "No services or Windows components were restarted automatically."
Write-Tsl3Info "==============================================="

}

$Tsl3ExitCode = 0
try {
    $CurrentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $CurrentPrincipal = New-Object Security.Principal.WindowsPrincipal($CurrentIdentity)
    if (-not $CurrentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $Tsl3ExitCode = 4
        throw 'Administrator privileges are required.'
    }

    Invoke-Main
}
catch {
    if ($Tsl3ExitCode -eq 0) {
        $Tsl3ExitCode = 1
    }
    Write-Tsl3Error ("Execution failed: " + $_.Exception.Message)
    Write-Tsl3LogOnly ("Exception details: " + ($_ | Out-String))
}
finally {
    Stop-Tsl3Run -ExitCode $Tsl3ExitCode
}

if ($Tsl3ExitCode -ne 0) {
    throw "Customize-PleskClone failed. See the TSL3 run log for details."
}
