# ==========================================================
# Tech Support L3 - Windows Loader (loader.ps1)
# Team    : Tech Support L3
# Version : 1.0.0
# Location: https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1
# Purpose : Run report for the TSL3 PowerShell scripts, the Windows twin of lib/loader.sh.
#           At the end of every run the result goes to the TSL3 panel (same endpoint, same JSON
#           schema, same run_id) and, best effort, by email. Nothing has to be installed on the
#           server: Windows PowerShell 5.1 and the .NET Framework are enough.
# Requires: Windows PowerShell 5.1 or later
#
# Usage (top of a script that is started with `iex (irm ...)`):
#
#   try { iex (irm 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.ps1') } catch { }
#   if (-not (Get-Command Start-Tsl3Run -ErrorAction SilentlyContinue)) {
#       function Start-Tsl3Run { } ; function Stop-Tsl3Run { }
#   }
#   Start-Tsl3Run -Name 'add_iranserver'
#   ...
#   Stop-Tsl3Run -ExitCode 0          # or 1 when the script failed
#
# Reporting is best effort: it never throws, never changes the script's result and prints nothing
# to the console. Diagnostics go to the run log only.
#
# Environment overrides (all optional):
#   TSL3_REPORT_URL      panel endpoint ("" = no panel report)
#   TSL3_REPORT_TOKEN    only if the panel has a run-report token set (sent as X-Run-Token)
#   TSL3_REPORT_LOG      true (default) = also upload the run log of this loader (never a transcript)
#   TSL3_SKIP_REPORT     true = do not report this run at all
#   TSL3_MAIL_TO         recipient ("" = no email)             default tsl3@iranserver.com
#   TSL3_MAIL_ON         all | failed | off                    default all
#   TSL3_MAIL_LOG_LINES  last log lines in a failed-run email  default 30 (0 = none)
#   TSL3_MAIL_TIMEOUT    seconds the email may take            default 10
#   TSL3_PANEL_URL       panel address for links in the email
#   TSL3_SMTP_HOST       relay to use instead of the recipient's MX (+ TSL3_SMTP_PORT, TSL3_SMTP_USER,
#                        TSL3_SMTP_PASS, TSL3_SMTP_FROM). Without TSL3_SMTP_HOST the message is sent
#                        straight to the MX of the recipient's domain on port 25 (no credentials).
# ==========================================================

function Get-Tsl3Env {
    param([string]$Name, [string]$Default = '')
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ($null -eq $v) { return $Default }
    return $v
}

function Write-Tsl3Line {
    param([string]$Level, [string]$Color, [string]$Message, [switch]$LogOnly)
    $line = '[{0}] [{1,-7}] - {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($global:Tsl3 -and $global:Tsl3.LogFile) {
        try { Add-Content -LiteralPath $global:Tsl3.LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
    }
    if (-not $LogOnly -and (Get-Tsl3Env 'SILENT_MODE' 'false') -ne 'true') { Write-Host $line -ForegroundColor $Color }
}
function Write-Tsl3Info    { param([string]$Message) Write-Tsl3Line 'INFO'    'Cyan'    $Message }
function Write-Tsl3Success { param([string]$Message) Write-Tsl3Line 'SUCCESS' 'Green'   $Message }
function Write-Tsl3Warning { param([string]$Message) Write-Tsl3Line 'WARNING' 'Yellow'  $Message }
function Write-Tsl3Error   { param([string]$Message) Write-Tsl3Line 'ERROR'   'Red'     $Message }
function Write-Tsl3LogOnly { param([string]$Message) Write-Tsl3Line 'LOG_ONLY' 'Gray' $Message -LogOnly }

# Removes control characters and hides secrets (password=..., token: ...), then caps the length.
function Protect-Tsl3Text {
    param([string]$Text, [int]$Max = 200)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text -replace '[\r\n\t]', ' '
    $t = $t -replace '[\x00-\x1f\x7f]', ''
    $t = [regex]::Replace($t, '(?i)(pass(word)?|passwd|pwd|token|secret|api.?key|auth[a-z]*)([=: ]+)\S+', '$1$3****')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) }
    return $t
}

# Script arguments for the report with secrets replaced, in the panel's "inputs" format.
function Get-Tsl3SafeInputs {
    param([string[]]$Arguments)
    $sensitive = '(pass|pwd|secret|token|api.?key|credential|private.?key|auth)'
    $inputs = @(); $text = @(); $hideNext = $false; $i = 0
    foreach ($arg in @($Arguments)) {
        $i++; $redacted = $false
        if ($hideNext) { $arg = '****'; $redacted = $true; $hideNext = $false }
        elseif ($arg -match "(?i)^-{1,2}[^=]*$sensitive[^=]*=") { $arg = ($arg -split '=', 2)[0] + '=****'; $redacted = $true }
        elseif ($arg -match "(?i)^-{1,2}[A-Za-z0-9_.-]*$sensitive[A-Za-z0-9_.-]*$") { $hideNext = $true }
        $text += $arg
        $inputs += @{ kind = 'arg'; index = $i; value = $(if ($redacted) { '' } else { [string]$arg }); redacted = $redacted }
    }
    return @{ Text = ($text -join ' '); Inputs = $inputs }
}

function Get-Tsl3HostInfo {
    $short = $env:COMPUTERNAME
    $domain = ''
    try { $domain = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().DomainName } catch { }
    $fqdn = if ($domain) { "$short.$domain" } else { $short }
    $ip = ''
    try {
        $cfg = Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.IPv4DefaultGateway -and $_.IPv4Address } | Select-Object -First 1
        if ($cfg) { $ip = [string]$cfg.IPv4Address[0].IPAddress }
    } catch { }
    if (-not $ip) {
        try { $ip = [string]([Net.Dns]::GetHostAddresses($short) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1) } catch { }
    }
    $os = ''
    try { $os = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).Caption } catch { }
    $osKey = ($os.ToLower() -replace 'microsoft ', '' -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $osKey) { $osKey = 'windows' }
    if ($osKey.Length -gt 32) { $osKey = $osKey.Substring(0, 32) }
    $panel = 'none'
    if (Test-Path 'C:\Program Files (x86)\Plesk') { $panel = 'plesk' }
    return @{
        Short = $short
        Fqdn  = ($fqdn -replace '[^A-Za-z0-9._-]', '')
        Host  = (($fqdn -replace '[^A-Za-z0-9._-]', '') -replace '^(.{1,64}).*$', '$1')
        Ip    = $ip
        Os    = $osKey
        Panel = $panel
    }
}

# Function : Start-Tsl3Run
# Starts logging for this run. Call it once, right after loading the loader.
# -Name      script file name without .ps1 (the panel knows scripts by its lower-case form)
# -Arguments the script's own arguments (secrets are hidden in the report)
function Start-Tsl3Run {
    param([Parameter(Mandatory)][string]$Name, [string[]]$Arguments = @())
    try {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $logDir = Join-Path $env:ProgramData 'TSL3\logs'
        try { New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null }
        catch { $logDir = Join-Path $env:TEMP 'tsl3\logs'; New-Item -ItemType Directory -Path $logDir -Force -ErrorAction SilentlyContinue | Out-Null }
        $remote = [string]::IsNullOrEmpty($PSCommandPath)
        $url = (Get-Tsl3Env 'TSL3_SCRIPTS_URL' 'https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells')
        $global:Tsl3 = @{
            Name      = $Name
            Key       = $Name.ToLower()
            Arguments = @($Arguments)
            RunId     = [guid]::NewGuid().ToString()
            Stopwatch = [Diagnostics.Stopwatch]::StartNew()
            Workdir   = (Get-Location).Path
            ScriptPath = $(if ($remote) { "iex (irm $url/$Name.ps1)" } else { $PSCommandPath })
            Command   = $(if ($remote) { "iex (irm $url/$Name.ps1)" } else { $PSCommandPath })
            User      = [Environment]::UserName
            Pid       = $PID
            Reported  = $false
            LogFile   = (Join-Path $logDir ('{0}_{1}.log' -f $Name, (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss')))
            MailStatus = 'skipped'
            MailDetail = ''
        }
        New-Item -ItemType File -Path $global:Tsl3.LogFile -Force -ErrorAction SilentlyContinue | Out-Null
        Write-Tsl3Info "[$Name] script started by user [$($global:Tsl3.User)] with PID [$PID]"
        Write-Tsl3LogOnly "Log file: $($global:Tsl3.LogFile)"
    } catch { }
}

function Set-Tsl3MailResult {
    param([string]$Status, [string]$Detail)
    $global:Tsl3.MailStatus = $Status
    $global:Tsl3.MailDetail = Protect-Tsl3Text $Detail 200
    Write-Tsl3LogOnly "Email report: status=$Status - $($global:Tsl3.MailDetail)"
}

# Sends the message straight over SMTP with System.Net.Mail (part of .NET, nothing to install).
# Returns @{ Ok; Detail; Timeout }. "Ok" means the SMTP server ACCEPTED the message (250). When it is the
# recipient's own MX that is final acceptance for the mailbox; with a relay it only means the relay took it.
function Send-Tsl3Mail {
    param($Message, [string[]]$Servers, [int]$Port, [int]$TimeoutSec, $Credential)
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $last = 'no SMTP server to try'
    foreach ($server in $Servers) {
        foreach ($ssl in @($true, $false)) {
            if ($deadline.Elapsed.TotalSeconds -ge ($TimeoutSec * 2)) { return @{ Ok = $false; Timeout = $true; Detail = "SMTP did not finish in time ($last)" } }
            $client = $null
            try {
                $client = New-Object Net.Mail.SmtpClient($server, $Port)
                $client.EnableSsl = $ssl
                $client.DeliveryMethod = 'Network'
                if ($Credential) { $client.Credentials = $Credential }
                $task = $client.SendMailAsync($Message)
                if (-not $task.Wait($TimeoutSec * 1000)) {
                    return @{ Ok = $false; Timeout = $true; Detail = "SMTP $server`:$Port did not answer within ${TimeoutSec}s" }
                }
                $client.Dispose()
                return @{ Ok = $true; Timeout = $false; Detail = "accepted by SMTP server $server`:$Port$(if ($ssl) { ' (TLS)' } else { ' (no TLS)' })" }
            } catch {
                $ex = $_.Exception
                while ($ex.InnerException) { $ex = $ex.InnerException }
                $last = "$server`:$Port$(if ($ssl) { ' TLS' } else { '' }): $($ex.Message)"
                if ($client) { try { $client.Dispose() } catch { } }
            }
        }
    }
    return @{ Ok = $false; Timeout = $false; Detail = $last }
}

# Emails the result, with a strict timeout, BEFORE the panel report so that the outcome can be sent to the panel as
# mail_status / mail_detail (accepted | failed | timeout | unavailable | skipped). Never throws.
function Send-Tsl3RunMail {
    param([int]$Code, [string]$Status, [int]$Duration, $HostInfo, [string]$ArgsText)
    try {
        $to = Get-Tsl3Env 'TSL3_MAIL_TO' 'tsl3@iranserver.com'
        $on = Get-Tsl3Env 'TSL3_MAIL_ON' 'all'
        if (-not $to -or $on -eq 'off') { Set-Tsl3MailResult 'skipped' 'email disabled (TSL3_MAIL_TO empty or TSL3_MAIL_ON=off)'; return }
        if ($on -eq 'failed' -and $Status -eq 'success') { Set-Tsl3MailResult 'skipped' 'TSL3_MAIL_ON=failed and the run succeeded'; return }
        if ($to -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { Set-Tsl3MailResult 'failed' 'TSL3_MAIL_TO is not a valid address'; return }

        $timeout = 10
        if ((Get-Tsl3Env 'TSL3_MAIL_TIMEOUT') -match '^\d+$' -and [int](Get-Tsl3Env 'TSL3_MAIL_TIMEOUT') -gt 0) { $timeout = [int](Get-Tsl3Env 'TSL3_MAIL_TIMEOUT') }
        $panelUrl = Get-Tsl3Env 'TSL3_PANEL_URL' 'https://dash.techsup.ir'
        $g = $global:Tsl3

        $servers = @(); $port = 25; $cred = $null
        $relay = Get-Tsl3Env 'TSL3_SMTP_HOST'
        if ($relay) {
            $servers = @($relay)
            $port = $(if ((Get-Tsl3Env 'TSL3_SMTP_PORT') -match '^\d+$') { [int](Get-Tsl3Env 'TSL3_SMTP_PORT') } else { 587 })
            if (Get-Tsl3Env 'TSL3_SMTP_USER') { $cred = New-Object Net.NetworkCredential((Get-Tsl3Env 'TSL3_SMTP_USER'), (Get-Tsl3Env 'TSL3_SMTP_PASS')) }
        } else {
            $domain = $to.Split('@')[-1]
            try {
                $servers = @(Resolve-DnsName -Name $domain -Type MX -DnsOnly -ErrorAction Stop |
                    Where-Object { $_.Type -eq 'MX' -and $_.NameExchange } | Sort-Object Preference | Select-Object -First 2 | ForEach-Object { $_.NameExchange })
            } catch { }
            if ($servers.Count -eq 0) { $servers = @($domain) }
        }

        $from = Get-Tsl3Env 'TSL3_SMTP_FROM' "tsl3-scripts@$(if ($HostInfo.Fqdn -match '\.') { $HostInfo.Fqdn } else { 'localhost.localdomain' })"
        $body = New-Object Text.StringBuilder
        [void]$body.AppendLine("Script:    $($g.Name)")
        [void]$body.AppendLine("Status:    $Status")
        [void]$body.AppendLine("Exit code: $Code")
        [void]$body.AppendLine("Server:    $($HostInfo.Fqdn) ($($HostInfo.Ip))")
        [void]$body.AppendLine("User:      $($g.User) (PID $($g.Pid))")
        [void]$body.AppendLine("Duration:  ${Duration}s")
        [void]$body.AppendLine("Started in: $($g.Workdir)")
        [void]$body.AppendLine("Command:   $($g.Command) $ArgsText")
        [void]$body.AppendLine("Finished:  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
        [void]$body.AppendLine("Log file:  $($g.LogFile)")
        [void]$body.AppendLine("Run ID:    $($g.RunId)")
        [void]$body.AppendLine('')
        [void]$body.AppendLine("This run:    $panelUrl/scripts/runs?q=$($g.RunId)")
        [void]$body.AppendLine("Server runs: $panelUrl/scripts/runs?hosts=$($HostInfo.Short)")
        $lines = 30
        if ((Get-Tsl3Env 'TSL3_MAIL_LOG_LINES') -match '^\d+$') { $lines = [int](Get-Tsl3Env 'TSL3_MAIL_LOG_LINES') }
        # A failed run carries the end of its log (successful runs don't: logs may hold generated passwords).
        if ($Status -ne 'success' -and $lines -gt 0 -and (Test-Path -LiteralPath $g.LogFile)) {
            [void]$body.AppendLine('')
            [void]$body.AppendLine("--- last $lines lines of the log ---")
            Get-Content -LiteralPath $g.LogFile -Tail $lines -ErrorAction SilentlyContinue | ForEach-Object { [void]$body.AppendLine($_) }
        }

        $msg = New-Object Net.Mail.MailMessage
        try {
            $msg.From = New-Object Net.Mail.MailAddress($from, 'TSL3 scripts')
            $msg.To.Add($to)
            $msg.Subject = "[TSL3 script] $($g.Name) $Status on $($HostInfo.Short) (exit $Code)"
            $msg.SubjectEncoding = [Text.Encoding]::UTF8
            $msg.BodyEncoding = [Text.Encoding]::UTF8
            $msg.Body = $body.ToString()
            Write-Tsl3LogOnly "Email report: submitting to $($servers -join ', ') port $port, timeout ${timeout}s"
            $r = Send-Tsl3Mail -Message $msg -Servers $servers -Port $port -TimeoutSec $timeout -Credential $cred
            if ($r.Ok) { Set-Tsl3MailResult 'accepted' ($r.Detail + '; inbox delivery is not confirmed') }
            elseif ($r.Timeout) { Set-Tsl3MailResult 'timeout' $r.Detail }
            else { Set-Tsl3MailResult 'failed' $r.Detail }
        } finally { $msg.Dispose() }
    } catch {
        Set-Tsl3MailResult 'failed' "email step error: $($_.Exception.Message)"
    }
}

# Function : Stop-Tsl3Run
# Logs the result, sends the email and then the run report to the panel. Reports once. Never throws.
function Stop-Tsl3Run {
    param([int]$ExitCode = 0)
    try {
        $g = $global:Tsl3
        if (-not $g -or $g.Reported) { return }
        $g.Reported = $true
        $duration = [int]$g.Stopwatch.Elapsed.TotalSeconds
        if ($ExitCode -eq 0) { Write-Tsl3Success "[$($g.Name)] script completed successfully (${duration}s)." }
        else { Write-Tsl3Error "[$($g.Name)] script failed with exit code: $ExitCode (${duration}s)" }

        if ((Get-Tsl3Env 'TSL3_SKIP_REPORT' 'false') -eq 'true') { return }
        if ($g.Key -notmatch '^[a-z0-9_-]{1,64}$') { return }
        $status = 'success'
        if ($ExitCode -ne 0) { $status = 'failed' }
        if ($ExitCode -in 129, 130, 143) { $status = 'cancelled' }

        $hostInfo = Get-Tsl3HostInfo
        $safe = Get-Tsl3SafeInputs -Arguments $g.Arguments

        Send-Tsl3RunMail -Code $ExitCode -Status $status -Duration $duration -HostInfo $hostInfo -ArgsText $safe.Text

        $url = Get-Tsl3Env 'TSL3_REPORT_URL' 'https://api.techsup.ir/api/scripts/run'
        if (-not $url) { Write-Tsl3LogOnly 'Run report was not sent to the panel (TSL3_REPORT_URL empty).'; return }
        $payload = [ordered]@{
            script       = $g.Key
            status       = $status
            exit_code    = $ExitCode
            host         = $(if ($hostInfo.Host) { $hostInfo.Host } else { 'unknown' })
            duration     = $duration
            run_id       = $g.RunId
            ip           = $hostInfo.Ip
            user         = $g.User
            pid          = $g.Pid
            os           = $hostInfo.Os
            control_panel = $hostInfo.Panel
            log_file     = $g.LogFile
            workdir      = $g.Workdir
            script_path  = $g.ScriptPath
            command      = ("$($g.Command) $($safe.Text)").Trim()
            mail_status  = $g.MailStatus
            mail_detail  = $g.MailDetail
            inputs       = @($safe.Inputs)
        }
        $json = ConvertTo-Json -InputObject $payload -Depth 5 -Compress
        $headers = @{}
        # Same value as «توکن گزارش اجرای اسکریپت‌ها» (SCRIPT_RUN_TOKEN) in the panel's Settings. Anyone who can read this
        # repo can read it: it only keeps random internet traffic out of the run stats. Rotate it in the panel and here together.
        $reportToken = Get-Tsl3Env 'TSL3_REPORT_TOKEN' '43569f8154245e5340dab839f29d79facb5adc178aba3823ec3a2ab47bc80a29'
        if ($reportToken) { $headers['X-Run-Token'] = $reportToken }
        $ProgressPreference = 'SilentlyContinue'
        try {
            Invoke-WebRequest -Uri $url -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json; charset=utf-8' `
                -Headers $headers -UseBasicParsing -TimeoutSec 4 -ErrorAction Stop | Out-Null
            Write-Tsl3LogOnly 'Run report delivered to the panel.'
            if ((Get-Tsl3Env 'TSL3_REPORT_LOG' 'true') -eq 'true' -and (Test-Path -LiteralPath $g.LogFile) -and (Get-Item -LiteralPath $g.LogFile).Length -gt 0) {
                try {
                    $log = [IO.File]::ReadAllBytes($g.LogFile)
                    if ($log.Length -gt 2000000) { $log = $log[($log.Length - 2000000)..($log.Length - 1)] }
                    Invoke-WebRequest -Uri "$url/log?script=$($g.Key)&run_id=$($g.RunId)" -Method Post -Body $log -ContentType 'text/plain; charset=utf-8' `
                        -Headers $headers -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop | Out-Null
                } catch { Write-Tsl3LogOnly "Run log was not uploaded to the panel: $(Protect-Tsl3Text $_.Exception.Message)" }
            }
        } catch {
            Write-Tsl3LogOnly "Run report was not delivered to the panel (unreachable or rejected): $(Protect-Tsl3Text $_.Exception.Message)"
        }
    } catch { }
}
