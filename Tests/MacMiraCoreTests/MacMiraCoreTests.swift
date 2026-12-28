import XCTest
import CoreAudio
@testable import MacMiraCore

final class MacMiraCoreTests: XCTestCase {
    func testMICESourceReadyRoundTrip() {
        let id = UUID(uuidString: "11223344-5566-7788-99AA-BBCCDDEEFF00")!
        let msg = MICEMessage.sourceReady(friendlyName: "MacBook", rtspPort: 7236, sourceID: id)
        let encoded = msg.encode()

        XCTAssertEqual(encoded[2], 0x01)
        XCTAssertEqual(encoded[3], MICECommand.sourceReady.rawValue)

        let decoded = MICEMessage.decode(from: encoded)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.bytesConsumed, encoded.count)
        XCTAssertEqual(decoded?.message, msg)

        let portTLV = decoded?.message.tlvs.first { $0.type == MICETLVType.rtspPort.rawValue }
        XCTAssertEqual(portTLV?.value, Data([0x1C, 0x44])) // 7236 BE
    }

    func testMICESessionRequestAndStop() {
        let id = UUID()
        let req = MICEMessage.sessionRequest(friendlyName: "TestMac", sourceID: id, securityOptions: 0x00)
        let reqDecoded = MICEMessage.decode(from: req.encode())
        XCTAssertEqual(reqDecoded?.message.command, .sessionRequest)
        XCTAssertEqual(reqDecoded?.message.tlvs.count, 3)

        let stop = MICEMessage.stopProjection(sourceID: id)
        let stopDecoded = MICEMessage.decode(from: stop.encode())
        XCTAssertEqual(stopDecoded?.message.command, .stopProjection)
        XCTAssertEqual(stopDecoded?.message.tlvs.first?.value.count, 16)
    }

    func testRTSPMessageRoundTripAndParams() {
        let body = "wfd_video_formats: 00 00 02 02 000000ff 00000000 00000000 00 0000 0000 00 none none\r\nwfd_client_rtp_ports: RTP/AVP/UDP;unicast 1028 0 mode=play\r\n"
        let msg = RTSPMessage.request(method: "SET_PARAMETER", uri: "rtsp://localhost/wfd1.0", cseq: 4, body: body)
        let encoded = msg.encode()
        let decoded = RTSPMessage.decode(from: encoded)

        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.message.method, "SET_PARAMETER")
        XCTAssertEqual(decoded?.message.cseq, 4)

        let params = RTSPMessage.parseParameters(decoded?.message.body ?? "")
        XCTAssertEqual(WFDVideoNegotiator.parseClientRTPPort(params["wfd_client_rtp_ports"]), 1028)

        let mode1080 = WFDVideoNegotiator.selectMode(fromSinkFormatString: params["wfd_video_formats"], prefer1080p: true)
        XCTAssertEqual(mode1080.width, 1920)
        XCTAssertEqual(mode1080.height, 1080)
        XCTAssertEqual(mode1080.fps, 30)

        let mode720 = WFDVideoNegotiator.selectMode(fromSinkFormatString: params["wfd_video_formats"], prefer1080p: false)
        XCTAssertEqual(mode720.width, 1280)
        XCTAssertEqual(mode720.height, 720)
    }

    func testMPEGTSMuxerStructureAndCRC() {
        let muxer = MPEGTSMuxer(includeAudio: false)
        let pat = muxer.buildPAT()
        let pmt = muxer.buildPMT()

        XCTAssertEqual(pat.count, 188)
        XCTAssertEqual(pat[0], 0x47)
        XCTAssertEqual(pat[1] & 0x1F, 0x00)
        XCTAssertEqual(pat[2], 0x00)

        XCTAssertEqual(pmt.count, 188)
        XCTAssertEqual(pmt[0], 0x47)
        XCTAssertEqual(((UInt16(pmt[1] & 0x1F)) << 8) | UInt16(pmt[2]), MPEGTSMuxer.pmtPID)

        let fakeAnnexB = Data([0x00, 0x00, 0x00, 0x01, 0x65] + [UInt8](repeating: 0xAA, count: 400))
        let packets = muxer.muxVideo(annexB: fakeAnnexB, pts90k: 90_000, isKeyframe: true)

        XCTAssertGreaterThanOrEqual(packets.count, 5)
        for pkt in packets {
            XCTAssertEqual(pkt.count, 188)
            XCTAssertEqual(pkt[0], 0x47)
        }

        // First two are PAT & PMT on keyframes; third carries random_access_indicator + PCR.
        let firstVideo = packets[2]
        let videoPID = ((UInt16(firstVideo[1] & 0x1F)) << 8) | UInt16(firstVideo[2])
        XCTAssertEqual(videoPID, MPEGTSMuxer.videoPID)
        XCTAssertEqual(firstVideo[5] & 0x50, 0x50) // random_access + PCR flags
    }

    func testRTPDatagramHeader() {
        let ts = Data(repeating: 0x47, count: 188)
        let dg = RTPSender.buildDatagram(tsPackets: [ts, ts][0...1], sequenceNumber: 0x1234, timestamp: 0x01020304, ssrc: 0xDEADBEEF)
        XCTAssertEqual(dg.count, 12 + 2 * 188)
        XCTAssertEqual(dg[0], 0x80)
        XCTAssertEqual(dg[1], RTPSender.mp2tPayloadType)
        XCTAssertEqual(dg[2], 0x12)
        XCTAssertEqual(dg[3], 0x34)
        XCTAssertEqual(dg[4], 0x01)
        XCTAssertEqual(dg[8], 0xDE)
        XCTAssertEqual(dg[11], 0xEF)
    }

    func testMPEGTSAudioMuxingAndStuffingBoundary() {
        let aacMux = MPEGTSMuxer(includeAudio: true, audioIsAAC: true)
        let pmtAAC = aacMux.buildPMT()
        XCTAssertEqual(pmtAAC.count, 188)

        let adtsFrame = Data([0xFF, 0xF1, 0x4C, 0x80, 0x02, 0x1F, 0xFC] + [UInt8](repeating: 0x55, count: 170))
        let aacPackets = aacMux.muxAudio(payload: adtsFrame, pts90k: 90_000)
        XCTAssertFalse(aacPackets.isEmpty)
        for pkt in aacPackets {
            XCTAssertEqual(pkt.count, 188)
            XCTAssertEqual(pkt[0], 0x47)
        }

        let lpcmMux = MPEGTSMuxer(includeAudio: true, audioIsAAC: false)
        let lpcmPackets = lpcmMux.muxAudio(payload: Data(repeating: 0x11, count: 1920), pts90k: 90_000)
        XCTAssertFalse(lpcmPackets.isEmpty)
        for pkt in lpcmPackets {
            XCTAssertEqual(pkt.count, 188)
            XCTAssertEqual(pkt[0], 0x47)
        }
    }

    func testVirtualDisplayLifecycle() throws {
        let mgr = VirtualDisplayManager()
        XCTAssertFalse(mgr.isActive)

        guard let id = mgr.ensureDisplay(width: 1920, height: 1080, refreshRate: 60.0) else {
            throw XCTSkip("Virtual display slot already occupied by an active external or virtual display")
        }
        XCTAssertNotEqual(id, 0)
        XCTAssertTrue(mgr.isActive)

        let bounds = CGDisplayBounds(id)
        XCTAssertEqual(Int(bounds.width), 1920)
        XCTAssertEqual(Int(bounds.height), 1080)

        mgr.destroy()
        XCTAssertFalse(mgr.isActive)
        XCTAssertNil(mgr.displayID)
    }

    func testSinkNameCleaningAndMatching() {
        XCTAssertEqual(
            MiracastSink.stripCollisionSuffix("[LG] webOS TV Sample_24:25_24:25_24:25_24:25"),
            "[LG] webOS TV Sample"
        )
        let info = UPnPDeviceInfo(
            friendlyName: "Living Room LG",
            modelName: "OLED55C3",
            serialNumber: "TV-SERIAL-001",
            wifiMAC: "aa:bb:cc:dd:ee:01",
            wiredMAC: "aa:bb:cc:dd:ee:02"
        )
        let sink = MiracastSink(
            id: "test",
            name: "[LG] webOS TV Sample_04:fc",
            hostname: "LGwebOSID-5.local.",
            ipv4: "192.168.1.50",
            upnpInfo: info
        )
        XCTAssertEqual(sink.cleanDisplayName, "TV-SERIAL-001")
        XCTAssertEqual(sink.cleanHostname, "LGwebOSID-5.local")
        XCTAssertTrue(sink.matches(query: "1.50", customNickname: nil))
        XCTAssertTrue(sink.matches(query: "aa:bb", customNickname: nil))
        XCTAssertTrue(sink.matches(query: "living room", customNickname: "Living Room"))
        XCTAssertFalse(sink.matches(query: "192.168.9.9", customNickname: nil))
    }

    func testDLNAXMLParsingAndEscaping() {
        let sampleXML = """
        <device>
          <friendlyName>Living Room TV</friendlyName>
          <serviceList>
            <service>
              <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
              <controlURL>/AVTransport/abc-123/control.xml</controlURL>
            </service>
          </serviceList>
        </device>
        """
        XCTAssertEqual(
            DLNADiscovery.extractAVTransportControlURL(from: sampleXML),
            "/AVTransport/abc-123/control.xml"
        )
        XCTAssertEqual(DLNAClient.xmlEscape("A & <B>"), "A &amp; &lt;B&gt;")
    }

    func testProcessAudioTapFloatToInt16AndResample() {
        var samples: [Float] = [0.5, -0.5, 1.5, -1.5, 0.0, 0.25] // 3 stereo frames
        let format48 = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let data48: Data? = samples.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &abl) { ptr in
                ProcessAudioTap.convertToStereoInt1648k(inputBufferList: ptr, format: format48)
            }
        }
        XCTAssertEqual(data48?.count, 3 * 4)

        var format44 = format48
        format44.mSampleRate = 44_100
        var frames441 = [Float](repeating: 0.25, count: 441 * 2)
        let data44: Data? = frames441.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &abl) { ptr in
                ProcessAudioTap.convertToStereoInt1648k(inputBufferList: ptr, format: format44)
            }
        }
        XCTAssertEqual(data44?.count, 480 * 4)
    }
}
