#!/usr/bin/env pwsh
# Offline check of earmark-watchdog.ps1 on macOS or Linux (PowerShell 7 and python3): a fake wsl.exe (sh), a fake
# /v2/health (python3) and stub Task Scheduler cmdlets. Nothing touches WSL or a real server.
#   pwsh server/windows/test-watchdog.ps1
# ASCII only: Windows PowerShell 5.1 reads a .ps1 without BOM in the ANSI code page.
$ErrorActionPreference = 'Stop'
$watchdog = Join-Path $PSScriptRoot 'earmark-watchdog.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) "earmark-watchdog-test-$PID"
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$state = Join-Path $tmp 'state'
$log = Join-Path $state 'watchdog.log'
$calls = Join-Path $tmp 'calls.log'    # every fake wsl.exe argv, one argument per line, then --
$events = Join-Path $tmp 'events.log'  # shutdown / stop / start, in order
$mode = Join-Path $tmp 'health'        # ok: 200 with gpu; anything else: 500

# The fake checks that the sh -c script reached it as one argument that parses.
$fakeWsl = Join-Path $tmp 'wsl'
Set-Content -Path $fakeWsl -Value @'
#!/bin/sh
d=$(dirname "$0")
printf '%s\n' "$@" -- >> "$d/calls.log"
case "$*" in
--shutdown) echo shutdown >> "$d/events.log"; exit 0 ;;
*nvidia-smi*)
    case $(cat "$d/gpu") in
    ok) echo 'GPU 0: NVIDIA Fake (UUID: GPU-0)'; exit 0 ;;
    hang) sleep 30; exit 0 ;;
    *) echo 'Failed to initialize NVML: Generic operating system error'; exit 255 ;;
    esac ;;
*'/bin/sh -c '*)
    for last; do :; done
    sh -n -c "$last" || exit 2
    cat "$d/busy"; exit 0 ;;
esac
echo "unexpected: $*" >&2; exit 2
'@
chmod +x $fakeWsl

$portFile = Join-Path $tmp 'port'
$stub = Join-Path $tmp 'health.py'
Set-Content -Path $stub -Value @'
import http.server, re, sys
port_file, mode_file = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = open(mode_file).read().strip() == 'ok'
        if not re.fullmatch(r'/v2/health\?nonce=[0-9a-f]{64}', self.path):
            code, body = 400, b'{"error":"nonce must be 64 hex characters"}'
        elif ok:
            code, body = 200, b'{"commit":"x","gpu":"NVIDIA Fake","proof":"00"}'
        else:
            code, body = 500, b'{"error":"down"}'
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
s = http.server.HTTPServer(('127.0.0.1', 0), H)
open(port_file + '.tmp', 'w').write(str(s.server_port))
__import__('os').rename(port_file + '.tmp', port_file)
s.serve_forever()
'@
$server = Start-Process python3 -PassThru -ArgumentList @($stub, $portFile, $mode)
for ($i = 0; -not (Test-Path $portFile) -and $i -lt 100; $i++) { Start-Sleep -Milliseconds 100 }
$port = [int](Get-Content $portFile)
$closedPort = & { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p }

# Task Scheduler stubs: functions win over cmdlets, and the watchdog sees the caller's functions.
$global:keep = 'Running'      # state of the keep-alive task, $null = no such task
$global:healthAfterStart = 'ok'
function Get-ScheduledTask { [CmdletBinding()] param([string]$TaskName)
    if ($global:keep) { [pscustomobject]@{ TaskName = $TaskName; State = $global:keep } } }
function Stop-ScheduledTask { [CmdletBinding()] param([string]$TaskName)
    Add-Content $events "stop $TaskName"; $global:keep = 'Ready' }
function Start-ScheduledTask { [CmdletBinding()] param([string]$TaskName)
    Add-Content $events "start $TaskName"; $global:keep = 'Running'; Set-Content $mode $global:healthAfterStart }

$failures = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "ok   $Name" -ForegroundColor Green } else { Write-Host "FAIL $Name" -ForegroundColor Red; $script:failures++ }
}

function Run([string]$Health, [string]$Gpu, [string]$Busy = "server_up=0`n", [string]$Keep = 'Running',
             [string]$LastRestart, [switch]$DryRun, [int]$HealthPort = $port, [int]$WaitSec = 3, [int]$WslTimeoutSec = 10) {
    Remove-Item -Recurse -Force $state, $calls, $events -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $state | Out-Null
    Set-Content $mode $Health
    Set-Content (Join-Path $tmp 'gpu') $Gpu
    Set-Content (Join-Path $tmp 'busy') $Busy -NoNewline
    if ($LastRestart) { Set-Content (Join-Path $state 'last-restart.txt') $LastRestart }
    $global:keep = $(if ($Keep) { $Keep } else { $null })
    & $watchdog -StateDir $state -WslExe $fakeWsl -Port $HealthPort -WaitSec $WaitSec -WslTimeoutSec $WslTimeoutSec -DryRun:$DryRun *> $null
    [pscustomobject]@{
        Code = $LASTEXITCODE
        Log = $(if (Test-Path $log) { Get-Content $log -Raw } else { '' })
        Calls = $(if (Test-Path $calls) { Get-Content $calls -Raw } else { '' })
        Events = $(if (Test-Path $events) { (Get-Content $events) -join ',' } else { '' })
        Restarted = Test-Path (Join-Path $state 'last-restart.txt')
    }
}
$ago = { param($min) [datetime]::UtcNow.AddMinutes(-$min).ToString('o') }

try {
    $r = Run -Health ok -Gpu bad
    Check 'healthy: exit 0, nothing to do, WSL not touched' ($r.Code -eq 0 -and $r.Log -match 'nothing to do' -and $r.Calls -eq '' -and $r.Events -eq '')

    $r = Run -Health ok -Gpu ok -DryRun
    Check 'healthy, dry run: still runs both WSL checks, no shutdown' ($r.Code -eq 0 -and $r.Log -match '\[dry-run\]' -and
        $r.Log -match 'gpu ok, GPU 0: NVIDIA Fake' -and $r.Log -match 'job.json running: none' -and
        $r.Calls -match 'nvidia-smi' -and $r.Calls -match '/bin/sh' -and $r.Calls -notmatch '--shutdown' -and $r.Events -eq '')
    Check 'the busy script reaches sh -c as one argument' ($r.Calls -match "(?m)^-c\r?\ncd \|\| exit 3; .*exit 0\r?\n--")

    $r = Run -Health bad -Gpu ok
    Check 'server 500, GPU ok: no restart' ($r.Code -eq 0 -and $r.Log -match 'GPU works in WSL' -and $r.Events -eq '' -and -not $r.Restarted)

    $r = Run -Health bad -Gpu ok -Keep Ready -HealthPort $closedPort
    Check 'server not answering, GPU ok, keep-alive not running: starts it, no shutdown' ($r.Code -eq 0 -and
        $r.Events -eq 'start WSL keepalive' -and $r.Log -match "started 'WSL keepalive'" -and -not $r.Restarted)

    $r = Run -Health bad -Gpu ok -Keep Ready -DryRun
    Check 'same, dry run: only says so' ($r.Code -eq 0 -and $r.Events -eq '' -and $r.Log -match "would start 'WSL keepalive'")

    $r = Run -Health bad -Gpu bad -Busy "server_up=1`nrunning_job=earmark-server/jobs/rec-1/job.json`n"
    Check 'both fail, a job runs on a live server: no restart' ($r.Code -eq 0 -and $r.Log -match 'job.json running: rec-1' -and
        $r.Log -match 'skip: a job is being transcribed' -and $r.Events -eq '' -and -not $r.Restarted)

    $r = Run -Health bad -Gpu bad -Busy "server_up=0`nrunning_job=earmark-server/jobs/rec-1/job.json`n" -HealthPort $closedPort
    Check 'both fail, job.json running but no live server (the crash-loop case): restart' ($r.Code -eq 1 -and
        $r.Log -match 'stale' -and $r.Events -eq 'stop WSL keepalive,shutdown,start WSL keepalive' -and $r.Restarted)

    $r = Run -Health bad -Gpu bad
    Check 'both fail: stop keep-alive, shutdown, start keep-alive, health back' ($r.Code -eq 0 -and
        $r.Events -eq 'stop WSL keepalive,shutdown,start WSL keepalive' -and $r.Log -match 'back: health ok, gpu NVIDIA Fake' -and $r.Restarted)
    Check 'the restart time is saved as UTC' ([datetime]::Parse((Get-Content (Join-Path $state 'last-restart.txt') -Raw).Trim(),
        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).Kind -eq 'Utc')

    $r = Run -Health bad -Gpu bad -DryRun
    Check 'both fail, dry run: would restart, changes nothing' ($r.Code -eq 0 -and $r.Log -match 'would restart WSL' -and
        $r.Events -eq '' -and $r.Calls -notmatch '--shutdown' -and -not $r.Restarted)

    $r = Run -Health bad -Gpu bad -LastRestart (& $ago 10)
    Check 'both fail, restarted 10 min ago: skip' ($r.Code -eq 0 -and $r.Log -match 'less than 30 min ago' -and $r.Events -eq '')

    $r = Run -Health bad -Gpu bad -LastRestart (& $ago 40)
    Check 'both fail, restarted 40 min ago: restart' ($r.Code -eq 0 -and $r.Events -match 'shutdown')

    $r = Run -Health bad -Gpu bad -LastRestart 'garbage'
    Check 'unreadable restart time: warned and ignored' ($r.Code -eq 0 -and $r.Log -match 'cannot read' -and $r.Events -match 'shutdown')

    $r = Run -Health bad -Gpu bad -Keep $null
    Check 'both fail, no keep-alive task: error, no shutdown' ($r.Code -eq 1 -and $r.Log -match "no enabled scheduled task 'WSL keepalive'" -and $r.Events -eq '')

    $r = Run -Health bad -Gpu bad -Keep Disabled
    Check 'both fail, keep-alive task disabled: error, no shutdown' ($r.Code -eq 1 -and $r.Log -match 'no enabled scheduled task' -and $r.Events -eq '')

    $global:healthAfterStart = 'bad'
    $r = Run -Health bad -Gpu bad -WaitSec 2
    $global:healthAfterStart = 'ok'
    Check 'restart that does not bring health back: exit 1, logged' ($r.Code -eq 1 -and $r.Log -match 'health still fails 2 s after the restart')

    $r = Run -Health bad -Gpu bad -Busy "garbage`n"
    Check 'busy check unreadable: logged, restart still allowed (the server does not answer)' ($r.Code -eq 0 -and
        $r.Log -match 'check failed' -and $r.Events -match 'shutdown')

    $r = Run -Health bad -Gpu hang -WslTimeoutSec 2
    Check 'nvidia-smi hangs: counts as a GPU failure' ($r.Log -match 'gpu exit -1, no answer in 2 s' -and $r.Events -match 'shutdown')

    Remove-Item -Recurse -Force $state -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $state | Out-Null
    Set-Content $log ('x' * 1100KB)
    Set-Content $mode ok
    & $watchdog -StateDir $state -WslExe $fakeWsl -Port $port *> $null
    Check 'log over 1 MB rotates to watchdog.log.1' ((Test-Path "$log.1") -and (Get-Item $log).Length -lt 1KB)

    $ascii = @(Get-ChildItem $PSScriptRoot -Filter *.ps1 | Where-Object { [IO.File]::ReadAllBytes($_.FullName) -gt 127 } | ForEach-Object Name)
    Check "scripts are ASCII (Windows PowerShell 5.1): $($ascii -join ', ')" ($ascii.Count -eq 0)
} finally {
    Stop-Process -Id $server.Id -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($failures) { Write-Host "$failures failed"; exit 1 }
Write-Host 'all passed'
