import Foundation
import ScreenCaptureKit
import VideoToolbox
import AudioToolbox
import CoreMedia
import CoreVideo

public struct CaptureTarget: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let title: String
    public let width: Int
    public let height: Int
    public let isMain: Bool

    public init(id: UInt32, title: String, width: Int, height: Int, isMain: Bool) {
        self.id = id
        self.title = title
        self.width = width
        self.height = height
        self.isMain = isMain
    }
}

public final class ScreenEncoder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let videoQueue = DispatchQueue(label: "com.macmira.capture.video")
    private let audioQueue = DispatchQueue(label: "com.macmira.capture.audio")
    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var audioConverter: AudioConverterRef?
    private var audioOutputIsAAC = true
    private var pcmRingBuffer = Data()
    private var startPTS: CMTime?
    private let ptsLock = NSLock()
    private var encodedFrameCount: UInt64 = 0
    private var isRunning = false

    public var onEncodedFrame: (@Sendable (_ annexB: Data, _ pts90k: UInt64, _ isKeyframe: Bool) -> Void)?
    public var onEncodedAudio: (@Sendable (_ payload: Data, _ pts90k: UInt64) -> Void)?
    public var onLog: (@Sendable (String) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    public static func availableDisplays() async throws -> [CaptureTarget] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        return content.displays.enumerated().map { idx, display in
            let label = idx == 0 ? "Built-in / Primary Display" : "Display \(idx + 1)"
            return CaptureTarget(
                id: display.displayID,
                title: "\(label) (\(display.width)x\(display.height))",
                width: display.width,
                height: display.height,
                isMain: idx == 0
            )
        }
    }

    public func start(
        displayID: CGDirectDisplayID?,
        width: Int,
        height: Int,
        fps: Int,
        bitrateMbps: Int,
        useHighProfile: Bool,
        captureAudio: Bool = false,
        audioIsAAC: Bool = true
    ) async throws {
        stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "MacMira.Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display available to capture"])
        }

        try setupEncoder(width: width, height: height, fps: fps, bitrateMbps: bitrateMbps, useHighProfile: useHighProfile)

        self.audioOutputIsAAC = audioIsAAC
        self.pcmRingBuffer.removeAll()
        if captureAudio && audioIsAAC {
            try setupAACEncoder()
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = captureAudio
        if captureAudio {
            config.sampleRate = 48_000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        self.stream = stream
        ptsLock.withLock { startPTS = nil }
        self.encodedFrameCount = 0
        self.isRunning = true

        try await stream.startCapture()
        let audioLabel = captureAudio ? (audioIsAAC ? " + AAC 48kHz" : " + LPCM 48kHz") : ""
        onLog?("Capturing \(width)x\(height)@\(fps) fps (\(bitrateMbps) Mbps H.264\(audioLabel))")
    }

    public func stop() {
        isRunning = false
        if let stream {
            stream.stopCapture { _ in }
        }
        stream = nil

        if let session = compressionSession {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        compressionSession = nil

        if let conv = audioConverter {
            AudioConverterDispose(conv)
        }
        audioConverter = nil
        pcmRingBuffer.removeAll()
        ptsLock.withLock { startPTS = nil }
    }

    private func setupEncoder(width: Int, height: Int, fps: Int, bitrateMbps: Int, useHighProfile: Bool) throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )

        guard status == noErr, let session else {
            throw NSError(domain: "MacMira.Encoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Failed to create H.264 encoder (\(status))"])
        }

        let profile: CFString = useHighProfile
            ? kVTProfileLevel_H264_High_AutoLevel
            : kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
        let bitRate = max(1_500_000, bitrateMbps * 1_000_000)

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: max(1, fps) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitRate as CFNumber)
        let dataRateLimits: [Int] = [bitRate / 4, 1]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(session)
        self.compressionSession = session
    }

    private func setupAACEncoder() throws {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var converter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &converter)
        guard status == noErr, let converter else {
            throw NSError(domain: "MacMira.Audio", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Failed to create AAC encoder (\(status))"])
        }
        var bitrate: UInt32 = 192_000
        AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
        self.audioConverter = converter
    }

    private func relativePTS90k(for pts: CMTime) -> UInt64 {
        let base: CMTime = ptsLock.withLock {
            if let existing = startPTS {
                return existing
            }
            startPTS = pts
            return pts
        }
        let relSeconds = max(0.0, CMTimeGetSeconds(CMTimeSubtract(pts, base)))
        return UInt64(relSeconds * 90_000.0)
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isRunning else { return }
        if type == .screen {
            handleVideoSample(sampleBuffer)
        } else if type == .audio {
            handleAudioSample(sampleBuffer)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard let session = compressionSession else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        _ = relativePTS90k(for: pts)

        var flags: VTEncodeInfoFlags = []
        var properties: [CFString: Any] = [:]
        if encodedFrameCount == 0 {
            properties[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        }
        encodedFrameCount += 1

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: properties.isEmpty ? nil : (properties as CFDictionary),
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard let pcm16Interleaved = Self.extractInterleavedInt16Stereo(from: sampleBuffer),
              !pcm16Interleaved.isEmpty else {
            return
        }

        let pts90k = relativePTS90k(for: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        pcmRingBuffer.append(pcm16Interleaved)

        if audioOutputIsAAC {
            let frameBytes = 1024 * 4 // 1024 stereo 16-bit samples
            while pcmRingBuffer.count >= frameBytes {
                let chunk = Data(pcmRingBuffer.prefix(frameBytes))
                pcmRingBuffer.removeFirst(frameBytes)
                if let adts = encodeAACADTS(pcm16: chunk) {
                    onEncodedAudio?(adts, pts90k)
                }
            }
        } else {
            // WFD LPCM: 480 samples (10 ms at 48 kHz) = 1920 bytes big-endian 16-bit stereo.
            let frameBytes = 480 * 4
            while pcmRingBuffer.count >= frameBytes {
                let chunk = Data(pcmRingBuffer.prefix(frameBytes))
                pcmRingBuffer.removeFirst(frameBytes)
                var be = Data(capacity: frameBytes)
                chunk.withUnsafeBytes { raw in
                    let samples = raw.bindMemory(to: UInt16.self)
                    for s in samples {
                        be.append(UInt8((s >> 8) & 0xFF))
                        be.append(UInt8(s & 0xFF))
                    }
                }
                onEncodedAudio?(be, pts90k)
            }
        }
    }

    private func encodeAACADTS(pcm16: Data) -> Data? {
        guard let converter = audioConverter else { return nil }
        final class InputBox {
            var data: Data
            var consumed = false
            init(_ data: Data) { self.data = data }
        }
        let box = InputBox(pcm16)
        var outBuffer = [UInt8](repeating: 0, count: 4096)
        var ioOutputPacketCount: UInt32 = 1
        var packetDesc = AudioStreamPacketDescription()

        let status: OSStatus = outBuffer.withUnsafeMutableBytes { outRaw in
            var outList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(outRaw.count),
                    mData: outRaw.baseAddress
                )
            )
            return withUnsafeMutablePointer(to: &packetDesc) { descPtr in
                let userData = Unmanaged.passUnretained(box).toOpaque()
                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, _, inUserData in
                        guard let inUserData else { return -1 }
                        let input = Unmanaged<InputBox>.fromOpaque(inUserData).takeUnretainedValue()
                        if input.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        input.consumed = true
                        ioNumberDataPackets.pointee = UInt32(input.data.count / 4)
                        input.data.withUnsafeMutableBytes { raw in
                            ioData.pointee.mNumberBuffers = 1
                            ioData.pointee.mBuffers.mNumberChannels = 2
                            ioData.pointee.mBuffers.mDataByteSize = UInt32(raw.count)
                            ioData.pointee.mBuffers.mData = raw.baseAddress
                        }
                        return noErr
                    },
                    userData,
                    &ioOutputPacketCount,
                    &outList,
                    descPtr
                )
            }
        }

        guard status == noErr, ioOutputPacketCount > 0 else { return nil }
        let rawAACLen = Int(packetDesc.mDataByteSize)
        guard rawAACLen > 0, rawAACLen <= outBuffer.count else { return nil }

        // 7-byte ADTS header for AAC-LC, 48 kHz (freqIdx=3), stereo (chanCfg=2).
        let frameLen = rawAACLen + 7
        var adts = Data(capacity: frameLen)
        adts.append(0xFF)
        adts.append(0xF1) // MPEG-4, Layer 0, no CRC
        adts.append(UInt8(((2 - 1) << 6) | (3 << 2) | (2 >> 2)))
        adts.append(UInt8(((2 & 3) << 6) | ((frameLen >> 11) & 0x03)))
        adts.append(UInt8((frameLen >> 3) & 0xFF))
        adts.append(UInt8(((frameLen & 0x07) << 5) | 0x1F))
        adts.append(0xFC)
        adts.append(contentsOf: outBuffer[0..<rawAACLen])
        return adts
    }

    private static func extractInterleavedInt16Stereo(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = Int(asbd.mChannelsPerFrame)

        var bufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSize > 0 else { return nil }

        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty else { return nil }

        var out = Data(capacity: numFrames * 4)
        func floatToInt16(_ v: Float) -> Int16 {
            let clamped = max(-1.0, min(1.0, v))
            return Int16(clamped * 32767.0)
        }

        if isFloat {
            if isNonInterleaved && buffers.count >= 2,
               let leftPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
               let rightPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<numFrames {
                    var l = floatToInt16(leftPtr[i]).littleEndian
                    var r = floatToInt16(rightPtr[i]).littleEndian
                    withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
                    withUnsafeBytes(of: &r) { out.append(contentsOf: $0) }
                }
            } else if let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<numFrames {
                    let lVal = ptr[i * max(1, channels)]
                    let rVal = channels > 1 ? ptr[i * channels + 1] : lVal
                    var l = floatToInt16(lVal).littleEndian
                    var r = floatToInt16(rVal).littleEndian
                    withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
                    withUnsafeBytes(of: &r) { out.append(contentsOf: $0) }
                }
            }
        } else if asbd.mBitsPerChannel == 16, let ptr = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
            if channels >= 2 && !isNonInterleaved {
                out.append(UnsafeBufferPointer(start: ptr, count: numFrames * 2))
            } else {
                for i in 0..<numFrames {
                    var s = ptr[i].littleEndian
                    withUnsafeBytes(of: &s) { out.append(contentsOf: $0); out.append(contentsOf: $0) }
                }
            }
        }

        return out
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onLog?("ScreenCaptureKit stopped: \(error.localizedDescription)")
        onError?(error)
    }

    private static let compressionOutputCallback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
        guard status == noErr, let refcon, let sampleBuffer else { return }
        let encoder = Unmanaged<ScreenEncoder>.fromOpaque(refcon).takeUnretainedValue()
        encoder.handleEncodedSampleBuffer(sampleBuffer)
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isRunning else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pts90k = relativePTS90k(for: pts)

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        guard let annexB = Self.convertToAnnexB(sampleBuffer: sampleBuffer, isKeyframe: isKeyframe) else {
            return
        }
        onEncodedFrame?(annexB, pts90k, isKeyframe)
    }

    public static func convertToAnnexB(sampleBuffer: CMSampleBuffer, isKeyframe: Bool) -> Data? {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var output = Data()

        output.append(contentsOf: startCode)
        output.append(contentsOf: [0x09, 0xF0])

        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var parameterSetCount = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &parameterSetCount,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<parameterSetCount {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let ptr, size > 0 {
                    output.append(contentsOf: startCode)
                    output.append(ptr, count: size)
                }
            }
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == noErr, let dataPointer, totalLength > 4 else {
            return nil
        }

        var offset = 0
        while offset + 4 <= totalLength {
            var nalLength: UInt32 = 0
            memcpy(&nalLength, dataPointer.advanced(by: offset), 4)
            nalLength = CFSwapInt32BigToHost(nalLength)
            offset += 4
            guard nalLength > 0, offset + Int(nalLength) <= totalLength else {
                break
            }
            output.append(contentsOf: startCode)
            dataPointer.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: Int(nalLength)) { bytePtr in
                output.append(bytePtr, count: Int(nalLength))
            }
            offset += Int(nalLength)
        }

        return output
    }
}
