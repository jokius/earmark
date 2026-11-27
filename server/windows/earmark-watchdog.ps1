# Watchdog for the earmark whisper server in WSL2 (server/deploy.sh). Task Scheduler runs it every 5 minutes; see
# README.md next to it. A Windows NVIDIA driver update leaves a running WSL on the old /usr/lib/wsl/lib: CUDA fails
# ("driver version is insufficient"), nvidia-smi fails, and the server crash-loops until `wsl --shutdown`. This script
# does that restart, only when both /v2/health and nvidia-smi in WSL fail, no job is being transcribed, and the last
# restart was at least -CooldownMinutes ago. WSL comes back the way it is kept alive after logon: through the
# keep-alive scheduled task (-KeepaliveTask), which runs `wsl.exe -d <distro> --exec /bin/sleep infinity`.
# Windows PowerShell 5.1 and PowerShell 7. ASCII only: 5.1 reads a .ps1 without BOM in the ANSI code page.
[CmdletBinding()]
param(
    [switch]$DryRun,  # run every check and log what would be done; change nothing
    [string]$Distro = 'Ubuntu-24.04',
    [int]$Port = 8178,
    [string]$KeepaliveTask = 'WSL keepalive',
    [int]$CooldownMinutes = 30,
    [int]$WaitSec = 180,       # how long /v2/health may take to come back after the restart
    [int]$WslTimeoutSec = 60,  # per wsl.exe check; a hung WSL counts as a failed check
    [string]$StateDir = (Join-Path $env:LOCALAPPDATA 'earmark-watchdog'),
    [string]$WslExe = 'wsl.exe'
)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'  # wsl.exe's own messages in UTF-8 instead of UTF-16
$Log = Join-Path $StateDir 'watchdog.log'
$StateFile = Join-Path $StateDir 'last-restart.txt'

# Inside WSL, as the distro's default user (the server's): has a server process lived 60 s (a crash-looping one lives
# about a second), and which job.json files say "running". The server writes "running" before whisper starts and
# done/failed after; one that died mid-job leaves it, so "running" counts only next to a live server.
# One line, no double quotes or backslashes: it reaches sh -c intact through the Windows command line.
# comm of earmark-whisper-server is cut to 15 characters; earmark-server* covers the dev instance too.
$BusyScript = @'
cd || exit 3; up=0; for t in $(ps -C earmark-whisper -o etimes=); do [ $t -ge 60 ] && up=1; done; echo server_up=$up; for f in earmark-server*/jobs/*/job.json; do grep -qsE '.state.:.running.' $f && echo running_job=$f; done; exit 0
'@

function Write-Log([string]$Message) {
    $line = '{0} {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $(if ($DryRun) { '[dry-run] ' } else { '' }), $Message
    Write-Host $line
    try { Add-Content -Path $Log -Value $line -Encoding UTF8 } catch { Write-Host "cannot write ${Log}: $($_.Exception.Message)" }
}

function Get-FirstLine([string]$Text) {
    $first = ($Text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if ($first) { $first.Trim() } else { '' }
}

# wsl.exe with a timeout; never throws. Arguments are quoted for the Windows command line, so none may hold " or \.
function Invoke-Wsl([string[]]$WslArgs, [int]$TimeoutSec = $WslTimeoutSec) {
    foreach ($a in $WslArgs) { if ($a -match '["\\]') { throw "wsl argument with a quote or backslash: $a" } }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WslExe
    $psi.Arguments = ($WslArgs | ForEach-Object { if ($_ -match '\s' -or $_ -eq '') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    try { $p = [Diagnostics.Process]::Start($psi) }
    catch { return [pscustomobject]@{ Exit = -1; Out = "cannot start ${WslExe}: $($_.Exception.Message)" } }
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        return [pscustomobject]@{ Exit = -1; Out = "no answer in $TimeoutSec s" }
    }
    $p.WaitForExit()  # lets the stream readers finish
    [pscustomobject]@{ Exit = $p.ExitCode; Out = ($out.Result + "`n" + $err.Result).Trim() }
}

# The server listens only once it has a CUDA GPU, so a 200 with a gpu field is healthy. The proof is not checked: that
# needs the token, which stays on the server and the Mac.
function Get-Health {
    $nonce = -join (1..64 | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
    try {
        $gpu = (Invoke-RestMethod -UseBasicParsing -TimeoutSec 10 -Uri "http://127.0.0.1:$Port/v2/health?nonce=$nonce").gpu
        if ($gpu) { return [pscustomobject]@{ Ok = $true; Note = "ok, gpu $gpu" } }
        [pscustomobject]@{ Ok = $false; Note = 'answer without a gpu field' }
    } catch {
        [pscustomobject]@{ Ok = $false; Note = (Get-FirstLine $_.Exception.Message) }
    }
}

# /usr/lib/wsl/lib is where WSL mounts the Windows driver's libraries and nvidia-smi: the copy that goes stale.
function Get-Gpu {
    $r = Invoke-Wsl @('-d', $Distro, '--exec', '/usr/lib/wsl/lib/nvidia-smi', '-L')
    $ok = $r.Exit -eq 0 -and $r.Out -match '(?m)^GPU \d+:'
    [pscustomobject]@{ Ok = $ok; Note = '{0}{1}' -f $(if ($ok) { 'ok, ' } else { "exit $($r.Exit), " }), (Get-FirstLine $r.Out) }
}

function Get-Busy {
    $r = Invoke-Wsl @('-d', $Distro, '--exec', '/bin/sh', '-c', $BusyScript.Trim())
    if ($r.Exit -ne 0 -or $r.Out -notmatch 'server_up=([01])') {
        return [pscustomobject]@{ Busy = $false; Note = "check failed (exit $($r.Exit): $(Get-FirstLine $r.Out))" }
    }
    $up = $Matches[1] -eq '1'
    $jobs = @([regex]::Matches($r.Out, 'running_job=\S*/jobs/([^/\s]+)/job\.json') | ForEach-Object { $_.Groups[1].Value })
    $note = '{0}; job.json running: {1}' -f $(if ($up) { 'server up >= 60 s' } else { 'no server up >= 60 s' }),
        $(if ($jobs.Count) { $jobs -join ', ' } else { 'none' })
    if ($jobs.Count -and -not $up) { $note += ' (stale: the server died on it and requeues it on start)' }
    [pscustomobject]@{ Busy = ($up -and $jobs.Count -gt 0); Note = $note }
}

function Get-KeepaliveState {
    try { $t = Get-ScheduledTask -TaskName $KeepaliveTask -ErrorAction SilentlyContinue } catch { $t = $null }
    if ($t) { [string]$t.State } else { $null }
}

function Get-LastRestart {
    if (-not (Test-Path $StateFile)) { return $null }
    try {
        [datetime]::Parse((Get-Content $StateFile -Raw).Trim(), [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    } catch {
        Write-Log "warning: cannot read $StateFile, ignoring it"
        $null
    }
}

function Restart-Wsl {
    Set-Content -Path $StateFile -Value ([datetime]::UtcNow.ToString('o'))  # first: a failure below still counts
    Write-Log "restarting WSL: stop '$KeepaliveTask', wsl --shutdown, start '$KeepaliveTask'"
    try { Stop-ScheduledTask -TaskName $KeepaliveTask } catch { Write-Log "warning: cannot stop '$KeepaliveTask': $(Get-FirstLine $_.Exception.Message)" }
    $r = Invoke-Wsl @('--shutdown') 120
    Write-Log "wsl --shutdown: exit $($r.Exit) $(Get-FirstLine $r.Out)"
    # Its wsl.exe ends with the VM; a start while the task still shows Running would be ignored.
    for ($i = 0; $i -lt 30 -and (Get-KeepaliveState) -eq 'Running'; $i++) { Start-Sleep -Seconds 1 }
    try { Start-ScheduledTask -TaskName $KeepaliveTask }
    catch { Write-Log "error: cannot start '$KeepaliveTask', WSL stays down: $(Get-FirstLine $_.Exception.Message)"; return 1 }
    $deadline = (Get-Date).AddSeconds($WaitSec)
    do {
        Start-Sleep -Seconds ([Math]::Min(5, $WaitSec))
        $h = Get-Health
    } until ($h.Ok -or (Get-Date) -ge $deadline)
    if ($h.Ok) { Write-Log "back: health $($h.Note)"; return 0 }
    Write-Log "error: health still fails $WaitSec s after the restart: $($h.Note)"
    1
}

function Invoke-Watchdog {
    $health = Get-Health
    $gpu = $null
    $busy = $null
    if ($DryRun -or -not $health.Ok) { $gpu = Get-Gpu }
    if ($DryRun -or (-not $health.Ok -and -not $gpu.Ok)) { $busy = Get-Busy }
    $keep = Get-KeepaliveState
    $facts = "health $($health.Note)"
    if ($gpu) { $facts += " | gpu $($gpu.Note)" }
    if ($busy) { $facts += " | $($busy.Note)" }
    if ($DryRun -or -not $health.Ok) { $facts += " | keep-alive '$KeepaliveTask': $(if ($keep) { $keep } else { 'not found' })" }
    Write-Log $facts

    if ($health.Ok) { Write-Log 'nothing to do'; return 0 }
    if ($gpu.Ok) {
        if ($keep -and $keep -notin 'Running', 'Disabled') {
            # WSL was not held (the check above has just booted it): bring the holder back, no restart needed.
            if ($DryRun) { Write-Log "would start '$KeepaliveTask'"; return 0 }
            try { Start-ScheduledTask -TaskName $KeepaliveTask; Write-Log "started '$KeepaliveTask'"; return 0 }
            catch { Write-Log "error: cannot start '$KeepaliveTask': $(Get-FirstLine $_.Exception.Message)"; return 1 }
        }
        Write-Log 'server down but the GPU works in WSL: not the driver problem, WSL is left alone'
        return 0
    }
    if (-not $keep -or $keep -eq 'Disabled') {
        Write-Log "error: no enabled scheduled task '$KeepaliveTask' to bring WSL back after a shutdown, so no restart (see README.md)"
        return 1
    }
    $last = Get-LastRestart
    if ($last -and ([datetime]::UtcNow - $last).TotalMinutes -lt $CooldownMinutes) {
        Write-Log ('skip: last restart {0:yyyy-MM-dd HH:mm:ss} UTC, less than {1} min ago' -f $last, $CooldownMinutes)
        return 0
    }
    if ($busy.Busy) { Write-Log 'skip: a job is being transcribed'; return 0 }
    if ($DryRun) { Write-Log "would restart WSL: stop '$KeepaliveTask', wsl --shutdown, start '$KeepaliveTask', wait for health"; return 0 }
    Restart-Wsl
}

try {
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 1MB) { Move-Item -Force $Log "$Log.1" }
    $code = Invoke-Watchdog | Select-Object -Last 1
} catch {
    Write-Log "error: $($_.Exception.Message)"
    $code = 1
}
exit $code
