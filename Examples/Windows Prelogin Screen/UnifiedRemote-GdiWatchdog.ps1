# Unified Remote GDI watchdog (Windows, runs in the signed-in user's session).
#
# Why: the Unified Remote user-session process (RemoteServerWin.exe) leaks exactly one GDI object for every image
# the Screen remote serves (measured on Server 3.13.0.2501: 607 -> 708 -> 909 -> 1010 after 100, 200 and 100
# requests). Windows refuses new GDI objects at 10000 per process, and Screen then stays on "Loading screen...".
# What: every 30 seconds, restart that process
#   - when it reaches $GdiLimit (hard limit, may interrupt a Screen session for a few seconds);
#   - when it holds $IdleGdiLimit or more and the count has not moved for $IdleChecks checks: Screen is most likely
#     not in use, so the hard limit is rarely reached;
#   - when it is missing, duplicated, or has lost its link to the Windows service (port 9595) on two checks.
# Logon watch: for $LogonWatchSeconds after it starts (at logon), it checks every 10 s and relinks the agent on the
# first check without the link (agent older than 15 s). Why: when the owner types the password through Screen, the phone
# disconnects as the desktop appears and the service drops the agent link. The normal checks took 1.5 min to restore it.
# If the user quits the agent, the watchdog starts it again; to stop it, disable the scheduled task.
# Options: -CheckOnce runs one check; -ForceRestart (with -CheckOnce) restarts once, as a test.
param([switch]$CheckOnce, [switch]$ForceRestart, [int]$GdiLimit = 9000, [int]$IdleGdiLimit = 3000, [int]$IdleChecks = 10,
    [int]$LogonWatchSeconds = 180)
$ErrorActionPreference = 'Stop'
if ($ForceRestart -and -not $CheckOnce) { throw 'ForceRestart requires CheckOnce' }

$remotePath = 'C:\Program Files (x86)\Unified Remote 3\RemoteServerWin.exe'
$sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
$lastGdi = -1
$idleCount = 0
$logDirectory = Join-Path $env:LOCALAPPDATA 'Unified Remote'
$logPath = Join-Path $logDirectory 'GdiWatchdog.log'
$lastAttempt = [datetime]::MinValue
$missingAgentChecks = 0
if ($sessionId -eq 0) { throw 'This watchdog must run in a user session' }
if (-not (Test-Path -LiteralPath $remotePath -PathType Leaf)) { throw 'Unified Remote executable missing' }

# Prevent two copies of the watchdog from racing each other at logon.
$watchdogMutex = New-Object System.Threading.Mutex($false, 'Local\UnifiedRemoteGdiWatchdog')
try {
    if (-not $watchdogMutex.WaitOne(0, $false)) {
        exit 0
    }
}
catch [System.Threading.AbandonedMutexException] {
    # Ownership is granted when a previous owner crashed.
}
catch {
    exit 0
}

New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class UnifiedRemoteGuiResources {
    [DllImport("user32.dll")]
    public static extern uint GetGuiResources(IntPtr hProcess, uint uiFlags);
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();
}
'@

# Local time. Above 256 KB, the log keeps its last 500 lines.
function Write-Log {
    param([string]$text)
    Add-Content -LiteralPath $logPath -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $text)
    if ((Get-Item -LiteralPath $logPath).Length -gt 262144) {
        $tail = Get-Content -LiteralPath $logPath -Tail 500
        Set-Content -LiteralPath $logPath -Value $tail
    }
}

function Get-UserRemoteProcess {
    @(Get-Process -Name RemoteServerWin -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $sessionId })
}

function Restart-UserRemote {
    param([string]$reason)

    $script:lastAttempt = Get-Date
    $current = @(Get-UserRemoteProcess)
    Write-Log ("{0}; closing {1} user instance(s)" -f $reason, $current.Count)
    $script:lastGdi = -1
    $script:idleCount = 0

    foreach ($process in $current) {
        if (-not $process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction Stop
            if (-not $process.WaitForExit(10000)) { throw 'Old instance did not exit' }
        }
    }

    # Re-check for a concurrent startup before launching anything.
    if (@(Get-UserRemoteProcess).Count -gt 0) {
        throw 'An instance appeared concurrently; deferring restart'
    }
    $replacement = Start-Process -FilePath $remotePath -WorkingDirectory (Split-Path $remotePath) -WindowStyle Hidden -PassThru -ErrorAction Stop
    if ($replacement.WaitForExit(5000)) { throw 'Replacement exited during startup' }
    $running = @(Get-UserRemoteProcess)
    if ($running.Count -ne 1 -or $running[0].Id -ne $replacement.Id) { throw 'Replacement verification failed' }
    $gdi = [UnifiedRemoteGuiResources]::GetGuiResources($running[0].Handle, 0)
    if ($gdi -eq 0 -or $gdi -ge $gdiLimit) { throw 'Replacement GDI check failed' }
    Write-Log ("verified PID {0}; GDI={1}" -f $replacement.Id, $gdi)
}

Write-Log ("watchdog started (local time; hard limit {0}, idle limit {1} after {2} unchanged checks; logon watch {3} s)" -f $gdiLimit, $IdleGdiLimit, $IdleChecks, $LogonWatchSeconds)
# This watchdog is the only thing that starts the agent at logon. The Windows startup entry "Unified Remote V3" is
# removed: Windows ran it up to 89 s after logon, and two launchers gave "Another instance of Unified Remote is running".
$logonWatchUntil = if ($CheckOnce) { [datetime]::MinValue } else { (Get-Date).AddSeconds($LogonWatchSeconds) }
function Get-CheckInterval { if ((Get-Date) -lt $logonWatchUntil) { 10 } else { 30 } }
try {
do {
    try {
    # Do not recreate a desktop agent in a remote/disconnected session.
    # The SYSTEM service must serve the physical console at the sign-in screen.
    if ([UnifiedRemoteGuiResources]::WTSGetActiveConsoleSessionId() -ne $sessionId) {
        $missingAgentChecks = 0
        if (-not $CheckOnce) { Start-Sleep -Seconds (Get-CheckInterval) }
        continue
    }
    $processes = @(Get-UserRemoteProcess)

    if (((Get-Date) - $script:lastAttempt).TotalSeconds -lt $(if ((Get-Date) -lt $logonWatchUntil) { 20 } else { 120 })) {
        # Back off after any restart attempt, successful or failed (shorter during the logon watch: when the watchdog
        # itself started the agent at logon, a link lost right after must not wait two minutes).
    }
    elseif ($ForceRestart) {
        Restart-UserRemote -reason 'controlled restart test'
    }
    elseif ($processes.Count -eq 0) {
        Restart-UserRemote -reason 'user process absent'
    }
    elseif ($processes.Count -gt 1) {
        Restart-UserRemote -reason 'duplicate user instances detected'
    }
    elseif ($processes.Count -gt 0) {
        $service = Get-Service -Name RemoteServerWin -ErrorAction SilentlyContinue
        $logonWatch = (Get-Date) -lt $logonWatchUntil
        $minimumAge = if ($logonWatch) { 15 } else { 60 }
        $neededMisses = if ($logonWatch) { 1 } else { 2 }
        if ($service -and $service.Status -eq 'Running' -and ((Get-Date) - $processes[0].StartTime).TotalSeconds -ge $minimumAge) {
            $agentConnections = @(Get-NetTCPConnection -OwningProcess $processes[0].Id -State Established -ErrorAction SilentlyContinue |
                Where-Object { $_.RemotePort -eq 9595 -and $_.RemoteAddress -in @('::1', '127.0.0.1') })
            if ($agentConnections.Count -eq 0) { $missingAgentChecks++ }
            else { $missingAgentChecks = 0 }
            if ($missingAgentChecks -ge $neededMisses) {
                $missingAgentChecks = 0
                Restart-UserRemote -reason $(if ($logonWatch) { 'service agent connection missing (logon watch)' } else { 'service agent connection missing on two checks' })
                $processes = @()
            }
        }
        else { $missingAgentChecks = 0 }
        foreach ($process in $processes) {
            try {
                $gdiCount = [UnifiedRemoteGuiResources]::GetGuiResources($process.Handle, 0)
                if ($gdiCount -ge $gdiLimit) {
                    Restart-UserRemote -reason ("GDI={0} on PID {1}" -f $gdiCount, $process.Id)
                    break
                }
                # Quiet recycle: the count grows with every Screen image, so an unchanged count means Screen is most likely not in use.
                if ($gdiCount -ge $IdleGdiLimit -and $gdiCount -eq $script:lastGdi) { $script:idleCount++ }
                else { $script:idleCount = 0 }
                $script:lastGdi = $gdiCount
                if ($script:idleCount -ge $IdleChecks) {
                    Restart-UserRemote -reason ("idle recycle, GDI={0} on PID {1}" -f $gdiCount, $process.Id)
                    break
                }
            }
            catch {
                Write-Log ("monitor error: {0}" -f $_.Exception.Message)
            }
        }
    }

    }
    catch {
        Write-Log ("recovery failed: {0}" -f $_.Exception.Message)
        if ($CheckOnce) { throw }
    }
    if (-not $CheckOnce) { Start-Sleep -Seconds (Get-CheckInterval) }
} while (-not $CheckOnce)
}
finally { $watchdogMutex.ReleaseMutex(); $watchdogMutex.Dispose() }
