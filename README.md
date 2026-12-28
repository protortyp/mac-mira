# MacMira

Cast a macOS desktop, virtual second display, or single window with audio to DLNA and Miracast TVs over Wi-Fi. Native Swift, zero external dependencies.

Built for TVs without AirPlay (such as LG webOS and hotel TVs).

## Install

Requires macOS 14.2+ and Xcode Command Line Tools (`swift`).

```sh
git clone https://github.com/protortyp/mac-mira.git
cd mac-mira
./scripts/build_app.sh --install
open /Applications/MacMira.app
```

Grant **Local Network**, **Screen Recording**, and **System Audio Recording Only** permissions when macOS prompts.

## What it does

- **Discovery**: finds DLNA `MediaRenderer` TVs (multicast SSDP plus local `/22` unicast fallback when Wi-Fi blocks multicast) and `_display._tcp.local.` Miracast sinks. Filter by name, IP, or MAC, or type any TV IP directly.
- **Extended TV desktop**: creates a 1080p/720p virtual monitor (`CGVirtualDisplay`) so you can drag a browser onto the TV while keeping your MacBook screen free. Opens a 60 fps local preview window (`Option+click` jumps the cursor, `Esc` returns it) and tears down the virtual display when you stop sharing.
- **TV-only audio**: uses Core Audio Process Taps (`CATapDescription.muteBehavior = .mutedWhenTapped`) to mute apps shown on the TV on your Mac speakers while streaming their 48 kHz AAC audio to the TV. No BlackHole or virtual audio drivers.
- **Hardware pipeline**: `ScreenCaptureKit` -> `VideoToolbox` H.264 + `AudioToolbox` AAC-LC -> MPEG-2 TS muxer with static-screen keepalive -> HTTP `video/mp2t` (DLNA) or RTP/UDP (MS-MICE).

## CLI

```sh
swift test
swift run macmira-cli --list
swift run macmira-cli --test-dlna <tv-ip>
```

## Limits

- **No Wi-Fi Direct (P2P)**: macOS does not expose Wi-Fi Direct APIs to apps. Both devices must be on the same Wi-Fi/LAN. TVs that accept only Wi-Fi Direct Miracast without DLNA or MS-MICE cannot connect.
- **DLNA buffering latency**: Smart TV DLNA players typically buffer 2-4 seconds. Use the local 0 ms preview window to aim clicks, or switch to **Window** mode for video playback.
- **Per-app audio muting**: Core Audio mutes by application process tree (for example, all Brave windows), not per browser tab.

[MIT License](LICENSE)
