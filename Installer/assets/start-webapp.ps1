# Resolves the database connection for this station, then starts the Next.js standalone server.
#
# app\src\env.js declares REMOTE_DATABASE_URL as required (z.string().min(1)) and reads it straight
# from the process environment, with no fallback. The .env shipped by the installer carries
# REMOTE_DATABASE_URL_PROD, and REMOTE_DATABASE_URL_STAGE only in a test build (MBA-1012 6c-2,
# Build-Station-Installer.ps1 -IncludeStage) - the plain name lives in .env.local, a development file
# the installer does not ship - so a fresh install started a server that threw on startup before it
# could listen.
#
# A calibration station targets production. Set MABA_DB_TARGET=STAGE in the machine environment to
# point a test bench (a test build) at staging instead; the ComServer reads the same variable
# (StationDatabase.Apply), so both use the same database. The chosen target is exported as
# MABA_DB_TARGET for the web app, whose env.js then keeps it.
#
# Console output is ASCII: Windows Server consoles render Hebrew as mojibake.

$ErrorActionPreference = 'Stop'

$appDir = Split-Path -Parent $PSScriptRoot
$webapp = Join-Path $appDir 'webapp'
$logDir = Join-Path $appDir 'logs'

<#  Getting a logger is the FIRST thing this script does, and it must not be able to fail.
    Under Program Files the logs folder can be unwritable, and with ErrorActionPreference=Stop the
    old code died on the New-Item above - before Write-Log existed. The symptom was a station where
    the web app never started and not one line was written anywhere to say why, which cost a long
    afternoon of guessing. If the install folder cannot take the log, fall back to TEMP and say so
    in the first line, so the next person knows where to look.  #>
$logFallbackReason = $null
try {
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    $probe = Join-Path $logDir ('.write-probe-{0}' -f $PID)
    Set-Content -LiteralPath $probe -Value 'x' -ErrorAction Stop
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
}
catch {
    $logFallbackReason = $_.Exception.Message
    $logDir = Join-Path $env:TEMP 'CalibrationSoftware-logs'
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
}

# node's stdout redirect truncates its target, so the launcher keeps its own log.
$log = Join-Path $logDir 'webapp-launcher.log'
$nodeLog = Join-Path $logDir 'webapp.log'

function Write-Log([string]$Message) {
    try {
        Add-Content -Path $log -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding utf8
    }
    catch { }   # logging must never be the thing that stops the station starting
}

if ($logFallbackReason) {
    Write-Log ("WARNING: {0}\logs is not writable ({1}). Logging to {2} instead." -f $appDir, $logFallbackReason, $logDir)
}

<#  Defined here, before the first thing that can fail, because of what happened on 2026-09-09: a
    station was reinstalled twice, would not come up, and sent NOTHING to the share. The publish used
    to sit below the prerequisite checks, so the four failures that stop the web app dead - no node,
    no server.js, no .env, no database URL in it - each exited before any log could travel. The one
    situation where the log is the only evidence we will ever get was the one that produced none.  #>
$publishLogs = Join-Path $PSScriptRoot 'publish-logs.ps1'

function Publish-StationLogs([string]$When) {
    if (-not (Test-Path $publishLogs)) { return }
    try {
        & $publishLogs -AppDir $appDir
        Write-Log ("Published logs to the shared folder ({0})." -f $When)
    }
    catch {
        Write-Log ("Log publish skipped: {0}" -f $_.Exception.Message)
    }
}

# Every prerequisite failure below ships what it just wrote before it goes.
function Exit-WithLogs([string]$Reason) {
    Publish-StationLogs $Reason
    exit 1
}

<#  Everything below is written down because it is what we actually had to ask for, one machine at
    a time, when a station would not come up: which build, which node, where it is running from. #>
Write-Log '--------------------------------------------------------------'
Write-Log ("Launcher starting. user={0}  computer={1}" -f $env:USERNAME, $env:COMPUTERNAME)
Write-Log ("App folder: {0}" -f $appDir)
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($nodeCmd) {
    $nodeVersion = (& node --version 2>&1) -join ' '
    Write-Log ("node: {0}  ({1})" -f $nodeVersion, $nodeCmd.Source)
}
else {
    Write-Log 'ERROR: node was not found on PATH. The web app cannot start. Install Node.js.'
    Exit-WithLogs 'no node'
}

$server = Join-Path $webapp 'server.js'
if (-not (Test-Path $server)) {
    Write-Log 'ERROR: server.js not found; webapp not installed.'
    Exit-WithLogs 'no server.js'
}

# MBA-1012 6c-2 (review of #135): the target is resolved, trimmed and exported whatever happens below, so env.js
# follows it also when the machine presets REMOTE_DATABASE_URL. env.js takes REMOTE_DATABASE_URL_<target> from the
# .env first and the preset only when that line is missing, so the preset is normally overridden - and said so
$target = 'PROD'
if ($env:MABA_DB_TARGET -and $env:MABA_DB_TARGET.Trim()) { $target = $env:MABA_DB_TARGET.Trim().ToUpper() }
$env:MABA_DB_TARGET = $target

<#  MBA-1079: a RELAY build (Build-Station-Installer.ps1 -Relay) carries no database login. Its .env names the
    Vercel deployment the web app passes every call to - MABA_RELAY_URL_PROD, and _STAGE in a test build - and
    env.js then needs no REMOTE_DATABASE_URL. The target picks the line, as it picks the database line below.  #>
$relayEnvFile = Join-Path $webapp '.env'
$isRelayBuild = (Test-Path $relayEnvFile) -and (Select-String -Path $relayEnvFile -Pattern '^\s*MABA_RELAY_URL' -Quiet)
if ($isRelayBuild) {
    $relayPattern = '^\s*MABA_RELAY_URL_' + [regex]::Escape($target) + '\s*=\s*"?([^"\r\n]+)"?\s*$'
    $relayUrl = $null
    foreach ($line in (Get-Content -Path $relayEnvFile -Encoding utf8)) {
        $m = [regex]::Match($line, $relayPattern)
        if ($m.Success) { $relayUrl = $m.Groups[1].Value.Trim(); break }
    }
    if (-not $relayUrl) {
        Write-Log "ERROR: relay build, but MABA_RELAY_URL_$target is not in .env (MABA_DB_TARGET=$target); cannot start."
        Exit-WithLogs 'no relay url'
    }
    Write-Log "Relay mode (MBA-1079): no database login on this station; calls go to $relayUrl (MABA_DB_TARGET=$target)."
    if ($env:REMOTE_DATABASE_URL) {
        Write-Log 'WARNING: REMOTE_DATABASE_URL is preset in the environment; relay mode does not use it.'
    }
}

if (-not $isRelayBuild -and $env:REMOTE_DATABASE_URL) {
    Write-Log "WARNING: REMOTE_DATABASE_URL is preset in the environment; the .env REMOTE_DATABASE_URL_$target line takes precedence when present (MABA_DB_TARGET=$target)."
}

if (-not $isRelayBuild -and -not $env:REMOTE_DATABASE_URL) {

    $envFile = Join-Path $webapp '.env'
    if (-not (Test-Path $envFile)) {
        Write-Log "ERROR: $envFile is missing; cannot resolve REMOTE_DATABASE_URL."
        Exit-WithLogs 'no .env'
    }

    # Match REMOTE_DATABASE_URL_<TARGET>, tolerating surrounding quotes. The value is a connection
    # string with a password in it and is never written to the log.
    $pattern = '^\s*REMOTE_DATABASE_URL_' + [regex]::Escape($target) + '\s*=\s*"?([^"\r\n]+)"?\s*$'
    $value = $null
    foreach ($line in (Get-Content -Path $envFile -Encoding utf8)) {
        $m = [regex]::Match($line, $pattern)
        if ($m.Success) { $value = $m.Groups[1].Value; break }
    }

    if (-not $value) {
        Write-Log "ERROR: REMOTE_DATABASE_URL_$target not found in .env; cannot start."
        Exit-WithLogs 'no database url'
    }

    $env:REMOTE_DATABASE_URL = $value
    Write-Log "Resolved REMOTE_DATABASE_URL from REMOTE_DATABASE_URL_$target."
}

<#  MBA-1080: the key that signs staff sign-in sessions. The web app refuses every staff sign-in in
    production without STAFF_SESSION_SECRET, and a station runs NODE_ENV=production.

    It is NOT in the shipped .env, on purpose (scripts\New-StationEnv.ps1 leaves it out). A station's
    sessions only ever live on this machine's localhost, so nothing else needs to know the key, and a
    value baked into the installer would be the same on every station: whoever read it off one
    machine could sign in as anyone on all of them. Instead each station makes its own on first
    launch and keeps it in the launching user's profile, which only that user can read and which an
    upgrade does not touch. Deleting the file signs everyone on this station out; that is all.  #>
function Read-StaffSessionSecret([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    <#  ReadAllText, not Get-Content -Raw: on PS 5.1 that returns $null for a 0-byte file (a power cut
        mid-write), even cast to [string], and the .Trim() then threw on every later launch instead of
        regenerating the key (PR #106 review; measured). A file another launch is still writing is
        locked, so retry briefly before giving up.  #>
    for ($attempt = 1; ; $attempt++) {
        try {
            $existing = [IO.File]::ReadAllText($Path).Trim()
            break
        }
        catch [System.IO.IOException] {
            if ($attempt -ge 15) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
    if ($existing.Length -ge 32) { return $existing }
    return $null
}

function Get-StaffSessionSecret([string]$Path) {
    $existing = Read-StaffSessionSecret $Path
    if ($existing) { return @{ Value = $existing; Created = $false } }

    $bytes = New-Object byte[] 48
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $value = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')

    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    if (Test-Path -LiteralPath $Path) {
        # Another launch may have created it since the read above (PR #106 review); read again, so only
        # a file that is still unusable (empty, truncated) gets replaced.
        $now = Read-StaffSessionSecret $Path
        if ($now) { return @{ Value = $now; Created = $false } }
        [IO.File]::WriteAllText($Path, $value, [Text.Encoding]::ASCII)
        return @{ Value = $value; Created = $true }
    }

    # First launch: create-new, so that when two launches race, the second reads the first one's key
    # instead of overwriting the key the running node already holds (PR #106 review).
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    }
    catch [System.IO.IOException] {
        $winner = Read-StaffSessionSecret $Path
        if ($winner) { return @{ Value = $winner; Created = $false } }
        throw
    }
    try {
        $data = [Text.Encoding]::ASCII.GetBytes($value)
        $stream.Write($data, 0, $data.Length)
    }
    finally { $stream.Dispose() }
    return @{ Value = $value; Created = $true }
}

if (-not $env:STAFF_SESSION_SECRET) {
    $secretFile = '(unresolved)'
    try {
        # Inside the try: a stripped environment without LOCALAPPDATA must still log why it stopped.
        $profileDir = $env:LOCALAPPDATA
        if (-not $profileDir) { $profileDir = [Environment]::GetFolderPath('LocalApplicationData') }
        if (-not $profileDir) { throw 'no LOCALAPPDATA for this user' }
        $secretFile = Join-Path $profileDir 'MabaCalibration\staff-session-secret'
        $secret = Get-StaffSessionSecret $secretFile
        $env:STAFF_SESSION_SECRET = $secret.Value
        # The value itself is never logged.
        if ($secret.Created) { Write-Log ("Staff sign-in key created: {0}" -f $secretFile) }
        else { Write-Log ("Staff sign-in key loaded: {0}" -f $secretFile) }
    }
    catch {
        Write-Log ("ERROR: cannot read or create the staff sign-in key at {0} ({1}). Nobody could sign in." -f $secretFile, $_.Exception.Message)
        Exit-WithLogs 'no staff session key'
    }
}

# Ship the PREVIOUS run's logs before this one starts overwriting them - that is the crash case,
# and it is the only moment the files are complete. Best effort: a station with no route to the
# share must still start.
Publish-StationLogs 'previous run'

# A station that already has something on the port starts a server that exits at once, and the
# only trace is a stack in node's own log. Name the holder instead: on a workstation it is usually
# a development server, and on a station a webapp nobody stopped.
$port = 3000
if ($env:PORT) { $port = [int]$env:PORT }

$holder = $null
try {
    $holder = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop |
        Select-Object -First 1 -ExpandProperty OwningProcess
}
catch {
    # No listener, or the cmdlet is unavailable on this Windows build - either way, carry on.
}

if ($holder) {
    $name = (Get-Process -Id $holder -ErrorAction SilentlyContinue).ProcessName
    Write-Log ("ERROR: port {0} is already in use by process {1} ({2}). The web app cannot start." -f $port, $holder, $name)
    Write-Host ("Port {0} is already in use by {1} (PID {2}). Stop it and run this again." -f $port, $name, $holder)
    Exit-WithLogs 'port already in use'
}

Write-Log '===== WEBAPP SESSION STARTED ====='

$errLog = Join-Path $logDir 'webapp-error.log'
$node = Start-Process -FilePath 'node' -ArgumentList 'server.js' -WorkingDirectory $webapp `
    -WindowStyle Hidden -RedirectStandardOutput $nodeLog -RedirectStandardError $errLog -PassThru

<#  Say plainly whether it worked. "Started node" is not the same as "the page is up": node can
    exit a second later on a bad environment, and the old log stopped at the launch line either
    way, so a broken station and a healthy one produced identical logs.  #>
Write-Log ("node started, pid {0}. Waiting for it to listen on {1}..." -f $node.Id, $port)

$listening = $false
for ($i = 0; $i -lt 45; $i++) {
    Start-Sleep -Seconds 2

    if ($node.HasExited) {
        Write-Log ("ERROR: node exited after {0}s with code {1}. See webapp-error.log." -f ($i * 2), $node.ExitCode)
        $firstError = Get-Content -Path $errLog -ErrorAction SilentlyContinue |
            Where-Object { $_ -notmatch '^\s+at ' -and $_.Trim() -ne '' } | Select-Object -First 3
        foreach ($line in $firstError) { Write-Log ("  node said: {0}" -f $line.Trim()) }
        Publish-StationLogs 'crash'
        exit 1
    }

    $up = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    if ($up) { $listening = $true; break }
}

if ($listening) {
    Write-Log ("OK: the web app is serving on http://localhost:{0} after {1}s." -f $port, ($i * 2))
}
else {
    Write-Log ("WARNING: node is running (pid {0}) but nothing is listening on {1} after 90s." -f $node.Id, $port)
}

<#  Publish again, now that the outcome is known. The publish above ships whatever the file held
    when the run started, which is always one run behind - so the line that actually says whether
    the station came up ("OK: the web app is serving" / "ERROR: node exited") never reached the
    share until somebody launched the station a second time. Every remote diagnosis so far has been
    made on logs that stopped at the launch line for exactly this reason.  #>
Publish-StationLogs 'this run'
