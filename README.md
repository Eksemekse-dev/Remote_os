# RemoteOS

RemoteOS is a Windows remote-display and input-control system with an iPhone client.

## Features

- Live Windows screen preview over a local network.
- Mouse mode (move, click, scroll) and touchpad mode (relative pointer movement and gestures).
- iPhone keyboard text input.
- First-use device pairing with explicit approval on Windows and persistent trusted-device keys.
- Optional Wake-on-LAN packet sender for a configured PC.

## Architecture

- `ios/RemoteOS`: SwiftUI iPhone application.
- `windows/RemoteOS.Host`: headless .NET 8 host. It runs in the logged-in user's session so Windows desktop capture and input APIs can access the desktop.
- `windows/install.ps1`: publishes the host, creates an automatic logon scheduled task, and configures Windows Firewall.
- `build.sh`: builds only the iOS app and packages an unsigned IPA.

## Install on Windows

Run PowerShell as Administrator:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\windows\install.ps1
```

The installer publishes the host and registers it to start at every user logon without opening a GUI window. The host listens on TCP port 8765 by default.

On the first connection, the iPhone displays a pairing code. Approve the request in the host's local console window by entering the displayed code. The approved device remains trusted after restarts. Do not expose the host port to the public internet; use a trusted LAN or VPN.

## Build iOS IPA

Requires macOS, Xcode, and the iOS SDK:

```bash
./build.sh
```

Output: `build/RemoteOS.ipa`. The IPA is unsigned; sign it with your Apple development team before installing on a physical iPhone.

## Wake-on-LAN

Enable Wake-on-LAN in the PC firmware and network adapter settings, then enter the PC's MAC address in the iPhone app. Wake-on-LAN depends on hardware, firmware, and network support and may not work across routers.

## Security notes

Pairing is required before control commands are accepted. Use only on a trusted network. The initial LAN transport is not intended for direct internet exposure; a production deployment should add TLS with a trusted certificate and stronger account/device management.
