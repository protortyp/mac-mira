import Foundation
import MacMiraCore
import CoreGraphics

@main
struct MacMiraCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args.contains("--list") {
            await listSinks()
            return
        }
        if let idx = args.firstIndex(of: "--test-dlna"), idx + 1 < args.count {
            await testDLNA(ip: args[idx + 1])
            return
        }
        printUsage()
    }

    static func printUsage() {
        print("""
        Usage:
          macmira-cli --list               Discover DLNA MediaRenderers and Miracast displays
          macmira-cli --test-dlna <ip>     Stream native Swift MPEG-TS screen capture for 8s to verify DLNA TV
          macmira-cli --help               Show this help
        """)
    }

    static func listSinks() async {
        let discovery = SinkDiscovery()
        final class Box: @unchecked Sendable {
            var latest: [MiracastSink] = []
        }
        let box = Box()

        discovery.onUpdate = { sinks in
            box.latest = sinks
        }
        discovery.start()
        try? await Task.sleep(nanoseconds: 4_500_000_000)
        discovery.stop()

        let sinks = box.latest
        if sinks.isEmpty {
            print("No DLNA or Miracast displays found.")
            return
        }

        print("Found \(sinks.count) display(s):")
        for sink in sinks {
            let host = sink.cleanHostname ?? "-"
            let mac = sink.displayMAC ?? "-"
            let avail = sink.sessionAvailable ? "available" : "busy"
            print("  [\(sink.transport.label)] \(sink.cleanDisplayName) | \(sink.displayAddress) | \(host) | MAC \(mac) | \(avail)")
        }
    }

    static func testDLNA(ip: String) async {
        print("Probing DLNA MediaRenderer on \(ip)...")
        guard let renderer = await DLNADiscovery.probeRenderer(ipv4: ip),
              let controlURL = URL(string: renderer.avTransportControlURL) else {
            print("No DLNA MediaRenderer found at \(ip)")
            return
        }
        print("Found: \(renderer.friendlyName) (\(renderer.avTransportControlURL))")

        let mux = MPEGTSMuxer(includeAudio: true, audioIsAAC: true)
        let server = HTTPTSServer()
        let enc = ScreenEncoder()
        let client = DLNAClient(controlURL: controlURL)

        server.onLog = { print("  \($0)") }
        server.onClientConnected = { enc.forceNextKeyframe() }
        enc.onLog = { print("  \($0)") }
        enc.onEncodedFrame = { annexB, pts90k, isKeyframe in
            let pkts = mux.muxVideo(annexB: annexB, pts90k: pts90k, isKeyframe: isKeyframe)
            server.broadcastTSPackets(pkts, isKeyframe: isKeyframe)
        }
        enc.onEncodedAudio = { payload, pts90k in
            let pkts = mux.muxAudio(payload: payload, pts90k: pts90k)
            server.broadcastTSPackets(pkts, isKeyframe: false)
        }

        do {
            let port = try await server.start(preferredPort: 18768)
            try await enc.start(
                selection: .display(CGMainDisplayID()),
                width: 1280,
                height: 720,
                fps: 30,
                bitrateMbps: 6,
                useHighProfile: false,
                captureAudio: true,
                audioIsAAC: true
            )
            try? await Task.sleep(nanoseconds: 350_000_000)

            let localIP = WFDSession.localIPv4Address(toward: ip) ?? "127.0.0.1"
            let streamURL = "http://\(localIP):\(port)/live.ts"
            print("Stream URL: \(streamURL)")

            _ = try? await client.stop()
            try await client.setAVTransportURI(streamURL: streamURL, title: "MacMira Native Test")
            print("SetAVTransportURI -> OK")
            try await client.play()
            print("Play -> OK")

            for sec in 1...6 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let state = (try? await client.getTransportState()) ?? "?"
                let s = server.stats
                print("  t=\(sec)s | state=\(state) | clients=\(s.clients) | KB=\(s.bytes / 1024) | tsPkts=\(s.packets)")
            }

            _ = try? await client.stop()
            print("Stop -> OK")
        } catch {
            print("Test failed: \(error.localizedDescription)")
        }

        enc.stop()
        server.stop()
    }
}
