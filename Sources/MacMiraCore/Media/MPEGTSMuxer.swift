import Foundation

public final class MPEGTSMuxer: @unchecked Sendable {
    public static let packetSize = 188
    public static let syncByte: UInt8 = 0x47
    public static let patPID: UInt16 = 0x0000
    public static let pmtPID: UInt16 = 0x1000
    public static let videoPID: UInt16 = 0x1011
    public static let audioPID: UInt16 = 0x1100

    private let lock = NSLock()
    private let includeAudio: Bool
    private let audioIsAAC: Bool

    private var patCC: UInt8 = 0
    private var pmtCC: UInt8 = 0
    private var videoCC: UInt8 = 0
    private var audioCC: UInt8 = 0

    public init(includeAudio: Bool = false, audioIsAAC: Bool = true) {
        self.includeAudio = includeAudio
        self.audioIsAAC = audioIsAAC
    }

    public func buildPAT() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return buildPATLocked()
    }

    public func buildPMT() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return buildPMTLocked()
    }

    public func muxVideo(annexB: Data, pts90k: UInt64, isKeyframe: Bool) -> [Data] {
        lock.lock()
        defer { lock.unlock() }

        var packets: [Data] = []
        if isKeyframe {
            packets.append(buildPATLocked())
            packets.append(buildPMTLocked())
        }

        // H.264 video PES allows PES_packet_length = 0 (unbounded) inside TS.
        var pes = Data()
        pes.append(contentsOf: [0x00, 0x00, 0x01, 0xE0])
        pes.append(contentsOf: [0x00, 0x00])
        pes.append(0x80)
        pes.append(0x80)
        pes.append(0x05)
        pes.append(contentsOf: Self.encodePTS(pts90k))
        pes.append(annexB)

        let pcrBase = pts90k & 0x1_FFFF_FFFF
        packets.append(contentsOf: packetizePESLocked(
            pes,
            pid: Self.videoPID,
            cc: &videoCC,
            pcrBase: pcrBase,
            randomAccess: isKeyframe
        ))
        return packets
    }

    public func muxAudio(payload: Data, pts90k: UInt64) -> [Data] {
        guard includeAudio, !payload.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        var body = payload
        let streamID: UInt8
        if audioIsAAC {
            streamID = 0xC0
        } else {
            // Wi-Fi Display LPCM private_stream_1 4-byte sub-header: sub_stream_id=0xA0, num_au=0x06, quant/freq/ch.
            streamID = 0xBD
            var wrapped = Data([0xA0, 0x06, 0x00, 0x03])
            wrapped.append(payload)
            body = wrapped
        }

        let pesLen = UInt16(min(body.count + 8, 65535))
        var pes = Data()
        pes.append(contentsOf: [0x00, 0x00, 0x01, streamID])
        pes.append(UInt8((pesLen >> 8) & 0xFF))
        pes.append(UInt8(pesLen & 0xFF))
        pes.append(0x80)
        pes.append(0x80)
        pes.append(0x05)
        pes.append(contentsOf: Self.encodePTS(pts90k))
        pes.append(body)

        return packetizePESLocked(
            pes,
            pid: Self.audioPID,
            cc: &audioCC,
            pcrBase: nil,
            randomAccess: false
        )
    }

    private func buildPATLocked() -> Data {
        var section = Data()
        section.append(0x00)
        section.append(0xB0)
        section.append(0x0D)
        section.append(0x00)
        section.append(0x01)
        section.append(0xC1)
        section.append(0x00)
        section.append(0x00)
        section.append(0x00)
        section.append(0x01)
        section.append(0xE0 | UInt8((Self.pmtPID >> 8) & 0x1F))
        section.append(UInt8(Self.pmtPID & 0xFF))

        let crc = Self.crc32MPEG2(section)
        section.append(contentsOf: Self.bigEndianUInt32(crc))

        var packet = Data(count: Self.packetSize)
        packet[0] = Self.syncByte
        packet[1] = 0x40 | UInt8((Self.patPID >> 8) & 0x1F)
        packet[2] = UInt8(Self.patPID & 0xFF)
        packet[3] = 0x10 | (patCC & 0x0F)
        patCC = (patCC + 1) & 0x0F
        packet[4] = 0x00
        let copyLen = min(section.count, Self.packetSize - 5)
        packet.replaceSubrange(5..<(5 + copyLen), with: section.prefix(copyLen))
        if 5 + copyLen < Self.packetSize {
            packet.replaceSubrange((5 + copyLen)..<Self.packetSize, with: repeatElement(0xFF, count: Self.packetSize - 5 - copyLen))
        }
        return packet
    }

    private func buildPMTLocked() -> Data {
        var streams = Data()
        // H.264 video elementary stream
        streams.append(0x1B)
        streams.append(0xE0 | UInt8((Self.videoPID >> 8) & 0x1F))
        streams.append(UInt8(Self.videoPID & 0xFF))
        streams.append(0xF0)
        streams.append(0x00)

        if includeAudio {
            if audioIsAAC {
                streams.append(0x0F)
                streams.append(0xE0 | UInt8((Self.audioPID >> 8) & 0x1F))
                streams.append(UInt8(Self.audioPID & 0xFF))
                streams.append(0xF0)
                streams.append(0x00)
            } else {
                // WFD LPCM stream_type 0x83 with 4-byte LPCM descriptor (48 kHz, 16-bit, stereo).
                streams.append(0x83)
                streams.append(0xE0 | UInt8((Self.audioPID >> 8) & 0x1F))
                streams.append(UInt8(Self.audioPID & 0xFF))
                streams.append(0xF0)
                streams.append(0x04)
                streams.append(contentsOf: [0x83, 0x02, 0x46, 0x3F])
            }
        }

        let sectionLength = UInt16(9 + streams.count + 4)
        var section = Data()
        section.append(0x02)
        section.append(0xB0 | UInt8((sectionLength >> 8) & 0x0F))
        section.append(UInt8(sectionLength & 0xFF))
        section.append(0x00)
        section.append(0x01)
        section.append(0xC1)
        section.append(0x00)
        section.append(0x00)
        section.append(0xE0 | UInt8((Self.videoPID >> 8) & 0x1F))
        section.append(UInt8(Self.videoPID & 0xFF))
        section.append(0xF0)
        section.append(0x00)
        section.append(streams)

        let crc = Self.crc32MPEG2(section)
        section.append(contentsOf: Self.bigEndianUInt32(crc))

        var packet = Data(count: Self.packetSize)
        packet[0] = Self.syncByte
        packet[1] = 0x40 | UInt8((Self.pmtPID >> 8) & 0x1F)
        packet[2] = UInt8(Self.pmtPID & 0xFF)
        packet[3] = 0x10 | (pmtCC & 0x0F)
        pmtCC = (pmtCC + 1) & 0x0F
        packet[4] = 0x00
        let copyLen = min(section.count, Self.packetSize - 5)
        packet.replaceSubrange(5..<(5 + copyLen), with: section.prefix(copyLen))
        if 5 + copyLen < Self.packetSize {
            packet.replaceSubrange((5 + copyLen)..<Self.packetSize, with: repeatElement(0xFF, count: Self.packetSize - 5 - copyLen))
        }
        return packet
    }

    private func packetizePESLocked(
        _ pes: Data,
        pid: UInt16,
        cc: inout UInt8,
        pcrBase: UInt64?,
        randomAccess: Bool
    ) -> [Data] {
        var result: [Data] = []
        let total = pes.count
        var offset = 0
        var isFirst = true

        while offset < total {
            var packet = Data(repeating: 0xFF, count: Self.packetSize)
            packet[0] = Self.syncByte
            packet[1] = (isFirst ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F)
            packet[2] = UInt8(pid & 0xFF)

            let remaining = total - offset
            var headerLen = 4
            var hasAdaptation = false
            var adaptationLen = 0

            if isFirst && pcrBase != nil {
                hasAdaptation = true
                adaptationLen = 7
            }

            let maxPayloadWithoutPadding = Self.packetSize - headerLen - (hasAdaptation ? (1 + adaptationLen) : 0)
            if remaining < maxPayloadWithoutPadding {
                hasAdaptation = true
                let neededStuffing = maxPayloadWithoutPadding - remaining
                if adaptationLen == 0 {
                    // Adding the adaptation field length byte itself consumes 1 byte of the deficit.
                    adaptationLen = neededStuffing - 1
                } else {
                    adaptationLen += neededStuffing
                }
            }

            if hasAdaptation {
                packet[3] = 0x30 | (cc & 0x0F)
                cc = (cc + 1) & 0x0F
                if adaptationLen == 0 {
                    packet[4] = 0x00
                    headerLen = 5
                } else {
                    packet[4] = UInt8(adaptationLen)
                    var flags: UInt8 = 0x00
                    if randomAccess && isFirst { flags |= 0x40 }
                    if pcrBase != nil && isFirst { flags |= 0x10 }
                    packet[5] = flags

                    if let base = pcrBase, isFirst {
                        let b = base & 0x1_FFFF_FFFF
                        packet[6] = UInt8((b >> 25) & 0xFF)
                        packet[7] = UInt8((b >> 17) & 0xFF)
                        packet[8] = UInt8((b >> 9) & 0xFF)
                        packet[9] = UInt8((b >> 1) & 0xFF)
                        packet[10] = UInt8(((b & 1) << 7) | 0x7E)
                        packet[11] = 0x00
                    }
                    headerLen = 5 + adaptationLen
                }
            } else {
                packet[3] = 0x10 | (cc & 0x0F)
                cc = (cc + 1) & 0x0F
            }

            let writable = Self.packetSize - headerLen
            let chunkSize = min(remaining, writable)
            let startIdx = pes.index(pes.startIndex, offsetBy: offset)
            let endIdx = pes.index(startIdx, offsetBy: chunkSize)
            packet.replaceSubrange(headerLen..<(headerLen + chunkSize), with: pes[startIdx..<endIdx])
            offset += chunkSize
            isFirst = false
            result.append(packet)
        }

        return result
    }

    public static func encodePTS(_ pts90k: UInt64) -> [UInt8] {
        let pts = pts90k & 0x1_FFFF_FFFF
        let b0 = UInt8(0x21 | ((pts >> 29) & 0x0E))
        let b1 = UInt8((pts >> 22) & 0xFF)
        let b2 = UInt8(0x01 | ((pts >> 14) & 0xFE))
        let b3 = UInt8((pts >> 7) & 0xFF)
        let b4 = UInt8(0x01 | ((pts << 1) & 0xFE))
        return [b0, b1, b2, b3, b4]
    }

    public static func crc32MPEG2(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 {
                if (crc & 0x8000_0000) != 0 {
                    crc = (crc << 1) ^ 0x04C1_1DB7
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }

    private static func bigEndianUInt32(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
    }
}
