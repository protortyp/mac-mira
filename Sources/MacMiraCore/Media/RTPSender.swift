import Foundation
import Network

public final class RTPSender: @unchecked Sendable {
    public static let packetsPerDatagram = 7
    public static let mp2tPayloadType: UInt8 = 33

    private let queue = DispatchQueue(label: "com.macmira.rtp")
    private var connection: NWConnection?
    private var sequenceNumber: UInt16 = UInt16.random(in: 0...UInt16.max)
    private let ssrc: UInt32 = UInt32.random(in: 1...UInt32.max)

    private var sentPackets: UInt64 = 0
    private var sentBytes: UInt64 = 0

    public var stats: (packets: UInt64, bytes: UInt64) {
        queue.sync { (sentPackets, sentBytes) }
    }

    public var onLog: (@Sendable (String) -> Void)?

    public init() {}

    public func start(host: String, remotePort: UInt16, localPort: UInt16? = nil) throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: remotePort) else {
            throw NSError(domain: "MacMira.RTP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid RTP port \(remotePort)"])
        }

        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        if let localPort, let nwLocal = NWEndpoint.Port(rawValue: localPort) {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.any), port: nwLocal)
        }

        let conn = NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: nwPort), using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onLog?("RTP/UDP ready -> \(host):\(remotePort)")
            case .failed(let err):
                self?.onLog?("RTP/UDP failed: \(err.localizedDescription)")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    public func sendTSPackets(_ tsPackets: [Data], timestamp90k: UInt64) {
        guard !tsPackets.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, let conn = self.connection else { return }
            let rtpTS = UInt32(truncatingIfNeeded: timestamp90k)

            var index = 0
            while index < tsPackets.count {
                let end = min(index + Self.packetsPerDatagram, tsPackets.count)
                let datagram = Self.buildDatagram(
                    tsPackets: tsPackets[index..<end],
                    sequenceNumber: self.sequenceNumber,
                    timestamp: rtpTS,
                    ssrc: self.ssrc
                )
                self.sequenceNumber &+= 1
                self.sentPackets += 1
                self.sentBytes += UInt64(datagram.count)
                conn.send(content: datagram, completion: .idempotent)
                index = end
            }
        }
    }

    public func stop() {
        connection?.cancel()
        connection = nil
    }

    public static func buildDatagram(
        tsPackets: ArraySlice<Data>,
        sequenceNumber: UInt16,
        timestamp: UInt32,
        ssrc: UInt32
    ) -> Data {
        var datagram = Data(capacity: 12 + tsPackets.count * MPEGTSMuxer.packetSize)
        datagram.append(0x80) // V=2, P=0, X=0, CC=0
        datagram.append(mp2tPayloadType)
        datagram.append(UInt8((sequenceNumber >> 8) & 0xFF))
        datagram.append(UInt8(sequenceNumber & 0xFF))
        datagram.append(UInt8((timestamp >> 24) & 0xFF))
        datagram.append(UInt8((timestamp >> 16) & 0xFF))
        datagram.append(UInt8((timestamp >> 8) & 0xFF))
        datagram.append(UInt8(timestamp & 0xFF))
        datagram.append(UInt8((ssrc >> 24) & 0xFF))
        datagram.append(UInt8((ssrc >> 16) & 0xFF))
        datagram.append(UInt8((ssrc >> 8) & 0xFF))
        datagram.append(UInt8(ssrc & 0xFF))
        for pkt in tsPackets {
            datagram.append(pkt)
        }
        return datagram
    }
}
