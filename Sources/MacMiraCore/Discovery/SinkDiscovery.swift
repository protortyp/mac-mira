import Foundation
import Network
import Darwin
import dnssd

public struct MiracastSink: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let hostname: String?
    public let ipv4: String?
    public let port: UInt16
    public let deviceName: String?
    public let protocolVersion: String?
    public let hdcpVersion: String?
    public let sessionAvailable: Bool
    public let p2pMAC: String?
    public let rawTXT: [String: String]

    public var displayAddress: String {
        if let ipv4, !ipv4.isEmpty {
            return "\(ipv4):\(port)"
        }
        if let hostname, !hostname.isEmpty {
            return "\(hostname):\(port)"
        }
        return "port \(port)"
    }

    public var connectHost: String? {
        if let ipv4, !ipv4.isEmpty { return ipv4 }
        if let hostname, !hostname.isEmpty { return hostname }
        return nil
    }

    public var shortMAC: String? {
        guard let p2pMAC, !p2pMAC.isEmpty else { return nil }
        let parts = p2pMAC.split(separator: ":")
        guard parts.count >= 2 else { return p2pMAC }
        return parts.suffix(2).joined(separator: ":").uppercased()
    }

    public init(
        id: String,
        name: String,
        hostname: String? = nil,
        ipv4: String? = nil,
        port: UInt16 = 7250,
        deviceName: String? = nil,
        protocolVersion: String? = nil,
        hdcpVersion: String? = nil,
        sessionAvailable: Bool = true,
        p2pMAC: String? = nil,
        rawTXT: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.ipv4 = ipv4
        self.port = port
        self.deviceName = deviceName
        self.protocolVersion = protocolVersion
        self.hdcpVersion = hdcpVersion
        self.sessionAvailable = sessionAvailable
        self.p2pMAC = p2pMAC
        self.rawTXT = rawTXT
    }
}

private final class PassiveResolver: @unchecked Sendable {
    let sinkID: String
    private let queue: DispatchQueue
    private var resolveRef: DNSServiceRef?
    private var addrRef: DNSServiceRef?
    private var resolvedHost: String?
    private var resolvedPort: UInt16 = 7250
    private var finished = false
    private let onResolved: @Sendable (String, String?, String?, UInt16) -> Void

    init(
        sinkID: String,
        name: String,
        type: String,
        domain: String,
        queue: DispatchQueue,
        onResolved: @escaping @Sendable (String, String?, String?, UInt16) -> Void
    ) {
        self.sinkID = sinkID
        self.queue = queue
        self.onResolved = onResolved

        var sdRef: DNSServiceRef?
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceResolve(
            &sdRef,
            0,
            0,
            name,
            type,
            domain,
            Self.resolveCallback,
            ctx
        )
        if err == kDNSServiceErr_NoError, let sdRef {
            self.resolveRef = sdRef
            DNSServiceSetDispatchQueue(sdRef, queue)
        }
    }

    func cancel() {
        finished = true
        if let addrRef {
            DNSServiceRefDeallocate(addrRef)
            self.addrRef = nil
        }
        if let resolveRef {
            DNSServiceRefDeallocate(resolveRef)
            self.resolveRef = nil
        }
    }

    private static let resolveCallback: DNSServiceResolveReply = { _, _, ifaceIndex, errorCode, _, hosttarget, portBigEndian, _, _, context in
        guard errorCode == kDNSServiceErr_NoError, let context, let hosttarget else { return }
        let resolver = Unmanaged<PassiveResolver>.fromOpaque(context).takeUnretainedValue()
        guard !resolver.finished else { return }

        let host = String(cString: hosttarget)
        let port = UInt16(bigEndian: portBigEndian)
        resolver.resolvedHost = host
        resolver.resolvedPort = port

        if let resolveRef = resolver.resolveRef {
            DNSServiceRefDeallocate(resolveRef)
            resolver.resolveRef = nil
        }

        // Emit hostname + port immediately, then resolve IPv4 via passive mDNS A-record lookup.
        resolver.onResolved(resolver.sinkID, host, nil, port)

        var addrRef: DNSServiceRef?
        let err = DNSServiceGetAddrInfo(
            &addrRef,
            0,
            ifaceIndex,
            DNSServiceProtocol(kDNSServiceProtocol_IPv4),
            host,
            PassiveResolver.addrCallback,
            context
        )
        if err == kDNSServiceErr_NoError, let addrRef {
            resolver.addrRef = addrRef
            DNSServiceSetDispatchQueue(addrRef, resolver.queue)
        }
    }

    private static let addrCallback: DNSServiceGetAddrInfoReply = { _, _, _, errorCode, _, address, _, context in
        guard errorCode == kDNSServiceErr_NoError, let context, let address else { return }
        let resolver = Unmanaged<PassiveResolver>.fromOpaque(context).takeUnretainedValue()
        guard !resolver.finished else { return }
        guard address.pointee.sa_family == sa_family_t(AF_INET) else { return }

        var addrIn = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addrIn.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return }
        let ipv4 = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)

        resolver.onResolved(resolver.sinkID, resolver.resolvedHost, ipv4, resolver.resolvedPort)
        resolver.cancel()
    }
}

public final class SinkDiscovery: @unchecked Sendable {
    public static let serviceType = "_display._tcp"

    private let queue = DispatchQueue(label: "com.macmira.discovery")
    private var browser: NWBrowser?
    private var resultsByID: [String: MiracastSink] = [:]
    private var activeResolvers: [String: PassiveResolver] = [:]

    public var onUpdate: (@Sendable ([MiracastSink]) -> Void)?
    public var onLog: (@Sendable (String) -> Void)?

    public init() {}

    public func start() {
        stop()
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.serviceType, domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)
        self.browser = browser

        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onLog?("mDNS browser ready for \(Self.serviceType).local.")
            case .failed(let error):
                self?.onLog?("mDNS browser failed: \(error.localizedDescription)")
            case .waiting(let error):
                self?.onLog?("mDNS browser waiting: \(error.localizedDescription)")
            default:
                break
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.handleResults(results)
        }

        browser.start(queue: queue)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        queue.sync {
            for (_, resolver) in activeResolvers {
                resolver.cancel()
            }
            activeResolvers.removeAll()
        }
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        var currentIDs = Set<String>()

        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else {
                continue
            }
            let id = "\(name).\(type).\(domain)"
            currentIDs.insert(id)

            var txt: [String: String] = [:]
            if case let .bonjour(record) = result.metadata {
                txt = record.dictionary
            }

            let existing = resultsByID[id]
            let sesAvail = (txt["ses_avail"] ?? "1") != "0"
            let sink = MiracastSink(
                id: id,
                name: name,
                hostname: existing?.hostname,
                ipv4: existing?.ipv4,
                port: existing?.port ?? 7250,
                deviceName: txt["dev_name"] ?? existing?.deviceName,
                protocolVersion: txt["proto_ver"] ?? existing?.protocolVersion,
                hdcpVersion: txt["Hdcp"] ?? existing?.hdcpVersion,
                sessionAvailable: sesAvail,
                p2pMAC: txt["p2pMAC"] ?? existing?.p2pMAC,
                rawTXT: txt.isEmpty ? (existing?.rawTXT ?? [:]) : txt
            )
            resultsByID[id] = sink

            if sink.ipv4 == nil && activeResolvers[id] == nil {
                startPassiveResolve(id: id, name: name, type: type, domain: domain)
            }
        }

        for id in Array(activeResolvers.keys) where !currentIDs.contains(id) {
            activeResolvers[id]?.cancel()
            activeResolvers.removeValue(forKey: id)
        }
        resultsByID = resultsByID.filter { currentIDs.contains($0.key) }
        emitUpdate()
    }

    // Passive mDNS SRV/A resolution avoids opening TCP connections to unrelated TVs on shared Wi-Fi.
    private func startPassiveResolve(id: String, name: String, type: String, domain: String) {
        let resolver = PassiveResolver(
            sinkID: id,
            name: name,
            type: type,
            domain: domain,
            queue: queue
        ) { [weak self] sinkID, host, ipv4, port in
            guard let self, let existing = self.resultsByID[sinkID] else { return }
            self.resultsByID[sinkID] = MiracastSink(
                id: existing.id,
                name: existing.name,
                hostname: host ?? existing.hostname,
                ipv4: ipv4 ?? existing.ipv4,
                port: port,
                deviceName: existing.deviceName,
                protocolVersion: existing.protocolVersion,
                hdcpVersion: existing.hdcpVersion,
                sessionAvailable: existing.sessionAvailable,
                p2pMAC: existing.p2pMAC,
                rawTXT: existing.rawTXT
            )
            if ipv4 != nil {
                self.activeResolvers.removeValue(forKey: sinkID)
            }
            self.emitUpdate()
        }
        activeResolvers[id] = resolver

        queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self, let active = self.activeResolvers[id] else { return }
            active.cancel()
            self.activeResolvers.removeValue(forKey: id)
        }
    }

    private func emitUpdate() {
        let sorted = resultsByID.values.sorted {
            if $0.sessionAvailable != $1.sessionAvailable {
                return $0.sessionAvailable && !$1.sessionAvailable
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        onUpdate?(sorted)
    }
}
