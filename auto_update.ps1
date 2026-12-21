# Weekly auto-update for the West Texas Economic Report.
#
# Why this exists: the GitHub repo is a fork, and GitHub does not fire `schedule`
# events in forked repositories, so .github/workflows/update-data.yml never runs
# on its cron. This script does the same job from a local Windows Scheduled Task.
# If the fork is ever detached (Settings -> Danger Zone -> Leave fork network),
# the GitHub Action will start working again and this task can be deleted.
#
# ---------------------------------------------------------------------------
# HARD-WON LESSONS. Do not undo these without reading the reason.
#
# 1. Do NOT name a parameter $Args. It is a PowerShell automatic variable, so a
#    `param([string[]]$Args)` silently binds to ZERO elements. From 2026-09-25
#    to 2026-12-21 that made `& $python @Args` run `python` with no arguments,
#    which starts an interactive REPL, which blocks on stdin until the Task
#    Scheduler killed the run at its 1-hour limit (result 0x40010004). Eleven
#    consecutive weekly runs logged "--- run start ---" and nothing else.
#
# 2. Every child process gets stdin from NUL. Nothing in an unattended task may
#    ever wait for a human to type. This alone would have prevented fault 1 from
#    hanging.
#
# 3. Do NOT use $ErrorActionPreference = 'Stop' with `2>&1` on native commands.
#    In Windows PowerShell 5.1 that turns each stderr line into a terminating
#    error. python and git both write ordinary progress to stderr (Streamlit's
#    "missing ScriptRunContext", git's "Created autostash" / "To https://..."),
#    so benign output aborted the run and got logged as the failure.
#
# 4. Log BEFORE each step, not just after. A step that hangs must leave a
#    breadcrumb naming it, or the next person debugging this gets a blank log.
# ---------------------------------------------------------------------------

$ErrorActionPreference = 'Continue'
$repo   = 'C:\Users\alexa\OneDrive\Documents\West Texas Economic Report'
$log    = Join-Path $repo 'auto_update.log'
$status = Join-Path $repo 'auto_update_status.json'

function Log($msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $log -Value $line -Encoding utf8
}

# Run a command line, capped by a hard timeout. Returns the exit code
# (124 on timeout).
#
# The command goes into a temp .cmd file rather than through -ArgumentList:
# Start-Process re-quotes arguments containing spaces and redirection
# operators, which silently mangled the command line and produced an empty
# exit code. A batch file is passed to cmd.exe verbatim, so there is nothing
# to mangle. Output is redirected to a file inside the batch file (not via
# ProcessStartInfo) so a full pipe buffer can never deadlock the wait.
function Invoke-Step {
    param(
        [Parameter(Mandatory)][string] $Label,
        [Parameter(Mandatory)][string] $CommandLine,
        [int] $TimeoutSeconds = 1200
    )
    Log "> $Label"
    $tag     = [guid]::NewGuid().ToString('N')
    $outFile = Join-Path $env:TEMP "wter_$tag.out"
    $cmdFile = Join-Path $env:TEMP "wter_$tag.cmd"

    @(
        '@echo off'
        "cd /d `"$repo`""
        "$CommandLine > `"$outFile`" 2>&1"
        'exit /b %ERRORLEVEL%'
    ) | Set-Content -Path $cmdFile -Encoding ascii

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = 'cmd.exe'
    $psi.Arguments              = "/c `"$cmdFile`""
    $psi.WorkingDirectory       = $repo
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    # Own stdin so we can close it immediately: any child that tries to read
    # input gets EOF instead of blocking forever (see lesson 1 up top).
    $psi.RedirectStandardInput  = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $proc.StandardInput.Close()

    $code = 0
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        try { $proc.Kill() } catch { }
        Log "  !! TIMEOUT after $TimeoutSeconds s - killed"
        $code = 124
    } else {
        $code = $proc.ExitCode
    }

    if (Test-Path $outFile) {
        Get-Content $outFile | ForEach-Object { Log "    $_" }
    }
    Remove-Item $outFile, $cmdFile -Force -ErrorAction SilentlyContinue
    Log "  exit=$code"
    return $code
}

# Machine-readable heartbeat so a silent failure is detectable without reading
# the log. docs/ publishes nothing about this; it is purely local monitoring.
function Write-Status($state, $detail) {
    $obj = [ordered]@{
        state      = $state      # ok | nochange | error
        detail     = $detail
        finished   = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')
        head       = (& git -C $repo rev-parse --short HEAD 2>$null)
    }
    ($obj | ConvertTo-Json) | Set-Content -Path $status -Encoding utf8
}

function Fail($msg) {
    Log "ERROR: $msg"
    Log '--- run end (FAILED) ---'
    Write-Status 'error' $msg
    exit 1
}

Set-Location $repo
Log '--- run start ---'

# Never let git block on an interactive credential prompt.
$env:GIT_TERMINAL_PROMPT = '0'
# Force the parquet caches under data/cache/ to re-fetch. Without this a build
# serves months-old numbers under a freshly stamped "Last updated" date.
$env:WTER_REFRESH = '1'
$env:PYTHONUTF8   = '1'

$py = Join-Path $repo '.venv\Scripts\python.exe'
if (-not (Test-Path $py)) { Fail "venv python not found at $py" }

# 1. Rebuild the static dashboard (build.py loads .env for FRED/BEA keys).
if ((Invoke-Step 'build.py (refresh + rebuild)' "`"$py`" build.py" 1800) -ne 0) {
    Fail 'build.py failed or timed out'
}

# 2. Stage only the generated docs/ tree; leave everything else alone.
if ((Invoke-Step 'git add docs' 'git add docs') -ne 0) { Fail 'git add failed' }

$staged = & git diff --cached --name-only
if (-not $staged) {
    Log 'No data changes; nothing to commit.'
    Log '--- run end (no-op) ---'
    Write-Status 'nochange' 'build succeeded; docs/ byte-identical'
    exit 0
}
Log ("Staged: {0}" -f ($staged -join ', '))

if ((Invoke-Step 'git commit' 'git commit -m "Update dashboard data"') -ne 0) {
    Fail 'git commit failed'
}

# 3. Rebase onto anything already on the remote. --autostash is required: a
#    plain rebase aborts with "cannot pull with rebase: You have unstaged
#    changes" if ANY tracked file is dirty (an edited CLAUDE.md did exactly
#    that on 2026-09-25), stranding the built commit locally.
if ((Invoke-Step 'git pull --rebase --autostash' 'git pull --rebase --autostash') -ne 0) {
    Fail 'git pull --rebase failed'
}

# 4. Push to GitHub Pages.
if ((Invoke-Step 'git push' 'git push') -ne 0) { Fail 'git push failed' }

Log '--- run end (pushed) ---'
Write-Status 'ok' 'pushed updated docs/'
exit 0
