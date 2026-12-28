import Foundation
import Combine
import CoreGraphics

@MainActor
public final class CastingController: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case connecting(String)
        case streaming(String)
        case error(String)

        public var isActive: Bool {
            switch self {
            case .connecting, .streaming: return true
            default: return false
            }
        }

        public var label: String {
            switch self {
            case .idle: return "Ready"
            case .connecting(let step): return step
            case .streaming(let detail): return detail
            case .error(let msg): return msg
            }
        }
    }

    @Published public private(set) var sinks: [MiracastSink] = []
    @Published public private(set) var displays: [CaptureTarget] = []
    @Published public var selectedSinkID: String?
    @Published public var selectedDisplayID: UInt32?
    @Published public var prefer1080p: Bool = true
    @Published public var shareAudio: Bool = true
    @Published public var bitrateMbps: Int = 8
    @Published public var sendSessionRequestFirst: Bool = false
    @Published public var manualHost: String = ""
    @Published public var manualPort: String = "7250"

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var packetsSent: UInt64 = 0
    @Published public private(set) var megabytesSent: Double = 0
    @Published public private(set) var elapsedSeconds: Int = 0

    private let discovery = SinkDiscovery()
    private var miceClient: MICEClient?
    private var wfdSession: WFDSession?
    private var muxer: MPEGTSMuxer?
    private var rtpSender: RTPSender?
    private var screenEncoder: ScreenEncoder?
    private var statsTimer: Timer?
    private var streamStartedAt: Date?

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    public init() {
        discovery.onUpdate = { [weak self] updated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sinks = updated
                if self.selectedSinkID == nil, let first = updated.first {
                    self.selectedSinkID = first.id
                }
            }
        }
        discovery.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendLog(msg)
            }
        }
    }

    public func startDiscovery() {
        discovery.start()
        Task {
            await refreshDisplays()
        }
    }

    public func stopDiscovery() {
        discovery.stop()
    }

    public func refreshDisplays() async {
        do {
            let list = try await ScreenEncoder.availableDisplays()
            self.displays = list
            if self.selectedDisplayID == nil {
                self.selectedDisplayID = list.first?.id
            }
        } catch {
            appendLog("Display query needs Screen Recording permission: \(error.localizedDescription)")
        }
    }

    public func connectToSelected() {
        let host: String
        let port: UInt16
        let label: String

        if let id = selectedSinkID,
           let sink = sinks.first(where: { $0.id == id }),
           let resolved = sink.connectHost {
            host = resolved
            port = sink.port
            label = sink.name
        } else if !manualHost.trimmingCharacters(in: .whitespaces).isEmpty {
            host = manualHost.trimmingCharacters(in: .whitespaces)
            port = UInt16(manualPort) ?? 7250
            label = host
        } else {
            phase = .error("Select a TV or enter an IP address.")
            return
        }

        startCasting(host: host, port: port, sinkLabel: label)
    }

    public func startCasting(host: String, port: UInt16 = 7250, sinkLabel: String) {
        stopCasting(sendStopMessage: false)
        logs.removeAll()
        packetsSent = 0
        megabytesSent = 0
        elapsedSeconds = 0
        phase = .connecting("Starting RTSP server...")
        appendLog("Connecting to \(sinkLabel) (\(host):\(port))")

        let friendlyName = Host.current().localizedName ?? "MacBook"
        let rtsp = WFDSession(listenPort: 7236, localRTPPort: 19000, prefer1080p: prefer1080p, enableAudio: shareAudio)
        let mice = MICEClient()

        self.wfdSession = rtsp
        self.miceClient = mice

        rtsp.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(msg) }
        }
        rtsp.onStateChange = { [weak self] stateText in
            Task { @MainActor [weak self] in
                guard let self, self.phase.isActive else { return }
                if stateText.hasPrefix("Streaming") {
                    self.phase = .streaming(stateText)
                } else {
                    self.phase = .connecting(stateText)
                }
            }
        }
        rtsp.onPlay = { [weak self] params in
            Task { @MainActor [weak self] in
                await self?.beginMediaPipeline(params: params)
            }
        }
        rtsp.onTeardown = { [weak self] in
            Task { @MainActor [weak self] in
                self?.appendLog("Session ended by TV")
                self?.stopCasting(sendStopMessage: false)
            }
        }

        mice.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(msg) }
        }
        mice.onDisconnect = { [weak self] reason in
            Task { @MainActor [weak self] in
                if let reason {
                    self?.appendLog("MS-MICE disconnected: \(reason)")
                }
            }
        }

        Task {
            do {
                try await rtsp.start(expectingSinkHost: host)
                phase = .connecting("Signaling TV via MS-MICE...")
                try await mice.sendSourceReady(
                    toHost: host,
                    port: port,
                    friendlyName: friendlyName,
                    rtspPort: 7236,
                    sendSessionRequestFirst: sendSessionRequestFirst
                )
                phase = .connecting("Waiting for TV to accept...")
            } catch {
                appendLog("Connection failed: \(error.localizedDescription)")
                phase = .error("Connection failed: \(error.localizedDescription)")
                stopMediaAndNetwork(sendStopMessage: false)
            }
        }
    }

    public func stopCasting(sendStopMessage: Bool = true) {
        stopMediaAndNetwork(sendStopMessage: sendStopMessage)
        if case .error = phase {
            // Keep error visible until next connect
        } else {
            phase = .idle
        }
    }

    private func beginMediaPipeline(params: WFDNegotiatedParams) async {
        let mux = MPEGTSMuxer(includeAudio: params.useAudio, audioIsAAC: params.audioIsAAC)
        let rtp = RTPSender()
        let enc = ScreenEncoder()

        self.muxer = mux
        self.rtpSender = rtp
        self.screenEncoder = enc

        rtp.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(msg) }
        }
        enc.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(msg) }
        }
        enc.onError = { [weak self] err in
            Task { @MainActor [weak self] in
                self?.phase = .error("Capture error: \(err.localizedDescription)")
                self?.stopMediaAndNetwork(sendStopMessage: true)
            }
        }
        enc.onEncodedFrame = { annexB, pts90k, isKeyframe in
            let tsPackets = mux.muxVideo(annexB: annexB, pts90k: pts90k, isKeyframe: isKeyframe)
            rtp.sendTSPackets(tsPackets, timestamp90k: pts90k)
        }
        enc.onEncodedAudio = { payload, pts90k in
            let tsPackets = mux.muxAudio(payload: payload, pts90k: pts90k)
            rtp.sendTSPackets(tsPackets, timestamp90k: pts90k)
        }

        do {
            try rtp.start(host: params.sinkHost, remotePort: params.sinkRTPPort, localPort: params.localRTPPort)
            try await enc.start(
                displayID: selectedDisplayID,
                width: params.width,
                height: params.height,
                fps: params.fps,
                bitrateMbps: bitrateMbps,
                useHighProfile: params.profile == 0x02,
                captureAudio: params.useAudio,
                audioIsAAC: params.audioIsAAC
            )
            streamStartedAt = Date()
            statsTimer?.invalidate()
            statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let rtp = self.rtpSender else { return }
                    let s = rtp.stats
                    self.packetsSent = s.packets
                    self.megabytesSent = Double(s.bytes) / 1_048_576.0
                    if let started = self.streamStartedAt {
                        self.elapsedSeconds = Int(Date().timeIntervalSince(started))
                    }
                }
            }
        } catch {
            appendLog("Failed to start capture/RTP: \(error.localizedDescription)")
            phase = .error("Capture failed: \(error.localizedDescription)")
            stopMediaAndNetwork(sendStopMessage: true)
        }
    }

    private func stopMediaAndNetwork(sendStopMessage: Bool) {
        statsTimer?.invalidate()
        statsTimer = nil
        streamStartedAt = nil

        screenEncoder?.stop()
        screenEncoder = nil
        rtpSender?.stop()
        rtpSender = nil
        muxer = nil

        if sendStopMessage {
            miceClient?.sendStopProjection()
        }
        miceClient?.close()
        miceClient = nil

        wfdSession?.stop()
        wfdSession = nil
    }

    public func appendLog(_ message: String) {
        let ts = Self.timeFormatter.string(from: Date())
        logs.append("[\(ts)] \(message)")
        if logs.count > 200 {
            logs.removeFirst(logs.count - 200)
        }
    }
}
