import Foundation
import Network

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false

    func tryTrigger() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if triggered { return false }
        triggered = true
        return true
    }
}

public final class MICEClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.macmira.mice")
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private let sourceID: UUID

    public var onLog: (@Sendable (String) -> Void)?
    public var onMessage: (@Sendable (MICEMessage) -> Void)?
    public var onDisconnect: (@Sendable (String?) -> Void)?

    public init(sourceID: UUID = UUID()) {
        self.sourceID = sourceID
    }

    public func sendSourceReady(
        toHost host: String,
        port: UInt16 = 7250,
        friendlyName: String,
        rtspPort: UInt16 = 7236,
        sendSessionRequestFirst: Bool = false
    ) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "MacMira.MICE", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let conn = NWConnection(to: endpoint, using: .tcp)
        self.connection = conn

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            conn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.tryTrigger() {
                        self?.onLog?("MS-MICE TCP connected to \(host):\(port)")
                        continuation.resume()
                    }
                case .failed(let err):
                    if once.tryTrigger() {
                        continuation.resume(throwing: err)
                    } else {
                        self?.onDisconnect?(err.localizedDescription)
                    }
                case .cancelled:
                    if once.tryTrigger() {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }

        startReceiving()

        if sendSessionRequestFirst {
            let req = MICEMessage.sessionRequest(friendlyName: friendlyName, sourceID: sourceID, securityOptions: 0x00)
            try await send(req)
            onLog?("MS-MICE -> SESSION_REQUEST (name='\(friendlyName)')")
            try await Task.sleep(nanoseconds: 250_000_000)
        }

        let ready = MICEMessage.sourceReady(
            friendlyName: sendSessionRequestFirst ? nil : friendlyName,
            rtspPort: rtspPort,
            sourceID: sourceID
        )
        try await send(ready)
        onLog?("MS-MICE -> SOURCE_READY (rtspPort=\(rtspPort), sourceID=\(sourceID.uuidString.prefix(8)))")
    }

    public func sendStopProjection() {
        guard let conn = connection else { return }
        let msg = MICEMessage.stopProjection(sourceID: sourceID)
        let payload = msg.encode()
        conn.send(content: payload, completion: .contentProcessed { [weak self] err in
            if let err {
                self?.onLog?("MS-MICE STOP_PROJECTION send error: \(err.localizedDescription)")
            } else {
                self?.onLog?("MS-MICE -> STOP_PROJECTION")
            }
        })
    }

    public func close() {
        connection?.cancel()
        connection = nil
    }

    private func send(_ message: MICEMessage) async throws {
        guard let conn = connection else {
            throw NSError(domain: "MacMira.MICE", code: 2, userInfo: [NSLocalizedDescriptionKey: "MS-MICE not connected"])
        }
        let payload = message.encode()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: payload, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func startReceiving() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                while let decoded = MICEMessage.decode(from: self.receiveBuffer) {
                    self.receiveBuffer.removeFirst(decoded.bytesConsumed)
                    self.onLog?("MS-MICE <- \(decoded.message.command) (\(decoded.message.tlvs.count) TLVs)")
                    self.onMessage?(decoded.message)
                }
            }
            if isComplete {
                self.onLog?("MS-MICE TCP closed by sink")
                return
            }
            if let error {
                self.onLog?("MS-MICE receive error: \(error.localizedDescription)")
                return
            }
            self.startReceiving()
        }
    }
}
