@preconcurrency import AVFoundation
import CoreImage
import Foundation
@preconcurrency import WebRTC

enum RecordingFileError: LocalizedError {
    case unavailable, empty, writeFailed

    var errorDescription: String? {
        switch self {
        case .unavailable: "録画を開始できませんでした。"
        case .empty: "録画が短すぎるため保存できませんでした。"
        case .writeFailed: "録画ファイルを保存できませんでした。"
        }
    }
}

enum RecordingFiles {
    static var directory: URL {
        URL.documentsDirectory.appending(path: "Recordings", directoryHint: .isDirectory)
    }

    static func prepareDirectory() throws -> URL {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var properties = URLResourceValues()
        properties.isExcludedFromBackup = true
        try folder.setResourceValues(properties)
        return folder
    }

    static func list() -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        return (files ?? []).filter { $0.pathExtension == "mp4" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

/// Producers replace the latest frame per side and buffer short PCM chunks.
/// Video composition, audio mixing and every writer operation run on one serial queue.
final class CallMovieWriter: @unchecked Sendable {
    enum Side { case local, remote }

    private struct Frame {
        let value: RTCVideoFrame
        let seconds: Double
    }

    private struct AudioChunk {
        let pcm: Data
        let frameCount: Int
        let rate: Double
        let start: Int
        var end: Int { start + Int(ceil(Double(frameCount) * Double(CallMovieWriter.rate) / rate)) }
    }

    private struct Inbox {
        var localAllowed = true
        var local: Frame?
        var remote: Frame?
        var audio: [AudioChunk] = []
        var accepting = true
    }

    private static let width = 960
    private static let height = 540
    private static let rate: Int32 = 48_000
    private static let audioBlock = 960
    private let queue = DispatchQueue(label: "VideoChatPoC.MovieWriter", qos: .userInitiated)
    private let lock = NSLock()
    private var inbox = Inbox()
    private let clockStart: Double
    private let writer: AVAssetWriter
    private let onFailure: @Sendable () -> Void
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput
    private let pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let pcmFormat: CMAudioFormatDescription
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private let tempURL: URL
    private let targetURL: URL
    private var timer: DispatchSourceTimer?
    private var lastVideoPTS = CMTime.invalid
    private var audioCursor = 0
    private var pendingAudio: [AudioChunk] = []

    init(directory: URL? = nil, onFailure: @escaping @Sendable () -> Void = {}) throws {
        let directory = try directory ?? RecordingFiles.prepareDirectory()
        self.onFailure = onFailure
        let id = UUID().uuidString
        let timestamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        tempURL = directory.appending(path: ".partial-\(id).mp4")
        targetURL = directory.appending(path: "Call-\(timestamp)-\(id.prefix(8)).mp4")
        writer = try AVAssetWriter(outputURL: tempURL, fileType: .mp4)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264.rawValue,
            AVVideoWidthKey: Self.width,
            AVVideoHeightKey: Self.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_200_000],
        ])
        audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 72_000,
        ])
        pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Self.width,
                kCVPixelBufferHeightKey as String: Self.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])

        var format = AudioStreamBasicDescription(
            mSampleRate: Double(Self.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var description: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &format, layoutSize: 0,
                layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &description) == noErr, let description else {
            throw RecordingFileError.unavailable
        }
        pcmFormat = description
        videoInput.expectsMediaDataInRealTime = true
        audioInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else { throw RecordingFileError.unavailable }
        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: tempURL)
            throw RecordingFileError.unavailable
        }
        writer.startSession(atSourceTime: .zero)
        clockStart = AVAudioTime.seconds(forHostTime: mach_absolute_time())

        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        timer.schedule(deadline: .now(), repeating: .milliseconds(67), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.encode(flush: false) }
        timer.resume()
    }

    func captureFrame(_ frame: RTCVideoFrame?, side: Side) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard inbox.accepting else { return }
        let entry = frame.map { Frame(value: $0, seconds: elapsed()) }
        switch side {
        case .local: if inbox.localAllowed { inbox.local = entry }
        case .remote: inbox.remote = entry
        }
    }

    func allowLocalVideo(_ allowed: Bool) {
        lock.withLock {
            inbox.localAllowed = allowed
            if !allowed { inbox.local = nil }
        }
    }

    func captureAudio(_ samples: UnsafeRawPointer, frames: Int, rate: Double, hostTime: UInt64, side: Side) {
        guard rate.isFinite, rate >= 8_000, rate <= 96_000, frames <= 4096, lock.try() else { return }
        defer { lock.unlock() }
        guard inbox.accepting, inbox.audio.count < 160 else { return }
        let seconds = AVAudioTime.seconds(forHostTime: hostTime) - clockStart
        guard abs(seconds - elapsed()) < 2 else { return }
        // Both directions use the audio unit's host clock. Muting is applied by CallAudioTap.
        let start = Int((seconds * Double(Self.rate)).rounded())
        inbox.audio.append(AudioChunk(pcm: Data(bytes: samples, count: frames * 2),
                                      frameCount: frames, rate: rate, start: start))
    }

    func finish() async throws -> URL {
        closeInbox()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.timer?.cancel()
                self.timer = nil
                self.encode(flush: true)
                guard self.writer.status == .writing, self.lastVideoPTS.isValid, self.audioCursor > 0 else {
                    let failure: RecordingFileError = self.writer.status == .failed ? .writeFailed : .empty
                    self.cancelOnQueue()
                    continuation.resume(throwing: failure)
                    return
                }
                self.videoInput.markAsFinished()
                self.audioInput.markAsFinished()
                self.writer.finishWriting {
                    do {
                        guard self.writer.status == .completed else { throw RecordingFileError.writeFailed }
                        try FileManager.default.setAttributes(
                            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                            ofItemAtPath: self.tempURL.path
                        )
                        try FileManager.default.moveItem(at: self.tempURL, to: self.targetURL)
                        continuation.resume(returning: self.targetURL)
                    } catch {
                        try? FileManager.default.removeItem(at: self.tempURL)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    func discard() {
        closeInbox()
        queue.async { self.cancelOnQueue() }
    }

    private func closeInbox() { lock.withLock { inbox.accepting = false } }

    private func cancelOnQueue() {
        timer?.cancel()
        timer = nil
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: tempURL)
    }

    private func elapsed() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) - clockStart }

    private func encode(flush: Bool) {
        guard writer.status == .writing else {
            if !flush, writer.status == .failed {
                timer?.cancel()
                timer = nil
                onFailure()
            }
            return
        }
        let now = elapsed()
        let snapshot = lock.withLock {
            let snapshot = (inbox.local, inbox.remote, inbox.audio)
            inbox.audio.removeAll(keepingCapacity: true)
            return snapshot
        }
        pendingAudio.append(contentsOf: snapshot.2)
        let audioLimit = Int(max(0, now - (flush ? 0 : 0.15)) * Double(Self.rate))
        let earliest = max(audioCursor, audioLimit - Int(Self.rate))
        pendingAudio.removeAll { $0.end <= earliest }
        appendAudio(until: audioLimit, flush: flush)

        let pts = CMTime(seconds: now, preferredTimescale: 600)
        guard videoInput.isReadyForMoreMediaData, !lastVideoPTS.isValid || pts > lastVideoPTS,
              let pool = pixelAdaptor.pixelBufferPool else { return }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return }
        let bounds = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        let left = CGRect(x: 0, y: 0, width: Self.width / 2, height: Self.height)
        let right = left.offsetBy(dx: left.width, dy: 0)
        var image = CIImage(color: .black).cropped(to: bounds)
        if let frame = snapshot.0, now - frame.seconds < 0.6, let local = self.image(frame.value, fittedIn: left) {
            image = local.composited(over: image)
        }
        if let frame = snapshot.1, now - frame.seconds < 0.6, let remote = self.image(frame.value, fittedIn: right) {
            image = remote.composited(over: image)
        }
        imageContext.render(image, to: pixelBuffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        if pixelAdaptor.append(pixelBuffer, withPresentationTime: lastVideoPTS.isValid ? pts : .zero) {
            lastVideoPTS = pts
        }
    }

    private func appendAudio(until limit: Int, flush: Bool) {
        while audioCursor < limit && audioInput.isReadyForMoreMediaData {
            let count = min(Self.audioBlock, limit - audioCursor)
            if count < Self.audioBlock && !flush { break }
            var mix = [Int32](repeating: 0, count: count)
            for chunk in pendingAudio {
                let start = max(audioCursor, chunk.start)
                let end = min(audioCursor + count, chunk.end)
                guard start < end else { continue }
                chunk.pcm.withUnsafeBytes { pcm in
                    let samples = pcm.bindMemory(to: Int16.self)
                    for position in start..<end {
                        let source = Int(Double(position - chunk.start) * chunk.rate / Double(Self.rate))
                        if source < samples.count {
                            mix[position - audioCursor] += Int32(samples[source]) * 3 / 4
                        }
                    }
                }
            }
            let pcm = mix.map { Int16(clamping: $0) }
            guard let sample = audioSample(pcm), audioInput.append(sample) else { break }
            audioCursor += count
            pendingAudio.removeAll { $0.end <= audioCursor }
        }
    }

    private func audioSample(_ pcm: [Int16]) -> CMSampleBuffer? {
        let length = pcm.count * 2
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = pcm.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Self.rate),
                                       presentationTimeStamp: CMTime(value: Int64(audioCursor), timescale: Self.rate),
                                       decodeTimeStamp: .invalid)
        var size = 2
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: pcmFormat,
            sampleCount: pcm.count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer) == noErr else { return nil }
        return buffer
    }

    private func image(_ frame: RTCVideoFrame, fittedIn tile: CGRect) -> CIImage? {
        let source: CIImage
        if let native = frame.buffer as? RTCCVPixelBuffer {
            let full = CIImage(cvPixelBuffer: native.pixelBuffer)
            let crop = CGRect(x: CGFloat(native.cropX),
                              y: full.extent.height - CGFloat(native.cropY + native.cropHeight),
                              width: CGFloat(native.cropWidth), height: CGFloat(native.cropHeight))
            source = full.cropped(to: crop)
        } else if let converted = Self.copyI420(frame.buffer.toI420()) {
            source = CIImage(cvPixelBuffer: converted)
        } else {
            return nil
        }

        let rotation: CGImagePropertyOrientation = switch frame.rotation.rawValue {
        case 90: .right
        case 180: .down
        case 270: .left
        default: .up
        }
        let rotated = source.oriented(rotation)
        let extent = rotated.extent
        guard !extent.isEmpty else { return nil }
        let scale = min(tile.width / extent.width, tile.height / extent.height)
        let normalized = rotated.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let resized = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return resized.transformed(by: CGAffineTransform(
            translationX: tile.midX - resized.extent.width / 2,
            y: tile.midY - resized.extent.height / 2
        ))
    }

    private static func copyI420(_ source: any RTCI420BufferProtocol) -> CVPixelBuffer? {
        let width = Int(source.width), height = Int(source.height)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                   nil, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<height {
            memcpy(y + row * yStride, source.dataY + row * Int(source.strideY), width)
        }
        for row in 0..<Int(source.chromaHeight) {
            let u = source.dataU + row * Int(source.strideU)
            let v = source.dataV + row * Int(source.strideV)
            for column in 0..<Int(source.chromaWidth) {
                uv[row * uvStride + 2 * column] = u[column]
                uv[row * uvStride + 2 * column + 1] = v[column]
            }
        }
        return buffer
    }
}

final class RecordingVideoSink: NSObject, RTCVideoRenderer {
    private let writer: CallMovieWriter
    private let side: CallMovieWriter.Side

    init(writer: CallMovieWriter, side: CallMovieWriter.Side) {
        self.writer = writer
        self.side = side
    }

    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) { writer.captureFrame(frame, side: side) }
}
