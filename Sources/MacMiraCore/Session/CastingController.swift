import Foundation
import Combine
import CoreGraphics
import AppKit

@MainActor
public final class CastingController: ObservableObject {
    public enum ShareMode: String, CaseIterable, Identifiable {
        case desktop = "Desktop"
        case window = "Window"
        public var id: String { rawValue }
    }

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
    @Published public private(set) var windows: [WindowTarget] = []
    @Published public private(set) var virtualDisplayActive: Bool = false
    @Published public private(set) var nicknames: [String: String] = [:]

    @Published public var tvQuery: String = "" {
        didSet {
            autoSelectIfUniqueMatch()
        }
    }
    @Published public var selectedSinkID: String?
    @Published public var shareMode: ShareMode = .desktop
    @Published public var selectedDisplayID: UInt32?
    @Published public var selectedWindowID: UInt32?
    @Published public var prefer1080p: Bool = true
    @Published public var shareAudio: Bool = true
    @Published public var bitrateMbps: Int = 8
    @Published public var sendSessionRequestFirst: Bool = false
    @Published public var manualPort: String = "7250"

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var packetsSent: UInt64 = 0
    @Published public private(set) var megabytesSent: Double = 0
    @Published public private(set) var elapsedSeconds: Int = 0

    private let discovery = SinkDiscovery()
    private let virtualDisplay = VirtualDisplayManager()
    private var miceClient: MICEClient?
    private var wfdSession: WFDSession?
    private var muxer: MPEGTSMuxer?
    private var rtpSender: RTPSender?
    private var screenEncoder: ScreenEncoder?
    private var statsTimer: Timer?
    private var streamStartedAt: Date?
    private var terminationObserver: NSObjectProtocol?

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let nicknamesKey = "com.macmira.tvNicknames"

    public init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.nicknamesKey) as? [String: String] {
            self.nicknames = saved
        }

        discovery.onUpdate = { [weak self] updated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sinks = updated
                if self.selectedSinkID == nil, let first = self.filteredSinks.first {
                    self.selectedSinkID = first.id
                }
                self.autoSelectIfUniqueMatch()
            }
        }
        discovery.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendLog(msg)
            }
        }

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopCasting(sendStopMessage: true)
                self?.removeVirtualDisplay()
            }
        }
    }

    public func startDiscovery() {
        discovery.start()
        Task {
            await refreshSources()
        }
    }

    public func stopDiscovery() {
        discovery.stop()
    }

    public func refreshSources() async {
        do {
            let result = try await ScreenEncoder.availableTargets(virtualDisplayID: virtualDisplay.displayID)
            self.displays = result.displays
            self.windows = result.windows
            self.virtualDisplayActive = virtualDisplay.isActive

            if let current = selectedDisplayID, !result.displays.contains(where: { $0.id == current }) {
                selectedDisplayID = nil
            }
            if selectedDisplayID == nil {
                selectedDisplayID = result.displays.first(where: { $0.isVirtual })?.id ?? result.displays.first?.id
            }

            if let currentWin = selectedWindowID, !result.windows.contains(where: { $0.id == currentWin }) {
                selectedWindowID = nil
            }
            if selectedWindowID == nil {
                selectedWindowID = result.windows.first?.id
            }
        } catch {
            appendLog("Source query needs Screen Recording permission: \(error.localizedDescription)")
        }
    }

    public func createVirtualDesktop() {
        let width = prefer1080p ? 1920 : 1280
        let height = prefer1080p ? 1080 : 720
        guard let displayID = virtualDisplay.ensureDisplay(width: width, height: height, refreshRate: 60.0) else {
            appendLog("Failed to create virtual extended desktop")
            return
        }
        virtualDisplayActive = true
        shareMode = .desktop
        selectedDisplayID = displayID
        appendLog("Created Extended TV Desktop (\(width)x\(height), ID \(displayID)) to the right of your main display")

        Task {
            // Give WindowServer a moment to register the new virtual display before querying ScreenCaptureKit.
            try? await Task.sleep(nanoseconds: 350_000_000)
            await refreshSources()
            selectedDisplayID = displayID
            if case .streaming = phase {
                await applySelectionChangeLive()
            }
        }
    }

    public func removeVirtualDisplay() {
        let removedID = virtualDisplay.displayID
        virtualDisplay.destroy()
        virtualDisplayActive = false
        if removedID != nil {
            appendLog("Removed Extended TV Desktop")
        }
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await refreshSources()
            if case .streaming = phase, removedID != nil, selectedDisplayID == removedID {
                await applySelectionChangeLive()
            }
        }
    }

    public func selectDisplay(_ id: UInt32) {
        shareMode = .desktop
        selectedDisplayID = id
        if case .streaming = phase {
            Task { await applySelectionChangeLive() }
        }
    }

    public func selectWindow(_ id: UInt32) {
        shareMode = .window
        selectedWindowID = id
        if case .streaming = phase {
            Task { await applySelectionChangeLive() }
        }
    }

    public func applySelectionChangeLive() async {
        guard case .streaming = phase, let enc = screenEncoder else { return }
        guard let selection = currentCaptureSelection() else { return }
        do {
            try await enc.switchSelection(selection)
        } catch {
            appendLog("Live switch failed: \(error.localizedDescription)")
        }
    }

    private func currentCaptureSelection() -> CaptureSelection? {
        switch shareMode {
        case .desktop:
            if let id = selectedDisplayID ?? displays.first?.id {
                return .display(id)
            }
            return .display(CGMainDisplayID())
        case .window:
            if let id = selectedWindowID ?? windows.first?.id {
                return .window(id)
            }
            return nil
        }
    }

    public var filteredSinks: [MiracastSink] {
        let matched = sinks.filter { sink in
            sink.matches(query: tvQuery, customNickname: nickname(for: sink))
        }
        return matched.sorted { lhs, rhs in
            let lhsNamed = nickname(for: lhs) != nil
            let rhsNamed = nickname(for: rhs) != nil
            if lhsNamed != rhsNamed { return lhsNamed }
            if lhs.sessionAvailable != rhs.sessionAvailable { return lhs.sessionAvailable }
            return (lhs.ipv4 ?? lhs.name).localizedCaseInsensitiveCompare(rhs.ipv4 ?? rhs.name) == .orderedAscending
        }
    }

    public var directIPCandidate: String? {
        let trimmed = tvQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hostPart = trimmed.split(separator: ":").first.map(String.init) ?? trimmed
        let octets = hostPart.split(separator: ".")
        guard octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return hostPart
    }

    public func nickname(for sink: MiracastSink) -> String? {
        if let n = nicknames[sink.stableKey], !n.isEmpty { return n }
        if let ipv4 = sink.ipv4, let n = nicknames["ip:\(ipv4)"], !n.isEmpty { return n }
        return nil
    }

    public func displayTitle(for sink: MiracastSink) -> String {
        if let nick = nickname(for: sink) {
            return nick
        }
        return sink.cleanDisplayName
    }

    public func setNickname(_ name: String, for sink: MiracastSink) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            nicknames.removeValue(forKey: sink.stableKey)
            if let ipv4 = sink.ipv4 {
                nicknames.removeValue(forKey: "ip:\(ipv4)")
            }
        } else {
            nicknames[sink.stableKey] = cleaned
        }
        UserDefaults.standard.set(nicknames, forKey: Self.nicknamesKey)
    }

    private func autoSelectIfUniqueMatch() {
        let matches = filteredSinks
        if matches.count == 1, let only = matches.first {
            selectedSinkID = only.id
        } else if matches.isEmpty, directIPCandidate != nil {
            selectedSinkID = nil
        }
    }

    public var canConnect: Bool {
        if let id = selectedSinkID, sinks.contains(where: { $0.id == id && $0.connectHost != nil }) {
            return true
        }
        return directIPCandidate != nil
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
            label = displayTitle(for: sink)
        } else if let directIP = directIPCandidate {
            host = directIP
            port = UInt16(manualPort) ?? 7250
            label = directIP
        } else {
            phase = .error("Select a TV or type its IP address.")
            return
        }

        if shareMode == .window && selectedWindowID == nil {
            phase = .error("Select a window to share.")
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
        // Resize virtual display to match the negotiated TV resolution if it's the selected target.
        if shareMode == .desktop, let vID = virtualDisplay.displayID, selectedDisplayID == vID {
            _ = virtualDisplay.ensureDisplay(width: params.width, height: params.height, refreshRate: Double(params.fps))
        }

        let selection = currentCaptureSelection() ?? .display(CGMainDisplayID())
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
                selection: selection,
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
