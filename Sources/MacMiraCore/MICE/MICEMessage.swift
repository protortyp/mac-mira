import Foundation

public enum MICECommand: UInt8, Sendable {
    case sourceReady = 0x01
    case stopProjection = 0x02
    case securityHandshake = 0x03
    case sessionRequest = 0x04
    case pinChallenge = 0x05
    case pinResponse = 0x06
}

public enum MICETLVType: UInt8, Sendable {
    case friendlyName = 0x00
    case rtsps = 0x01
    case rtspPort = 0x02
    case sourceID = 0x03
    case securityToken = 0x04
    case securityOptions = 0x05
    case pinChallenge = 0x06
    case pinResponseReason = 0x07
    case sessionRequestResult = 0x08
}

public struct MICETLV: Equatable, Sendable {
    public let type: UInt8
    public let value: Data

    public init(type: UInt8, value: Data) {
        self.type = type
        self.value = value
    }

    public init(type: MICETLVType, value: Data) {
        self.type = type.rawValue
        self.value = value
    }

    public static func friendlyName(_ name: String) -> MICETLV {
        let utf16 = Array(name.utf16)
        var data = Data(capacity: utf16.count * 2)
        for unit in utf16 {
            data.append(UInt8(unit & 0xFF))
            data.append(UInt8((unit >> 8) & 0xFF))
        }
        if data.count > 520 {
            data = data.prefix(520)
        }
        return MICETLV(type: .friendlyName, value: data)
    }

    public static func rtspPort(_ port: UInt16) -> MICETLV {
        var data = Data(capacity: 2)
        data.append(UInt8((port >> 8) & 0xFF))
        data.append(UInt8(port & 0xFF))
        return MICETLV(type: .rtspPort, value: data)
    }

    public static func sourceID(_ bytes: Data) -> MICETLV {
        precondition(bytes.count == 16, "MS-MICE Source ID must be 16 bytes")
        return MICETLV(type: .sourceID, value: bytes)
    }

    public static func sourceID(uuid: UUID) -> MICETLV {
        let data = withUnsafeBytes(of: uuid.uuid) { Data($0) }
        return .sourceID(data)
    }

    public static func securityOptions(_ flags: UInt8) -> MICETLV {
        return MICETLV(type: .securityOptions, value: Data([flags]))
    }

    public func encode() -> Data {
        let length = UInt16(value.count)
        var out = Data(capacity: 3 + value.count)
        out.append(type)
        out.append(UInt8((length >> 8) & 0xFF))
        out.append(UInt8(length & 0xFF))
        out.append(value)
        return out
    }
}

public struct MICEMessage: Equatable, Sendable {
    public static let protocolVersion: UInt8 = 0x01

    public let version: UInt8
    public let command: MICECommand
    public let tlvs: [MICETLV]

    public init(version: UInt8 = MICEMessage.protocolVersion, command: MICECommand, tlvs: [MICETLV]) {
        self.version = version
        self.command = command
        self.tlvs = tlvs
    }

    public static func sourceReady(
        friendlyName: String?,
        rtspPort: UInt16 = 7236,
        sourceID: UUID
    ) -> MICEMessage {
        var tlvs: [MICETLV] = []
        if let friendlyName {
            tlvs.append(.friendlyName(friendlyName))
        }
        tlvs.append(.rtspPort(rtspPort))
        tlvs.append(.sourceID(uuid: sourceID))
        return MICEMessage(command: .sourceReady, tlvs: tlvs)
    }

    public static func sessionRequest(
        friendlyName: String,
        sourceID: UUID,
        securityOptions: UInt8 = 0x00
    ) -> MICEMessage {
        let tlvs: [MICETLV] = [
            .friendlyName(friendlyName),
            .sourceID(uuid: sourceID),
            .securityOptions(securityOptions),
        ]
        return MICEMessage(command: .sessionRequest, tlvs: tlvs)
    }

    public static func stopProjection(sourceID: UUID) -> MICEMessage {
        return MICEMessage(command: .stopProjection, tlvs: [.sourceID(uuid: sourceID)])
    }

    public func encode() -> Data {
        var body = Data()
        for tlv in tlvs {
            body.append(tlv.encode())
        }
        let totalSize = UInt16(4 + body.count)
        var out = Data(capacity: Int(totalSize))
        out.append(UInt8((totalSize >> 8) & 0xFF))
        out.append(UInt8(totalSize & 0xFF))
        out.append(version)
        out.append(command.rawValue)
        out.append(body)
        return out
    }

    public static func decode(from data: Data) -> (message: MICEMessage, bytesConsumed: Int)? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data)
        let totalSize = Int((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
        guard totalSize >= 4, bytes.count >= totalSize else { return nil }

        let version = bytes[2]
        guard let command = MICECommand(rawValue: bytes[3]) else { return nil }

        var offset = 4
        var tlvs: [MICETLV] = []
        while offset + 3 <= totalSize {
            let tlvType = bytes[offset]
            let tlvLen = Int((UInt16(bytes[offset + 1]) << 8) | UInt16(bytes[offset + 2]))
            offset += 3
            guard offset + tlvLen <= totalSize else { return nil }
            let val = Data(bytes[offset..<(offset + tlvLen)])
            tlvs.append(MICETLV(type: tlvType, value: val))
            offset += tlvLen
        }

        return (MICEMessage(version: version, command: command, tlvs: tlvs), totalSize)
    }
}
