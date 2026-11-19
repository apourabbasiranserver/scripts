#requires -Version 5.1
<#
# ==========================================================
# Script      : disk_cleanup_audit.ps1
# Description : Audits disk usage on Windows shared-hosting servers running Plesk and IIS.
#               Scans Plesk backup directories, custom backup directories, Windows Temp,
#               and IIS log directories to identify large files and aged cleanup candidates.
#               Groups split Plesk ZIP archives so individual archive parts are never
#               reported as separate cleanup targets.
#               Generates CSV and TXT reports with file sizes, last modification times,
#               age, scan errors, and cleanup recommendations.
#               The script is strictly read-only: it never deletes, moves, truncates,
#               renames, or changes customer files, permissions, or running services.
#               Dry-run is supported for explicit audit-only execution.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.0.1
# Date        : 2026-11-19
# Usage       : .\disk_cleanup_audit.ps1 [-TempAgeDays 7] [-IisLogAgeDays 30]
#               [-BackupReviewAgeDays 30] [-Top 100] [-OutputDirectory "C:\ProgramData\TSL3\reports"]
#               [-DryRun]
# Options     : -TempAgeDays          Minimum age in days for Windows Temp candidates (default: 7).
#               -IisLogAgeDays        Minimum age in days for IIS log review (default: 30).
#               -BackupReviewAgeDays  Minimum age in days for backup retention review (default: 30).
#               -Top                  Maximum candidate rows displayed/exported (default: 50).
#               -OutputDirectory      Directory for CSV and TXT reports.
#               -DryRun               Explicitly selects audit-only mode; no cleanup is implemented.
# Requires    : Administrator recommended for complete filesystem visibility,
#               Windows PowerShell 5.1, Windows Server, Plesk and/or IIS.
# Exit codes  : 0 OK (audit completed), 1 execution error, 2 invalid arguments.
# Files       : %ProgramData%\TSL3\logs\disk_cleanup_audit_*.log
#               %ProgramData%\TSL3\reports\disk_cleanup_candidates_*.csv
#               %ProgramData%\TSL3\reports\disk_cleanup_audit_*.txt
# ==========================================================
#>

[CmdletBinding()]
param(
    [ValidateRange(1, 3650)]
    [int]$TempAgeDays = 7,

    [ValidateRange(1, 3650)]
    [int]$IisLogAgeDays = 30,

    [ValidateRange(1, 3650)]
    [int]$BackupReviewAgeDays = 30,

    [ValidateRange(1, 500)]
    [int]$Top = 50,

    [ValidateNotNullOrEmpty()]
    [string]$OutputDirectory = (Join-Path $env:ProgramData 'TSL3\reports'),

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$SCRIPT_VERSION = '1.0.1'
$SCRIPT_NAME = 'disk_cleanup_audit'
$EXIT_CODE = 0
$RUN_STARTED = $false

# Load the official TSL3 Windows loader. Reporting is best-effort by design.
try {
    iex (irm 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1')
} catch { }

if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
    function Start-Tsl3Run { }
    function Stop-Tsl3Run { }
}

$RUN_ARGUMENTS = @(
    '-TempAgeDays', [string]$TempAgeDays,
    '-IisLogAgeDays', [string]$IisLogAgeDays,
    '-BackupReviewAgeDays', [string]$BackupReviewAgeDays,
    '-Top', [string]$Top,
    '-OutputDirectory', $OutputDirectory
)
if ($DryRun) {
    $RUN_ARGUMENTS += '-DryRun'
}

Start-Tsl3Run -Name $SCRIPT_NAME -Arguments $RUN_ARGUMENTS
$RUN_STARTED = $true

# Function    : Write-AuditInfo
# Description : Writes an informational message through the official TSL3 loader.
# Arguments   : $Message - Message to write.
# Returns     : None.
function Write-AuditInfo {
    param([Parameter(Mandatory)][string]$Message)
    if (Get-Command Write-Tsl3Info -ErrorAction SilentlyContinue) {
        Write-Tsl3Info -Message $Message
    } else {
        Write-Host "[INFO] $Message" -ForegroundColor Cyan
    }
}

# Function    : Write-AuditWarning
# Description : Writes a warning through the official TSL3 loader.
# Arguments   : $Message - Message to write.
# Returns     : None.
function Write-AuditWarning {
    param([Parameter(Mandatory)][string]$Message)
    if (Get-Command Write-Tsl3Warning -ErrorAction SilentlyContinue) {
        Write-Tsl3Warning -Message $Message
    } else {
        Write-Host "[WARNING] $Message" -ForegroundColor Yellow
    }
}

# Function    : Write-AuditError
# Description : Writes an error through the official TSL3 loader.
# Arguments   : $Message - Message to write.
# Returns     : None.
function Write-AuditError {
    param([Parameter(Mandatory)][string]$Message)
    if (Get-Command Write-Tsl3Error -ErrorAction SilentlyContinue) {
        Write-Tsl3Error -Message $Message
    } else {
        Write-Host "[ERROR] $Message" -ForegroundColor Red
    }
}

# Function    : Format-Bytes
# Description : Converts a byte count to a readable size string.
# Arguments   : $Bytes - File size in bytes.
# Returns     : Formatted size string.
function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

# Function    : Get-TreeInventory
# Description : Scans one directory tree without following reparse points and collects file statistics.
# Arguments   : $Path - Root directory; $Mode - Temp, IIS, or Backup; $AgeDays - Candidate age threshold.
# Returns     : Inventory object with totals, scan errors, and review candidates.
function Get-TreeInventory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('Temp', 'IIS', 'Backup')][string]$Mode,
        [Parameter(Mandatory)][int]$AgeDays
    )

    $result = [ordered]@{
        Path = $Path
        Exists = $false
        FileCount = 0L
        TotalBytes = 0L
        Errors = 0
        Candidates = New-Object System.Collections.Generic.List[object]
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return [pscustomobject]$result
    }

    $result.Exists = $true
    $cutoff = (Get-Date).AddDays(-$AgeDays)
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($Path)
    $backupGroups = @{}

    while ($pending.Count -gt 0) {
        $current = $pending.Pop()

        try {
            $entries = Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop
        } catch {
            $result.Errors++
            if (Get-Command Write-Tsl3LogOnly -ErrorAction SilentlyContinue) {
                Write-Tsl3LogOnly "Cannot enumerate [$current]: $($_.Exception.Message)"
            }
            continue
        }

        foreach ($entry in $entries) {
            try {
                if ($entry.PSIsContainer) {
                    # Reparse points are skipped to avoid loops and scanning outside the selected tree.
                    if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $pending.Push($entry.FullName)
                    }
                    continue
                }

                $result.FileCount++
                $result.TotalBytes += [long]$entry.Length

                if ($Mode -eq 'Temp' -and $entry.LastWriteTime -lt $cutoff) {
                    $result.Candidates.Add([pscustomobject]@{
                        Type = 'Old temporary file - review'
                        Path = $entry.FullName
                        SizeBytes = [long]$entry.Length
                        Size = Format-Bytes ([long]$entry.Length)
                        LastWriteTime = $entry.LastWriteTime
                        AgeDays = [int]((New-TimeSpan -Start $entry.LastWriteTime -End (Get-Date)).TotalDays)
                        Recommendation = 'Review only. Confirm the file is not used by an active process or application before any cleanup.'
                    })
                } elseif ($Mode -eq 'IIS' -and $entry.LastWriteTime -lt $cutoff) {
                    $result.Candidates.Add([pscustomobject]@{
                        Type = 'Old IIS log - retention review'
                        Path = $entry.FullName
                        SizeBytes = [long]$entry.Length
                        Size = Format-Bytes ([long]$entry.Length)
                        LastWriteTime = $entry.LastWriteTime
                        AgeDays = [int]((New-TimeSpan -Start $entry.LastWriteTime -End (Get-Date)).TotalDays)
                        Recommendation = 'Review IIS log retention, troubleshooting needs, and compliance requirements before cleanup.'
                    })
                } elseif ($Mode -eq 'Backup') {
                    # Only backup-like file extensions are included; unrelated files are not cleanup candidates.
                    $leaf = $entry.Name
                    if ($leaf -notmatch '(?i)(\.zip(\.\d+)?|\.7z|\.tar|\.tar\.gz|\.tgz|\.bak|\.dump|\.sql(\.gz)?)$') {
                        continue
                    }

                    # Split Plesk ZIP parts are aggregated as one logical backup group.
                    if ($leaf -match '(?i)^(.*\.zip)\.\d+$') {
                        $groupName = $Matches[1]
                    } else {
                        $groupName = $leaf
                    }

                    $groupKey = Join-Path $entry.DirectoryName $groupName
                    if (-not $backupGroups.ContainsKey($groupKey)) {
                        $backupGroups[$groupKey] = [ordered]@{
                            Path = $groupKey
                            SizeBytes = 0L
                            LatestWrite = [datetime]::MinValue
                            Parts = 0
                        }
                    }

                    $backupGroups[$groupKey].SizeBytes += [long]$entry.Length
                    $backupGroups[$groupKey].Parts++
                    if ($entry.LastWriteTime -gt $backupGroups[$groupKey].LatestWrite) {
                        $backupGroups[$groupKey].LatestWrite = $entry.LastWriteTime
                    }
                }
            } catch {
                $result.Errors++
                if (Get-Command Write-Tsl3LogOnly -ErrorAction SilentlyContinue) {
                    Write-Tsl3LogOnly "Cannot inspect [$($entry.FullName)]: $($_.Exception.Message)"
                }
            }
        }
    }

    if ($Mode -eq 'Backup') {
        foreach ($group in $backupGroups.Values) {
            if ($group.LatestWrite -lt $cutoff) {
                $age = [int]((New-TimeSpan -Start $group.LatestWrite -End (Get-Date)).TotalDays)
                $result.Candidates.Add([pscustomobject]@{
                    Type = 'Old backup group - manual review'
                    Path = $group.Path
                    SizeBytes = [long]$group.SizeBytes
                    Size = Format-Bytes ([long]$group.SizeBytes)
                    LastWriteTime = $group.LatestWrite
                    AgeDays = $age
                    Recommendation = "Never delete automatically. Verify the Plesk backup catalog, restore points, backup schedule, retention policy, and all split parts. Group contains $($group.Parts) file(s)/part(s)."
                })
            }
        }
    }

    return [pscustomobject]$result
}

# Function    : Get-DiskSummary
# Description : Retrieves fixed local disk capacity and free-space information.
# Arguments   : None.
# Returns     : Array of local disk summary objects.
function Get-DiskSummary {
    try {
        return @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop |
            Select-Object DeviceID,
                @{Name='SizeGB'; Expression={ [math]::Round($_.Size / 1GB, 2) }},
                @{Name='FreeGB'; Expression={ [math]::Round($_.FreeSpace / 1GB, 2) }},
                @{Name='FreePercent'; Expression={ if ($_.Size -gt 0) { [math]::Round(($_.FreeSpace / $_.Size) * 100, 2) } else { 0 } }})
    } catch {
        Write-AuditWarning "Could not read logical disk statistics: $($_.Exception.Message)"
        return @()
    }
}

# Function    : Invoke-DiskCleanupAudit
# Description : Runs the read-only inventory and writes CSV and TXT reports.
# Arguments   : None.
# Returns     : None.
function Invoke-DiskCleanupAudit {
    Write-AuditInfo "Starting disk audit version $SCRIPT_VERSION on [$env:COMPUTERNAME]."
    Write-AuditInfo 'READ-ONLY MODE: no customer files or services will be changed.'
    if ($DryRun) {
        Write-AuditInfo 'Dry-run explicitly enabled.'
    }

    $scanTargets = @(
        [pscustomobject]@{ Path = "$env:windir\Temp"; Mode = 'Temp'; AgeDays = $TempAgeDays },
        [pscustomobject]@{ Path = $env:TEMP; Mode = 'Temp'; AgeDays = $TempAgeDays },
        [pscustomobject]@{ Path = "$env:SystemDrive\inetpub\logs\LogFiles"; Mode = 'IIS'; AgeDays = $IisLogAgeDays },
        [pscustomobject]@{ Path = 'C:\Program Files (x86)\Plesk\Backup'; Mode = 'Backup'; AgeDays = $BackupReviewAgeDays },
        [pscustomobject]@{ Path = 'C:\backups'; Mode = 'Backup'; AgeDays = $BackupReviewAgeDays }
    )

    $inventories = New-Object System.Collections.Generic.List[object]
    $allCandidates = New-Object System.Collections.Generic.List[object]

    foreach ($target in $scanTargets) {
        if ([string]::IsNullOrWhiteSpace($target.Path)) { continue }

        Write-AuditInfo "Scanning [$($target.Path)]"
        $inventory = Get-TreeInventory -Path $target.Path -Mode $target.Mode -AgeDays $target.AgeDays
        $inventories.Add($inventory)

        if ($inventory.Exists) {
            Write-AuditInfo ("Files: {0}; total size: {1}; scan errors: {2}" -f $inventory.FileCount, (Format-Bytes $inventory.TotalBytes), $inventory.Errors)
            foreach ($candidate in $inventory.Candidates) {
                $allCandidates.Add($candidate)
            }
        } else {
            Write-AuditWarning "Path not found; skipped: [$($target.Path)]"
        }
    }

    $diskSummary = @(Get-DiskSummary)
    if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $OutputDirectory -Force -ErrorAction Stop | Out-Null
    }

    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $csvPath = Join-Path $OutputDirectory "disk_cleanup_candidates_$timestamp.csv"
    $reportPath = Join-Path $OutputDirectory "disk_cleanup_audit_$timestamp.txt"
    $sortedCandidates = @($allCandidates | Sort-Object -Property SizeBytes -Descending | Select-Object -First $Top)

    if ($sortedCandidates.Count -gt 0) {
        $sortedCandidates | Select-Object Type, Path, SizeBytes, Size, LastWriteTime, AgeDays, Recommendation |
            Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    } else {
        '"Type","Path","SizeBytes","Size","LastWriteTime","AgeDays","Recommendation"' |
            Set-Content -LiteralPath $csvPath -Encoding UTF8
    }

    $report = New-Object System.Collections.Generic.List[string]
    $report.Add("Disk Cleanup Audit - $SCRIPT_VERSION")
    $report.Add("Server: $env:COMPUTERNAME")
    $report.Add("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $report.Add('Mode: READ ONLY - no files, permissions, or services were changed')
    $report.Add('')
    $report.Add('DISK SPACE')
    foreach ($disk in $diskSummary) {
        $report.Add(("{0} | Size: {1} GB | Free: {2} GB ({3}%)" -f $disk.DeviceID, $disk.SizeGB, $disk.FreeGB, $disk.FreePercent))
    }

    $report.Add('')
    $report.Add('SCANNED PATHS')
    foreach ($inventory in $inventories) {
        if ($inventory.Exists) {
            $report.Add(("{0} | Files: {1} | Total: {2} | Errors: {3}" -f $inventory.Path, $inventory.FileCount, (Format-Bytes $inventory.TotalBytes), $inventory.Errors))
        } else {
            $report.Add("$($inventory.Path) | NOT FOUND")
        }
    }

    $report.Add('')
    $report.Add("TOP $Top REVIEW CANDIDATES")
    if ($sortedCandidates.Count -eq 0) {
        $report.Add('No files matched the configured age rules.')
    } else {
        foreach ($candidate in $sortedCandidates) {
            $report.Add(("{0} | {1} | {2} | {3} days old" -f $candidate.Type, $candidate.Size, $candidate.Path, $candidate.AgeDays))
            $report.Add("  $($candidate.Recommendation)")
        }
    }

    $report.Add('')
    $report.Add('SAFETY')
    $report.Add('No delete, move, truncate, rename, permission-change, or service-control operation exists in this version.')
    $report.Add('Temporary files and IIS logs are review candidates only; confirm active use and retention before cleanup.')
    $report.Add('Old backup groups are manual-review only. Never remove individual split archive parts.')
    $report.Add('Website content, mail data, databases, Plesk configuration, and customer data are not cleanup targets.')

    $report | Set-Content -LiteralPath $reportPath -Encoding UTF8

    Write-AuditSuccess "Audit completed. Candidate groups/files: $($allCandidates.Count)."
    Write-AuditInfo "CSV report: [$csvPath]"
    Write-AuditInfo "TXT report: [$reportPath]"
}

# Function    : Write-AuditSuccess
# Description : Writes a success message through the official TSL3 loader.
# Arguments   : $Message - Message to write.
# Returns     : None.
function Write-AuditSuccess {
    param([Parameter(Mandatory)][string]$Message)
    if (Get-Command Write-Tsl3Success -ErrorAction SilentlyContinue) {
        Write-Tsl3Success -Message $Message
    } else {
        Write-Host "[SUCCESS] $Message" -ForegroundColor Green
    }
}

try {
    Invoke-DiskCleanupAudit
} catch {
    $EXIT_CODE = 1
    Write-AuditError "Audit failed: $($_.Exception.Message)"
    if (Get-Command Write-Tsl3LogOnly -ErrorAction SilentlyContinue) {
        Write-Tsl3LogOnly $_.ScriptStackTrace
    }
} finally {
    if ($RUN_STARTED) {
        Stop-Tsl3Run -ExitCode $EXIT_CODE
    }
}

Returns $EXIT_CODE
