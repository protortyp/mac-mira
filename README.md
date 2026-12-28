# MacMira

Native macOS wireless screen & audio casting app for TVs without AirPlay. Supports **DLNA MediaRenderers** (live HTTP MPEG-TS over Wi-Fi) and **Miracast over Infrastructure (MS-MICE)**, plus a built-in **Extended Virtual Desktop (`CGVirtualDisplay`)** so you can drag windows onto your TV while keeping your MacBook desktop free.

## Features

- **Automatic discovery**: finds DLNA MediaRenderers (multicast + local subnet unicast SSDP, even on hotel Wi-Fi that blocks multicast) and `_display._tcp.local.` Miracast sinks.
- **Extended TV Desktop**: creates a 1080p/720p virtual second monitor (`MacMira TV`) positioned right of your main display, or lets you share your Built-in Desktop, any external monitor, or a single application window — with live switching mid-stream.
- **Hardware pipeline**: `ScreenCaptureKit` display & system audio capture → `VideoToolbox` real-time H.264 + `AudioToolbox` AAC-LC 48 kHz → MPEG-2 TS muxer with static-screen keepalive → HTTP streaming (DLNA) or RTP/UDP (MS-MICE). Zero external dependencies.

## Requirements

- macOS 14 or newer
- Swift 6 / Xcode Command Line Tools
- Screen Recording and Local Network permissions

## Build and install

```bash
swift test
./scripts/build_app.sh --install
open /Applications/MacMira.app
```

CLI tools:

```bash
swift run macmira-cli --list
swift run macmira-cli --test-dlna <tv-ip>
```
