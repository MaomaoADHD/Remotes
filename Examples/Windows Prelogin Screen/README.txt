SIGN IN TO WINDOWS WITH UNIFIED REMOTE - OPT-IN EXAMPLE

For a Windows PC with no keyboard nearby: after a restart, open Screen in the
app, see the Windows sign-in screen, type the password. Related to #197.
Checking out this repository changes nothing; each part has its own installer.
Developed with AI assistance. What was tested is in VALIDATION.txt.

WHAT IS MISSING IN A STOCK INSTALLATION

1. The server starts with the user's session, so nothing answers before sign-in.
2. Screen cannot show the sign-in screen: it stays on "Loading screen...".
3. Screen freezes after a while (#71): the server process of the session leaks
   one GDI object per image, and Windows allows 10,000 per process. At four
   images per second that is about 40 minutes of open Screen.

Part A (installer.ps1) solves 1 and works around 3. Part B (Setup.ps1) solves 2
and needs part A.

FILES

Part A - the server before sign-in, and the watchdog
  installer.ps1                            Install, -Uninstall, -Status.
  UnifiedRemote-GdiWatchdog.ps1            The watchdog.
  UnifiedRemote-GdiWatchdog-launcher.vbs   Runs it without a console window.
Part B - the image of the sign-in screen
  Setup.ps1                 Install and uninstall.
  Bridge.cs                 SYSTEM helper, no external libraries.
  Screen.remote.lua.in      The stock Screen script plus the helper's images.
  AdapterFiles.ps1          Backup, patching and exact restoration of Screen.
  Build.ps1, Test.ps1, Test-Adapter.lua   Build and tests; change nothing installed.

REQUIREMENTS

Windows x64, Unified Remote Server 3.13.0.2501, 64-bit Windows PowerShell 5.1,
.NET Framework v4 compiler (csc.exe, included in Windows). The user of Unified
Remote must be an administrator of the PC: installer.ps1 refuses to run from
another account.

BEFORE INSTALLING

With part A the server answers from boot, as SYSTEM, to anyone allowed to
connect. Set up its authentication and firewall scope first. Part B can also
show UAC prompts. Keep another way to reach the PC while you try this.

INSTALL

Elevated PowerShell, signed in at the console as the user of Unified Remote:

    .\installer.ps1
    .\installer.ps1 -Status
    .\Setup.ps1 -Action Install -EnableSecureDesktopCapture

Setup.ps1 only accepts the known stock Screen script
(SHA-256) and refuses an existing installation. Reopen Screen, lock and unlock,
then try a real restart.

UNINSTALL

    .\Setup.ps1 -Action Uninstall     restores the stock Screen script exactly
    .\installer.ps1 -Uninstall        the server starts with the session again

PART A - HOW IT WORKS

- The server's own Windows service (/registerService) answers from boot. The
  server process of the user's session becomes its agent; Screen on the desktop
  needs it.
- A loopback relay, [::1]:9595 to 127.0.0.1:9595: the agent looks for the
  service on "localhost", which Windows resolves to IPv6 first, while the
  service listens on IPv4 only.
- The watchdog runs in the user's session, from logon. One script, two jobs:
  * Keep the agent there. It starts the agent at logon and links it again when
    the service drops it, which happens when a phone connected before sign-in
    disconnects. It checks every 10 s for 3 minutes, then every 30 s.
  * Avoid the freeze. It restarts the agent at 9,000 GDI objects, or from 3,000
    when the count has not moved for 5 minutes, which normally means that Screen
    is not in use. A restart takes a few seconds.
    This works around the leak; the fix belongs in the server.
- IMPORTANT: Unified Remote's own automatic start must stay off. Otherwise it
  and the watchdog compete to start the agent, and you get two agents.
  installer.ps1 turns the "auto-start" setting off and removes the Windows
  startup entry. Do not turn it on again in the server settings: the program
  would write the entry again at its next launch. -Uninstall turns it back on.
- If you quit the server process of your session, the watchdog starts it again
  within 30 s. To stop it, disable the task "Unified Remote GDI Watchdog".

PART B - HOW IT WORKS

SYSTEM broker in session 0
  -> starts a worker in the console session with its own SYSTEM token
  -> the worker opens the input desktop and copies it with GDI
  -> one JPEG and one status file in a protected folder
  -> the Screen script shows that image on the sign-in screen

- It captures only while Screen asks for it, about four images per second.
  Otherwise it reports IDLE and removes the last image.
- On the desktop, Screen uses its stock capture. The helper's image is a
  fallback if that capture fails.
- It opens no network port, injects nothing into Winlogon, logs no keys and
  stores no credentials.
- The startup task is "Unified Remote Prelogin Bridge". Only SYSTEM,
  administrators and the chosen reader can read its files.

SECURITY AND REMAINING INTEGRATION WORK

- The helper crosses the normal desktop boundary, and it relies on Unified
  Remote's own authorization. This needs a security review.
- The image is a plain file protected by its permissions. After a crash the
  last one can remain.
- The image and its description are replaced one after the other; the Screen
  script checks age, size and format, not the image's digest.
- Primary display only, up to 16 million pixels (4K and 5K, not 8K). RDP, fast user switching, several GPUs and HDR were not
  tested.
