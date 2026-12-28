import Foundation
import Network
import Darwin
import dnssd

public enum SinkTransport: Hashable, Sendable {
    case dlna(controlURL: String)
    case mice

    public var isDLNA: Bool {
        if case .dlna = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .dlna: return "DLNA"
        case .mice: return "Miracast"
        }
    }
}

public struct MiracastSink: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let transport: SinkTransport
    public let hostname: String?
    public let ipv4: String?
    public let port: UInt16
    public let deviceName: String?
    public let protocolVersion: String?
    public let hdcpVersion: String?
    public let sessionAvailable: Bool
    public let p2pMAC: String?
    public let upnpInfo: UPnPDeviceInfo?
    public let rawTXT: [String: String]

    public var stableKey: String {
        if case .dlna = transport, let ipv4 { return "dlna:\(name):\(ipv4)" }
        if let mac = displayMAC, !mac.isEmpty { return "mac:\(mac.lowercased())" }
        if let ipv4, !ipv4.isEmpty { return "ip:\(ipv4)" }
        return id
    }

    public var displayMAC: String? {
        upnpInfo?.wifiMAC ?? p2pMAC
    }

    public var cleanDisplayName: String {
        if case .dlna = transport {
            return name
        }
        if let serial = upnpInfo?.serialNumber, !serial.isEmpty {
            return serial
        }
        if let fn = upnpInfo?.friendlyName, !fn.isEmpty {
            return fn
        }
        return Self.stripCollisionSuffix(name)
    }

    public var cleanHostname: String? {
        guard let hostname, !hostname.isEmpty else { return nil }
        return hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
    }

    public var displayAddress: String {
        if case .dlna = transport, let ipv4 {
            return ipv4
        }
        if let ipv4, !ipv4.isEmpty {
            return "\(ipv4):\(port)"
        }
        if let host = cleanHostname {
            return "\(host):\(port)"
        }
        return "port \(port)"
    }

    public var connectHost: String? {
        if let ipv4, !ipv4.isEmpty { return ipv4 }
        if let host = cleanHostname { return host }
        return nil
    }

    public func matches(query: String, customNickname: String?) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let fields: [String?] = [
            customNickname,
            name,
            cleanDisplayName,
            transport.label,
            cleanHostname,
            ipv4,
            displayAddress,
            p2pMAC,
            upnpInfo?.wifiMAC,
            upnpInfo?.wiredMAC,
            upnpInfo?.modelName,
            upnpInfo?.serialNumber,
        ]
        return fields.compactMap { $0?.lowercased() }.contains { $0.contains(q) }
    }

    public static func stripCollisionSuffix(_ raw: String) -> String {
        let pattern = #"(_[0-9a-fA-F]{2}:[0-9a-fA-F]{2})+$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return raw }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let stripped = regex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
        return stripped.isEmpty ? raw : stripped
    }

    public init(
        id: String,
        name: String,
        transport: SinkTransport = .mice,
        hostname: String? = nil,
        ipv4: String? = nil,
        port: UInt16 = 7250,
        deviceName: String? = nil,
        protocolVersion: String? = nil,
        hdcpVersion: String? = nil,
        sessionAvailable: Bool = true,
        p2pMAC: String? = nil,
        upnpInfo: UPnPDeviceInfo? = nil,
        rawTXT: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.hostname = hostname
        self.ipv4 = ipv4
        self.port = port
        self.deviceName = deviceName
        self.protocolVersion = protocolVersion
        self.hdcpVersion = hdcpVersion
        self.sessionAvailable = sessionAvailable
        self.p2pMAC = p2pMAC
        self.upnpInfo = upnpInfo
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
            PassiveResolver.resolveCallback,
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
    private var miceResultsByID: [String: MiracastSink] = [:]
    private var dlnaResultsByID: [String: MiracastSink] = [:]
    private var activeResolvers: [String: PassiveResolver] = [:]
    private var enrichedIPs = Set<String>()
    private var dlnaTask: Task<Void, Never>?

    public var onUpdate: (@Sendable ([MiracastSink]) -> Void)?
    public var onLog: (@Sendable (String) -> Void)?

    public init() {}

    public func start() {
        stop()
        queue.sync {
            enrichedIPs.removeAll()
        }

        // 1. Discover DLNA MediaRenderers (works on LG webOS TVs even when multicast SSDP is blocked).
        dlnaTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let renderers = await DLNADiscovery.discoverRenderers(onLog: self.onLog)
            guard !Task.isCancelled else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                var fresh: [String: MiracastSink] = [:]
                for dev in renderers {
                    let id = "dlna:\(dev.udn ?? dev.ipv4)"
                    let urlPort = URL(string: dev.avTransportControlURL)?.port.map(UInt16.init) ?? 1900
                    fresh[id] = MiracastSink(
                        id: id,
                        name: dev.friendlyName,
                        transport: .dlna(controlURL: dev.avTransportControlURL),
                        hostname: dev.modelDescription,
                        ipv4: dev.ipv4,
                        port: urlPort,
                        deviceName: dev.modelName,
                        protocolVersion: "DLNA",
                        sessionAvailable: true,
                        upnpInfo: UPnPDeviceInfo(friendlyName: dev.friendlyName, modelName: dev.modelName)
                    )
                }
                self.dlnaResultsByID = fresh
                self.emitUpdate()
            }
        }

        // 2. Discover Miracast over Infrastructure (_display._tcp) sinks via passive mDNS.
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
        dlnaTask?.cancel()
        dlnaTask = nil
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

            let existing = miceResultsByID[id]
            let sesAvail = (txt["ses_avail"] ?? "1") != "0"
            let sink = MiracastSink(
                id: id,
                name: name,
                transport: .mice,
                hostname: existing?.hostname,
                ipv4: existing?.ipv4,
                port: existing?.port ?? 7250,
                deviceName: txt["dev_name"] ?? existing?.deviceName,
                protocolVersion: txt["proto_ver"] ?? existing?.protocolVersion,
                hdcpVersion: txt["Hdcp"] ?? existing?.hdcpVersion,
                sessionAvailable: sesAvail,
                p2pMAC: txt["p2pMAC"] ?? existing?.p2pMAC,
                upnpInfo: existing?.upnpInfo,
                rawTXT: txt.isEmpty ? (existing?.rawTXT ?? [:]) : txt
            )
            miceResultsByID[id] = sink

            if sink.ipv4 == nil && activeResolvers[id] == nil {
                startPassiveResolve(id: id, name: name, type: type, domain: domain)
            }
        }

        for id in Array(activeResolvers.keys) where !currentIDs.contains(id) {
            activeResolvers[id]?.cancel()
            activeResolvers.removeValue(forKey: id)
        }
        miceResultsByID = miceResultsByID.filter { currentIDs.contains($0.key) }
        emitUpdate()
    }

    private func startPassiveResolve(id: String, name: String, type: String, domain: String) {
        let resolver = PassiveResolver(
            sinkID: id,
            name: name,
            type: type,
            domain: domain,
            queue: queue
        ) { [weak self] sinkID, host, ipv4, port in
            guard let self, let existing = self.miceResultsByID[sinkID] else { return }
            self.miceResultsByID[sinkID] = MiracastSink(
                id: existing.id,
                name: existing.name,
                transport: .mice,
                hostname: host ?? existing.hostname,
                ipv4: ipv4 ?? existing.ipv4,
                port: port,
                deviceName: existing.deviceName,
                protocolVersion: existing.protocolVersion,
                hdcpVersion: existing.hdcpVersion,
                sessionAvailable: existing.sessionAvailable,
                p2pMAC: existing.p2pMAC,
                upnpInfo: existing.upnpInfo,
                rawTXT: existing.rawTXT
            )
            if let ipv4 {
                self.activeResolvers.removeValue(forKey: sinkID)
                self.maybeEnrichViaUPnP(sinkID: sinkID, ipv4: ipv4)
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

    private func maybeEnrichViaUPnP(sinkID: String, ipv4: String) {
        guard enrichedIPs.insert(ipv4).inserted else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let info = await SinkEnricher.fetchUPnPInfo(ipv4: ipv4) else { return }
            self?.queue.async { [weak self] in
                guard let self, let existing = self.miceResultsByID[sinkID] else { return }
                self.miceResultsByID[sinkID] = MiracastSink(
                    id: existing.id,
                    name: existing.name,
                    transport: .mice,
                    hostname: existing.hostname,
                    ipv4: existing.ipv4,
                    port: existing.port,
                    deviceName: existing.deviceName,
                    protocolVersion: existing.protocolVersion,
                    hdcpVersion: existing.hdcpVersion,
                    sessionAvailable: existing.sessionAvailable,
                    p2pMAC: existing.p2pMAC,
                    upnpInfo: info,
                    rawTXT: existing.rawTXT
                )
                self.emitUpdate()
            }
        }
    }

    private func emitUpdate() {
        let combined = Array(dlnaResultsByID.values) + Array(miceResultsByID.values)
        let sorted = combined.sorted { lhs, rhs in
            if lhs.transport.isDLNA != rhs.transport.isDLNA {
                return lhs.transport.isDLNA
            }
            if lhs.sessionAvailable != rhs.sessionAvailable {
                return lhs.sessionAvailable && !rhs.sessionAvailable
            }
            return (lhs.ipv4 ?? lhs.name).localizedCaseInsensitiveCompare(rhs.ipv4 ?? rhs.name) == .orderedAscending
        }
        onUpdate?(sorted)
    }
}
