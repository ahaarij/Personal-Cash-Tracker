# Cash Flow App - Auto-Update Script
# Called by Task Scheduler every 5 minutes.
# Pulls latest code from GitHub; rebuilds and restarts services only if changed.

$RepoPath = $PSScriptRoot
if (-not $RepoPath) { $RepoPath = Split-Path -Parent $MyInvocation.MyCommand.Path }

# Ensure git and node are on PATH (Task Scheduler runs with a minimal environment)
$env:PATH = "C:\Program Files\Git\cmd;C:\Program Files\Git\bin;C:\Program Files\nodejs;$env:PATH"

# Ensure logs directory exists
$LogDir = "$RepoPath\logs"
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory $LogDir | Out-Null }
$LogFile = "$LogDir\update.log"

function Log($msg) {
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content $LogFile "[$ts] $msg"
}
function GitRun([string[]]$argv) {
    # Run git; return what it printed as plain text, and set $gitOk from its exit code.
    $out = & git @argv 2>&1 | ForEach-Object { "$_" } | Out-String
    $script:gitOk = ($LASTEXITCODE -eq 0)
    return $out.Trim()
}
# Alerts are optional: a missing or broken notify.ps1 must never stop a deploy.
if (Test-Path "$PSScriptRoot\notify.ps1") { try { . "$PSScriptRoot\notify.ps1" } catch { } }
if (-not (Get-Command Send-DeployAlert -ErrorAction SilentlyContinue)) { function Send-DeployAlert([string]$text) { } }

Set-Location $RepoPath

$before = git rev-parse HEAD 2>$null

$out = GitRun @("fetch", "-q", "origin", "main")
if (-not $gitOk) {
    Log "ERROR: git fetch failed - check credentials/network: $out"
    exit 1
}

if ($before -eq (git rev-parse origin/main 2>$null)) {
    # Heartbeat - confirms Task Scheduler is running even when there are no changes
    Log "No changes (HEAD=$before)"
    exit 0
}

# Move to GitHub's main. Normally a fast-forward. If that can't be done (main's history was
# rewritten on GitHub, or files here were changed), set any changed files aside in git stash
# and take GitHub's main as it is, so the server never gets stuck on an old version.
$out = GitRun @("merge", "--ff-only", "-q", "origin/main")
if (-not $gitOk) {
    Log "Can't fast-forward to GitHub's main ($out); moving to it"
    if (git status --porcelain --untracked-files=no) {
        $out = GitRun @("-c", "user.name=update", "-c", "user.email=update@localhost", "stash", "push", "-q", "-m", "set aside by update.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm')")
        Log "Files changed on this server were set aside in git stash (see: git stash list) $out"
    }
    $out = GitRun @("reset", "-q", "--hard", "origin/main")
    if (-not $gitOk) {
        Log "ERROR: couldn't move to GitHub's main: $out. Fix by hand: git reset --hard origin/main"
        Send-DeployAlert "[Cash Flow App] Update stuck on ${env:COMPUTERNAME}: couldn't move to GitHub's main"
        exit 1
    }
}

$after = git rev-parse HEAD 2>$null

Log "Update detected ($before -> $after), rebuilding..."

# Find nssm.exe
$nssmCmd = Get-Command nssm -ErrorAction SilentlyContinue
$nssmExe = if ($nssmCmd) { $nssmCmd.Source } else { $null }
if (-not $nssmExe) {
    $nssmSearchPaths = @(
        "$env:USERPROFILE\OneDrive*\Desktop\CCI-MIS\nssm\nssm.exe",
        "C:\nssm\nssm.exe",
        "C:\tools\nssm\nssm.exe",
        "C:\ProgramData\chocolatey\bin\nssm.exe"
    )
    foreach ($p in $nssmSearchPaths) {
        $found = Resolve-Path $p -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $nssmExe = $found.Path; break }
    }
}

if (-not $nssmExe) {
    Log "WARNING: nssm.exe not found - services will NOT be restarted after this build"
}

try {
    Set-Location "$RepoPath\frontend"
    npm install --silent 2>$null
    npm run build
    if ($LASTEXITCODE -ne 0) { throw "Frontend build failed" }
    Log "Frontend build OK."

    Set-Location "$RepoPath\backend"
    npm install --silent 2>$null
    npm run build
    if ($LASTEXITCODE -ne 0) { throw "Backend build failed" }
    Log "Backend build OK."

    Set-Location $RepoPath

    if ($nssmExe) {
        & $nssmExe restart cashflow-backend
        & $nssmExe restart cashflow-caddy
        Log "Services restarted."
    }

    Log "Deploy complete."
    Send-DeployAlert "[Cash Flow App] Deployed $($before.Substring(0,7)) -> $($after.Substring(0,7)) on $env:COMPUTERNAME"
} catch {
    Log "ERROR during build/restart: $_"
    Send-DeployAlert "[Cash Flow App] Build FAILED on ${env:COMPUTERNAME}: $_"
}
