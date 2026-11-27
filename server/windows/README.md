# Watchdog for the server in WSL2 on Windows

When Windows installs a new NVIDIA driver, a WSL that is already running keeps the old driver's
libraries in `/usr/lib/wsl/lib`. CUDA then fails (`CUDA driver version is insufficient for CUDA
runtime version`), `nvidia-smi` in WSL fails (`Failed to initialize NVML`), and the server
crash-loops in systemd. Only `wsl --shutdown` fixes it, and recordings wait in the meantime.
[`earmark-watchdog.ps1`](earmark-watchdog.ps1) runs every 5 minutes from Task Scheduler and
restarts WSL only when all of these hold:

- `/v2/health` on port 8178 does not answer, or answers without a GPU;
- `nvidia-smi -L` in WSL fails or does not answer within 60 seconds;
- no job is being transcribed: no server process has lived 60 seconds, or no job's `job.json` says
  `running`. A server that died mid-job leaves `running` behind, and that does not count;
- the last restart was at least 30 minutes ago (`last-restart.txt`).

WSL comes back the way it is kept running in the first place: through the **keep-alive scheduled
task** that starts at logon and runs `conhost.exe --headless wsl.exe -d <distro> --exec /bin/sleep
infinity`. With nothing attached, WSL stops a distro about 15 seconds after its last `wsl.exe`
session ends, even with systemd services running, so the server needs such a task anyway. The
watchdog stops that task, runs `wsl --shutdown` and starts the task again. systemd then brings back
sshd and the lingering user units, the server among them. Then it waits up to 3 minutes for
`/v2/health`. Without an enabled keep-alive task it logs an error and never shuts WSL down; if the
task is missing, the registration script prints the command that creates it. The default name is
`WSL keepalive`; `-KeepaliveTask` changes it. Server down while the GPU works in WSL is a different
problem, and WSL is left alone. The one exception: if the keep-alive task is not running, the
watchdog starts it.

The task runs only while the distro's owner is logged on to Windows, like the keep-alive task. A
task set to "run whether user is logged on or not" runs in session 0, where WSL from the Store does
not start ([microsoft/WSL#9231](https://github.com/microsoft/WSL/issues/9231)). After a reboot
neither task runs until that user logs on. For a box that must come back on its own, turn on
automatic logon and lock the screen at logon.

## Install

**These scripts have not run in PowerShell yet.** They were checked only by reading them, and only
the shell part of the busy check ran against a live server. So start with one run by hand with
`-DryRun` and read the log. Register the task, which runs without `-DryRun`, only after that log
looks right.

Copy this folder to the Windows PC. As the Windows user who owns the WSL distro, in a normal (not
elevated) PowerShell, run from that folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\earmark-watchdog.ps1 -DryRun   # every check, nothing changed
Get-Content "$env:LOCALAPPDATA\earmark-watchdog\watchdog.log" -Tail 20
```

On a healthy server the log has one line with `health ok, gpu <GPU>`, `gpu ok, GPU 0: ...`,
`job.json running: none` and `keep-alive 'WSL keepalive': Running`, then `nothing to do`. If that
looks right, register the task:

```powershell
powershell -ExecutionPolicy Bypass -File .\register-earmark-watchdog.ps1   # -Distro Ubuntu-24.04 -KeepaliveTask 'WSL keepalive' -Port 8178
```

It checks that the distro and the keep-alive task exist and that this user can start the task. It
copies the watchdog to `%LOCALAPPDATA%\earmark-watchdog\` and registers the task `earmark watchdog`,
which runs at logon and every 5 minutes. Running it again replaces the task. The log and the state
file live in the same folder. The log moves to `watchdog.log.1` past 1 MB.

## Check

```powershell
$w = "$env:LOCALAPPDATA\earmark-watchdog"
powershell -ExecutionPolicy Bypass -File "$w\earmark-watchdog.ps1" -DryRun   # every check, nothing changed
Get-Content "$w\watchdog.log" -Tail 20
Start-ScheduledTask -TaskName 'earmark watchdog'                          # one real run, as scheduled
Get-ScheduledTaskInfo -TaskName 'earmark watchdog'                        # LastRunTime; its outcome is in the log
```

`-DryRun` always runs both WSL checks. With a healthy server, the log line shows `health ok, gpu
<GPU>`, `gpu ok, GPU 0: ...` and `job.json running: none`. It writes what it would do, prefixed with
`[dry-run]`. A real run on a healthy server only checks `/v2/health` and logs `nothing to do`. The
watchdog never reads the server's token: `/v2/health` answers without it, and the proof in the
answer is not checked.

On a Mac or Linux with PowerShell 7 and python3, `pwsh server/windows/test-watchdog.ps1` runs the
decision logic against a fake `wsl.exe` and a fake `/v2/health`.

## Remove

```powershell
powershell -ExecutionPolicy Bypass -File .\register-earmark-watchdog.ps1 -Unregister
Remove-Item -Recurse "$env:LOCALAPPDATA\earmark-watchdog"   # the script, log and state, if you want them gone
```

The keep-alive task is not touched.
