<<<<<<< HEAD
# ==========================================================
# Script      : Win_exporter.ps1
# Description : Installs the TSL3 extra metrics for windows_exporter on a Windows
#               server. It creates three collector scripts in C:\node_exporter,
#               one hourly scheduled task (SYSTEM) for each of them, runs each
#               collector once and checks that windows_exporter serves the
#               metrics (default port 9182). The collectors write .prom files to
#               C:\node_exporter\textfile_collector:
#
#                 plesk_license.ps1  -> plesk_license.prom
#                     plesk_license_invalid, plesk_license_expired,
#                     plesk_version_info, plesk_license_info
#                 plesk_accounts.ps1 -> plesk_accounts.prom
#                     plesk_customers_total (admin not included),
#                     plesk_customers_suspended_total,
#                     plesk_subscriptions_suspended_total, plesk_resellers_total,
#                     plesk_accounts_scrape_success,
#                     plesk_accounts_scrape_timestamp_seconds
#                 check_firewall.ps1 -> windows_firewall.prom
#                     windows_firewall_enabled (1 = all profiles enabled)
#
#               The two Plesk collectors are skipped (with a warning) when Plesk
#               is not installed. A value that cannot be read is left out of the
#               .prom file instead of being written as 0. Running the installer
#               again updates the collectors and the tasks.
# Team        : Tech Support L3
# Author      : A.Pourabbas
# Version     : 1.0.0
# Usage       : Win_exporter.ps1 [-Uninstall] [-DryRun] [-InstallDir <dir>] [-TextfileDir <dir>]
#               [-IntervalHours <1-23>] [-ExporterPort <port>] [-Help] [-Version]
#               Install : iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Win_exporter.ps1)
#               Options : & ([scriptblock]::Create((irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Win_exporter.ps1))) -DryRun
#               (with iex the parameters keep their defaults; use the scriptblock form to pass options)
# Options     : (none)          Install or update
#               -Uninstall      Remove the three tasks, the three collectors and the three .prom files
#               -DryRun         Show what would be done, change nothing (Administrator not required)
#               -InstallDir     Folder of the collector scripts (default: C:\node_exporter)
#               -TextfileDir    windows_exporter textfile folder (default: C:\node_exporter\textfile_collector)
#               -IntervalHours  Run interval of every task in hours, 1 to 23 (default: 1)
#               -ExporterPort   windows_exporter port used for the final check (default: 9182)
#               -Help           Show usage
#               -Version        Show script version
#               Folders must be local paths without spaces (for example C:\node_exporter).
# Requires    : Administrator, Windows PowerShell 5.1 or later, windows_exporter with the
#               textfile collector reading -TextfileDir, Plesk for Windows (Plesk collectors only)
# Exit codes  : 0 OK, 1 error (including a collector whose first run failed), 2 usage,
#               3 dependency, 4 permission
#               When started with iex or a scriptblock the exit code is only set in
#               $LASTEXITCODE, so the calling PowerShell session is not closed.
# Files       : <InstallDir>\plesk_license.ps1, plesk_accounts.ps1, check_firewall.ps1
#               <TextfileDir>\plesk_license.prom, plesk_accounts.prom, windows_firewall.prom
#               Scheduled tasks: Plesk License Exporter, Plesk Accounts Exporter,
#               Windows Firewall Exporter
# ==========================================================

param(
    [switch]$Uninstall,
    [switch]$DryRun,
    [string]$InstallDir = 'C:\node_exporter',
    [string]$TextfileDir = 'C:\node_exporter\textfile_collector',
    [int]$IntervalHours = 1,
    [int]$ExporterPort = 9182,
    [switch]$Help,
    [switch]$Version
)

$SCRIPT_NAME    = 'Win_exporter'
$SCRIPT_VERSION = '1.0.0'

$EXIT_OK         = 0
$EXIT_ERROR      = 1
$EXIT_USAGE      = 2
$EXIT_DEPENDENCY = 3
$EXIT_PERMISSION = 4

# Function    : Show-Usage
# Description : Prints usage and options
function Show-Usage {
@"
Usage: $SCRIPT_NAME.ps1 [-Uninstall] [-DryRun] [-InstallDir <dir>] [-TextfileDir <dir>]
                        [-IntervalHours <1-23>] [-ExporterPort <port>] [-Help] [-Version]

  (no option)      Install or update the three collectors and their scheduled tasks
  -Uninstall       Remove the three tasks, the three collectors and the three .prom files
  -DryRun          Show what would be done, change nothing
  -InstallDir      Folder of the collector scripts (default: C:\node_exporter)
  -TextfileDir     windows_exporter textfile folder (default: C:\node_exporter\textfile_collector)
  -IntervalHours   Run interval of every task in hours, 1 to 23 (default: 1)
  -ExporterPort    windows_exporter port used for the final check (default: 9182)
  -Help            Show this help
  -Version         Show script version

Folders must be local paths without spaces.
"@
}

# Help and version are answered before the loader so they need no network and are not reported.
# When started with iex or a scriptblock, "return" is used instead of "exit" so the caller's session stays open.
if ($Help)    { Show-Usage; if ($PSCommandPath) { exit $EXIT_OK }; return }
if ($Version) { "$SCRIPT_NAME $SCRIPT_VERSION"; if ($PSCommandPath) { exit $EXIT_OK }; return }

# --- TSL3 loader (best effort: the install must still work when the loader is unreachable) ---
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    iex (irm -TimeoutSec 10 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1')
} catch { }
if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { param([string]$Name, [string[]]$Arguments) }
    function Stop-Tsl3Run { param([int]$ExitCode) }
    function Write-Tsl3Info    { param([string]$Message) Write-Host ('[{0}] [INFO   ] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Cyan }
    function Write-Tsl3Success { param([string]$Message) Write-Host ('[{0}] [SUCCESS] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Green }
    function Write-Tsl3Warning { param([string]$Message) Write-Host ('[{0}] [WARNING] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Yellow }
    function Write-Tsl3Error   { param([string]$Message) Write-Host ('[{0}] [ERROR  ] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Red }
    function Write-Tsl3LogOnly { param([string]$Message) }
}
$reportArgs = @()
foreach ($key in $PSBoundParameters.Keys) { $reportArgs += "-$key=$($PSBoundParameters[$key])" }
Start-Tsl3Run -Name $SCRIPT_NAME -Arguments $reportArgs

# Trailing backslashes are removed here (not in a function) so that every function sees the same value
$InstallDir = $InstallDir.TrimEnd('\')
$TextfileDir = $TextfileDir.TrimEnd('\')

# Function    : Get-LicenseCollectorScript
# Description : Returns the text of plesk_license.ps1 (the collector that the license task runs).
#               The collectors are plain ASCII, do not use the TSL3 loader (so an hourly run sends
#               no report to the panel) and print with Write-Host only.
# Arguments   : $PromPath - full path of the .prom file the collector writes
# Returns     : string
function Get-LicenseCollectorScript {
    param([string]$PromPath)
    $template = @'
# ==========================================================
# plesk_license.ps1 (version @@VERSION@@)
# Generated by Win_exporter.ps1 (Tech Support L3). Do not edit: running the
# installer again overwrites this file.
# Writes the Plesk license and version metrics for the windows_exporter textfile collector.
# Exit codes: 0 OK, 1 the license details could not be read or the file could not be written, 2 usage
# ==========================================================
param([string]$OutputFile = '@@PROM@@')

if ($OutputFile -notmatch '\.prom$') { Write-Host "OutputFile must end in .prom: $OutputFile"; exit 2 }

$PleskExe = $null
foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
    if (Test-Path -LiteralPath $c -PathType Leaf) { $PleskExe = $c; break }
}
if (-not $PleskExe) {
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $PleskExe = $cmd.Source }
}
if (-not $PleskExe) { Write-Host 'plesk.exe was not found'; exit 1 }

# Runs plesk.exe and returns the exit code and the output lines (stdout and stderr together)
function Invoke-Plesk {
    param([string[]]$Arguments)
    $global:LASTEXITCODE = 0
    $all = & $PleskExe @Arguments 2>&1
    $exit = $LASTEXITCODE
    $lines = @()
    foreach ($i in @($all)) {
        $t = "$i".Trim()
        if ($t -and $t -ne 'System.Management.Automation.RemoteException') { $lines += $t }
    }
    [pscustomobject]@{ Exit = $exit; Lines = $lines }
}

# Returns the text after the first colon of the first line that matches the pattern, or ''
function Get-KeyValue {
    param([string[]]$Lines, [string]$Pattern)
    $m = @($Lines | Where-Object { $_ -match $Pattern } | Select-Object -First 1)
    if ($m.Count -eq 0) { return '' }
    $parts = ([string]$m[0]).Split(':', 2)
    if ($parts.Count -lt 2) { return '' }
    return $parts[1].Trim()
}

# Escapes a value for use inside a Prometheus label
function Get-LabelValue {
    param([string]$Text)
    return (($Text -replace '\\', '\\') -replace '"', '\"' -replace '[\r\n]', ' ')
}

$ver = Invoke-Plesk -Arguments @('version')
$version = Get-KeyValue -Lines $ver.Lines -Pattern 'Product version'
if (-not $version) { $version = 'unknown' }

# "keyinfo.exe" is what works on the Plesk servers this was written for; "keyinfo" is the documented name
$key = Invoke-Plesk -Arguments @('bin', 'keyinfo.exe', '--list')
if ($key.Exit -ne 0) { $key = Invoke-Plesk -Arguments @('bin', 'keyinfo', '--list') }

# The license is reported as invalid when the check prints the word "invalid"
$lic = Invoke-Plesk -Arguments @('bin', 'license', '-c')
Write-Host "license check (exit $($lic.Exit)): $(($lic.Lines | Select-Object -First 3) -join ' | ')"
$invalid = [int]([bool]($lic.Lines | Where-Object { $_ -match 'invalid' }))

$edition     = Get-KeyValue -Lines $key.Lines -Pattern 'edition-name'
$license_id  = Get-KeyValue -Lines $key.Lines -Pattern 'plesk_key_id'
$update_date = Get-KeyValue -Lines $key.Lines -Pattern 'license_update_date'
$expire_date = Get-KeyValue -Lines $key.Lines -Pattern 'lim_date'

# A license whose expiry date cannot be read counts as expired
$expired = 1
try {
    $expDate = [datetime]::ParseExact($expire_date, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
    if ($expDate -ge (Get-Date)) { $expired = 0 }
} catch { }
$readOk = [bool]$expire_date
Write-Host "version=$version edition=$edition license_id=$license_id expire_date=$expire_date invalid=$invalid expired=$expired"

$lines = @()
$lines += '# HELP plesk_license_invalid 1 if the Plesk license check reports an invalid license'
$lines += '# TYPE plesk_license_invalid gauge'
$lines += "plesk_license_invalid $invalid"
$lines += '# HELP plesk_license_expired 1 if the Plesk license is expired or its expiry date cannot be read'
$lines += '# TYPE plesk_license_expired gauge'
$lines += "plesk_license_expired $expired"
$lines += '# HELP plesk_version_info Plesk product version'
$lines += '# TYPE plesk_version_info gauge'
$lines += ('plesk_version_info{{version="{0}"}} 1' -f (Get-LabelValue $version))
$lines += '# HELP plesk_license_info Plesk license details'
$lines += '# TYPE plesk_license_info gauge'
$lines += ('plesk_license_info{{edition="{0}",license_id="{1}",update_date="{2}",expire_date="{3}"}} 1' -f (Get-LabelValue $edition), (Get-LabelValue $license_id), (Get-LabelValue $update_date), (Get-LabelValue $expire_date))

# Written to a .tmp file first and then renamed, so the exporter never reads a half-written file
$tmp = "$OutputFile.tmp"
try {
    [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $OutputFile -Force -ErrorAction Stop
} catch {
    Write-Host "Could not write ${OutputFile}: $($_.Exception.Message)"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Metrics written to $OutputFile"
if ($readOk) { exit 0 } else { Write-Host 'The license details (keyinfo) could not be read.'; exit 1 }
'@
    return $template.Replace('@@VERSION@@', $SCRIPT_VERSION).Replace('@@PROM@@', $PromPath)
}

# Function    : Get-AccountsCollectorScript
# Description : Returns the text of plesk_accounts.ps1 (customers, suspended, resellers)
# Arguments   : $PromPath - full path of the .prom file the collector writes
# Returns     : string
function Get-AccountsCollectorScript {
    param([string]$PromPath)
    $template = @'
# ==========================================================
# plesk_accounts.ps1 (version @@VERSION@@)
# Generated by Win_exporter.ps1 (Tech Support L3). Do not edit: running the
# installer again overwrites this file.
# Writes the Plesk account counts for the windows_exporter textfile collector.
# Exit codes: 0 OK, 1 a count could not be read or the file could not be written, 2 usage
# ==========================================================
param([string]$OutputFile = '@@PROM@@')

if ($OutputFile -notmatch '\.prom$') { Write-Host "OutputFile must end in .prom: $OutputFile"; exit 2 }

$PleskExe = $null
foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
    if (Test-Path -LiteralPath $c -PathType Leaf) { $PleskExe = $c; break }
}
if (-not $PleskExe) {
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $PleskExe = $cmd.Source }
}
if (-not $PleskExe) { Write-Host 'plesk.exe was not found' }

# Runs plesk.exe and returns the exit code, stdout lines and stderr lines
function Invoke-Plesk {
    param([string[]]$Arguments)
    $out = @(); $err = @(); $exit = -1
    if ($PleskExe) {
        $global:LASTEXITCODE = 0
        $all = & $PleskExe @Arguments 2>&1
        $exit = $LASTEXITCODE
        foreach ($i in @($all)) {
            if ($i -is [System.Management.Automation.ErrorRecord]) {
                if ($i.ToString() -ne 'System.Management.Automation.RemoteException') { $err += $i.ToString() }
            }
            elseif ($null -ne $i) { $out += [string]$i }
        }
    }
    [pscustomobject]@{ Exit = $exit; Out = $out; Err = $err }
}

# Reads the single number printed by a "plesk db" SELECT COUNT query, or $null when it fails
function Get-DbCount {
    param([string]$Label, [string]$Query)
    $r = Invoke-Plesk -Arguments @('db', $Query)
    if ($r.Exit -ne 0) {
        Write-Host "$Label : database query failed (exit $($r.Exit)) $(($r.Err + $r.Out | Select-Object -First 2) -join ' | ')"
        return $null
    }
    $row = @($r.Out | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\|?\s*\d+\s*\|?$' } | Select-Object -Last 1)
    if ($row.Count -eq 0) {
        Write-Host "$Label : database query returned no number"
        return $null
    }
    $n = [int]($row[0] -replace '[^\d]', '')
    Write-Host "$Label : $n"
    return $n
}

# Customers come from the database (admin is not a customer). The CLI list is only a fallback and also lists 'admin'.
$customers = Get-DbCount 'customers' "SELECT COUNT(*) FROM clients WHERE type='client'"
if ($null -eq $customers) {
    $r = Invoke-Plesk -Arguments @('bin', 'customer', '--list')
    if ($r.Exit -eq 0) {
        $customers = @($r.Out | Where-Object { $_.Trim() -ne '' -and $_.Trim() -ne 'admin' }).Count
        Write-Host "customers : $customers (CLI fallback)"
    }
}

# "plesk bin reseller --list" is not supported on every Plesk version, so the database is used
$resellers = Get-DbCount 'resellers' "SELECT COUNT(*) FROM clients WHERE type='reseller'"

# Suspension is stored on the subscription (domains.status, 0 = active), not on the customer
$suspSubs = Get-DbCount 'suspended subscriptions' 'SELECT COUNT(*) FROM domains WHERE webspace_id=0 AND status<>0'
$suspCust = Get-DbCount 'suspended customers' "SELECT COUNT(DISTINCT d.cl_id) FROM domains d JOIN clients c ON c.id=d.cl_id WHERE d.webspace_id=0 AND d.status<>0 AND c.type='client'"

$success = [int]($null -ne $customers -and $null -ne $resellers -and $null -ne $suspSubs -and $null -ne $suspCust)
$epoch = New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)
$now = [int64]([DateTime]::UtcNow - $epoch).TotalSeconds

# A count that could not be read is left out, so Grafana shows "no data" instead of a false 0
$lines = @()
if ($null -ne $customers) {
    $lines += '# HELP plesk_customers_total Number of Plesk customers (users), admin not included'
    $lines += '# TYPE plesk_customers_total gauge'
    $lines += "plesk_customers_total $customers"
}
if ($null -ne $suspCust) {
    $lines += '# HELP plesk_customers_suspended_total Number of customers with at least one suspended subscription'
    $lines += '# TYPE plesk_customers_suspended_total gauge'
    $lines += "plesk_customers_suspended_total $suspCust"
}
if ($null -ne $suspSubs) {
    $lines += '# HELP plesk_subscriptions_suspended_total Number of suspended subscriptions'
    $lines += '# TYPE plesk_subscriptions_suspended_total gauge'
    $lines += "plesk_subscriptions_suspended_total $suspSubs"
}
if ($null -ne $resellers) {
    $lines += '# HELP plesk_resellers_total Number of Plesk resellers'
    $lines += '# TYPE plesk_resellers_total gauge'
    $lines += "plesk_resellers_total $resellers"
}
$lines += '# HELP plesk_accounts_scrape_success 1 if all counts were read successfully, 0 otherwise'
$lines += '# TYPE plesk_accounts_scrape_success gauge'
$lines += "plesk_accounts_scrape_success $success"
$lines += '# HELP plesk_accounts_scrape_timestamp_seconds Unix time of the last run of the Plesk accounts collector'
$lines += '# TYPE plesk_accounts_scrape_timestamp_seconds gauge'
$lines += "plesk_accounts_scrape_timestamp_seconds $now"

# Written to a .tmp file first and then renamed, so the exporter never reads a half-written file
$tmp = "$OutputFile.tmp"
try {
    [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $OutputFile -Force -ErrorAction Stop
} catch {
    Write-Host "Could not write ${OutputFile}: $($_.Exception.Message)"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Metrics written to $OutputFile (scrape_success=$success)"
if ($success -eq 1) { exit 0 } else { exit 1 }
'@
    return $template.Replace('@@VERSION@@', $SCRIPT_VERSION).Replace('@@PROM@@', $PromPath)
}

# Function    : Get-FirewallCollectorScript
# Description : Returns the text of check_firewall.ps1 (Windows Firewall status)
# Arguments   : $PromPath - full path of the .prom file the collector writes
# Returns     : string
function Get-FirewallCollectorScript {
    param([string]$PromPath)
    $template = @'
# ==========================================================
# check_firewall.ps1 (version @@VERSION@@)
# Generated by Win_exporter.ps1 (Tech Support L3). Do not edit: running the
# installer again overwrites this file.
# Writes the Windows Firewall status for the windows_exporter textfile collector.
# Exit codes: 0 OK, 1 the status could not be read or the file could not be written, 2 usage
# ==========================================================
param([string]$OutputFile = '@@PROM@@')

if ($OutputFile -notmatch '\.prom$') { Write-Host "OutputFile must end in .prom: $OutputFile"; exit 2 }

# The status is 1 only when every firewall profile (Domain, Private, Public) is enabled
try { $profiles = @(Get-NetFirewallProfile -ErrorAction Stop) }
catch { Write-Host "Get-NetFirewallProfile failed: $($_.Exception.Message)"; exit 1 }
if ($profiles.Count -eq 0) { Write-Host 'Get-NetFirewallProfile returned no profiles'; exit 1 }

$disabled = @($profiles | Where-Object { "$($_.Enabled)" -eq 'False' })
$status = [int]($disabled.Count -eq 0)
Write-Host "profiles: $(($profiles | ForEach-Object { "$($_.Name)=$($_.Enabled)" }) -join ', ')"

$lines = @()
$lines += '# HELP windows_firewall_enabled Windows Firewall enabled status (1 = all profiles enabled)'
$lines += '# TYPE windows_firewall_enabled gauge'
$lines += "windows_firewall_enabled $status"

# Written to a .tmp file first and then renamed, so the exporter never reads a half-written file
$tmp = "$OutputFile.tmp"
try {
    [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $OutputFile -Force -ErrorAction Stop
} catch {
    Write-Host "Could not write ${OutputFile}: $($_.Exception.Message)"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Metrics written to $OutputFile (windows_firewall_enabled=$status)"
exit 0
'@
    return $template.Replace('@@VERSION@@', $SCRIPT_VERSION).Replace('@@PROM@@', $PromPath)
}

# Function    : Get-CollectorList
# Description : Describes the three collectors: script file, .prom file, task name, the metric used to
#               check the endpoint, whether Plesk is needed and the function that builds the script
# Returns     : array of hashtables
function Get-CollectorList {
    return @(
        @{ Key = 'plesk_license';  File = 'plesk_license.ps1';  Prom = 'plesk_license.prom';  Task = 'Plesk License Exporter';   Marker = 'plesk_license_invalid';       NeedsPlesk = $true;  Builder = 'Get-LicenseCollectorScript' },
        @{ Key = 'plesk_accounts'; File = 'plesk_accounts.ps1'; Prom = 'plesk_accounts.prom'; Task = 'Plesk Accounts Exporter';  Marker = 'plesk_accounts_scrape_success'; NeedsPlesk = $true;  Builder = 'Get-AccountsCollectorScript' },
        @{ Key = 'check_firewall'; File = 'check_firewall.ps1'; Prom = 'windows_firewall.prom'; Task = 'Windows Firewall Exporter'; Marker = 'windows_firewall_enabled';   NeedsPlesk = $false; Builder = 'Get-FirewallCollectorScript' }
    )
}

# Function    : Find-PleskExe
# Description : Locates plesk.exe
# Returns     : full path, or $null when Plesk is not installed
function Find-PleskExe {
    foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

# Function    : Test-TaskExists
# Description : Checks whether a scheduled task exists
# Arguments   : $Name - task name
# Returns     : $true or $false
function Test-TaskExists {
    param([string]$Name)
    & schtasks.exe /Query /TN $Name *> $null
    return ($LASTEXITCODE -eq 0)
}

# Function    : Test-ExporterConfig
# Description : Warns when windows_exporter does not read the textfile folder. The service
#               command line is only a hint (settings can also come from a config file), so
#               this never fails the install; the metrics endpoint is the real check.
function Test-ExporterConfig {
    $svc = $null
    try { $svc = Get-CimInstance Win32_Service -Filter "Name='windows_exporter'" -ErrorAction Stop } catch { }
    if (-not $svc) {
        Write-Tsl3Warning 'Service windows_exporter was not found. Make sure an exporter reads the textfile folder.'
        return
    }
    if ($svc.PathName -match 'textfile\.director(?:y|ies)[= ]+"?([^"\s]+)') {
        $dirs = @($Matches[1] -split ',' | ForEach-Object { $_.TrimEnd('\') })
        if ($dirs -contains $TextfileDir) { Write-Tsl3Info "windows_exporter reads the textfile folder $TextfileDir" }
        else { Write-Tsl3Warning "windows_exporter reads '$($dirs -join ', ')' and not '$TextfileDir'. Use -TextfileDir or change the exporter." }
    }
    else {
        Write-Tsl3Info 'The textfile folder of windows_exporter is not on its service command line; it is checked through the metrics endpoint at the end.'
    }
}

# Function    : Find-OtherTasks
# Description : Warns about scheduled tasks with another name that run one of the collector scripts, because
#               they would run it twice (for example a task that was created by hand before this installer)
# Arguments   : $Collectors - the collectors that are installed
function Find-OtherTasks {
    param($Collectors)
    try {
        $ours = @($Collectors | ForEach-Object { $_.Task })
        $names = @($Collectors | ForEach-Object { [regex]::Escape($_.File) })
        $pattern = '(?i)(' + ($names -join '|') + ')'
        foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
            if ($ours -contains $t.TaskName) { continue }
            $text = (@($t.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' '
            if ($text -match $pattern) {
                Write-Tsl3Warning "Another task '$($t.TaskPath)$($t.TaskName)' also runs a collector ($($Matches[1])). Delete it to avoid double runs: schtasks /Delete /TN `"$($t.TaskName)`" /F"
            }
        }
    } catch { Write-Tsl3LogOnly "Could not list the scheduled tasks: $($_.Exception.Message)" }
}

# Function    : Install-Collector
# Description : Writes the collector script and creates or updates its scheduled task
# Arguments   : $Collector - one entry of Get-CollectorList
# Returns     : $true on success, $false on error
function Install-Collector {
    param($Collector)
    $path = Join-Path $InstallDir $Collector.File
    $prom = Join-Path $TextfileDir $Collector.Prom
    $prefix = $(if ($DryRun) { '[dry-run] would: ' } else { '' })

    $content = & $Collector.Builder -PromPath $prom
    if ($content -match '[^\x09\x0a\x0d\x20-\x7e]') {
        Write-Tsl3Error "Internal error: the text of $($Collector.File) contains non-ASCII characters."
        return $false
    }

    $current = $null
    if (Test-Path -LiteralPath $path -PathType Leaf) { $current = [IO.File]::ReadAllText($path) }
    if ($current -eq $content) {
        Write-Tsl3Info "$($Collector.File) is already up to date."
    }
    else {
        Write-Tsl3Info "${prefix}$(if ($null -ne $current) { 'update' } else { 'write' }) $path"
        if (-not $DryRun) {
            try { [IO.File]::WriteAllText($path, $content, (New-Object Text.UTF8Encoding($false))) }
            catch { Write-Tsl3Error "Could not write ${path}: $($_.Exception.Message)"; return $false }
        }
    }

    $existed = Test-TaskExists -Name $Collector.Task
    Write-Tsl3Info "${prefix}$(if ($existed) { 'update' } else { 'create' }) scheduled task '$($Collector.Task)' (every $IntervalHours hour(s), SYSTEM)"
    if ($DryRun) { return $true }

    $taskCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path"
    $result = & schtasks.exe /Create /TN $Collector.Task /SC HOURLY /MO ([string]$IntervalHours) /RU SYSTEM /RL HIGHEST /F /TR $taskCommand 2>&1
    Write-Tsl3LogOnly "schtasks /Create '$($Collector.Task)' exit $LASTEXITCODE : $($result -join ' ')"
    if ($LASTEXITCODE -ne 0) {
        Write-Tsl3Error "Could not create the scheduled task '$($Collector.Task)': $($result -join ' ')"
        return $false
    }
    # Stop a hanging command after 10 minutes (the default limit is 72 hours). Not critical.
    try {
        $task = Get-ScheduledTask -TaskName $Collector.Task -ErrorAction Stop
        $task.Settings.ExecutionTimeLimit = 'PT10M'
        Set-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null
    } catch { Write-Tsl3Warning "Could not set the 10 minute run limit on '$($Collector.Task)': $($_.Exception.Message)" }
    return $true
}

# Function    : Test-Collector
# Description : Runs one collector once and shows its output and its metrics
# Arguments   : $Collector - one entry of Get-CollectorList
# Returns     : $true when the collector exited with 0
function Test-Collector {
    param($Collector)
    $path = Join-Path $InstallDir $Collector.File
    $prom = Join-Path $TextfileDir $Collector.Prom
    Write-Tsl3Info "Running $($Collector.File) once..."
    $run = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path 2>&1
    $runExit = $LASTEXITCODE
    foreach ($line in @($run)) { if ("$line".Trim()) { Write-Tsl3Info "  $($Collector.Key): $line" } }
    if (-not (Test-Path -LiteralPath $prom -PathType Leaf)) {
        Write-Tsl3Error "$($Collector.File) did not create $prom (exit $runExit)."
        return $false
    }
    foreach ($line in (Get-Content -LiteralPath $prom | Where-Object { $_ -notmatch '^#' })) { Write-Tsl3Info "  metric: $line" }
    if ($runExit -ne 0) {
        Write-Tsl3Error "$($Collector.File) finished with exit code ${runExit}: at least one value could not be read."
        return $false
    }
    return $true
}

# Function    : Install-All
# Description : Installs every collector that can run on this server, runs each once and checks
#               that windows_exporter serves the metrics
# Returns     : exit code
function Install-All {
    $prefix = $(if ($DryRun) { '[dry-run] would: ' } else { '' })
    $plesk = Find-PleskExe
    $collectors = @()
    foreach ($c in (Get-CollectorList)) {
        if ($c.NeedsPlesk -and -not $plesk) { Write-Tsl3Warning "plesk.exe was not found, $($c.File) is skipped."; continue }
        $collectors += $c
    }
    if ($collectors.Count -eq 0) {
        Write-Tsl3Error 'Nothing to install.'
        return $EXIT_DEPENDENCY
    }
    if ($plesk) { Write-Tsl3Info "plesk.exe: $plesk" }

    Test-ExporterConfig

    foreach ($dir in @($InstallDir, $TextfileDir)) {
        if (Test-Path -LiteralPath $dir -PathType Container) { continue }
        Write-Tsl3Info "${prefix}create folder $dir"
        if (-not $DryRun) {
            try { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
            catch { Write-Tsl3Error "Could not create ${dir}: $($_.Exception.Message)"; return $EXIT_ERROR }
        }
    }

    $failed = 0
    foreach ($c in $collectors) { if (-not (Install-Collector -Collector $c)) { $failed++ } }
    if ($failed -gt 0) { return $EXIT_ERROR }
    Find-OtherTasks -Collectors $collectors

    if ($DryRun) {
        Write-Tsl3Info "[dry-run] would: run each collector once and check http://localhost:$ExporterPort/metrics"
        Write-Tsl3Success 'Dry run finished, nothing was changed.'
        return $EXIT_OK
    }

    foreach ($c in $collectors) { if (-not (Test-Collector -Collector $c)) { $failed++ } }

    try {
        $ProgressPreference = 'SilentlyContinue'
        $page = (Invoke-WebRequest -UseBasicParsing -Uri "http://localhost:$ExporterPort/metrics" -TimeoutSec 10 -ErrorAction Stop).Content
        foreach ($c in $collectors) {
            if ($page -match [regex]::Escape($c.Marker)) { Write-Tsl3Success "Port ${ExporterPort} serves $($c.Marker)." }
            else { Write-Tsl3Warning "Port ${ExporterPort} answers but $($c.Marker) is missing. windows_exporter does not read $TextfileDir (see the warning above)." }
        }
    } catch {
        Write-Tsl3Warning "Could not read http://localhost:${ExporterPort}/metrics: $($_.Exception.Message)"
    }

    if ($failed -gt 0) { return $EXIT_ERROR }
    Write-Tsl3Success "Installed $($collectors.Count) collector(s). Each task runs every $IntervalHours hour(s)."
    return $EXIT_OK
}

# Function    : Uninstall-All
# Description : Removes the three tasks, the three collector scripts and the three .prom files. Only these
#               fixed items are removed; the folders are kept.
# Returns     : exit code
function Uninstall-All {
    $prefix = $(if ($DryRun) { '[dry-run] would: ' } else { '' })
    $errors = 0
    foreach ($c in (Get-CollectorList)) {
        if (Test-TaskExists -Name $c.Task) {
            Write-Tsl3Info "${prefix}delete scheduled task '$($c.Task)'"
            if (-not $DryRun) {
                $result = & schtasks.exe /Delete /TN $c.Task /F 2>&1
                Write-Tsl3LogOnly "schtasks /Delete '$($c.Task)' exit $LASTEXITCODE : $($result -join ' ')"
                if ($LASTEXITCODE -ne 0) { Write-Tsl3Error "Could not delete the task '$($c.Task)': $($result -join ' ')"; $errors++ }
            }
        }
        else { Write-Tsl3Info "Scheduled task '$($c.Task)' does not exist." }

        foreach ($file in @((Join-Path $InstallDir $c.File), (Join-Path $TextfileDir $c.Prom))) {
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Write-Tsl3Info "Not found, skipped: $file"; continue }
            Write-Tsl3Info "${prefix}delete $file"
            if (-not $DryRun) {
                try { Remove-Item -LiteralPath $file -Force -ErrorAction Stop }
                catch { Write-Tsl3Error "Could not delete ${file}: $($_.Exception.Message)"; $errors++ }
            }
        }
    }
    if ($errors -gt 0) { return $EXIT_ERROR }
    Write-Tsl3Success $(if ($DryRun) { 'Dry run finished, nothing was changed.' } else { 'Uninstalled.' })
    return $EXIT_OK
}

# Function    : Invoke-Main
# Description : Validates the arguments and the environment, then installs or uninstalls
# Returns     : exit code
function Invoke-Main {
    foreach ($item in @(@('-InstallDir', $InstallDir), @('-TextfileDir', $TextfileDir))) {
        if ($item[1] -notmatch '^[A-Za-z]:\\[A-Za-z0-9_.\\-]+$' -or $item[1] -match '\.\.') {
            Write-Tsl3Error "$($item[0]) must be a local path without spaces, for example C:\node_exporter: $($item[1])"
            return $EXIT_USAGE
        }
    }
    if ($IntervalHours -lt 1 -or $IntervalHours -gt 23) {
        Write-Tsl3Error "-IntervalHours must be between 1 and 23: $IntervalHours"
        return $EXIT_USAGE
    }
    if ($ExporterPort -lt 1 -or $ExporterPort -gt 65535) {
        Write-Tsl3Error "-ExporterPort must be between 1 and 65535: $ExporterPort"
        return $EXIT_USAGE
    }

    # A dry run changes nothing, so it only warns about missing privileges
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        if (-not $DryRun) {
            Write-Tsl3Error 'This script must be run as Administrator.'
            return $EXIT_PERMISSION
        }
        Write-Tsl3Warning 'Not running as Administrator: this is only acceptable for a dry run.'
    }

    if (-not (Get-Command schtasks.exe -ErrorAction SilentlyContinue)) {
        Write-Tsl3Error 'schtasks.exe was not found.'
        return $EXIT_DEPENDENCY
    }

    Write-Tsl3Info "Script version $SCRIPT_VERSION, mode: $(if ($Uninstall) { 'uninstall' } else { 'install' })$(if ($DryRun) { ' (dry run)' })"
    if ($Uninstall) { return (Uninstall-All) }
    return (Install-All)
}

$exitCode = $EXIT_ERROR
try { $exitCode = [int]@(Invoke-Main)[-1] }
catch { Write-Tsl3Error "Unexpected error: $($_.Exception.Message)" }
Stop-Tsl3Run -ExitCode $exitCode
if ($PSCommandPath) { exit $exitCode }
$global:LASTEXITCODE = $exitCode
=======
# ==========================================================
# Script      : Win_exporter.ps1
# Description : Installs the TSL3 extra metrics for windows_exporter on a Windows
#               server. It creates three collector scripts in C:\node_exporter,
#               one hourly scheduled task (SYSTEM) for each of them, runs each
#               collector once and checks that windows_exporter serves the
#               metrics (default port 9182). The collectors write .prom files to
#               C:\node_exporter\textfile_collector:
#
#                 plesk_license.ps1  -> plesk_license.prom
#                     plesk_license_invalid, plesk_license_expired,
#                     plesk_version_info, plesk_license_info
#                 plesk_accounts.ps1 -> plesk_accounts.prom
#                     plesk_customers_total (admin not included),
#                     plesk_customers_suspended_total,
#                     plesk_subscriptions_suspended_total, plesk_resellers_total,
#                     plesk_accounts_scrape_success,
#                     plesk_accounts_scrape_timestamp_seconds
#                 check_firewall.ps1 -> windows_firewall.prom
#                     windows_firewall_enabled (1 = all profiles enabled)
#
#               The two Plesk collectors are skipped (with a warning) when Plesk
#               is not installed. A value that cannot be read is left out of the
#               .prom file instead of being written as 0. Running the installer
#               again updates the collectors and the tasks.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : Win_exporter.ps1 [-Uninstall] [-DryRun] [-InstallDir <dir>] [-TextfileDir <dir>]
#               [-IntervalHours <1-23>] [-ExporterPort <port>] [-Help] [-Version]
#               Install : iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Win_exporter.ps1)
#               Options : & ([scriptblock]::Create((irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Win_exporter.ps1))) -DryRun
#               (with iex the parameters keep their defaults; use the scriptblock form to pass options)
# Options     : (none)          Install or update
#               -Uninstall      Remove the three tasks, the three collectors and the three .prom files
#               -DryRun         Show what would be done, change nothing (Administrator not required)
#               -InstallDir     Folder of the collector scripts (default: C:\node_exporter)
#               -TextfileDir    windows_exporter textfile folder (default: C:\node_exporter\textfile_collector)
#               -IntervalHours  Run interval of every task in hours, 1 to 23 (default: 1)
#               -ExporterPort   windows_exporter port used for the final check (default: 9182)
#               -Help           Show usage
#               -Version        Show script version
#               Folders must be local paths without spaces (for example C:\node_exporter).
# Requires    : Administrator, Windows PowerShell 5.1 or later, windows_exporter with the
#               textfile collector reading -TextfileDir, Plesk for Windows (Plesk collectors only)
# Exit codes  : 0 OK, 1 error (including a collector whose first run failed), 2 usage,
#               3 dependency, 4 permission
#               When started with iex or a scriptblock the exit code is only set in
#               $LASTEXITCODE, so the calling PowerShell session is not closed.
# Files       : <InstallDir>\plesk_license.ps1, plesk_accounts.ps1, check_firewall.ps1
#               <TextfileDir>\plesk_license.prom, plesk_accounts.prom, windows_firewall.prom
#               Scheduled tasks: Plesk License Exporter, Plesk Accounts Exporter,
#               Windows Firewall Exporter
# ==========================================================

param(
    [switch]$Uninstall,
    [switch]$DryRun,
    [string]$InstallDir = 'C:\node_exporter',
    [string]$TextfileDir = 'C:\node_exporter\textfile_collector',
    [int]$IntervalHours = 1,
    [int]$ExporterPort = 9182,
    [switch]$Help,
    [switch]$Version
)

$SCRIPT_NAME    = 'Win_exporter'
$SCRIPT_VERSION = '1.0.0'

$EXIT_OK         = 0
$EXIT_ERROR      = 1
$EXIT_USAGE      = 2
$EXIT_DEPENDENCY = 3
$EXIT_PERMISSION = 4

# Function    : Show-Usage
# Description : Prints usage and options
function Show-Usage {
@"
Usage: $SCRIPT_NAME.ps1 [-Uninstall] [-DryRun] [-InstallDir <dir>] [-TextfileDir <dir>]
                        [-IntervalHours <1-23>] [-ExporterPort <port>] [-Help] [-Version]

  (no option)      Install or update the three collectors and their scheduled tasks
  -Uninstall       Remove the three tasks, the three collectors and the three .prom files
  -DryRun          Show what would be done, change nothing
  -InstallDir      Folder of the collector scripts (default: C:\node_exporter)
  -TextfileDir     windows_exporter textfile folder (default: C:\node_exporter\textfile_collector)
  -IntervalHours   Run interval of every task in hours, 1 to 23 (default: 1)
  -ExporterPort    windows_exporter port used for the final check (default: 9182)
  -Help            Show this help
  -Version         Show script version

Folders must be local paths without spaces.
"@
}

# Help and version are answered before the loader so they need no network and are not reported.
# When started with iex or a scriptblock, "return" is used instead of "exit" so the caller's session stays open.
if ($Help)    { Show-Usage; if ($PSCommandPath) { exit $EXIT_OK }; return }
if ($Version) { "$SCRIPT_NAME $SCRIPT_VERSION"; if ($PSCommandPath) { exit $EXIT_OK }; return }

# --- TSL3 loader (best effort: the install must still work when the loader is unreachable) ---
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    iex (irm -TimeoutSec 10 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1')
} catch { }
if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { param([string]$Name, [string[]]$Arguments) }
    function Stop-Tsl3Run { param([int]$ExitCode) }
    function Write-Tsl3Info    { param([string]$Message) Write-Host ('[{0}] [INFO   ] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Cyan }
    function Write-Tsl3Success { param([string]$Message) Write-Host ('[{0}] [SUCCESS] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Green }
    function Write-Tsl3Warning { param([string]$Message) Write-Host ('[{0}] [WARNING] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Yellow }
    function Write-Tsl3Error   { param([string]$Message) Write-Host ('[{0}] [ERROR  ] - {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -ForegroundColor Red }
    function Write-Tsl3LogOnly { param([string]$Message) }
}
$reportArgs = @()
foreach ($key in $PSBoundParameters.Keys) { $reportArgs += "-$key=$($PSBoundParameters[$key])" }
Start-Tsl3Run -Name $SCRIPT_NAME -Arguments $reportArgs

# Trailing backslashes are removed here (not in a function) so that every function sees the same value
$InstallDir = $InstallDir.TrimEnd('\')
$TextfileDir = $TextfileDir.TrimEnd('\')

# Function    : Get-LicenseCollectorScript
# Description : Returns the text of plesk_license.ps1 (the collector that the license task runs).
#               The collectors are plain ASCII, do not use the TSL3 loader (so an hourly run sends
#               no report to the panel) and print with Write-Host only.
# Arguments   : $PromPath - full path of the .prom file the collector writes
# Returns     : string
function Get-LicenseCollectorScript {
    param([string]$PromPath)
    $template = @'
# ==========================================================
# plesk_license.ps1 (version @@VERSION@@)
# Generated by Win_exporter.ps1 (Tech Support L3). Do not edit: running the
# installer again overwrites this file.
# Writes the Plesk license and version metrics for the windows_exporter textfile collector.
# Exit codes: 0 OK, 1 the license details could not be read or the file could not be written, 2 usage
# ==========================================================
param([string]$OutputFile = '@@PROM@@')

if ($OutputFile -notmatch '\.prom$') { Write-Host "OutputFile must end in .prom: $OutputFile"; exit 2 }

$PleskExe = $null
foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
    if (Test-Path -LiteralPath $c -PathType Leaf) { $PleskExe = $c; break }
}
if (-not $PleskExe) {
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $PleskExe = $cmd.Source }
}
if (-not $PleskExe) { Write-Host 'plesk.exe was not found'; exit 1 }

# Runs plesk.exe and returns the exit code and the output lines (stdout and stderr together)
function Invoke-Plesk {
    param([string[]]$Arguments)
    $global:LASTEXITCODE = 0
    $all = & $PleskExe @Arguments 2>&1
    $exit = $LASTEXITCODE
    $lines = @()
    foreach ($i in @($all)) {
        $t = "$i".Trim()
        if ($t -and $t -ne 'System.Management.Automation.RemoteException') { $lines += $t }
    }
    [pscustomobject]@{ Exit = $exit; Lines = $lines }
}

# Returns the text after the first colon of the first line that matches the pattern, or ''
function Get-KeyValue {
    param([string[]]$Lines, [string]$Pattern)
    $m = @($Lines | Where-Object { $_ -match $Pattern } | Select-Object -First 1)
    if ($m.Count -eq 0) { return '' }
    $parts = ([string]$m[0]).Split(':', 2)
    if ($parts.Count -lt 2) { return '' }
    return $parts[1].Trim()
}

# Escapes a value for use inside a Prometheus label
function Get-LabelValue {
    param([string]$Text)
    return (($Text -replace '\\', '\\') -replace '"', '\"' -replace '[\r\n]', ' ')
}

$ver = Invoke-Plesk -Arguments @('version')
$version = Get-KeyValue -Lines $ver.Lines -Pattern 'Product version'
if (-not $version) { $version = 'unknown' }

# "keyinfo.exe" is what works on the Plesk servers this was written for; "keyinfo" is the documented name
$key = Invoke-Plesk -Arguments @('bin', 'keyinfo.exe', '--list')
if ($key.Exit -ne 0) { $key = Invoke-Plesk -Arguments @('bin', 'keyinfo', '--list') }

# The license is reported as invalid when the check prints the word "invalid"
$lic = Invoke-Plesk -Arguments @('bin', 'license', '-c')
Write-Host "license check (exit $($lic.Exit)): $(($lic.Lines | Select-Object -First 3) -join ' | ')"
$invalid = [int]([bool]($lic.Lines | Where-Object { $_ -match 'invalid' }))

$edition     = Get-KeyValue -Lines $key.Lines -Pattern 'edition-name'
$license_id  = Get-KeyValue -Lines $key.Lines -Pattern 'plesk_key_id'
$update_date = Get-KeyValue -Lines $key.Lines -Pattern 'license_update_date'
$expire_date = Get-KeyValue -Lines $key.Lines -Pattern 'lim_date'

# A license whose expiry date cannot be read counts as expired
$expired = 1
try {
    $expDate = [datetime]::ParseExact($expire_date, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
    if ($expDate -ge (Get-Date)) { $expired = 0 }
} catch { }
$readOk = [bool]$expire_date
Write-Host "version=$version edition=$edition license_id=$license_id expire_date=$expire_date invalid=$invalid expired=$expired"

$lines = @()
$lines += '# HELP plesk_license_invalid 1 if the Plesk license check reports an invalid license'
$lines += '# TYPE plesk_license_invalid gauge'
$lines += "plesk_license_invalid $invalid"
$lines += '# HELP plesk_license_expired 1 if the Plesk license is expired or its expiry date cannot be read'
$lines += '# TYPE plesk_license_expired gauge'
$lines += "plesk_license_expired $expired"
$lines += '# HELP plesk_version_info Plesk product version'
$lines += '# TYPE plesk_version_info gauge'
$lines += ('plesk_version_info{{version="{0}"}} 1' -f (Get-LabelValue $version))
$lines += '# HELP plesk_license_info Plesk license details'
$lines += '# TYPE plesk_license_info gauge'
$lines += ('plesk_license_info{{edition="{0}",license_id="{1}",update_date="{2}",expire_date="{3}"}} 1' -f (Get-LabelValue $edition), (Get-LabelValue $license_id), (Get-LabelValue $update_date), (Get-LabelValue $expire_date))

# Written to a .tmp file first and then renamed, so the exporter never reads a half-written file
$tmp = "$OutputFile.tmp"
try {
    [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $OutputFile -Force -ErrorAction Stop
} catch {
    Write-Host "Could not write ${OutputFile}: $($_.Exception.Message)"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Metrics written to $OutputFile"
if ($readOk) { exit 0 } else { Write-Host 'The license details (keyinfo) could not be read.'; exit 1 }
'@
    return $template.Replace('@@VERSION@@', $SCRIPT_VERSION).Replace('@@PROM@@', $PromPath)
}

# Function    : Get-AccountsCollectorScript
# Description : Returns the text of plesk_accounts.ps1 (customers, suspended, resellers)
# Arguments   : $PromPath - full path of the .prom file the collector writes
# Returns     : string
function Get-AccountsCollectorScript {
    param([string]$PromPath)
    $template = @'
# ==========================================================
# plesk_accounts.ps1 (version @@VERSION@@)
# Generated by Win_exporter.ps1 (Tech Support L3). Do not edit: running the
# installer again overwrites this file.
# Writes the Plesk account counts for the windows_exporter textfile collector.
# Exit codes: 0 OK, 1 a count could not be read or the file could not be written, 2 usage
# ==========================================================
param([string]$OutputFile = '@@PROM@@')

if ($OutputFile -notmatch '\.prom$') { Write-Host "OutputFile must end in .prom: $OutputFile"; exit 2 }

$PleskExe = $null
foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
    if (Test-Path -LiteralPath $c -PathType Leaf) { $PleskExe = $c; break }
}
if (-not $PleskExe) {
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $PleskExe = $cmd.Source }
}
if (-not $PleskExe) { Write-Host 'plesk.exe was not found' }

# Runs plesk.exe and returns the exit code, stdout lines and stderr lines
function Invoke-Plesk {
    param([string[]]$Arguments)
    $out = @(); $err = @(); $exit = -1
    if ($PleskExe) {
        $global:LASTEXITCODE = 0
        $all = & $PleskExe @Arguments 2>&1
        $exit = $LASTEXITCODE
        foreach ($i in @($all)) {
            if ($i -is [System.Management.Automation.ErrorRecord]) {
                if ($i.ToString() -ne 'System.Management.Automation.RemoteException') { $err += $i.ToString() }
            }
            elseif ($null -ne $i) { $out += [string]$i }
        }
    }
    [pscustomobject]@{ Exit = $exit; Out = $out; Err = $err }
}

# Reads the single number printed by a "plesk db" SELECT COUNT query, or $null when it fails
function Get-DbCount {
    param([string]$Label, [string]$Query)
    $r = Invoke-Plesk -Arguments @('db', $Query)
    if ($r.Exit -ne 0) {
        Write-Host "$Label : database query failed (exit $($r.Exit)) $(($r.Err + $r.Out | Select-Object -First 2) -join ' | ')"
        return $null
    }
    $row = @($r.Out | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\|?\s*\d+\s*\|?$' } | Select-Object -Last 1)
    if ($row.Count -eq 0) {
        Write-Host "$Label : database query returned no number"
        return $null
    }
    $n = [int]($row[0] -replace '[^\d]', '')
    Write-Host "$Label : $n"
    return $n
}

# Customers come from the database (admin is not a customer). The CLI list is only a fallback and also lists 'admin'.
$customers = Get-DbCount 'customers' "SELECT COUNT(*) FROM clients WHERE type='client'"
if ($null -eq $customers) {
    $r = Invoke-Plesk -Arguments @('bin', 'customer', '--list')
    if ($r.Exit -eq 0) {
        $customers = @($r.Out | Where-Object { $_.Trim() -ne '' -and $_.Trim() -ne 'admin' }).Count
        Write-Host "customers : $customers (CLI fallback)"
    }
}

# "plesk bin reseller --list" is not supported on every Plesk version, so the database is used
$resellers = Get-DbCount 'resellers' "SELECT COUNT(*) FROM clients WHERE type='reseller'"

# Suspension is stored on the subscription (domains.status, 0 = active), not on the customer
$suspSubs = Get-DbCount 'suspended subscriptions' 'SELECT COUNT(*) FROM domains WHERE webspace_id=0 AND status<>0'
$suspCust = Get-DbCount 'suspended customers' "SELECT COUNT(DISTINCT d.cl_id) FROM domains d JOIN clients c ON c.id=d.cl_id WHERE d.webspace_id=0 AND d.status<>0 AND c.type='client'"

$success = [int]($null -ne $customers -and $null -ne $resellers -and $null -ne $suspSubs -and $null -ne $suspCust)
$epoch = New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)
$now = [int64]([DateTime]::UtcNow - $epoch).TotalSeconds

# A count that could not be read is left out, so Grafana shows "no data" instead of a false 0
$lines = @()
if ($null -ne $customers) {
    $lines += '# HELP plesk_customers_total Number of Plesk customers (users), admin not included'
    $lines += '# TYPE plesk_customers_total gauge'
    $lines += "plesk_customers_total $customers"
}
if ($null -ne $suspCust) {
    $lines += '# HELP plesk_customers_suspended_total Number of customers with at least one suspended subscription'
    $lines += '# TYPE plesk_customers_suspended_total gauge'
    $lines += "plesk_customers_suspended_total $suspCust"
}
if ($null -ne $suspSubs) {
    $lines += '# HELP plesk_subscriptions_suspended_total Number of suspended subscriptions'
    $lines += '# TYPE plesk_subscriptions_suspended_total gauge'
    $lines += "plesk_subscriptions_suspended_total $suspSubs"
}
if ($null -ne $resellers) {
    $lines += '# HELP plesk_resellers_total Number of Plesk resellers'
    $lines += '# TYPE plesk_resellers_total gauge'
    $lines += "plesk_resellers_total $resellers"
}
$lines += '# HELP plesk_accounts_scrape_success 1 if all counts were read successfully, 0 otherwise'
$lines += '# TYPE plesk_accounts_scrape_success gauge'
$lines += "plesk_accounts_scrape_success $success"
$lines += '# HELP plesk_accounts_scrape_timestamp_seconds Unix time of the last run of the Plesk accounts collector'
$lines += '# TYPE plesk_accounts_scrape_timestamp_seconds gauge'
$lines += "plesk_accounts_scrape_timestamp_seconds $now"

# Written to a .tmp file first and then renamed, so the exporter never reads a half-written file
$tmp = "$OutputFile.tmp"
try {
    [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $OutputFile -Force -ErrorAction Stop
} catch {
    Write-Host "Could not write ${OutputFile}: $($_.Exception.Message)"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Metrics written to $OutputFile (scrape_success=$success)"
if ($success -eq 1) { exit 0 } else { exit 1 }
'@
    return $template.Replace('@@VERSION@@', $SCRIPT_VERSION).Replace('@@PROM@@', $PromPath)
}

# Function    : Get-FirewallCollectorScript
# Description : Returns the text of check_firewall.ps1 (Windows Firewall status)
# Arguments   : $PromPath - full path of the .prom file the collector writes
# Returns     : string
function Get-FirewallCollectorScript {
    param([string]$PromPath)
    $template = @'
# ==========================================================
# check_firewall.ps1 (version @@VERSION@@)
# Generated by Win_exporter.ps1 (Tech Support L3). Do not edit: running the
# installer again overwrites this file.
# Writes the Windows Firewall status for the windows_exporter textfile collector.
# Exit codes: 0 OK, 1 the status could not be read or the file could not be written, 2 usage
# ==========================================================
param([string]$OutputFile = '@@PROM@@')

if ($OutputFile -notmatch '\.prom$') { Write-Host "OutputFile must end in .prom: $OutputFile"; exit 2 }

# The status is 1 only when every firewall profile (Domain, Private, Public) is enabled
try { $profiles = @(Get-NetFirewallProfile -ErrorAction Stop) }
catch { Write-Host "Get-NetFirewallProfile failed: $($_.Exception.Message)"; exit 1 }
if ($profiles.Count -eq 0) { Write-Host 'Get-NetFirewallProfile returned no profiles'; exit 1 }

$disabled = @($profiles | Where-Object { "$($_.Enabled)" -eq 'False' })
$status = [int]($disabled.Count -eq 0)
Write-Host "profiles: $(($profiles | ForEach-Object { "$($_.Name)=$($_.Enabled)" }) -join ', ')"

$lines = @()
$lines += '# HELP windows_firewall_enabled Windows Firewall enabled status (1 = all profiles enabled)'
$lines += '# TYPE windows_firewall_enabled gauge'
$lines += "windows_firewall_enabled $status"

# Written to a .tmp file first and then renamed, so the exporter never reads a half-written file
$tmp = "$OutputFile.tmp"
try {
    [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), [Text.Encoding]::ASCII)
    Move-Item -LiteralPath $tmp -Destination $OutputFile -Force -ErrorAction Stop
} catch {
    Write-Host "Could not write ${OutputFile}: $($_.Exception.Message)"
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Metrics written to $OutputFile (windows_firewall_enabled=$status)"
exit 0
'@
    return $template.Replace('@@VERSION@@', $SCRIPT_VERSION).Replace('@@PROM@@', $PromPath)
}

# Function    : Get-CollectorList
# Description : Describes the three collectors: script file, .prom file, task name, the metric used to
#               check the endpoint, whether Plesk is needed and the function that builds the script
# Returns     : array of hashtables
function Get-CollectorList {
    return @(
        @{ Key = 'plesk_license';  File = 'plesk_license.ps1';  Prom = 'plesk_license.prom';  Task = 'Plesk License Exporter';   Marker = 'plesk_license_invalid';       NeedsPlesk = $true;  Builder = 'Get-LicenseCollectorScript' },
        @{ Key = 'plesk_accounts'; File = 'plesk_accounts.ps1'; Prom = 'plesk_accounts.prom'; Task = 'Plesk Accounts Exporter';  Marker = 'plesk_accounts_scrape_success'; NeedsPlesk = $true;  Builder = 'Get-AccountsCollectorScript' },
        @{ Key = 'check_firewall'; File = 'check_firewall.ps1'; Prom = 'windows_firewall.prom'; Task = 'Windows Firewall Exporter'; Marker = 'windows_firewall_enabled';   NeedsPlesk = $false; Builder = 'Get-FirewallCollectorScript' }
    )
}

# Function    : Find-PleskExe
# Description : Locates plesk.exe
# Returns     : full path, or $null when Plesk is not installed
function Find-PleskExe {
    foreach ($c in @('C:\Program Files (x86)\Plesk\bin\plesk.exe', 'C:\Program Files\Plesk\bin\plesk.exe')) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    $cmd = Get-Command plesk.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

# Function    : Test-TaskExists
# Description : Checks whether a scheduled task exists
# Arguments   : $Name - task name
# Returns     : $true or $false
function Test-TaskExists {
    param([string]$Name)
    & schtasks.exe /Query /TN $Name *> $null
    return ($LASTEXITCODE -eq 0)
}

# Function    : Test-ExporterConfig
# Description : Warns when windows_exporter does not read the textfile folder. The service
#               command line is only a hint (settings can also come from a config file), so
#               this never fails the install; the metrics endpoint is the real check.
function Test-ExporterConfig {
    $svc = $null
    try { $svc = Get-CimInstance Win32_Service -Filter "Name='windows_exporter'" -ErrorAction Stop } catch { }
    if (-not $svc) {
        Write-Tsl3Warning 'Service windows_exporter was not found. Make sure an exporter reads the textfile folder.'
        return
    }
    if ($svc.PathName -match 'textfile\.director(?:y|ies)[= ]+"?([^"\s]+)') {
        $dirs = @($Matches[1] -split ',' | ForEach-Object { $_.TrimEnd('\') })
        if ($dirs -contains $TextfileDir) { Write-Tsl3Info "windows_exporter reads the textfile folder $TextfileDir" }
        else { Write-Tsl3Warning "windows_exporter reads '$($dirs -join ', ')' and not '$TextfileDir'. Use -TextfileDir or change the exporter." }
    }
    else {
        Write-Tsl3Info 'The textfile folder of windows_exporter is not on its service command line; it is checked through the metrics endpoint at the end.'
    }
}

# Function    : Find-OtherTasks
# Description : Warns about scheduled tasks with another name that run one of the collector scripts, because
#               they would run it twice (for example a task that was created by hand before this installer)
# Arguments   : $Collectors - the collectors that are installed
function Find-OtherTasks {
    param($Collectors)
    try {
        $ours = @($Collectors | ForEach-Object { $_.Task })
        $names = @($Collectors | ForEach-Object { [regex]::Escape($_.File) })
        $pattern = '(?i)(' + ($names -join '|') + ')'
        foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
            if ($ours -contains $t.TaskName) { continue }
            $text = (@($t.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' '
            if ($text -match $pattern) {
                Write-Tsl3Warning "Another task '$($t.TaskPath)$($t.TaskName)' also runs a collector ($($Matches[1])). Delete it to avoid double runs: schtasks /Delete /TN `"$($t.TaskName)`" /F"
            }
        }
    } catch { Write-Tsl3LogOnly "Could not list the scheduled tasks: $($_.Exception.Message)" }
}

# Function    : Install-Collector
# Description : Writes the collector script and creates or updates its scheduled task
# Arguments   : $Collector - one entry of Get-CollectorList
# Returns     : $true on success, $false on error
function Install-Collector {
    param($Collector)
    $path = Join-Path $InstallDir $Collector.File
    $prom = Join-Path $TextfileDir $Collector.Prom
    $prefix = $(if ($DryRun) { '[dry-run] would: ' } else { '' })

    $content = & $Collector.Builder -PromPath $prom
    if ($content -match '[^\x09\x0a\x0d\x20-\x7e]') {
        Write-Tsl3Error "Internal error: the text of $($Collector.File) contains non-ASCII characters."
        return $false
    }

    $current = $null
    if (Test-Path -LiteralPath $path -PathType Leaf) { $current = [IO.File]::ReadAllText($path) }
    if ($current -eq $content) {
        Write-Tsl3Info "$($Collector.File) is already up to date."
    }
    else {
        Write-Tsl3Info "${prefix}$(if ($null -ne $current) { 'update' } else { 'write' }) $path"
        if (-not $DryRun) {
            try { [IO.File]::WriteAllText($path, $content, (New-Object Text.UTF8Encoding($false))) }
            catch { Write-Tsl3Error "Could not write ${path}: $($_.Exception.Message)"; return $false }
        }
    }

    $existed = Test-TaskExists -Name $Collector.Task
    Write-Tsl3Info "${prefix}$(if ($existed) { 'update' } else { 'create' }) scheduled task '$($Collector.Task)' (every $IntervalHours hour(s), SYSTEM)"
    if ($DryRun) { return $true }

    $taskCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path"
    $result = & schtasks.exe /Create /TN $Collector.Task /SC HOURLY /MO ([string]$IntervalHours) /RU SYSTEM /RL HIGHEST /F /TR $taskCommand 2>&1
    Write-Tsl3LogOnly "schtasks /Create '$($Collector.Task)' exit $LASTEXITCODE : $($result -join ' ')"
    if ($LASTEXITCODE -ne 0) {
        Write-Tsl3Error "Could not create the scheduled task '$($Collector.Task)': $($result -join ' ')"
        return $false
    }
    # Stop a hanging command after 10 minutes (the default limit is 72 hours). Not critical.
    try {
        $task = Get-ScheduledTask -TaskName $Collector.Task -ErrorAction Stop
        $task.Settings.ExecutionTimeLimit = 'PT10M'
        Set-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null
    } catch { Write-Tsl3Warning "Could not set the 10 minute run limit on '$($Collector.Task)': $($_.Exception.Message)" }
    return $true
}

# Function    : Test-Collector
# Description : Runs one collector once and shows its output and its metrics
# Arguments   : $Collector - one entry of Get-CollectorList
# Returns     : $true when the collector exited with 0
function Test-Collector {
    param($Collector)
    $path = Join-Path $InstallDir $Collector.File
    $prom = Join-Path $TextfileDir $Collector.Prom
    Write-Tsl3Info "Running $($Collector.File) once..."
    $run = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path 2>&1
    $runExit = $LASTEXITCODE
    foreach ($line in @($run)) { if ("$line".Trim()) { Write-Tsl3Info "  $($Collector.Key): $line" } }
    if (-not (Test-Path -LiteralPath $prom -PathType Leaf)) {
        Write-Tsl3Error "$($Collector.File) did not create $prom (exit $runExit)."
        return $false
    }
    foreach ($line in (Get-Content -LiteralPath $prom | Where-Object { $_ -notmatch '^#' })) { Write-Tsl3Info "  metric: $line" }
    if ($runExit -ne 0) {
        Write-Tsl3Error "$($Collector.File) finished with exit code ${runExit}: at least one value could not be read."
        return $false
    }
    return $true
}

# Function    : Install-All
# Description : Installs every collector that can run on this server, runs each once and checks
#               that windows_exporter serves the metrics
# Returns     : exit code
function Install-All {
    $prefix = $(if ($DryRun) { '[dry-run] would: ' } else { '' })
    $plesk = Find-PleskExe
    $collectors = @()
    foreach ($c in (Get-CollectorList)) {
        if ($c.NeedsPlesk -and -not $plesk) { Write-Tsl3Warning "plesk.exe was not found, $($c.File) is skipped."; continue }
        $collectors += $c
    }
    if ($collectors.Count -eq 0) {
        Write-Tsl3Error 'Nothing to install.'
        return $EXIT_DEPENDENCY
    }
    if ($plesk) { Write-Tsl3Info "plesk.exe: $plesk" }

    Test-ExporterConfig

    foreach ($dir in @($InstallDir, $TextfileDir)) {
        if (Test-Path -LiteralPath $dir -PathType Container) { continue }
        Write-Tsl3Info "${prefix}create folder $dir"
        if (-not $DryRun) {
            try { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
            catch { Write-Tsl3Error "Could not create ${dir}: $($_.Exception.Message)"; return $EXIT_ERROR }
        }
    }

    $failed = 0
    foreach ($c in $collectors) { if (-not (Install-Collector -Collector $c)) { $failed++ } }
    if ($failed -gt 0) { return $EXIT_ERROR }
    Find-OtherTasks -Collectors $collectors

    if ($DryRun) {
        Write-Tsl3Info "[dry-run] would: run each collector once and check http://localhost:$ExporterPort/metrics"
        Write-Tsl3Success 'Dry run finished, nothing was changed.'
        return $EXIT_OK
    }

    foreach ($c in $collectors) { if (-not (Test-Collector -Collector $c)) { $failed++ } }

    try {
        $ProgressPreference = 'SilentlyContinue'
        $page = (Invoke-WebRequest -UseBasicParsing -Uri "http://localhost:$ExporterPort/metrics" -TimeoutSec 10 -ErrorAction Stop).Content
        foreach ($c in $collectors) {
            if ($page -match [regex]::Escape($c.Marker)) { Write-Tsl3Success "Port ${ExporterPort} serves $($c.Marker)." }
            else { Write-Tsl3Warning "Port ${ExporterPort} answers but $($c.Marker) is missing. windows_exporter does not read $TextfileDir (see the warning above)." }
        }
    } catch {
        Write-Tsl3Warning "Could not read http://localhost:${ExporterPort}/metrics: $($_.Exception.Message)"
    }

    if ($failed -gt 0) { return $EXIT_ERROR }
    Write-Tsl3Success "Installed $($collectors.Count) collector(s). Each task runs every $IntervalHours hour(s)."
    return $EXIT_OK
}

# Function    : Uninstall-All
# Description : Removes the three tasks, the three collector scripts and the three .prom files. Only these
#               fixed items are removed; the folders are kept.
# Returns     : exit code
function Uninstall-All {
    $prefix = $(if ($DryRun) { '[dry-run] would: ' } else { '' })
    $errors = 0
    foreach ($c in (Get-CollectorList)) {
        if (Test-TaskExists -Name $c.Task) {
            Write-Tsl3Info "${prefix}delete scheduled task '$($c.Task)'"
            if (-not $DryRun) {
                $result = & schtasks.exe /Delete /TN $c.Task /F 2>&1
                Write-Tsl3LogOnly "schtasks /Delete '$($c.Task)' exit $LASTEXITCODE : $($result -join ' ')"
                if ($LASTEXITCODE -ne 0) { Write-Tsl3Error "Could not delete the task '$($c.Task)': $($result -join ' ')"; $errors++ }
            }
        }
        else { Write-Tsl3Info "Scheduled task '$($c.Task)' does not exist." }

        foreach ($file in @((Join-Path $InstallDir $c.File), (Join-Path $TextfileDir $c.Prom))) {
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Write-Tsl3Info "Not found, skipped: $file"; continue }
            Write-Tsl3Info "${prefix}delete $file"
            if (-not $DryRun) {
                try { Remove-Item -LiteralPath $file -Force -ErrorAction Stop }
                catch { Write-Tsl3Error "Could not delete ${file}: $($_.Exception.Message)"; $errors++ }
            }
        }
    }
    if ($errors -gt 0) { return $EXIT_ERROR }
    Write-Tsl3Success $(if ($DryRun) { 'Dry run finished, nothing was changed.' } else { 'Uninstalled.' })
    return $EXIT_OK
}

# Function    : Invoke-Main
# Description : Validates the arguments and the environment, then installs or uninstalls
# Returns     : exit code
function Invoke-Main {
    foreach ($item in @(@('-InstallDir', $InstallDir), @('-TextfileDir', $TextfileDir))) {
        if ($item[1] -notmatch '^[A-Za-z]:\\[A-Za-z0-9_.\\-]+$' -or $item[1] -match '\.\.') {
            Write-Tsl3Error "$($item[0]) must be a local path without spaces, for example C:\node_exporter: $($item[1])"
            return $EXIT_USAGE
        }
    }
    if ($IntervalHours -lt 1 -or $IntervalHours -gt 23) {
        Write-Tsl3Error "-IntervalHours must be between 1 and 23: $IntervalHours"
        return $EXIT_USAGE
    }
    if ($ExporterPort -lt 1 -or $ExporterPort -gt 65535) {
        Write-Tsl3Error "-ExporterPort must be between 1 and 65535: $ExporterPort"
        return $EXIT_USAGE
    }

    # A dry run changes nothing, so it only warns about missing privileges
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        if (-not $DryRun) {
            Write-Tsl3Error 'This script must be run as Administrator.'
            return $EXIT_PERMISSION
        }
        Write-Tsl3Warning 'Not running as Administrator: this is only acceptable for a dry run.'
    }

    if (-not (Get-Command schtasks.exe -ErrorAction SilentlyContinue)) {
        Write-Tsl3Error 'schtasks.exe was not found.'
        return $EXIT_DEPENDENCY
    }

    Write-Tsl3Info "Script version $SCRIPT_VERSION, mode: $(if ($Uninstall) { 'uninstall' } else { 'install' })$(if ($DryRun) { ' (dry run)' })"
    if ($Uninstall) { return (Uninstall-All) }
    return (Install-All)
}

$exitCode = $EXIT_ERROR
try { $exitCode = [int]@(Invoke-Main)[-1] }
catch { Write-Tsl3Error "Unexpected error: $($_.Exception.Message)" }
Stop-Tsl3Run -ExitCode $exitCode
if ($PSCommandPath) { exit $exitCode }
$global:LASTEXITCODE = $exitCode
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
