import Foundation

public struct DLNAClient: Sendable {
    public let controlURL: URL

    public init(controlURL: URL) {
        self.controlURL = controlURL
    }

    public func stop() async throws {
        _ = try await soapCall(
            action: "Stop",
            body: "<InstanceID>0</InstanceID>",
            timeout: 5.0
        )
    }

    public func setAVTransportURI(streamURL: String, title: String = "MacMira Live Screen") async throws {
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="0" parentID="-1" restricted="1">
          <dc:title>\(Self.xmlEscape(title))</dc:title>
          <upnp:class>object.item.videoItem.videoBroadcast</upnp:class>
          <res protocolInfo="http-get:*:video/mp2t:DLNA.ORG_OP=00;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01700000000000000000000000000000">\(Self.xmlEscape(streamURL))</res>
        </item>
        </DIDL-Lite>
        """
        let body = """
        <InstanceID>0</InstanceID>
        <CurrentURI>\(Self.xmlEscape(streamURL))</CurrentURI>
        <CurrentURIMetaData>\(Self.xmlEscape(didl))</CurrentURIMetaData>
        """
        _ = try await soapCall(action: "SetAVTransportURI", body: body, timeout: 10.0)
    }

    public func play() async throws {
        // LG webOS blocks the Play SOAP response until the TV opens its player and buffers initial packets.
        _ = try await soapCall(
            action: "Play",
            body: "<InstanceID>0</InstanceID><Speed>1</Speed>",
            timeout: 20.0
        )
    }

    public func getTransportState() async throws -> String {
        let xml = try await soapCall(
            action: "GetTransportInfo",
            body: "<InstanceID>0</InstanceID>",
            timeout: 5.0
        )
        return SinkEnricher.extractXMLTag("CurrentTransportState", from: xml) ?? "UNKNOWN"
    }

    private func soapCall(action: String, body: String, timeout: TimeInterval) async throws -> String {
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
              \(body)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """

        var req = URLRequest(url: controlURL)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(envelope.utf8)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(for: req)
        let text = String(data: data, encoding: .utf8) ?? ""
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(
                domain: "MacMira.DLNA",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "DLNA \(action) failed (HTTP \(code))"]
            )
        }
        return text
    }

    public static func xmlEscape(_ str: String) -> String {
        str
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
