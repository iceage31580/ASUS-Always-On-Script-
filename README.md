# VivoBook Remote Availability

A PowerShell toolkit for keeping an ASUS VivoBook reachable for unattended Remote Desktop over Tailscale and diagnosing unexpected sleep, hibernation and session disconnections.

## Why I built it

I was using an ASUS VivoBook M1603QA as a remote workstation. It intermittently became unreachable even after disabling automatic sleep and setting the lid action to Do nothing on AC power. Windows Kernel-Power Event ID 187 identified AsusOptimization.exe as the caller of a power-state change (SystemAction 3, hibernation). Event 42 immediately followed with Application API as the reason.

The toolkit documents that troubleshooting workflow and provides a reversible configuration. Disabling the identified service is a targeted workaround to test, not a proven universal fix; long-term stability remains to be verified.

## Features

Everything is contained in one PowerShell script; no companion script is required. Heartbeat, audit, configuration and restore are separate modes.

- Audit supported sleep states, AC/battery policies, active power requests, network adapters, and service status.
- Read RDP session events and Kernel-Power events, including the executable recorded in Event ID 187.
- Prevent AC idle sleep and hibernation; set AC lid-close action to Do nothing; allow the display to turn off after 10 minutes by default.
- Leave battery settings unchanged to conserve battery power.
- Optionally enable Tailscale unattended mode and install Microsoft PowerToys.
- Optionally stop and disable ASUS Optimization, with explicit confirmation.
- Verify the applied AC power values; keep a local rollback snapshot.
- Optional Windows heartbeat: record uptime, last heartbeat gap, battery status, service state and RDP listener every minute.
- No embedded IP addresses, MAC addresses, credentials, firewall changes, automatic restart, or public exposure of RDP.

## Prerequisites

- Windows 11 on an ASUS laptop (developed from troubleshooting a VivoBook M1603QA).
- Elevated Windows PowerShell 5.1 or PowerShell 7.
- English powercfg output for configuration/rollback capture.
- Tailscale already installed and authenticated if using its optional flag.
- WinGet if using the PowerToys installation flag.
- A safe, ventilated stationary setup and preferably physical access when testing changes.

Remote Desktop hosting must already be supported and enabled on the computer. The script does not activate RDP, open firewall ports, or bypass authentication.

## Usage

Open PowerShell as administrator, change to the project directory, and run:

### 1. Audit only (default; no system changes)

    .\VivoBook-RemoteAvailability.ps1 -Mode Audit

To review a different time range (1–168 hours):

    .\VivoBook-RemoteAvailability.ps1 -Mode Audit -Hours 48

### 2. Apply AC power settings

    .\VivoBook-RemoteAvailability.ps1 -Mode Configure

This updates only the current power plan and leaves battery settings unchanged. Set -DisplayOffMinutes to adjust the display timeout (0 = never).

### 3. Apply the full diagnosed configuration

    .\VivoBook-RemoteAvailability.ps1 -Mode Configure -EnableTailscaleUnattended -InstallPowerToys -DisableAsusOptimization

The ASUS flag stops and disables the service only after the operator types DISABLE. Use that flag only if the audit establishes that ASUS Optimization is responsible and a supported MyASUS setting cannot resolve it. The service may support hotkeys, charging limits or performance-management functions; do not disable thermal protection drivers. Avoid operating in a bag or with blocked ventilation.

To install or update PowerToys independently, use:

    winget install --id Microsoft.PowerToys --exact --source winget

In PowerToys, enable Awake and select Keep awake indefinitely. Leave Keep screen on off. Awake is not a substitute for permanent AC power settings, particularly when Windows is locked or signed out.

### 4. Verify

    powercfg /requests
    powercfg /qh SCHEME_CURRENT SUB_SLEEP
    powercfg /qh SCHEME_CURRENT SUB_BUTTONS
    Get-Service ASUSOptimization,Tailscale,TermService

From another authorized device on your tailnet:

    Test-NetConnection <VIVOBOOK_TAILSCALE_IP> -Port 3389

Disconnect from RDP without signing out, wait, then test again. Compare the results against the Windows event logs. Do not reboot or deliberately sleep a remotely accessible computer without a physical recovery option.

### 5. Roll back recorded settings

    .\VivoBook-RemoteAvailability.ps1 -Mode Restore

The configuration saves a snapshot under ProgramData\VivoBookRemoteAvailability\rollback.json before applying changes. Restore returns the saved AC power settings and ASUS service configuration, including its original running state where possible. It does not automatically reverse Tailscale or uninstall PowerToys. A snapshot reflects the machine's state at the time of running the script, not necessarily factory defaults. If configuration fails partway through, the snapshot is kept; restore it before applying another configuration.

To manually reverse Tailscale unattended mode (only if desired and safe for remote access):

    tailscale set --unattended=false

To restore ASUS Optimization manually if it originally started automatically:

    sc.exe config ASUSOptimization start= auto
    sc.exe start ASUSOptimization

## Windows heartbeat (optional background task)

Install the integrated heartbeat on an already configured VivoBook without changing its power settings again:

    .\VivoBook-RemoteAvailability.ps1 -Mode Heartbeat -HeartbeatAction Install

The installer copies this same self-contained script to a protected Program Files directory and registers a Task Scheduler job running as LOCAL SYSTEM. It requests an initial record, runs at boot, and repeats every minute indefinitely. It runs without a signed-in user and permits battery operation, but does not wake the computer. Scheduled execution is best effort; a gap greater than 90 seconds flags a missed or delayed sample, not proof of sleep.

Check status:

    .\VivoBook-RemoteAvailability.ps1 -Mode Heartbeat -HeartbeatAction Status

View today's UTC CSV in real time from PowerShell:

    $log = Join-Path $env:ProgramFiles ("VivoBookRemoteAvailability\heartbeat-" + [DateTime]::UtcNow.ToString('yyyy-MM-dd') + ".csv")
    Get-Content -LiteralPath $log -Tail 10 -Wait

Each CSV records UTC time, gap in seconds, boot time, uptime, battery status, Tailscale/Remote Desktop/ASUS Optimization service status and whether a local TCP 3389 listener exists. It does not prove remote RDP or VPN reachability. Logs rotate daily and are retained for approximately 14 days. Standard users can read the logs but cannot modify the installed task script.

Remove the background task (logs retained):

    .\VivoBook-RemoteAvailability.ps1 -Mode Heartbeat -HeartbeatAction Uninstall

Main script Restore does not unregister the independent heartbeat; uninstall it separately when desired. The heartbeat cannot keep a sleeping or powered-off computer awake and is not an alternative to the external watchdog or AC power policy.

## Diagnostic event reference

| Provider / event ID | Purpose |
| --- | --- |
| Kernel-Power 42 | Entering sleep (check the reason) |
| Kernel-Power 107 | Resume from sleep |
| Kernel-Power 187 | Explicit power-state API request; inspect ApiCallerName |
| Kernel-Power 506 / 507 | Modern Standby entry / exit |
| Kernel-Power 566 | Session or power policy transition |
| RDP LocalSessionManager 21 / 23 | Session logon / logoff |
| RDP LocalSessionManager 24 / 25 | Session disconnect / reconnect |
| RDP LocalSessionManager 39 / 40 | Additional disconnection context |

Event 187 identifies the caller of an attempted power change, not necessarily the ultimate hardware or policy trigger. A standby event does not by itself prove that the network was unreachable. Correlate timestamps with independent connectivity tests.

## Limitations

This is a Windows-side toolkit only. It cannot prevent loss of AC power, an OS crash, a network outage, manual shutdown, or every firmware-driven power transition. It does not implement remote wake, a Raspberry Pi watchdog, or automatic RDP reconnect. Actual Windows execution and long-term stability must be validated on the target machine. Audit output may contain private hostnames, account names, paths and addresses; redact it before sharing. Do not publish rollback.json.

## References

- [Microsoft powercfg commands](https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/powercfg-command-line-options)
- [Microsoft POWER_ACTION enumeration](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntpoapi/ne-ntpoapi-power_action)
- [Microsoft PowerToys Awake](https://learn.microsoft.com/en-us/windows/powertoys/awake)
- [Tailscale unattended mode](https://tailscale.com/docs/how-to/run-unattended)
- [MyASUS Device Settings](https://www.asus.com/us/support/faq/1045651/)
