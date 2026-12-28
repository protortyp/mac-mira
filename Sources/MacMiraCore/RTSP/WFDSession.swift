import Foundation
import Network
import Darwin

public struct WFDNegotiatedParams: Sendable {
    public let width: Int
    public let height: Int
    public let fps: Int
    public let profile: UInt8
    public let level: UInt8
    public let ceaMask: UInt32
    public let sinkHost: String
    public let sinkRTPPort: UInt16
    public let localRTPPort: UInt16
    public let sessionID: String
    public let useAudio: Bool
    public let audioIsAAC: Bool

    public init(
        width: Int,
        height: Int,
        fps: Int,
        profile: UInt8,
        level: UInt8,
        ceaMask: UInt32,
        sinkHost: String,
        sinkRTPPort: UInt16,
        localRTPPort: UInt16,
        sessionID: String,
        useAudio: Bool,
        audioIsAAC: Bool
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.profile = profile
        self.level = level
        self.ceaMask = ceaMask
        self.sinkHost = sinkHost
        self.sinkRTPPort = sinkRTPPort
        self.localRTPPort = localRTPPort
        self.sessionID = sessionID
        self.useAudio = useAudio
        self.audioIsAAC = audioIsAAC
    }
}

public enum WFDVideoNegotiator {
    public struct CEAMode: Sendable {
        public let bit: UInt32
        public let width: Int
        public let height: Int
        public let fps: Int
    }

    // CEA resolution bit positions from Wi-Fi Display Spec Table 5-20.
    public static let preferredCEAModes: [CEAMode] = [
        CEAMode(bit: 1 << 7, width: 1920, height: 1080, fps: 30),
        CEAMode(bit: 1 << 5, width: 1280, height: 720, fps: 30),
        CEAMode(bit: 1 << 6, width: 1280, height: 720, fps: 60),
        CEAMode(bit: 1 << 8, width: 1920, height: 1080, fps: 24),
        CEAMode(bit: 1 << 4, width: 720, height: 576, fps: 50),
        CEAMode(bit: 1 << 2, width: 720, height: 480, fps: 60),
        CEAMode(bit: 1 << 0, width: 640, height: 480, fps: 60),
    ]

    public static func selectMode(
        fromSinkFormatString str: String?,
        prefer1080p: Bool
    ) -> (width: Int, height: Int, fps: Int, ceaMask: UInt32, profile: UInt8, level: UInt8) {
        var sinkCEA: UInt32 = 0
        var profile: UInt8 = 0x01 // CBP
        var level: UInt8 = 0x02   // Level 3.2

        if let str {
            let tokens = str.split(separator: " ").map(String.init)
            if tokens.count >= 5,
               let parsedProfile = UInt8(tokens[2], radix: 16),
               let parsedLevel = UInt8(tokens[3], radix: 16),
               let parsedCEA = UInt32(tokens[4], radix: 16) {
                sinkCEA = parsedCEA
                profile = (parsedProfile & 0x02) != 0 ? 0x02 : 0x01
                level = min(parsedLevel, 0x04)
            }
        }

        let orderedModes: [CEAMode] = prefer1080p
            ? preferredCEAModes
            : [preferredCEAModes[1], preferredCEAModes[2], preferredCEAModes[0], preferredCEAModes[3], preferredCEAModes[4], preferredCEAModes[5], preferredCEAModes[6]]

        if sinkCEA != 0 {
            for mode in orderedModes where (sinkCEA & mode.bit) != 0 {
                return (mode.width, mode.height, mode.fps, mode.bit, profile, level)
            }
        }

        return (1280, 720, 30, 1 << 5, 0x01, 0x01)
    }

    public static func formatVideoLine(ceaMask: UInt32, profile: UInt8, level: UInt8) -> String {
        let profHex = String(format: "%02x", profile)
        let lvlHex = String(format: "%02x", level)
        let ceaHex = String(format: "%08x", ceaMask)
        return "00 00 \(profHex) \(lvlHex) \(ceaHex) 00000000 00000000 00 0000 0000 00 none none"
    }

    public static func parseClientRTPPort(_ line: String?) -> UInt16? {
        guard let line else { return nil }
        for token in line.split(separator: " ") {
            if let port = UInt16(token), port > 0 {
                return port
            }
        }
        return nil
    }
}

public final class WFDSession: @unchecked Sendable {
    public let listenPort: UInt16
    public let localRTPPort: UInt16
    public let prefer1080p: Bool
    public let enableAudio: Bool

    private let queue = DispatchQueue(label: "com.macmira.rtsp")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var receiveBuffer = Data()

    private var nextCSeq = 1
    private var m1CSeq: Int?
    private var m3CSeq: Int?
    private var m4CSeq: Int?
    private var m5CSeq: Int?
    private var m1Done = false
    private var m2Done = false
    private var m3Started = false
    private var isClosed = false

    private var sessionID = String(format: "%08X", UInt32.random(in: 1...UInt32.max))
    private var sinkHost: String = ""
    private var negotiatedParams: WFDNegotiatedParams?

    public var onLog: (@Sendable (String) -> Void)?
    public var onStateChange: (@Sendable (String) -> Void)?
    public var onPlay: (@Sendable (WFDNegotiatedParams) -> Void)?
    public var onTeardown: (@Sendable () -> Void)?

    public init(
        listenPort: UInt16 = 7236,
        localRTPPort: UInt16 = 19000,
        prefer1080p: Bool = true,
        enableAudio: Bool = true
    ) {
        self.listenPort = listenPort
        self.localRTPPort = localRTPPort
        self.prefer1080p = prefer1080p
        self.enableAudio = enableAudio
    }

    public func start(expectingSinkHost host: String) async throws {
        stop()
        self.sinkHost = host
        self.isClosed = false

        guard let nwPort = NWEndpoint.Port(rawValue: listenPort) else {
            throw NSError(domain: "MacMira.RTSP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid RTSP port"])
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: nwPort)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleNewConnection(conn)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.tryTrigger() {
                        self?.onLog?("RTSP listener ready on TCP :\(self?.listenPort ?? 7236)")
                        continuation.resume()
                    }
                case .failed(let err):
                    if once.tryTrigger() {
                        continuation.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.start(queue: self.queue)
        }
    }

    public func stop() {
        isClosed = true
        connection?.cancel()
        connection = nil
        listener?.cancel()
        listener = nil
        receiveBuffer.removeAll()
        resetHandshakeState()
    }

    private func resetHandshakeState() {
        nextCSeq = 1
        m1CSeq = nil
        m3CSeq = nil
        m4CSeq = nil
        m5CSeq = nil
        m1Done = false
        m2Done = false
        m3Started = false
        negotiatedParams = nil
    }

    private func handleNewConnection(_ conn: NWConnection) {
        if let existing = connection {
            existing.cancel()
        }
        connection = conn
        receiveBuffer.removeAll()
        resetHandshakeState()

        if let remote = conn.currentPath?.remoteEndpoint,
           case let .hostPort(host, _) = remote {
            let cleaned = "\(host)".components(separatedBy: "%").first ?? "\(host)"
            if !cleaned.isEmpty {
                sinkHost = cleaned
            }
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onLog?("RTSP sink connected from \(self.sinkHost)")
                self.onStateChange?("Negotiating RTSP (M1)")
                self.startReceiving()
                self.sendM1Options()
            case .failed(let err):
                self.onLog?("RTSP connection failed: \(err.localizedDescription)")
                if !self.isClosed {
                    self.isClosed = true
                    self.onTeardown?()
                }
            case .cancelled:
                break
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func startReceiving() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                while let decoded = RTSPMessage.decode(from: self.receiveBuffer) {
                    self.receiveBuffer.removeFirst(decoded.bytesConsumed)
                    self.handleMessage(decoded.message)
                }
            }
            if isComplete {
                self.onLog?("RTSP connection closed by sink")
                if !self.isClosed {
                    self.isClosed = true
                    self.onTeardown?()
                }
                return
            }
            if let error {
                self.onLog?("RTSP receive error: \(error.localizedDescription)")
                return
            }
            self.startReceiving()
        }
    }

    private func send(_ message: RTSPMessage) {
        guard let conn = connection else { return }
        let label = message.isResponse ? "RES \(message.startLine)" : "REQ \(message.startLine)"
        onLog?("RTSP -> \(label)")
        if !message.body.isEmpty {
            onLog?("RTSP -> body: \(message.body.replacingOccurrences(of: "\r\n", with: " | "))")
        }
        conn.send(content: message.encode(), completion: .contentProcessed { [weak self] err in
            if let err {
                self?.onLog?("RTSP send error: \(err.localizedDescription)")
            }
        })
    }

    private func handleMessage(_ message: RTSPMessage) {
        onLog?("RTSP <- \(message.startLine) (CSeq=\(message.cseq ?? -1))")
        if !message.body.isEmpty {
            onLog?("RTSP <- body: \(message.body.replacingOccurrences(of: "\r\n", with: " | "))")
        }
        if message.isResponse {
            handleResponse(message)
        } else {
            handleRequest(message)
        }
    }

    private func sendM1Options() {
        let cseq = takeCSeq()
        m1CSeq = cseq
        let req = RTSPMessage.request(
            method: "OPTIONS",
            uri: "*",
            cseq: cseq,
            headers: [("Require", "org.wfa.wfd1.0")]
        )
        send(req)
    }

    private func maybeSendM3() {
        guard m1Done, m2Done, !m3Started else { return }
        m3Started = true
        let cseq = takeCSeq()
        m3CSeq = cseq
        let body = [
            "wfd_video_formats",
            "wfd_audio_codecs",
            "wfd_content_protection",
            "wfd_client_rtp_ports",
            "wfd_uibc_capability",
            "wfd_connector_type",
            "wfd_standby_resume_capability",
        ].joined(separator: "\r\n") + "\r\n"

        let req = RTSPMessage.request(
            method: "GET_PARAMETER",
            uri: "rtsp://localhost/wfd1.0",
            cseq: cseq,
            body: body
        )
        onStateChange?("Negotiating formats (M3)")
        send(req)
    }

    private func handleResponse(_ message: RTSPMessage) {
        guard let cseq = message.cseq else { return }

        if cseq == m1CSeq {
            m1Done = true
            maybeSendM3()
            return
        }

        if cseq == m3CSeq {
            let params = RTSPMessage.parseParameters(message.body)
            let mode = WFDVideoNegotiator.selectMode(
                fromSinkFormatString: params["wfd_video_formats"],
                prefer1080p: prefer1080p
            )
            let rtpPort = WFDVideoNegotiator.parseClientRTPPort(params["wfd_client_rtp_ports"]) ?? 1028
            let localIP = Self.localIPv4Address(toward: sinkHost) ?? "0.0.0.0"

            var audioLine = "none"
            var useAudio = false
            var audioIsAAC = false
            if enableAudio, let audioCaps = params["wfd_audio_codecs"]?.uppercased(), !audioCaps.contains("NONE") {
                if audioCaps.contains("AAC") {
                    audioLine = "AAC 00000001 00"
                    useAudio = true
                    audioIsAAC = true
                } else if audioCaps.contains("LPCM") {
                    audioLine = "LPCM 00000002 00"
                    useAudio = true
                }
            }

            negotiatedParams = WFDNegotiatedParams(
                width: mode.width,
                height: mode.height,
                fps: mode.fps,
                profile: mode.profile,
                level: mode.level,
                ceaMask: mode.ceaMask,
                sinkHost: sinkHost,
                sinkRTPPort: rtpPort,
                localRTPPort: localRTPPort,
                sessionID: sessionID,
                useAudio: useAudio,
                audioIsAAC: audioIsAAC
            )

            let videoLine = WFDVideoNegotiator.formatVideoLine(
                ceaMask: mode.ceaMask,
                profile: mode.profile,
                level: mode.level
            )
            let body = [
                "wfd_video_formats: \(videoLine)",
                "wfd_audio_codecs: \(audioLine)",
                "wfd_presentation_URL: rtsp://\(localIP)/wfd1.0/streamid=0 none",
                "wfd_client_rtp_ports: RTP/AVP/UDP;unicast \(rtpPort) 0 mode=play",
            ].joined(separator: "\r\n") + "\r\n"

            let m4CSeq = takeCSeq()
            self.m4CSeq = m4CSeq
            let m4 = RTSPMessage.request(
                method: "SET_PARAMETER",
                uri: "rtsp://localhost/wfd1.0",
                cseq: m4CSeq,
                body: body
            )
            onStateChange?("Configuring \(mode.width)x\(mode.height)@\(mode.fps) (M4)")
            send(m4)
            return
        }

        if cseq == m4CSeq {
            let m5CSeq = takeCSeq()
            self.m5CSeq = m5CSeq
            let m5 = RTSPMessage.request(
                method: "SET_PARAMETER",
                uri: "rtsp://localhost/wfd1.0",
                cseq: m5CSeq,
                body: "wfd_trigger_method: SETUP\r\n"
            )
            onStateChange?("Triggering stream setup (M5)")
            send(m5)
            return
        }
    }

    private func handleRequest(_ message: RTSPMessage) {
        let cseq = message.cseq ?? 0
        guard let method = message.method?.uppercased() else { return }

        switch method {
        case "OPTIONS":
            let res = RTSPMessage.response(
                cseq: cseq,
                headers: [("Public", "org.wfa.wfd1.0, GET_PARAMETER, SET_PARAMETER")]
            )
            send(res)
            m2Done = true
            maybeSendM3()

        case "SETUP":
            let sinkPort = negotiatedParams?.sinkRTPPort ?? 1028
            let res = RTSPMessage.response(
                cseq: cseq,
                headers: [
                    ("Session", "\(sessionID);timeout=60"),
                    ("Transport", "RTP/AVP/UDP;unicast;client_port=\(sinkPort);server_port=\(localRTPPort)"),
                ]
            )
            onStateChange?("Starting stream (M6)")
            send(res)

        case "PLAY":
            let res = RTSPMessage.response(
                cseq: cseq,
                headers: [("Session", sessionID)]
            )
            send(res)
            if let negotiatedParams {
                let audioTag = negotiatedParams.useAudio ? (negotiatedParams.audioIsAAC ? " + AAC" : " + LPCM") : ""
                onStateChange?("Streaming \(negotiatedParams.width)x\(negotiatedParams.height)@\(negotiatedParams.fps)\(audioTag)")
                onPlay?(negotiatedParams)
            }

        case "GET_PARAMETER", "SET_PARAMETER":
            send(RTSPMessage.response(cseq: cseq, headers: [("Session", sessionID)]))

        case "TEARDOWN":
            send(RTSPMessage.response(cseq: cseq, headers: [("Session", sessionID)]))
            isClosed = true
            onTeardown?()

        default:
            send(RTSPMessage.response(status: 501, reason: "Not Implemented", cseq: cseq))
        }
    }

    private func takeCSeq() -> Int {
        defer { nextCSeq += 1 }
        return nextCSeq
    }

    public static func localIPv4Address(toward remoteHost: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var remoteAddr = sockaddr_in()
        remoteAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remoteAddr.sin_family = sa_family_t(AF_INET)
        remoteAddr.sin_port = UInt16(7250).bigEndian

        let target = remoteHost.isEmpty ? "8.8.8.8" : remoteHost
        guard inet_pton(AF_INET, target, &remoteAddr.sin_addr) == 1 else {
            return nil
        }

        let connectResult = withUnsafePointer(to: &remoteAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else { return nil }

        var localAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &localAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else { return nil }

        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &localAddr.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
