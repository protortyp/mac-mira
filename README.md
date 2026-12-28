# MacMira

Native macOS Miracast over Infrastructure (MS-MICE) sender. Shares a Mac display over existing Wi-Fi to Miracast-capable TVs that advertise `_display._tcp.local.` (including LG webOS, Samsung, Windows Wireless Display, and hospitality TVs).

## Requirements

- macOS 14 or newer
- Swift 6 / Xcode Command Line Tools
- Screen Recording and Local Network permissions

macOS does not expose Wi-Fi Direct (P2P) APIs to apps, so MacMira uses **MS-MICE** (TCP 7250 signaling + RTSP 7236 WFD negotiation + MPEG-TS over RTP/UDP) over the shared Wi-Fi network.

## Build and run

```bash
swift test
./scripts/build_app.sh
open dist/MacMira.app
```

CLI discovery:

```bash
swift run macmira-cli --list
```
