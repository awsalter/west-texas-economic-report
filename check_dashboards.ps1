# Daily staleness watchdog for both public dashboards.
#
# Why this exists: between 2026-09-25 and 2026-12-21 the weekly auto-update ran
# every week and silently accomplished nothing. Nobody noticed for three months
# because a dashboard that has stopped updating looks exactly like one that
# updated to "no change". This script makes that failure mode loud.
#
# It deliberately checks the LIVE PUBLIC SITES rather than any local file or
# log. Local state can look healthy while the published page is months stale;
# what the public sees is the only thing that matters.

param(
    # Print the alert instead of showing a modal dialog (used for testing, and
    # safe to use when running this by hand from a console).
    [switch] $NoAlert,
    # Force every freshness threshold to this many days. -1 means "use the real
    # per-dashboard thresholds". Set to 0 to prove the alert path still fires.
    [int] $MaxAgeOverride = -1
)

$ErrorActionPreference = 'Continue'
$log = Join-Path $PSScriptRoot 'check_dashboards.log'

function Log($msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $log -Value $line -Encoding utf8
}

# West Texas rebuilds weekly; Texas Trends rebuilds on the 15th of each month.
# Thresholds allow a couple of missed cycles before crying wolf.
$checks = @(
    @{
        Name      = 'West Texas Economic Report'
        Url       = 'https://awsalter.github.io/west-texas-economic-report/'
        Pattern   = 'Last updated:\s*([A-Z][a-z]+ \d{1,2}, \d{4})'
        MaxAgeDays= 10
    },
    @{
        Name      = 'Texas Trends'
        Url       = 'https://awsalter.github.io/texas-trends/data/metadata.json'
        Pattern   = '"last_updated"\s*:\s*"([^"]+)"'
        MaxAgeDays= 45
    }
)

$problems = @()

foreach ($c in $checks) {
    try {
        $resp = Invoke-WebRequest -Uri $c.Url -TimeoutSec 60 -UseBasicParsing `
                                  -Headers @{ 'Cache-Control' = 'no-cache' }
        $m = [regex]::Match($resp.Content, $c.Pattern)
        if (-not $m.Success) {
            $problems += "$($c.Name): could not find a date on the live page."
            Log "$($c.Name): PATTERN NOT FOUND"
            continue
        }
        $dateText = $m.Groups[1].Value
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParse($dateText, [ref]$parsed)) {
            $problems += "$($c.Name): unparseable date '$dateText'."
            Log "$($c.Name): UNPARSEABLE '$dateText'"
            continue
        }
        $age = [int]((Get-Date) - $parsed).TotalDays
        $limit = if ($MaxAgeOverride -ge 0) { $MaxAgeOverride } else { $c.MaxAgeDays }
        if ($age -gt $limit) {
            $problems += "$($c.Name): last updated $dateText ($age days ago)."
            Log "$($c.Name): STALE - $dateText ($age days)"
        } else {
            Log "$($c.Name): ok - $dateText ($age days)"
        }
    }
    catch {
        $problems += "$($c.Name): site unreachable - $($_.Exception.Message)"
        Log "$($c.Name): UNREACHABLE - $($_.Exception.Message)"
    }
}

if ($problems.Count -eq 0) {
    Log 'All dashboards current.'
    exit 0
}

$body = "Dashboard auto-update problem:`n`n" + ($problems -join "`n") +
        "`n`nCheck auto_update.log and auto_update_status.json in`n" +
        'C:\Users\alexa\OneDrive\Documents\West Texas Economic Report'

Log ('ALERT: ' + ($problems -join ' | '))

if ($NoAlert) {
    Write-Output 'ALERT WOULD BE SHOWN:'
    Write-Output $body
    exit 1
}

# Pop a visible dialog. Task runs under an interactive logon, so this reaches
# the desktop. Wrapped because a headless/locked session can refuse it.
try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    [System.Windows.Forms.MessageBox]::Show(
        $body, 'Dashboard Not Updating',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
}
catch {
    try { & msg.exe * /time:0 $body } catch { Log 'Could not display an alert.' }
}

exit 1
