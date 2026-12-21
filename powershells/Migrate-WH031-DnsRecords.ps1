#Requires -Version 5.1
# ==========================================================
# Script      : Migrate-WH031-DnsRecords.ps1
# Description : Audits WH031 DNS and changes only approved service A records to the WH035 IPv4 address.
#               Inventories DNS zones and resource records and reports references to the old IP
#               (193.141.65.146). Audit is the default and does not change DNS.
#               Apply changes only exact A records approved in the CSV to 45.159.112.150.
#               Other addresses and unapproved names are left untouched. Nameserver targets,
#               delegated names, wildcard records, dynamic records, and multi-address owners
#               are excluded from automatic changes. NS, SOA, registrar glue, and PTR are not edited.
#               Before writing, the script verifies a CLIXML snapshot and a native DNS export
#               for each affected zone. It re-reads changes and journals Apply attempts so
#               Rollback can refuse records whose current state does not match the journal.
#               Apply and Rollback are previews unless -Commit is supplied and the operator
#               types the confirmation phrase. -DryRun and -WhatIf always prevent DNS writes.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.1.1
# Date        : 2026-12-21
# Usage       : .\Migrate-WH031-DnsRecords.ps1 [-Mode Audit|Apply|Rollback] [-ApprovedCsv <file>]
#               [-ChangeRun <directory>] [-OutputRoot <directory>] [-Commit] [-DryRun]
#               [-WhatIf] [-ShowHelp] [-ShowVersion]
# Options     : -Mode         Audit (default), Apply, or Rollback.
#               -ApprovedCsv  Apply only: CSV with Approved=YES and a Service/change reference.
#               -ChangeRun    Rollback only: original Apply run directory.
#               -OutputRoot   Existing protected local directory (default: %ProgramData%\WH031-DNS-Migration).
#               -Commit       Enable Apply or Rollback after typed confirmation; invalid in Audit.
#               -DryRun       Generate local reports without writing DNS, even with -Commit.
#               -WhatIf       Also prevents DNS writes and keeps local reports.
#               -ShowHelp     Print usage and options.
#               -ShowVersion  Print the script version.
# Requires    : 64-bit Windows PowerShell 5.1, elevated Administrator on WH031,
#               Windows DNS Server with the DnsServer module, and the reviewed TSL3 lib/loader.ps1.
# Exit codes  : 0 OK, 1 execution error, 2 invalid arguments or target, 3 dependency, 4 permission.
# Files       : %ProgramData%\TSL3\logs\Migrate-WH031-DnsRecords_*.log (loader default).
#               <OutputRoot>\<run>\zones.csv, records.csv, inventory-errors.txt.
#               <OutputRoot>\<run>\candidates.csv (Audit) or plan.csv (Apply/Rollback preview).
#               <OutputRoot>\<run>\backup\*.clixml, backup\*.dns, results.log (committed runs).
#               <OutputRoot>\<run>\attempts\*.json and *.json.verified (Apply journal).
# ==========================================================
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [string]$Mode = 'Audit',
    [string]$ApprovedCsv,
    [string]$ChangeRun,
    [string]$OutputRoot,
    [switch]$Commit,
    [switch]$DryRun,
    [Alias('h','Help')][switch]$ShowHelp,
    [Alias('V','Version')][switch]$ShowVersion
)

$SCRIPT_NAME = 'Migrate-WH031-DnsRecords'
$SCRIPT_VERSION = '1.1.1'
$LOADER_URL = 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1'
# Pin the reviewed Windows loader content (UTF-8 text, LF). Update only after reviewing loader changes.
$LOADER_SHA256 = '135a98a068d72b3e22e4f70bd1848233c2219d35b6c33e3237fc178d5e586cf2'
$entryCmdlet = $PSCmdlet
$processPreview = [bool]$WhatIfPreference
$WhatIfPreference = $false
$invokedFromFile = $MyInvocation.MyCommand -is [Management.Automation.ExternalScriptInfo]
$repoLoader = if ($PSScriptRoot) { Join-Path $PSScriptRoot '..\lib\loader.ps1' }
try {
    if ($repoLoader -and (Test-Path -LiteralPath $repoLoader -PathType Leaf)) {
        $loaderText = [IO.File]::ReadAllText((Get-Item -LiteralPath $repoLoader -ErrorAction Stop).FullName)
    } else {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $response = Invoke-WebRequest -Uri $LOADER_URL -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 15 -ErrorAction Stop
        $loaderText = [Text.UTF8Encoding]::new($false, $true).GetString($response.RawContentStream.ToArray())
    }
    $loaderText = $loaderText.Replace("`r`n", "`n").TrimStart([char]0xFEFF)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($loaderText))).Replace('-', '') }
    finally { $sha.Dispose() }
    if ($digest -ine $LOADER_SHA256) { throw 'The official loader does not match the reviewed SHA-256 pin.' }
    . ([scriptblock]::Create($loaderText))
} catch {
    Write-Error "TSL3 Windows loader unavailable or untrusted: $($_.Exception.Message)" -ErrorAction Continue
    if ($invokedFromFile) { exit 3 }
    $global:LASTEXITCODE = 3
    return
}

# The panel may upload the loader log. Send only fixed switches and counters, never paths, record data or errors with customer names.
$reportedMode = if ($Mode -in 'Audit','Apply','Rollback') { $Mode } else { 'Invalid' }
$runArguments = @('-Mode', $reportedMode)
if ($Commit) { $runArguments += '-Commit' }
if ($DryRun -or $processPreview) { $runArguments += '-DryRun' }
if ($ShowHelp) { $runArguments += '-ShowHelp' }
if ($ShowVersion) { $runArguments += '-ShowVersion' }
& { $WhatIfPreference = $false; $ConfirmPreference = 'None'; Start-Tsl3Run -Name $SCRIPT_NAME -Arguments $runArguments }
Write-Tsl3Info "$SCRIPT_NAME version $SCRIPT_VERSION (mode: $reportedMode)."

$server = 'WH031'
$oldIp = '193.141.65.146'
$newIp = '45.159.112.150'

# Function    : Show-Usage
# Description : Prints command usage and the DNS write gates.
# Arguments   : None.
# Returns     : Usage text.
function Show-Usage {
    @"
Usage: $SCRIPT_NAME.ps1 [-Mode Audit|Apply|Rollback] [-ApprovedCsv <file>]
       [-ChangeRun <directory>] [-OutputRoot <directory>] [-Commit] [-DryRun]
       [-WhatIf] [-ShowHelp] [-ShowVersion]

  -Mode         Audit (default), Apply, or Rollback.
  -ApprovedCsv  Apply only: approved CSV rows with Approved=YES and a Service reference.
  -ChangeRun    Rollback only: original Apply run directory.
  -OutputRoot   Existing protected local directory; default: %ProgramData%\WH031-DNS-Migration.
  -Commit       Enable DNS writes only after typed interactive approval.
  -DryRun       Never write DNS, even if -Commit is supplied. Keep local reports.
  -WhatIf       PowerShell preview: also suppresses DNS writes and keeps reports.
  -ShowHelp     Print this help.
  -ShowVersion  Print the script version.
"@
}

# Function    : Write-Report
# Description : Exports a local report, including during previews.
# Arguments   : Report name, rows, and the CSV header for an empty report.
# Returns     : None.
function Write-Report ($Name, $Rows, $Header) {
    $file = Join-Path $run $Name
    if ($Rows.Count) { $Rows | Export-Csv -LiteralPath $file -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false }
    else { Set-Content -LiteralPath $file -Value $Header -Encoding UTF8 -WhatIf:$false -Confirm:$false }
}

# Function    : Get-Fqdn
# Description : Resolves an apex or relative record owner to its name for comparisons.
# Arguments   : Zone and owner.
# Returns     : DNS name without the final root dot.
function Get-Fqdn ([string]$Zone, [string]$Owner) {
    if ($Owner -in '@','') { return $Zone.TrimEnd('.') }
    if ($Owner.EndsWith('.')) { return $Owner.TrimEnd('.') }
    if ($Zone -eq '.') { return $Owner }
    return "$Owner.$($Zone.TrimEnd('.'))"
}

# Function    : Test-StaticA
# Description : Rejects records with aging timestamps.
# Arguments   : DNS record.
# Returns     : Boolean.
function Test-StaticA ($Record) {
    $stamp = $Record.Timestamp
    return ($null -eq $stamp -or ($stamp -is [datetime] -and $stamp -eq [datetime]::MinValue) -or [string]$stamp -eq '0')
}

# Function    : Get-OptionalProperty
# Description : Reads optional fields across DNS module versions.
# Arguments   : Input object, property name, and fallback value.
# Returns     : Property value or fallback.
function Get-OptionalProperty ($Object, [string]$Name, $Default = $null) {
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

# Function    : Get-Snapshot
# Description : Inventories zone record sets and indexes nameserver targets and delegation cuts.
# Arguments   : None.
# Returns     : Snapshot and any inventory errors.
function Get-Snapshot {
    $sets = @{}
    $protected = @{}
    $issues = [Collections.Generic.List[object]]::new()
    $zoneRows = [Collections.Generic.List[object]]::new()
    $rows = [Collections.Generic.List[object]]::new()
    # Token boundaries prevent similar addresses from matching, while allowing SPF CIDR suffixes.
    $needle = '(?<![0-9.])' + [regex]::Escape($oldIp) + '(?![0-9.])'
    $serverPolicy = @(Get-DnsServerQueryResolutionPolicy | Where-Object IsEnabled).Count -gt 0
    foreach ($instance in Get-DnsServerVirtualizationInstance) {
        if ($instance.VirtualizationInstance -ne '.') {
            $issues.Add("Non-default virtualization instance not inventoried: $($instance.VirtualizationInstance)")
        }
    }
    foreach ($z in Get-DnsServerZone) {
        $name = [string]$z.ZoneName
        $why = [Collections.Generic.List[string]]::new()
        $reverse = [bool](Get-OptionalProperty $z 'IsReverseLookupZone' $false)
        $auto = [bool](Get-OptionalProperty $z 'IsAutoCreated' $false)
        $readonly = [bool](Get-OptionalProperty $z 'IsReadOnly' $false)
        $paused = [bool](Get-OptionalProperty $z 'IsPaused' $false)
        $shutdown = [bool](Get-OptionalProperty $z 'IsShutdown' $false)
        $signed = [bool](Get-OptionalProperty $z 'IsSigned' $false)
        $integrated = [bool](Get-OptionalProperty $z 'IsDsIntegrated' $false)
        if ($reverse -or $name -like '*.in-addr.arpa' -or $name -like '*.ip6.arpa' -or $name -in '.','GlobalNames','TrustAnchors') { $why.Add('SystemOrReverse') }
        if ($auto) { $why.Add('AutoCreated') }
        if ($z.ZoneType -ne 'Primary' -or $readonly -or $paused -or $shutdown) { $why.Add('NotWritablePrimary') }
        if ($signed) { $why.Add('DNSSEC') }
        if ($serverPolicy) { $why.Add('ServerQueryPolicy') }
        $zoneRows.Add([pscustomobject]@{ Zone=$name; Type=[string]$z.ZoneType; Reverse=$reverse; Integrated=$integrated; Eligibility=$why })
        if ($z.ZoneType -in 'Forwarder','Cache') { $why.Add('NoAuthoritativeRecordSet'); continue }
        try {
            $scopes = @('')
            # Read default records for reverse/system zones, but do not query unsupported scopes.
            if (-not $auto -and -not $why.Contains('SystemOrReverse') -and $z.ZoneType -eq 'Primary') {
                if (@(Get-DnsServerQueryResolutionPolicy -ZoneName $name | Where-Object IsEnabled).Count) { $why.Add('ZoneQueryPolicy') }
                $scopes += @(Get-DnsServerZoneScope -ZoneName $name | ForEach-Object {
                    $label = [string]$_.ZoneScope
                    if (-not $label) { throw 'Unrecognized zone scope.' }
                    if ($label.TrimEnd('.') -ne $name.TrimEnd('.')) { $label }
                })
                if ($scopes.Count -gt 1) { $why.Add('MultipleZoneScopes') }
            }
            foreach ($scope in $scopes) {
                $query = @{ ZoneName = $name }
                if ($scope) { $query.ZoneScope = $scope }
                $rr = @(Get-DnsServerResourceRecord @query)
                if (-not $scope) {
                    $nodes = @{}
                    foreach ($record in $rr) {
                        $owner = [string]$record.HostName
                        if (-not $nodes.ContainsKey($owner)) { $nodes[$owner] = [Collections.Generic.List[object]]::new() }
                        $nodes[$owner].Add($record)
                    }
                    $sets[$name] = @{ Records=$rr; Nodes=$nodes; Zone=$z; Why=$why; Cuts=@{} }
                }
                foreach ($record in $rr) {
                    $type = [string]$record.RecordType
                    if ($type -in 'DNSKEY','RRSIG','NSEC','NSEC3','NSEC3PARAM' -and -not $why.Contains('DNSSEC')) { $why.Add('DNSSEC') }
                    $owner = [string]$record.HostName
                    $fqdn = Get-Fqdn $name $owner
                    $data = [ordered]@{}
                    foreach ($prop in $record.RecordData.CimInstanceProperties) {
                        if ($prop.Value -is [Net.IPAddress]) { $data[$prop.Name] = [string]$prop.Value }
                        else { $data[$prop.Name] = $prop.Value }
                    }
                    if ($type -in 'NS','SOA') {
                        $field = if ($type -eq 'NS') { 'NameServer' } else { 'PrimaryServer' }
                        if (-not $data[$field]) { throw "Missing $field for $name/$owner" }
                        $protected[[string]$data[$field].TrimEnd('.')] = $true
                        if (-not $scope -and $type -eq 'NS' -and $fqdn -ne $name.TrimEnd('.')) {
                            $sets[$name].Cuts[$fqdn] = $true
                        }
                    }
                    $value = if ($data.Count) { ConvertTo-Json -InputObject $data -Depth 6 -Compress } else { '{}' }
                    $rows.Add([pscustomobject]@{ Zone=$name; Scope=$scope; Owner=$owner; FQDN=$fqdn; Type=$type;
                        TtlSeconds=[long]$record.TimeToLive.TotalSeconds; Timestamp=[string]$record.Timestamp;
                        OldIpReference=($value -match $needle); Data=$value })
                }
            }
        } catch { $issues.Add("${name}: $($_.Exception.Message)") }
    }
    return @{ Sets=$sets; Protected=$protected; Issues=$issues; Zones=$zoneRows; Records=$rows }
}

# Function    : Get-BlockReason
# Description : Rejects records outside the exact supported migration scope.
# Arguments   : Snapshot, zone, and relative owner.
# Returns     : Reason or empty string.
function Get-BlockReason ($Snapshot, [string]$Zone, [string]$Owner) {
    # Normal DNS hostnames only; apex is '@'. Reject wildcard and special labels.
    $label = '[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
    if ($Zone -notmatch "^$label(?:\.$label)+$" -or ($Owner -ne '@' -and $Owner -notmatch "^$label(?:\.$label)*$")) { return 'SpecialNameOrWildcard' }
    if (-not $Snapshot.Sets.ContainsKey($Zone)) { return 'ZoneNotInventoried' }
    $entry = $Snapshot.Sets[$Zone]
    if ($entry.Why.Count) { return ($entry.Why -join ';') }
    $fqdn = Get-Fqdn $Zone $Owner
    if ($Snapshot.Protected.ContainsKey($fqdn) -or $Owner -match '^ns[0-9]*(?:\.|$)') { return 'NameServerOrSOATarget' }
    # Do not use stale parent-zone copies beneath local child zones or delegations.
    $cursor = $fqdn
    while ($cursor -ne $Zone) {
        if ($entry.Cuts.ContainsKey($cursor) -or $Snapshot.ZoneNames.ContainsKey($cursor)) { return 'DelegatedOrChildZone' }
        $dot = $cursor.IndexOf('.')
        if ($dot -lt 0) { return 'InvalidOwner' }
        $cursor = $cursor.Substring($dot + 1)
    }
    if (-not $entry.Nodes.ContainsKey($Owner)) { return 'MissingOwner' }
    $node = @($entry.Nodes[$Owner].ToArray())
    $a = @($node | Where-Object RecordType -eq 'A')
    if ($a.Count -ne 1 -or @($node | Where-Object { $_.RecordType -in 'AAAA','CNAME','DNAME' }).Count) { return 'MultiAddressOrAliasNode' }
    if (-not (Test-StaticA $a[0])) { return 'DynamicOrUnknownTimestamp' }
    return ''
}

# Function    : Get-LiveA
# Description : Re-checks the live address set, TTL, static state, and optionally IPv4 address.
# Arguments   : Plan item and expected address (empty permits either address for rollback preflight).
# Returns     : The single qualifying live CIM record; throws on drift.
function Get-LiveA ($Item, [string]$ExpectedIp) {
    $node = @(Get-DnsServerResourceRecord -ZoneName $Item.Zone -Name $Item.Owner -Node)
    $a = @($node | Where-Object RecordType -eq 'A')
    if ($a.Count -ne 1 -or @($node | Where-Object { $_.RecordType -in 'AAAA','CNAME','DNAME' }).Count) {
        throw "Unexpected address set: $($Item.Zone)/$($Item.Owner)"
    }
    $actual = [string]$a[0].RecordData.IPv4Address
    if (($ExpectedIp -and $actual -ne $ExpectedIp) -or -not (Test-StaticA $a[0]) -or [long]$a[0].TimeToLive.TotalSeconds -ne [long]$Item.TtlSeconds) {
        throw "Address, TTL, or static state differs from plan: $($Item.Zone)/$($Item.Owner) (IP=$actual)"
    }
    return $a[0]
}

# Function    : Save-Backup
# Description : Exports and verifies both backups for each zone before any record write.
# Arguments   : Approved plan and fresh zone snapshot.
# Returns     : None; throws if any backup fails.
function Save-Backup ($Plan, $Snapshot) {
    $dir = Join-Path $run 'backup'
    [void][IO.Directory]::CreateDirectory($dir)
    foreach ($zone in ($Plan.Zone | Sort-Object -Unique)) {
        $entry = $Snapshot.Sets[$zone]
        $file = Join-Path $dir ("$zone.clixml")
        Export-Clixml -InputObject ([pscustomobject]@{ Zone=$entry.Zone; Records=$entry.Records }) -Depth 10 -LiteralPath $file
        $check = Import-Clixml -LiteralPath $file
        if (@($check.Records).Count -ne $entry.Records.Count -or $entry.Records.Count -eq 0) { throw "Backup verification failed: $zone" }
        # Native DNS export is an additional recovery artifact, not used for automatic rollback.
        $native = 'wh031-' + [guid]::NewGuid().ToString('N') + '.dns'
        Export-DnsServerZone -Name $zone -FileName $native -Confirm:$false
        $source = Join-Path (Join-Path $env:SystemRoot 'System32\dns') $native
        $copy = Join-Path $dir ("$zone.dns")
        [IO.File]::Copy($source, $copy, $false)
        if ((Get-Item -LiteralPath $copy).Length -le 0 -or (Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $copy).Hash) { throw "Native export verification failed: $zone" }
        [IO.File]::Delete($source)
    }
}

# Function    : Write-DurableJson
# Description : Persists an exclusive rollback intent or verified receipt.
# Arguments   : New file path and serializable payload.
# Returns     : None.
function Write-DurableJson ([string]$Path, $Data) {
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Data -Depth 6))
    $f = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $f.Write($bytes, 0, $bytes.Length); $f.Flush($true) } finally { $f.Dispose() }
}

# Function    : Invoke-Migration
# Description : Builds the report and executes the guarded DNS workflow.
# Arguments   : New run directory; caller holds the migration lock.
# Returns     : Report and plan paths on the output stream; throws on failure.
function Invoke-Migration ([string]$Run) {
    $snapshot = Get-Snapshot
    $snapshot.ZoneNames = @{}
    foreach ($z in $snapshot.Zones) { $snapshot.ZoneNames[[string]$z.Zone] = $true }
    $zonesReport = @($snapshot.Zones | Select-Object Zone,Type,Reverse,Integrated,@{n='Eligibility';e={$_.Eligibility -join ';'}})
    Write-Report 'zones.csv' $zonesReport 'Zone,Type,Reverse,Integrated,Eligibility'
    Write-Report 'records.csv' $snapshot.Records 'Zone,Scope,Owner,FQDN,Type,TtlSeconds,Timestamp,OldIpReference,Data'
    Set-Content -LiteralPath (Join-Path $run 'inventory-errors.txt') -Value ($snapshot.Issues -join [Environment]::NewLine) -Encoding UTF8 -WhatIf:$false -Confirm:$false

    if ($Mode -eq 'Audit') {
        $candidates = @(foreach ($r in $snapshot.Records) {
            if ($r.Type -ne 'A' -or -not $r.OldIpReference -or -not $snapshot.Sets.ContainsKey($r.Zone) -or [bool](Get-OptionalProperty $snapshot.Sets[$r.Zone].Zone 'IsReverseLookupZone' $false)) { continue }
            $block = if ($r.Scope) { 'NonDefaultScope' } else { Get-BlockReason $snapshot $r.Zone $r.Owner }
            if ($snapshot.Issues.Count) { $block = ('IncompleteInventory;' + $block).TrimEnd(';') }
            [pscustomobject]@{ Approved='NO'; Zone=$r.Zone; Owner=$r.Owner; FQDN=$r.FQDN; OldIp=$oldIp; NewIp=$newIp;
                TtlSeconds=$r.TtlSeconds; Service=''; BlockReason=$block }
        })
        Write-Report 'candidates.csv' $candidates 'Approved,Zone,Owner,FQDN,OldIp,NewIp,TtlSeconds,Service,BlockReason'
        if ($snapshot.Issues.Count) { throw 'Inventory incomplete. See inventory-errors.txt. No DNS changes were made.' }
        Write-Tsl3Success 'Audit complete; no DNS changes.'
        return
    }
    if ($snapshot.Issues.Count) { throw 'Inventory incomplete; no changes allowed.' }
    $plan = [Collections.Generic.List[object]]::new()
    $seen = @{}
    if ($Mode -eq 'Apply') {
        $inputRows = @(Import-Csv -LiteralPath $ApprovedCsv | Where-Object Approved -ceq 'YES')
        if (-not $inputRows.Count) { throw 'No rows marked Approved=YES.' }
        $from = $oldIp; $to = $newIp
    } else {
        $journalDir = Join-Path (Get-Item -LiteralPath $ChangeRun).FullName 'attempts'
        $inputRows = @(Get-ChildItem -LiteralPath $journalDir -File -Filter '*.json' | Sort-Object Name -Descending | ForEach-Object {
            $intent = Get-Content -LiteralPath $_.FullName -Encoding UTF8 -Raw | ConvertFrom-Json
            $receiptPath = $_.FullName + '.verified'
            $receipt = $false
            if (Test-Path -LiteralPath $receiptPath -PathType Leaf) {
                $receipt = (Get-Content -LiteralPath $receiptPath -Encoding UTF8 -Raw | ConvertFrom-Json).Verified -eq $true
            }
            $intent | Add-Member -NotePropertyName Verified -NotePropertyValue $receipt -PassThru
        })
        if (-not $inputRows.Count) { throw 'No attempted changes in this run.' }
        $from = $newIp; $to = $oldIp
    }
    foreach ($i in $inputRows) {
        if ($i.OldIp -cne $oldIp -or $i.NewIp -cne $newIp -or ([string]$i.TtlSeconds -notmatch '^[0-9]+$') -or [string]::IsNullOrWhiteSpace($i.Service)) {
            throw 'Invalid approval or journal row; use the generated schema and provide a service/change reference.'
        }
        if ($Mode -eq 'Rollback' -and ($i.Schema -ne 1 -or $i.Server -cne $server)) { throw 'Invalid rollback journal.' }
        $key = "$($i.Zone)/$($i.Owner)"
        if ($seen.ContainsKey($key)) { throw "Duplicate row: $key" }
        $seen[$key] = $true
        $reason = Get-BlockReason $snapshot $i.Zone $i.Owner
        if ($reason) { throw "Blocked ${key}: $reason. No changes made." }
        $live = Get-LiveA $i $(if ($Mode -eq 'Apply') { $from } else { '' })
        $ip = [string]$live.RecordData.IPv4Address
        if ($Mode -eq 'Rollback' -and -not $i.Verified -and $ip -eq $from) {
            throw "Ambiguous prior write: $key. Reconcile this attempt manually before rollback; no changes made."
        }
        $status = if ($ip -eq $from) { 'Ready' } elseif ($Mode -eq 'Rollback' -and $ip -eq $to) { 'AlreadyOriginal' } else { throw "Rollback conflict: $key ($ip)" }
        $plan.Add([pscustomobject]@{ Schema=1; Server=$server; Zone=$i.Zone; Owner=$i.Owner; FQDN=(Get-Fqdn $i.Zone $i.Owner);
            OldIp=$oldIp; NewIp=$newIp; TtlSeconds=[long]$i.TtlSeconds; Service=$i.Service; Status=$status })
    }
    Write-Report 'plan.csv' $plan ''
    $ready = @($plan | Where-Object Status -eq 'Ready')
    Write-Output (Join-Path $Run 'plan.csv')
    Write-Tsl3Info "Plan validated: $($ready.Count) ready of $($plan.Count) record(s)."
    if (-not $ready.Count -or -not $Commit -or $DryRun -or $processPreview) { Write-Tsl3Info 'No DNS changes. See the local plan.csv.'; return }
    if (-not $entryCmdlet.ShouldProcess("$server ($($ready.Count) exact A records)", "$Mode $from -> $to")) { return }
    $phrase = "$Mode $server $($ready.Count)"
    if ((Read-Host "After reviewing plan.csv, type '$phrase' to proceed") -cne $phrase) { throw 'Not approved. No DNS changes.' }

    # Capture a fresh snapshot after approval, then back up all affected zones before the first write.
    $fresh = Get-Snapshot
    $fresh.ZoneNames = @{}
    foreach ($z in $fresh.Zones) { $fresh.ZoneNames[[string]$z.Zone] = $true }
    if ($fresh.Issues.Count) { throw 'Final inventory incomplete; no changes allowed.' }
    foreach ($item in $ready) {
        $reason = Get-BlockReason $fresh $item.Zone $item.Owner
        if ($reason) { throw "Final preflight blocked $($item.FQDN): $reason" }
        $null = Get-LiveA $item $from
    }
    Save-Backup $ready $fresh
    $attempts = Join-Path $run 'attempts'
    if ($Mode -eq 'Apply') { [void][IO.Directory]::CreateDirectory($attempts) }
    $seq = 0
    foreach ($item in $ready) {
        $seq++
        try {
            $before = Get-LiveA $item $from
            $after = [ciminstance]::new($before)
            $recordData = [ciminstance]::new($before.RecordData)
            $recordData.IPv4Address = [Net.IPAddress]::Parse($to)
            $after.RecordData = $recordData
            if ([string]$before.RecordData.IPv4Address -ne $from) { throw 'Old CIM record unexpectedly changed.' }
            if ($Mode -eq 'Apply') {
                $attempt = Join-Path $attempts ('{0:D8}.json' -f $seq)
                Write-DurableJson $attempt $item
            }
            Set-DnsServerResourceRecord -ZoneName $item.Zone -OldInputObject $before -NewInputObject $after -Confirm:$false
            $null = Get-LiveA $item $to
            if ($Mode -eq 'Apply') { Write-DurableJson ($attempt + '.verified') @{ Verified = $true } }
            Add-Content -LiteralPath (Join-Path $run 'results.log') -Value "OK $($item.Zone)/$($item.Owner) $from -> $to" -Encoding UTF8
        } catch {
            Add-Content -LiteralPath (Join-Path $run 'results.log') -Value "STOP $($item.Zone)/$($item.Owner): $($_.Exception.Message)" -Encoding UTF8
            throw "Stopped on $($item.Zone)/$($item.Owner). Earlier changes may exist. Inspect $run and retain the original Apply run. $($_.Exception.Message)"
        }
    }
    Write-Tsl3Success "$Mode verified on local DNS for $($ready.Count) record(s)."
}

# Function    : Main
# Description : Validates arguments, platform, privileges, and DNS module availability.
# Arguments   : None; reads script parameters.
# Returns     : Help, version or local report paths; tracks exit status for the loader.
function Main {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    if ($ShowHelp) { Show-Usage; return }
    if ($ShowVersion) { Write-Output $SCRIPT_VERSION; return }

    $script:exitCode = 2
    if ($Mode -notin 'Audit','Apply','Rollback') { throw 'Mode must be Audit, Apply, or Rollback.' }
    if ($Mode -eq 'Audit' -and ($Commit -or $ApprovedCsv -or $ChangeRun)) { throw 'Audit does not accept Commit, ApprovedCsv or ChangeRun.' }
    if ($Mode -eq 'Apply' -and (-not $ApprovedCsv -or $ChangeRun -or -not (Test-Path -LiteralPath $ApprovedCsv -PathType Leaf))) { throw 'Apply requires an existing ApprovedCsv file and does not accept ChangeRun.' }
    if ($Mode -eq 'Rollback' -and (-not $ChangeRun -or $ApprovedCsv -or -not (Test-Path -LiteralPath $ChangeRun -PathType Container))) { throw 'Rollback requires an existing ChangeRun directory and does not accept ApprovedCsv.' }
    if ($env:COMPUTERNAME -ine $server) { throw 'This migration runs locally on WH031 only.' }
    if (-not $OutputRoot) { $OutputRoot = Join-Path $env:ProgramData 'WH031-DNS-Migration' }
    if (-not (Test-Path -LiteralPath $OutputRoot -PathType Container)) { throw 'Create the protected local OutputRoot first.' }
    $rootItem = Get-Item -LiteralPath $OutputRoot
    if ($rootItem.PSProvider.Name -ne 'FileSystem' -or $rootItem.FullName -notmatch '^[A-Za-z]:\\' -or [IO.DriveInfo]::new($rootItem.FullName.Substring(0, 3)).DriveType -ne 'Fixed') { throw 'OutputRoot must be on a local fixed drive.' }

    $script:exitCode = 3
    if (-not [Environment]::Is64BitProcess -or $PSVersionTable.PSEdition -ne 'Desktop') { throw '64-bit Windows PowerShell 5.1 is required.' }

    $script:exitCode = 4
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run as Administrator.' }

    $script:exitCode = 3
    Import-Module DnsServer -ErrorAction Stop
    $required = @('Get-DnsServerZone','Get-DnsServerZoneScope','Get-DnsServerResourceRecord',
        'Get-DnsServerVirtualizationInstance','Get-DnsServerQueryResolutionPolicy','Export-DnsServerZone','Set-DnsServerResourceRecord')
    foreach ($cmd in $required) { $null = Get-Command -Name $cmd -Module DnsServer -ErrorAction Stop }

    $script:exitCode = 1
    $id = '{0}-{1}' -f [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ'), [guid]::NewGuid().ToString('N')
    $script:localRun = Join-Path $rootItem.FullName $id
    [void][IO.Directory]::CreateDirectory($script:localRun)
    Write-Output $script:localRun
    $lock = [IO.File]::Open((Join-Path $rootItem.FullName 'migration.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try { Invoke-Migration -Run $script:localRun } finally { $lock.Dispose() }
}

$exitCode = 1
$localRun = $null
try {
    Main
    $exitCode = 0
} catch {
    Write-Tsl3Error "Migration did not complete (exit $exitCode). See the local error and run artifacts."
    if ($localRun) {
        try { [IO.File]::WriteAllText((Join-Path $localRun 'error.txt'), $_.Exception.Message) } catch { }
    }
    # Error stream is not the loader log; do not send customer-specific details to the TSL3 panel.
    Write-Error -ErrorRecord $_ -ErrorAction Continue
} finally {
    & { $WhatIfPreference = $false; $ConfirmPreference = 'None'; Stop-Tsl3Run -ExitCode $exitCode }
}
if ($invokedFromFile) { exit $exitCode }
$global:LASTEXITCODE = $exitCode
