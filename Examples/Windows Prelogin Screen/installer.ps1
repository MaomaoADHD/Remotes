# Makes Unified Remote answer before anyone signs in to Windows, and keeps its Screen remote working.
# Run elevated, while the person who uses Unified Remote is signed in at the console:
#   powershell -ExecutionPolicy Bypass -File installer.ps1              install, or install again over itself
#   powershell -ExecutionPolicy Bypass -File installer.ps1 -Uninstall   back to the stock behaviour
#   powershell -ExecutionPolicy Bypass -File installer.ps1 -Status      read only
#
# A stock installation starts with the user's session, so nothing answers at the sign-in screen. This sets up:
# 1. The server's own Windows service (/registerService, SYSTEM, automatic). It answers from boot; the process in the
#    user's session becomes its agent.
# 2. A loopback relay [::1]:9595 -> 127.0.0.1:9595. The agent looks for the service on "localhost", which Windows
#    resolves to IPv6 first, while the service listens on IPv4 only. Without it: "Connection refused: [::1]:9595".
# 3. The watchdog, a task at logon. It is the only thing that starts the agent (the Windows startup entry is removed),
#    links it again when the service drops it, and restarts it before the 10,000 GDI object limit that freezes Screen.
param([switch]$Uninstall, [switch]$Status)
$ErrorActionPreference = 'Stop'
$exe = 'C:\Program Files (x86)\Unified Remote 3\RemoteServerWin.exe'
$service = 'RemoteServerWin'
$folder = Join-Path $env:ProgramFiles 'Unified Remote GDI Watchdog'   # only administrators can change the script there
$task = 'Unified Remote GDI Watchdog'
$files = 'UnifiedRemote-GdiWatchdog.ps1', 'UnifiedRemote-GdiWatchdog-launcher.vbs'
$entry = 'Unified Remote V3'
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$approved = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
$config = 'http://127.0.0.1:9510/system/config'

function Get-Agent { @(Get-Process RemoteServerWin -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -ne 0 }) }
function Stop-Agent { Get-Agent | ForEach-Object { Stop-Process -Id $_.Id -Force } }
function Stop-Watchdog {
    Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -like '*UnifiedRemote-GdiWatchdog.ps1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
}
function Test-Relay { [bool](netsh interface portproxy show v6tov4 | Select-String '^\s*::1\s+9595\s') }
function Test-Link {
    $ids = @(Get-Agent | ForEach-Object Id)
    [bool](Get-NetTCPConnection -RemotePort 9595 -State Established -ErrorAction SilentlyContinue | Where-Object { $_.OwningProcess -in $ids })
}
function Get-AutoStart {
    if ((New-Object Net.WebClient).DownloadString($config) -match '"auto-start"\s*:\s*(true|false)') { $Matches[1] } else { throw 'auto-start setting not found' }
}
# "auto-start" is the program's own setting. While it is on, every launch writes the Windows startup entry again.
function Set-AutoStart([string]$value) {
    for ($i = 0; $i -lt 40; $i++) { try { [void](Get-AutoStart); break } catch { Start-Sleep -Milliseconds 500 } }
    $web = New-Object Net.WebClient
    $web.Encoding = [Text.Encoding]::UTF8
    $json = $web.DownloadString($config) -replace '("auto-start"\s*:\s*)(true|false)', ('${1}' + $value)
    $web.Headers['Content-Type'] = 'application/json'
    [void]$web.UploadString($config, 'POST', $json)
    if ((Get-AutoStart) -ne $value) { throw 'the auto-start setting was refused' }
}
function Show-Status {
    $s = Get-Service $service -ErrorAction SilentlyContinue
    'service: ' + $(if ($s) { "$($s.Status) $($s.StartType)" } else { 'absent' })
    'relay: ' + (Test-Relay)
    'watchdog task: ' + [bool](Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue)
    'Windows startup entry: ' + [bool](Get-ItemProperty $run -Name $entry -ErrorAction SilentlyContinue)
    'auto-start setting: ' + $(try { Get-AutoStart } catch { 'unreadable' })
    'agents: ' + (Get-Agent).Count + ', linked to the service: ' + (Test-Link)
}

if ($Status) { Show-Status; exit 0 }
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'run this elevated' }
if ((Get-CimInstance Win32_ComputerSystem).UserName -ne $me.Name) { throw 'run this as the user signed in at the console' }
if (-not (Test-Path $exe)) { throw 'Unified Remote Server 3 not found' }

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    Stop-Watchdog
    if (Get-Service $service -ErrorAction SilentlyContinue) {
        Start-Service $service
        Set-AutoStart 'true'
        Stop-Service $service -Force
        & $exe /unregisterService | Out-Null
    }
    Stop-Agent
    if (Test-Relay) { netsh interface portproxy delete v6tov4 listenaddress=::1 listenport=9595 | Out-Null }
    Set-ItemProperty $run -Name $entry -Value ('"' + $exe + '"')
    if (Test-Path $folder) {
        $files | ForEach-Object { Remove-Item (Join-Path $folder $_) -ErrorAction SilentlyContinue }
        if (-not (Get-ChildItem $folder -Force)) { Remove-Item $folder }
    }
    'removed; Unified Remote starts with the session again at the next sign-in'
    exit 0
}

Stop-Watchdog
Stop-Agent                                                       # it holds the ports the service needs
if (-not (Get-Service $service -ErrorAction SilentlyContinue)) {
    & $exe /registerService /startup=automatic | Out-Null
    for ($i = 0; $i -lt 20 -and -not (Get-Service $service -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
}
sc.exe config $service depend= Tcpip/Dhcp | Out-Null
netsh interface portproxy add v6tov4 listenaddress=::1 listenport=9595 connectaddress=127.0.0.1 connectport=9595 | Out-Null
Set-Service iphlpsvc -StartupType Automatic
Start-Service iphlpsvc
Start-Service $service
Set-AutoStart 'false'
Restart-Service $service -Force                                  # saving a setting alone leaves port 9595 closed
Remove-ItemProperty $run, $approved -Name $entry -ErrorAction SilentlyContinue

New-Item -ItemType Directory -Path $folder -Force | Out-Null
$files | ForEach-Object { Copy-Item (Join-Path $PSScriptRoot $_) $folder -Force }
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $folder + '\UnifiedRemote-GdiWatchdog-launcher.vbs"')
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $me.Name
$principal = New-ScheduledTaskPrincipal -UserId $me.Name -LogonType Interactive
$settings = New-ScheduledTaskSettingsSet -Hidden -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Starts the Unified Remote agent, keeps it linked, and restarts it before the Windows GDI object limit.' -Force | Out-Null
Start-ScheduledTask -TaskName $task
for ($i = 0; $i -lt 60 -and -not (Test-Link); $i++) { Start-Sleep -Milliseconds 500 }
Show-Status
if (-not (Test-Link)) { throw 'the agent is not linked to the service' }
