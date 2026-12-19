# RemoteOS

RemoteOS is a Windows remote-display and input-control system with an iPhone client.

## Features

- Live Windows screen preview over a local network.
- Mouse mode (move, left/right click) and touchpad mode.
- iPhone keyboard text input, including Enter and Backspace.
- Automatic reconnect when the Wi-Fi connection drops briefly.
- First-use device pairing with explicit approval on Windows and persistent trusted-device keys.
- Optional Wake-on-LAN packet sender for a configured PC.

## Architecture

- `ios/RemoteOS`: SwiftUI iPhone application.
- `windows/RemoteOS.Host`: headless .NET 8 host running in the logged-in user's session.
- `windows/install.ps1`: publishes the host, registers a hidden automatic logon task, and configures Windows Firewall.
- `windows/approve.ps1`: local confirmation command for first-time pairing.
- `build.sh`: builds only the iOS app and packages an unsigned IPA.
- `.github/workflows/windows-host.yml`: builds the Windows host on GitHub Actions and uploads it as an artifact.

## Install on Windows

Run PowerShell as Administrator from the repository folder:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\windows\install.ps1
```

The installer publishes the host, reserves its HTTP.sys URL, configures the firewall for Private networks, and starts it as a hidden task at user logon. The host has no visible GUI. The Windows user must be signed in and the desktop must be unlocked for screen capture and input.

On the first iPhone connection, a pairing request is stored locally on Windows. Approve it from a PowerShell window using:

```powershell
.\windows\approve.ps1
```

Review the code and type `YES` to approve. The device key is persisted across host restarts.

## Build iOS IPA

Requires macOS, Xcode, and the iOS SDK:

```bash
bash build.sh
```

Output: `build/RemoteOS.ipa`. The IPA is unsigned; sign it with your Apple development team before installing on a physical iPhone.

## Finding the PC on Wi-Fi

The app scans the iPhone's own Wi-Fi subnet (up to a /24 around the iPhone's address) for the host and lists every PC it finds. If "No RemoteOS PC found" appears:

- Make sure the host is running (it starts hidden at Windows logon) and the iPhone is on the same Wi-Fi as the PC, not on a guest/isolated network.
- Windows must classify the Wi-Fi as **Private**; the firewall rule is limited to Private networks. `install.ps1` warns if the network is Public.
- Allow **Local Network** access for RemoteOS in iOS Settings > Privacy & Security > Local Network.
- As a fallback, open "Enter IP manually" in the app and type the PC's IPv4 address (printed by `install.ps1`).

Each PC gets its own pairing key, so you can pair with several computers. Use Settings > "Forget pairing for this PC" to re-pair.

## Wake-on-LAN

Enable Wake-on-LAN in the PC firmware and network adapter settings, then enter the PC's MAC address in the iPhone app. Wake-on-LAN depends on hardware, firmware, and network support and may not work across routers.

## Security and limitations

The initial protocol uses plain HTTP/WebSocket on the local network. Pairing is required before control commands are accepted, but traffic is not encrypted. Do not expose port 8765 to the public internet; use only a trusted LAN until TLS and production-grade authentication are implemented. Wake-on-LAN also requires compatible PC and network settings.
