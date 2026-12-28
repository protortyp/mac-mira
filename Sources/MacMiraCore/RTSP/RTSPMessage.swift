import Foundation

public struct RTSPMessage: Equatable, Sendable {
    public var startLine: String
    public var headers: [(String, String)]
    public var body: String

    public init(startLine: String, headers: [(String, String)] = [], body: String = "") {
        self.startLine = startLine
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: RTSPMessage, rhs: RTSPMessage) -> Bool {
        guard lhs.startLine == rhs.startLine,
              lhs.body == rhs.body,
              lhs.headers.count == rhs.headers.count else {
            return false
        }
        return zip(lhs.headers, rhs.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public var isResponse: Bool {
        startLine.hasPrefix("RTSP/")
    }

    public var method: String? {
        guard !isResponse else { return nil }
        return startLine.split(separator: " ").first.map(String.init)
    }

    public var statusCode: Int? {
        guard isResponse else { return nil }
        let parts = startLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        return Int(parts[1])
    }

    public var cseq: Int? {
        header("CSeq").flatMap(Int.init)
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }

    public static func request(
        method: String,
        uri: String,
        cseq: Int,
        headers: [(String, String)] = [],
        body: String = ""
    ) -> RTSPMessage {
        var allHeaders: [(String, String)] = [("CSeq", "\(cseq)")]
        allHeaders.append(contentsOf: headers)
        return RTSPMessage(startLine: "\(method) \(uri) RTSP/1.0", headers: allHeaders, body: body)
    }

    public static func response(
        status: Int = 200,
        reason: String = "OK",
        cseq: Int,
        headers: [(String, String)] = [],
        body: String = ""
    ) -> RTSPMessage {
        var allHeaders: [(String, String)] = [("CSeq", "\(cseq)")]
        allHeaders.append(contentsOf: headers)
        return RTSPMessage(startLine: "RTSP/1.0 \(status) \(reason)", headers: allHeaders, body: body)
    }

    public func encode() -> Data {
        var outHeaders = headers.filter { $0.0.caseInsensitiveCompare("Content-Length") != .orderedSame }
        let bodyData = Data(body.utf8)
        if !bodyData.isEmpty {
            outHeaders.append(("Content-Type", "text/parameters"))
            outHeaders.append(("Content-Length", "\(bodyData.count)"))
        }
        var text = startLine + "\r\n"
        for (k, v) in outHeaders {
            text += "\(k): \(v)\r\n"
        }
        text += "\r\n"
        var data = Data(text.utf8)
        data.append(bodyData)
        return data
    }

    public static func decode(from data: Data) -> (message: RTSPMessage, bytesConsumed: Int)? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = data.range(of: separator) else {
            return nil
        }

        let headerData = data[data.startIndex..<headerRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return nil
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let startLine = lines.first, !startLine.isEmpty else {
            return nil
        }

        var headers: [(String, String)] = []
        var contentLength = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.append((key, val))
            if key.caseInsensitiveCompare("Content-Length") == .orderedSame {
                contentLength = Int(val) ?? 0
            }
        }

        let bodyStart = headerRange.upperBound
        let neededEnd = bodyStart + contentLength
        guard data.count >= neededEnd else {
            return nil
        }

        let bodyData = data[bodyStart..<neededEnd]
        let body = String(data: bodyData, encoding: .utf8) ?? ""
        let consumed = neededEnd - data.startIndex
        return (RTSPMessage(startLine: startLine, headers: headers, body: body), consumed)
    }

    public static func parseParameters(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in body.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            result[key] = val
        }
        return result
    }
}
