import Foundation
import Darwin

public struct UPnPDeviceInfo: Hashable, Sendable {
    public let friendlyName: String?
    public let modelName: String?
    public let serialNumber: String?
    public let wifiMAC: String?
    public let wiredMAC: String?

    public init(
        friendlyName: String? = nil,
        modelName: String? = nil,
        serialNumber: String? = nil,
        wifiMAC: String? = nil,
        wiredMAC: String? = nil
    ) {
        self.friendlyName = friendlyName
        self.modelName = modelName
        self.serialNumber = serialNumber
        self.wifiMAC = wifiMAC
        self.wiredMAC = wiredMAC
    }
}

public enum SinkEnricher {
    // Unicast SSDP M-SEARCH works even when hotel Wi-Fi blocks multicast UDP 239.255.255.250.
    public static func fetchUPnPInfo(ipv4: String) async -> UPnPDeviceInfo? {
        let locations = await Task.detached(priority: .utility) {
            unicastSSDPLocations(ipv4: ipv4)
        }.value

        guard !locations.isEmpty else { return nil }

        var friendlyName: String?
        var modelName: String?
        var serialNumber: String?
        var wifiMAC: String?
        var wiredMAC: String?

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for loc in locations {
            guard let url = URL(string: loc) else { continue }
            guard let (data, _) = try? await session.data(from: url),
                  let xml = String(data: data, encoding: .utf8) else {
                continue
            }

            if let fn = extractXMLTag("friendlyName", from: xml),
               !fn.isEmpty,
               fn.uppercased() != "LG SIGNAGE" {
                friendlyName = fn
            }
            if let mn = extractXMLTag("modelName", from: xml),
               !mn.isEmpty,
               mn.uppercased() != "WEBOS3",
               mn.uppercased() != "LG SMART TV" {
                modelName = mn
            } else if modelName == nil, let mn = extractXMLTag("modelNumber", from: xml), !mn.isEmpty, !mn.contains(".") {
                modelName = mn
            }
            if let sn = extractXMLTag("serialNumber", from: xml), !sn.isEmpty {
                serialNumber = sn
            }
            if let wm = extractXMLTag("wifiMac", from: xml), !wm.isEmpty {
                wifiMAC = wm.lowercased()
            }
            if let wired = extractXMLTag("wiredMac", from: xml), !wired.isEmpty {
                wiredMAC = wired.lowercased()
            }
        }

        if friendlyName == nil && modelName == nil && serialNumber == nil && wifiMAC == nil && wiredMAC == nil {
            return nil
        }

        return UPnPDeviceInfo(
            friendlyName: friendlyName,
            modelName: modelName,
            serialNumber: serialNumber,
            wifiMAC: wifiMAC,
            wiredMAC: wiredMAC
        )
    }

    public static func extractXMLTag(_ tag: String, from xml: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let start = xml.range(of: open),
              let end = xml.range(of: close, range: start.upperBound..<xml.endIndex) else {
            return nil
        }
        return xml[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unicastSSDPLocations(ipv4: String) -> [String] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: 350_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = UInt16(1900).bigEndian
        guard inet_pton(AF_INET, ipv4, &dest.sin_addr) == 1 else { return [] }

        let payload = "M-SEARCH * HTTP/1.1\r\nHOST: \(ipv4):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n"
        let bytes = Array(payload.utf8)
        _ = withUnsafePointer(to: &dest) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(fd, bytes, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var locations = Set<String>()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(0.9)

        while Date() < deadline {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            if let text = String(bytes: buffer[0..<n], encoding: .utf8) {
                for line in text.components(separatedBy: CharacterSet.newlines) {
                    if line.lowercased().hasPrefix("location:") {
                        let loc = line.dropFirst("location:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !loc.isEmpty {
                            locations.insert(loc)
                        }
                    }
                }
            }
        }

        return locations.sorted()
    }
}
