import Foundation
import MacMiraCore

@main
struct MacMiraCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args.contains("--list") {
            await listSinks()
            return
        }
        if args.contains("--help") || args.contains("-h") {
            printUsage()
            return
        }
        printUsage()
    }

    static func printUsage() {
        print("""
        Usage:
          macmira-cli --list    Discover Miracast over Infrastructure (_display._tcp) TVs
          macmira-cli --help    Show this help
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
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        discovery.stop()

        let sinks = box.latest
        if sinks.isEmpty {
            print("No _display._tcp.local. Miracast displays found.")
            return
        }

        print("Found \(sinks.count) Miracast display(s):")
        for sink in sinks {
            let host = sink.cleanHostname ?? "-"
            let mac = sink.displayMAC ?? "-"
            let avail = sink.sessionAvailable ? "available" : "busy"
            print("  \(sink.cleanDisplayName) | \(sink.displayAddress) | \(host) | MAC \(mac) | \(avail)")
        }
    }
}
