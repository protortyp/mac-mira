import Foundation
import Darwin

public struct DLNADevice: Hashable, Sendable {
    public let ipv4: String
    public let friendlyName: String
    public let modelName: String?
    public let modelDescription: String?
    public let udn: String?
    public let avTransportControlURL: String
    public let locationURL: String

    public init(
        ipv4: String,
        friendlyName: String,
        modelName: String?,
        modelDescription: String?,
        udn: String?,
        avTransportControlURL: String,
        locationURL: String
    ) {
        self.ipv4 = ipv4
        self.friendlyName = friendlyName
        self.modelName = modelName
        self.modelDescription = modelDescription
        self.udn = udn
        self.avTransportControlURL = avTransportControlURL
        self.locationURL = locationURL
    }
}

public enum DLNADiscovery {
    // Performs both multicast SSDP and unicast subnet SSDP (capped to /22) so hotel Wi-Fi
    // networks that drop 239.255.255.250 multicast still find local DLNA MediaRenderers.
    public static func discoverRenderers(onLog: (@Sendable (String) -> Void)? = nil) async -> [DLNADevice] {
        let subnetTargets = localIPv4SubnetTargets(maxHosts: 1024)
        onLog?("Scanning DLNA MediaRenderers (multicast + \(subnetTargets.count) local subnet hosts)...")

        let locationsByIP: [String: Set<String>] = await Task.detached(priority: .utility) {
            collectSSDPLocations(targets: subnetTargets)
        }.value

        var devices: [DLNADevice] = []
        await withTaskGroup(of: DLNADevice?.self) { group in
            for (ip, locs) in locationsByIP {
                group.addTask {
                    await fetchRenderer(ipv4: ip, locations: Array(locs))
                }
            }
            for await device in group {
                if let device {
                    devices.append(device)
                }
            }
        }

        let sorted = devices.sorted {
            $0.friendlyName.localizedCaseInsensitiveCompare($1.friendlyName) == .orderedAscending
        }
        onLog?("Found \(sorted.count) DLNA MediaRenderer(s)")
        return sorted
    }

    public static func probeRenderer(ipv4: String) async -> DLNADevice? {
        let locationsByIP: [String: Set<String>] = await Task.detached(priority: .utility) {
            collectSSDPLocations(targets: [ipv4], includeMulticast: false)
        }.value
        guard let locs = locationsByIP[ipv4], !locs.isEmpty else { return nil }
        return await fetchRenderer(ipv4: ipv4, locations: Array(locs))
    }

    private static func fetchRenderer(ipv4: String, locations: [String]) async -> DLNADevice? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for loc in locations.sorted() {
            guard let url = URL(string: loc) else { continue }
            guard let (data, _) = try? await session.data(from: url),
                  let xml = String(data: data, encoding: .utf8) else {
                continue
            }
            guard let controlPath = extractAVTransportControlURL(from: xml) else {
                continue
            }
            guard let controlURL = URL(string: controlPath, relativeTo: url)?.absoluteString else {
                continue
            }

            let friendly = SinkEnricher.extractXMLTag("friendlyName", from: xml) ?? ipv4
            let modelName = SinkEnricher.extractXMLTag("modelName", from: xml)
            let modelDesc = SinkEnricher.extractXMLTag("modelDescription", from: xml)
            let udn = SinkEnricher.extractXMLTag("UDN", from: xml)

            return DLNADevice(
                ipv4: ipv4,
                friendlyName: friendly,
                modelName: modelName,
                modelDescription: modelDesc,
                udn: udn,
                avTransportControlURL: controlURL,
                locationURL: loc
            )
        }
        return nil
    }

    public static func extractAVTransportControlURL(from xml: String) -> String? {
        // Locate the <service> block containing urn:schemas-upnp-org:service:AVTransport:1
        guard let svcRange = xml.range(of: "AVTransport:1") else { return nil }
        let tail = xml[svcRange.upperBound...]
        let endBoundary = tail.range(of: "</service>")?.lowerBound ?? tail.endIndex
        let block = String(tail[..<endBoundary])
        return SinkEnricher.extractXMLTag("controlURL", from: block)
    }

    private static func collectSSDPLocations(targets: [String], includeMulticast: Bool = true) -> [String: Set<String>] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        _ = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        func sendMSearch(to ip: String, st: String) {
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = UInt16(1900).bigEndian
            guard inet_pton(AF_INET, ip, &dest.sin_addr) == 1 else { return }
            let msg = "M-SEARCH * HTTP/1.1\r\nHOST: \(ip):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\n\r\n"
            let bytes = Array(msg.utf8)
            _ = withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, bytes, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var locationsByIP: [String: Set<String>] = [:]
        var buffer = [UInt8](repeating: 0, count: 4096)

        func drain(for seconds: Double) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                var srcAddr = sockaddr_in()
                var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &srcAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, &buffer, buffer.count, 0, sa, &srcLen)
                    }
                }
                if n > 0 {
                    var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &srcAddr.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil,
                       let text = String(bytes: buffer[0..<n], encoding: .utf8) {
                        let ip = String(decoding: ipBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        for line in text.components(separatedBy: CharacterSet.newlines) {
                            if line.lowercased().hasPrefix("location:") {
                                let loc = line.dropFirst("location:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                                if !loc.isEmpty {
                                    locationsByIP[ip, default: []].insert(loc)
                                }
                            }
                        }
                    }
                } else {
                    usleep(5_000)
                }
            }
        }

        if includeMulticast {
            sendMSearch(to: "239.255.255.250", st: "urn:schemas-upnp-org:device:MediaRenderer:1")
        }

        for (idx, ip) in targets.enumerated() {
            sendMSearch(to: ip, st: "urn:schemas-upnp-org:device:MediaRenderer:1")
            if idx % 128 == 127 {
                drain(for: 0.08)
            }
        }

        drain(for: targets.count == 1 ? 0.6 : 1.1)
        return locationsByIP
    }

    public static func localIPv4SubnetTargets(maxHosts: Int = 1024) -> [String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var chosenIP: UInt32?
        var chosenMask: UInt32?

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let iface = current.pointee
            let flags = Int32(iface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp,
               let addr = iface.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET),
               let mask = iface.ifa_netmask {
                let name = String(cString: iface.ifa_name)
                if name.hasPrefix("en") {
                    let ipVal = UInt32(bigEndian: addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                    let maskVal = UInt32(bigEndian: mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                    chosenIP = ipVal
                    chosenMask = maskVal
                    if name == "en0" { break }
                }
            }
            cursor = iface.ifa_next
        }

        guard let ip = chosenIP, let mask = chosenMask else { return [] }
        let network = ip & mask
        let broadcast = network | ~mask
        let total = Int(broadcast - network)

        // If the subnet is larger than maxHosts (e.g. /16), scan the /24 around our own IP.
        let startIP: UInt32
        let endIP: UInt32
        if total > maxHosts {
            let local24 = ip & 0xFFFF_FF00
            startIP = local24 + 1
            endIP = local24 + 254
        } else {
            startIP = network + 1
            endIP = broadcast - 1
        }

        guard startIP <= endIP else { return [] }
        var result: [String] = []
        result.reserveCapacity(Int(endIP - startIP + 1))
        for host in startIP...endIP where host != ip {
            let a = (host >> 24) & 0xFF
            let b = (host >> 16) & 0xFF
            let c = (host >> 8) & 0xFF
            let d = host & 0xFF
            result.append("\(a).\(b).\(c).\(d)")
        }
        return result
    }
}
