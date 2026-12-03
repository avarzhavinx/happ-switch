# Happ Switch

Happ Switch is a Windows VPN kill switch for the Happ VPN client in TUN mode. It keeps app traffic on the VPN tunnel, blocks leaks if the tunnel drops, and supports binding a compatible app directly to the tunnel adapter. The interface is in Russian.

## Features

- **Fail-closed firewall guard.** While enabled, Windows Firewall blocks outbound traffic by default. Narrow exceptions allow the Happ tunnel and its active transport endpoints, with optional local-network and Tailscale access.
- **DNS leak checks.** Detects conflicting DNS policies, blocks ordinary DNS and DNS-over-TLS on exception interfaces, and checks that fresh DNS queries succeed through the tunnel.
- **Tunnel health and outage verification.** Checks the adapter, route, VPN processes, effective firewall policy, and IPv4/IPv6 connectivity. It confirms that TCP and plain DNS cannot escape during a controlled tunnel outage.
- **Safe recovery.** Saves the original firewall policy before changing it. A rollback watchdog, journaled operations, and an emergency-off action help recover an interrupted setup.
- **App binding.** Can bind qBittorrent to the Happ tunnel adapter and block that client on exception interfaces. This is the app-specific integration currently supported.

## Requirements

- 64-bit Windows with Windows PowerShell 5.1 and the Windows Firewall `NetSecurity` module.
- The .NET Framework 4.x C# compiler (`csc.exe`) to build the WinForms app.
- Happ installed, with a server selected and TUN mode enabled. Approve the UAC prompt with the same Windows account that runs Happ.

## Tech stack

- C# WinForms on .NET Framework 4.x, with no external NuGet dependencies.
- Windows PowerShell 5.1 backend.
- Windows Firewall, network adapter and route APIs, and JSON files for operation state and results.

## Quick start

From the repository root, build the app:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File source\Build.ps1
```

Connect to a server in Happ using TUN mode, then run `Happ Switch.exe`. Keep the `scripts\` folder beside the executable; the app creates and uses a `data\` folder there for its operation journal and recovery files. Click **Включить** (On) and wait for the checks to finish. Use **Проверить** (Check) to refresh the verified status, or **Выключить** (Off) to restore the saved firewall and DNS settings.

To choose a qBittorrent save directory, copy `config.example.json` to `config.json` and change `QBitSavePath`. The config file is optional and git-ignored.

## How it works

When protection starts, the controller records the current Windows account and operation ID, exports the existing firewall policy, and starts an independent rollback watchdog. It then applies a default-block outbound policy with scoped exceptions for the active VPN endpoints and tunnel adapter. The tunnel firewall rule is refreshed as the adapter settles or changes.

Before and after enabling the guard, Happ Switch checks for foreign DNS policies and tests fresh DNS answers through the tunnel. It polls for the TUN adapter, route, VPN processes, and working HTTPS; if the connection is still settling, it retries within a timeout. When a DNS setup fails before the outage test, it can try one alternate DNS configuration. It then simulates a tunnel outage and verifies that ordinary TCP and DNS remain blocked before reconnecting and checking the tunnel again.

The UI state machine displays **On** or **Off** after backend verification and keeps recovery actions available when the state is **Unknown**. The backend records the **Starting** and **Stopping** phases in its session journal. After a timeout, the app checks the operation ID and backend state before clearing pending recovery status.

When protection is turned off, the saved firewall policy and DNS settings are restored and checked. Keep the `data\` folder with the app so it can access the recovery journal and backup.

## Build and test

Build to a custom path if needed. Keep a copy of `scripts\` next to the executable if you run it from that directory.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File source\Build.ps1 -OutputFile out\HappSwitch.exe
```

Run the local checks:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File source\Test.ps1
```

The test script exercises the UI operation state machine and mocked Windows inventory; it does not change the live firewall, VPN, registry, or network. A dry run of the qBittorrent configuration is also available:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Configure-Torrent.ps1 -DryRun
```

## Built with AI assistance

AI coding agents wrote much of the code under the author's direction.

## License

[MIT](LICENSE)
