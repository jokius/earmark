# Installs earmark-watchdog.ps1 (next to this file) to %LOCALAPPDATA%\earmark-watchdog and registers the Task Scheduler
# task "earmark watchdog" for the current user: at logon and every 5 minutes while that user is logged on.
# -Unregister removes the task. See README.md next to it.
# Run it in a normal PowerShell as the Windows user who owns the WSL distro (WSL distros belong to one user).
# Windows PowerShell 5.1 and PowerShell 7. ASCII only: 5.1 reads a .ps1 without BOM in the ANSI code page.
[CmdletBinding()]
param(
    [string]$Distro = 'Ubuntu-24.04',
    [string]$KeepaliveTask = 'WSL keepalive',
    [int]$Port = 8178,
    [switch]$Unregister
)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'  # wsl.exe -l in UTF-8 instead of UTF-16
$TaskName = 'earmark watchdog'
$Dir = Join-Path $env:LOCALAPPDATA 'earmark-watchdog'

if ($Unregister) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Removed the task '$TaskName'. Its script, log and state stay in $Dir; delete the folder to remove them."
    } else {
        Write-Host "No task '$TaskName'."
    }
    return
}

$distros = @(& wsl.exe -l -q | ForEach-Object { $_ -replace '[\s\x00\uFEFF]', '' })
if ($distros -notcontains $Distro) {
    throw "WSL distro '$Distro' is not registered for $env:USERNAME (wsl -l -q: $($distros -join ', ')). Run this as the user who owns it, or pass -Distro."
}
if (-not (Get-ScheduledTask -TaskName $KeepaliveTask -ErrorAction SilentlyContinue)) {
    throw ("No scheduled task '$KeepaliveTask': the watchdog brings WSL back through it after wsl --shutdown. Create it " +
        "(it also keeps WSL running after logon), then run this again:`n" +
        "  Register-ScheduledTask -TaskName '$KeepaliveTask' -Trigger (New-ScheduledTaskTrigger -AtLogOn -User `$env:USERNAME) " +
        "-Action (New-ScheduledTaskAction -Execute conhost.exe -Argument '--headless wsl.exe -d $Distro --exec /bin/sleep infinity') " +
        "-Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries)")
}
# The watchdog runs as this user and starts the keep-alive task after a shutdown: check this user may do that now
# (it does nothing while the task runs, and brings WSL up if it does not).
Start-ScheduledTask -TaskName $KeepaliveTask

New-Item -ItemType Directory -Force -Path $Dir | Out-Null
$watchdog = Join-Path $Dir 'earmark-watchdog.ps1'
Copy-Item -Force (Join-Path $PSScriptRoot 'earmark-watchdog.ps1') $watchdog
Unblock-File $watchdog  # a downloaded copy carries the internet zone mark

$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
# conhost --headless, as in the keep-alive task: no console window pops up every 5 minutes.
$action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument (
    '--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Distro "{1}" -KeepaliveTask "{2}" -Port {3}' -f
    $watchdog, $Distro, $KeepaliveTask, $Port)
$triggers = @(
    (New-ScheduledTaskTrigger -AtLogOn -User $user),
    (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5))
)
# Interactive (only while the user is logged on), not elevated: WSL from the Store does not start in session 0, where
# "run whether user is logged on or not" puts a task (microsoft/WSL#9231), and the keep-alive task it restarts runs
# only after logon anyway. At boot nothing runs until that user logs on, like the keep-alive.
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
    -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force `
    -Description 'Restarts WSL when the earmark whisper server and the GPU in WSL both fail (NVIDIA driver update).' | Out-Null

Write-Host "Registered '$TaskName' for ${user}: at logon and every 5 minutes, distro $Distro, port $Port, keep-alive '$KeepaliveTask'."
Write-Host "Script: $watchdog"
Write-Host "Log:    $(Join-Path $Dir 'watchdog.log')"
Write-Host "Check without changing anything: powershell -ExecutionPolicy Bypass -File `"$watchdog`" -DryRun"
