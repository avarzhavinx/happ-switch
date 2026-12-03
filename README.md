# Happ Switch

A Windows VPN kill-switch and leak-protection controller for the Happ client.

Happ Switch sits beside the Happ VPN client and enforces a strict, verifiable
default-deny policy while a tunnel is active. When the VPN drops, ordinary
internet access is blocked instead of leaking; when protection is turned off,
the original firewall and DNS state is restored.

The UI is in Russian (this was built as a personal tool). The README below is in
English.

## Features

- **Firewall default-deny with scoped allow rules.** All three Windows Firewall
  profiles are switched to *Block* outbound while protection is on. Outbound
  access is re-added only as narrow rules: the active VPN transport endpoints
  (Xray/sing-box), local DHCP renewal, an optional encrypted bootstrap resolver,
  and traffic bound to the `happ-tun` adapter.
- **DNS leak protection.** Detects DNS redirection (plain DNS, DNS-over-TLS,
  Tailscale MagicDNS, and third-party NRPT policies), blocks ports 53 and 853 on
  exception interfaces, and verifies the tunnel's DNS servers answer fresh
  wire-format queries.
- **Policy verification.** After every change, the *effective* firewall rules are
  compared against the expected rule set, with IPv4/IPv6 positive controls and a
  controlled-outage test that confirms no TCP or plain-DNS traffic escapes while
  the tunnel is down.
- **Safe rollback.** The existing firewall policy is exported before the first
  mutation. A journaled session plus an independent watchdog process roll back an
  interrupted setup, and an emergency-off launcher restores the original state.
- **LAN and Tailscale exceptions.** Optional, tightly scoped exceptions allow
  directly connected LAN hosts (with mDNS/SSDP) and Tailscale service transport
  plus tailnet peers, while still blocking DNS leaks on those interfaces.
- **BitTorrent client binding.** Optionally binds a local qBittorrent instance to
  the tunnel adapter (fail-closed when the adapter is absent) and can scrub its
  leftover metadata (.torrent/.fastresume files, path history, Recent shortcuts
  and jump lists).

## Architecture

The project is split into two cooperating halves that communicate through JSON
files under a `data/` folder.

- **C# / WinForms front end** (`source/`) — the tray application, the operation
  state machine, and the metadata-cleanup logic:
  - `HappSwitch.cs` — main window, status rendering, operation orchestration
  - `OperationState.cs` — conservative lifecycle model (enable/disable/emergency)
  - `TorrentCleanup.cs` / `TorrentRecent.cs` — qBittorrent metadata cleanup
- **PowerShell backend** (`scripts/`) — the actual system operations:
  - `Controller.ps1` — top-level operation coordinator (status/on/off/emergency)
  - `Enable-VPN-Guard.ps1` — firewall/DNS/outage verification during "On"
  - `Guard.Common.ps1` — firewall rule generation, DNS checks, rollback, probes
  - `Torrent.Common.ps1` — qBittorrent discovery and configuration
  - `Emergency-Off.ps1` / `Rollback-Watchdog.ps1` — emergency and watchdog recovery

The UI invokes PowerShell with an elevated process, a per-operation id, the
expected Windows SID, and a deadline; the backend writes a signed result file that
the UI reads back. This keeps the destructive steps (firewall changes) auditable
and recoverable.

## Tech stack

- C# / .NET Framework 4.x (WinForms), compiled with `csc.exe`, no external NuGet
  dependencies
- PowerShell 5.1
- Windows Firewall (`NetSecurity` cmdlets and `netsh advfirewall`), network
  adapters, and Windows services

## How to run

1. Build the executable:

   ```
   powershell -NoProfile -ExecutionPolicy Bypass -File source\Build.ps1 -OutputFile out\HappSwitch.exe
   ```

2. Connect the Happ client in TUN mode and start `Happ Switch.exe`. Approve the
   UAC prompt under the same Windows account. Click "Включить" (On) and wait for
   the outage test to finish; "Проверить" (Check) re-runs verification.

The application must run from a folder that also contains the `scripts/` and
`data/` directories (the emergency-off launcher uses the same layout).

## Configuration

Copy `config.example.json` to `config.json` in the project root and edit it. The
only required setting is the download location the BitTorrent client should use:

```json
{
  "QBitSavePath": "D:\\Media\\Shows"
}
```

`config.json` is git-ignored; the application falls back to
`config.example.json` (or a built-in default) when it is absent.

## How to test

```
powershell -NoProfile -ExecutionPolicy Bypass -File source\Test.ps1
```

The test suite is read-only: it runs pure state-machine checks and mocked
Windows-inventory scenarios and never touches the firewall, VPN, registry, or
network. A dry-run of the qBittorrent configuration is available too:

```
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Configure-Torrent.ps1 -DryRun
```

## Notes

This is a personal home project that controls network security for the author's
own machine and plays the author's own local media library. It is not a
distribution tool and ships with no subscription links, keys, or copyrighted
media.
