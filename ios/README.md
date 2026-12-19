# iOS client

Open `RemoteOS/RemoteOS.xcodeproj` in Xcode or run `./build.sh` from the repository root on macOS.

The app currently supports:
- Pairing with a Windows host after local Windows approval.
- Live screen preview.
- Mouse and touchpad movement, left/right click, and text input.
- Wake-on-LAN magic packet sending.

The initial protocol uses plain HTTP/WebSocket on the local network. Do not forward the host port to the internet. TLS and stronger production-grade transport security are still required for use outside a trusted LAN.
