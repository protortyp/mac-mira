import Foundation
import Network

public final class HTTPTSServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.macmira.httpts")
    private var listener: NWListener?
    private var activeClients: [ObjectIdentifier: NWConnection] = [:]
    private var recentKeyframeBuffer = Data()
    private var sentPackets: UInt64 = 0
    private var sentBytes: UInt64 = 0
    private var actualPort: UInt16 = 0

    public var port: UInt16 {
        queue.sync { actualPort }
    }

    public var stats: (packets: UInt64, bytes: UInt64, clients: Int) {
        queue.sync { (sentPackets, sentBytes, activeClients.count) }
    }

    public var onLog: (@Sendable (String) -> Void)?
    public var onClientConnected: (@Sendable () -> Void)?

    public init() {}

    public func start(preferredPort: UInt16 = 18765) async throws -> UInt16 {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let listener: NWListener
        if let nwPort = NWEndpoint.Port(rawValue: preferredPort),
           let fixed = try? NWListener(using: params, on: nwPort) {
            listener = fixed
        } else {
            listener = try NWListener(using: params)
        }
        self.listener = listener

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.tryTrigger() {
                        let p = listener.port?.rawValue ?? preferredPort
                        self?.actualPort = p
                        self?.onLog?("DLNA HTTP MPEG-TS server listening on :\(p)")
                        continuation.resume(returning: p)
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
        return boundPort
    }

    public func broadcastTSPackets(_ tsPackets: [Data], isKeyframe: Bool = false) {
        guard !tsPackets.isEmpty else { return }
        var chunk = Data(capacity: tsPackets.count * MPEGTSMuxer.packetSize)
        for pkt in tsPackets {
            chunk.append(pkt)
        }
        let payload = chunk
        let packetCount = UInt64(tsPackets.count)

        queue.async { [weak self] in
            guard let self else { return }
            if isKeyframe {
                self.recentKeyframeBuffer = payload
            } else if self.recentKeyframeBuffer.count < 512 * 1024 {
                self.recentKeyframeBuffer.append(payload)
            }

            guard !self.activeClients.isEmpty else { return }
            self.sentPackets += packetCount
            self.sentBytes += UInt64(payload.count)

            for (_, conn) in self.activeClients {
                conn.send(content: payload, completion: .contentProcessed { _ in })
            }
        }
    }

    public func stop() {
        queue.sync {
            for (_, conn) in activeClients {
                conn.cancel()
            }
            activeClients.removeAll()
            recentKeyframeBuffer.removeAll()
            listener?.cancel()
            listener = nil
            sentPackets = 0
            sentBytes = 0
            actualPort = 0
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readHTTPRequest(from: conn)
            case .failed, .cancelled:
                self.activeClients.removeValue(forKey: ObjectIdentifier(conn))
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readHTTPRequest(from conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self else { return }
            guard let data, let requestText = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }

            let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
            self.onLog?("DLNA HTTP <- \(firstLine)")

            let dlnaHeaders = [
                "HTTP/1.1 200 OK",
                "Content-Type: video/mp2t",
                "Connection: close",
                "transferMode.dlna.org: Streaming",
                "contentFeatures.dlna.org: DLNA.ORG_OP=00;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01700000000000000000000000000000",
                "",
                "",
            ].joined(separator: "\r\n")

            if firstLine.hasPrefix("HEAD ") {
                conn.send(content: Data(dlnaHeaders.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }

            if firstLine.hasPrefix("GET ") {
                let id = ObjectIdentifier(conn)
                conn.send(content: Data(dlnaHeaders.utf8), completion: .contentProcessed { [weak self] err in
                    guard let self else { return }
                    if err != nil {
                        conn.cancel()
                        return
                    }
                    self.activeClients[id] = conn
                    if !self.recentKeyframeBuffer.isEmpty {
                        conn.send(content: self.recentKeyframeBuffer, completion: .contentProcessed { _ in })
                    }
                    self.onClientConnected?()
                })
                return
            }

            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }
}
