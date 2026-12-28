import Foundation
import CoreAudio
import AudioToolbox
import ScreenCaptureKit
import CoreGraphics
import Darwin

public struct AudioAppTarget: Hashable, Sendable {
    public let pid: pid_t
    public let bundleID: String
    public let appName: String

    public init(pid: pid_t, bundleID: String, appName: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
    }
}

// Uses macOS Core Audio Process Taps (CATapDescription + mutedWhenTapped) to capture audio from
// specific apps shown on the TV while muting those apps on the local Mac speakers/headphones.
public final class ProcessAudioTap: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.macmira.audiotap")
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat = AudioStreamBasicDescription()
    private var activeProcessIDs: Set<AudioObjectID> = []
    private var pollTimer: DispatchSourceTimer?
    private var isRunning = false
    private var currentSelection: CaptureSelection?

    public var onPCM16Stereo48k: (@Sendable (Data) -> Void)?
    public var onLog: (@Sendable (String) -> Void)?

    public init() {}

    public func start(tracking selection: CaptureSelection) {
        stop()
        queue.sync {
            self.currentSelection = selection
            self.isRunning = true
        }
        refreshTargetApps()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.refreshTargetApps()
        }
        pollTimer = timer
        timer.resume()
    }

    public func updateSelection(_ selection: CaptureSelection) {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.currentSelection = selection
            self.refreshTargetApps()
        }
    }

    public func stop() {
        pollTimer?.cancel()
        pollTimer = nil
        queue.sync {
            self.isRunning = false
            self.currentSelection = nil
            self.teardownTapLocked()
        }
    }

    deinit {
        stop()
    }

    private func refreshTargetApps() {
        guard isRunning, let selection = currentSelection else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let apps = await Self.appsForSelection(selection)
            let matchedObjects = Self.matchingAudioProcessObjects(for: apps)
            self.queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                let newSet = Set(matchedObjects)
                guard newSet != self.activeProcessIDs else { return }

                let names = Array(Set(apps.map(\.appName))).sorted().joined(separator: ", ")
                if newSet.isEmpty {
                    if !self.activeProcessIDs.isEmpty {
                        self.teardownTapLocked()
                        self.onLog?("TV audio tap paused (no audio-active app on shared TV desktop)")
                    }
                    return
                }

                do {
                    try self.rebuildTapLocked(processObjects: Array(newSet))
                    self.activeProcessIDs = newSet
                    let label = names.isEmpty ? "\(newSet.count) process(es)" : names
                    self.onLog?("Muted locally & routing audio to TV: \(label)")
                } catch {
                    self.onLog?("TV-only audio tap error: \(error.localizedDescription)")
                }
            }
        }
    }

    private func rebuildTapLocked(processObjects: [AudioObjectID]) throws {
        teardownTapLocked()

        guard #available(macOS 14.2, *) else {
            throw NSError(
                domain: "MacMira.AudioTap",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "TV-only muted audio tap requires macOS 14.2 or newer"]
            )
        }

        let tapDesc = CATapDescription(stereoMixdownOfProcesses: processObjects)
        tapDesc.name = "MacMira TV Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.isMixdown = true
        tapDesc.isMono = false
        tapDesc.muteBehavior = .mutedWhenTapped

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw NSError(
                domain: "MacMira.AudioTap",
                code: Int(tapStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap failed (\(tapStatus)) — grant System Audio Recording permission"]
            )
        }
        self.tapID = createdTapID

        // Query tap's native stream format (usually Float32 stereo @ 48 kHz or 44.1 kHz).
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var fmt = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioObjectGetPropertyData(createdTapID, &fmtAddr, 0, nil, &fmtSize, &fmt) == noErr {
            self.tapFormat = fmt
        }

        let aggUID = "com.macmira.tapagg.\(UUID().uuidString)"
        let subTap: [String: Any] = [
            kAudioSubTapUIDKey as String: tapDesc.uuid.uuidString,
            kAudioSubTapDriftCompensationKey as String: true,
        ]
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "MacMira TV Audio Aggregate",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [subTap],
        ]

        var createdAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            teardownTapLocked()
            throw NSError(
                domain: "MacMira.AudioTap",
                code: Int(aggStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed (\(aggStatus))"]
            )
        }
        self.aggregateDeviceID = createdAggID

        let formatCopy = self.tapFormat
        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAggID, queue) { [weak self] _, inInputData, _, _, _ in
            guard let self, self.isRunning else { return }
            if let pcm = Self.convertToStereoInt1648k(inputBufferList: inInputData, format: formatCopy), !pcm.isEmpty {
                self.onPCM16Stereo48k?(pcm)
            }
        }
        guard ioStatus == noErr, let procID else {
            teardownTapLocked()
            throw NSError(
                domain: "MacMira.AudioTap",
                code: Int(ioStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcIDWithBlock failed (\(ioStatus))"]
            )
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(createdAggID, procID)
        guard startStatus == noErr else {
            teardownTapLocked()
            throw NSError(
                domain: "MacMira.AudioTap",
                code: Int(startStatus),
                userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart failed (\(startStatus))"]
            )
        }
    }

    private func teardownTapLocked() {
        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
        activeProcessIDs.removeAll()
    }

    public static func appsForSelection(_ selection: CaptureSelection) async -> [AudioAppTarget] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else {
            return []
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<pid_t>()
        var targets: [AudioAppTarget] = []

        func addApp(_ app: SCRunningApplication) {
            guard app.processID != myPID else { return }
            guard seen.insert(app.processID).inserted else { return }
            targets.append(AudioAppTarget(
                pid: app.processID,
                bundleID: app.bundleIdentifier,
                appName: app.applicationName
            ))
        }

        switch selection {
        case .window(let winID):
            if let win = content.windows.first(where: { $0.windowID == winID }),
               let app = win.owningApplication {
                addApp(app)
            }
        case .display(let displayID):
            let bounds = CGDisplayBounds(displayID)
            for win in content.windows {
                guard win.windowLayer == 0 else { continue }
                guard win.frame.width >= 120, win.frame.height >= 100 else { continue }
                let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
                guard bounds.contains(center) else { continue }
                if let app = win.owningApplication {
                    addApp(app)
                }
            }
        }
        return targets
    }

    public static func matchingAudioProcessObjects(for apps: [AudioAppTarget]) -> [AudioObjectID] {
        guard !apps.isEmpty else { return [] }

        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &dataSize, &objects) == noErr else {
            return []
        }

        let targetPIDs = Set(apps.map(\.pid))
        let targetBundles = Set(apps.map { $0.bundleID.lowercased() }.filter { !$0.isEmpty })
        let includesSafari = targetBundles.contains("com.apple.safari")

        var matched: [AudioObjectID] = []
        for objID in objects {
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid) == noErr, pid > 0 else {
                continue
            }

            if targetPIDs.contains(pid) || hasAncestor(pid: pid, in: targetPIDs) {
                matched.append(objID)
                continue
            }

            var bidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var bidRef: Unmanaged<CFString>?
            var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(objID, &bidAddr, 0, nil, &bidSize, &bidRef) == noErr,
               let bundle = (bidRef?.takeRetainedValue() as String?)?.lowercased(),
               !bundle.isEmpty {
                if targetBundles.contains(bundle) || targetBundles.contains(where: { bundle.hasPrefix($0 + ".") }) {
                    matched.append(objID)
                    continue
                }
                if includesSafari && (bundle == "com.apple.webkit.gpu" || bundle == "com.apple.webkit.webcontent") {
                    matched.append(objID)
                    continue
                }
            }
        }
        return matched
    }

    private static func hasAncestor(pid: pid_t, in targets: Set<pid_t>) -> Bool {
        var current = pid
        for _ in 0..<8 {
            guard let parent = parentPID(of: current), parent > 1, parent != current else {
                return false
            }
            if targets.contains(parent) {
                return true
            }
            current = parent
        }
        return false
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let res = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard res == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    public static func convertToStereoInt1648k(
        inputBufferList: UnsafePointer<AudioBufferList>,
        format: AudioStreamBasicDescription
    ) -> Data? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputBufferList))
        guard !buffers.isEmpty else { return nil }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000.0
        let channels = max(1, Int(format.mChannelsPerFrame))

        var floatL: [Float] = []
        var floatR: [Float] = []

        if isFloat {
            if isNonInterleaved && buffers.count >= 2,
               let lRaw = buffers[0].mData, let rRaw = buffers[1].mData {
                let n = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                guard n > 0 else { return nil }
                let lp = lRaw.assumingMemoryBound(to: Float.self)
                let rp = rRaw.assumingMemoryBound(to: Float.self)
                floatL = Array(UnsafeBufferPointer(start: lp, count: n))
                floatR = Array(UnsafeBufferPointer(start: rp, count: n))
            } else if let raw = buffers[0].mData {
                let totalFloats = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let n = totalFloats / channels
                guard n > 0 else { return nil }
                let p = raw.assumingMemoryBound(to: Float.self)
                floatL.reserveCapacity(n)
                floatR.reserveCapacity(n)
                for i in 0..<n {
                    let l = p[i * channels]
                    let r = channels > 1 ? p[i * channels + 1] : l
                    floatL.append(l)
                    floatR.append(r)
                }
            }
        } else {
            return nil
        }

        guard !floatL.isEmpty else { return nil }

        // Resample linearly if host audio device runs at a non-48kHz rate (e.g., 44.1 kHz).
        let outCount: Int
        let needsResample = abs(sampleRate - 48_000.0) > 1.0
        if needsResample {
            outCount = max(1, Int((Double(floatL.count) * 48_000.0 / sampleRate).rounded()))
        } else {
            outCount = floatL.count
        }

        var out = Data(capacity: outCount * 4)
        func toInt16(_ v: Float) -> Int16 {
            Int16(max(-1.0, min(1.0, v)) * 32767.0)
        }

        if !needsResample {
            for i in 0..<outCount {
                var l = toInt16(floatL[i]).littleEndian
                var r = toInt16(floatR[i]).littleEndian
                withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
                withUnsafeBytes(of: &r) { out.append(contentsOf: $0) }
            }
        } else {
            let ratio = Double(floatL.count - 1) / Double(max(1, outCount - 1))
            for i in 0..<outCount {
                let pos = Double(i) * ratio
                let idx = min(floatL.count - 1, Int(pos))
                let nextIdx = min(floatL.count - 1, idx + 1)
                let frac = Float(pos - Double(idx))
                let lVal = floatL[idx] * (1.0 - frac) + floatL[nextIdx] * frac
                let rVal = floatR[idx] * (1.0 - frac) + floatR[nextIdx] * frac
                var l = toInt16(lVal).littleEndian
                var r = toInt16(rVal).littleEndian
                withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
                withUnsafeBytes(of: &r) { out.append(contentsOf: $0) }
            }
        }

        return out
    }
}
