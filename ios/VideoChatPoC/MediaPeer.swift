import AVFoundation
import Foundation
@preconcurrency import WebRTC

struct WireCandidate: Sendable {
    let sdp: String
    let mid: String?
    let index: Int32

    init(sdp: String, mid: String?, index: Int32) {
        self.sdp = sdp
        self.mid = mid
        self.index = index
    }

    var message: SignalMessage {
        SignalMessage(type: "candidate", candidate: sdp, sdpMid: mid, sdpMLineIndex: index)
    }
}

enum IceState: String, Sendable {
    case new, checking, connected, completed, failed, disconnected, closed, unknown
    init(_ native: RTCIceConnectionState) {
        self = switch native {
        case .new: .new
        case .checking: .checking
        case .connected: .connected
        case .completed: .completed
        case .failed: .failed
        case .disconnected: .disconnected
        case .closed: .closed
        default: .unknown
        }
    }
}

enum PeerState: String, Sendable {
    case new, connecting, connected, disconnected, failed, closed, unknown
    init(_ native: RTCPeerConnectionState) {
        self = switch native {
        case .new: .new
        case .connecting: .connecting
        case .connected: .connected
        case .disconnected: .disconnected
        case .failed: .failed
        case .closed: .closed
        @unknown default: .unknown
        }
    }
}

// WebRTC owns the track. The delegate only transfers a reference for main-actor rendering.
struct RemoteVideo: @unchecked Sendable {
    let track: RTCVideoTrack
}

enum MediaEvent: Sendable {
    case candidate(WireCandidate)
    case ice(IceState)
    case peer(PeerState)
    case remoteVideo(RemoteVideo)
    case gatherError(Int)
}

private final class MediaDelegate: NSObject, RTCPeerConnectionDelegate, Sendable {
    private let publish: @Sendable (MediaEvent) -> Void
    init(publish: @escaping @Sendable (MediaEvent) -> Void) { self.publish = publish }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        publish(.candidate(WireCandidate(sdp: candidate.sdp, mid: candidate.sdpMid, index: candidate.sdpMLineIndex)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        publish(.ice(IceState(newState)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        publish(.peer(PeerState(newState)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver,
                        streams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCVideoTrack { publish(.remoteVideo(RemoteVideo(track: track))) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didFailToGatherIceCandidate event: RTCIceCandidateErrorEvent) {
        publish(.gatherError(Int(event.errorCode)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

@MainActor
final class MediaPeer {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.categoryOptions.insert(.defaultToSpeaker)
        RTCAudioSessionConfiguration.setWebRTC(audio)
        return RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
    }()

    private let pc: RTCPeerConnection
    private let delegate: MediaDelegate
    private let capturer: RTCCameraVideoCapturer
    private let audio: RTCAudioTrack
    let localVideo: RTCVideoTrack
    var hasRemoteDescription: Bool { pc.remoteDescription != nil }
    private var stopped = false

    init(settings: CallSettings, publish: @escaping @Sendable (MediaEvent) -> Void) throws {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.iceTransportPolicy = settings.mode == .relay ? .relay : .all
        config.iceServers = [RTCIceServer(urlStrings: settings.stunURLs)]
        if settings.hasTURN {
            config.iceServers.append(RTCIceServer(urlStrings: settings.turnURLs,
                                                  username: settings.turnUser,
                                                  credential: settings.turnPassword))
        }
        delegate = MediaDelegate(publish: publish)
        let factory = Self.factory
        guard let pc = factory.peerConnection(with: config, constraints: Self.constraints, delegate: delegate) else {
            throw CallError("rtc_setup")
        }
        self.pc = pc
        let source = factory.videoSource()
        source.adaptOutputFormat(toWidth: 640, height: 480, fps: 24)
        capturer = RTCCameraVideoCapturer(delegate: source)
        localVideo = factory.videoTrack(with: source, trackId: "camera")
        audio = factory.audioTrack(with: factory.audioSource(with: Self.constraints), trackId: "microphone")
        guard pc.add(audio, streamIds: ["media"]) != nil, pc.add(localVideo, streamIds: ["media"]) != nil else {
            pc.close()
            throw CallError("rtc_setup")
        }
    }

    private static var constraints: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }

    static func checkPermissions() async throws {
        let cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
        guard cameraAllowed else { throw CallError("camera_permission") }
        try Task.checkCancellation()
        let micAllowed = await AVAudioApplication.requestRecordPermission()
        guard micAllowed else { throw CallError("microphone_permission") }
    }

    func setMicrophone(_ enabled: Bool) {
        audio.isEnabled = enabled && !stopped
    }

    func setCamera(_ enabled: Bool) async throws {
        guard !stopped else { throw CancellationError() }
        guard enabled else {
            localVideo.isEnabled = false
            await capturer.stopCapture()
            return
        }
        let devices = RTCCameraVideoCapturer.captureDevices()
        guard let device = devices.first(where: { $0.position == .front }) ?? devices.first else {
            throw CallError("camera_unavailable")
        }
        let targetFPS = 24
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        let supported = formats.filter { format in
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(targetFPS) && $0.maxFrameRate >= Double(targetFPS) }
        }
        guard let format = supported.min(by: { formatScore($0) < formatScore($1) }) else {
            throw CallError("camera_unavailable")
        }
        do {
            try await capturer.startCapture(with: device, format: format, fps: targetFPS)
        } catch {
            throw CallError("camera_capture", nativeCode: (error as NSError).code)
        }
        guard !stopped else { throw CancellationError() }
        localVideo.isEnabled = true
    }

    private func formatScore(_ format: AVCaptureDevice.Format) -> Int {
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return abs(Int(size.width) - 640) + abs(Int(size.height) - 480)
    }

    func localDescription(_ type: String) async throws -> String {
        guard !stopped else { throw CancellationError() }
        do {
            let sdp = try await (type == "offer" ? pc.offer(for: Self.constraints) : pc.answer(for: Self.constraints))
            guard !stopped else { throw CancellationError() }
            try await pc.setLocalDescription(sdp)
            return sdp.sdp
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CallError("rtc_negotiation", nativeCode: (error as NSError).code)
        }
    }

    func remoteDescription(_ type: String, sdp: String) async throws {
        guard !stopped else { throw CancellationError() }
        do {
            try await pc.setRemoteDescription(RTCSessionDescription(type: type == "offer" ? .offer : .answer, sdp: sdp))
        } catch {
            throw CallError("rtc_negotiation", nativeCode: (error as NSError).code)
        }
    }

    func addCandidate(_ candidate: WireCandidate) async throws {
        guard !stopped else { throw CancellationError() }
        do {
            try await pc.add(RTCIceCandidate(sdp: candidate.sdp, sdpMLineIndex: candidate.index, sdpMid: candidate.mid))
        } catch {
            throw CallError("invalid_candidate", nativeCode: (error as NSError).code)
        }
    }

    func statistics(publish: @escaping @Sendable (StatsReport) -> Void) {
        guard !stopped else { return }
        pc.statistics { report in
            let stats = report.statistics.mapValues { native in
                let values = native.values.compactMapValues { value -> StatValue? in
                    if let string = value as? String { return .text(string) }
                    if let number = value as? NSNumber { return .number(number.doubleValue) }
                    return nil
                }
                return Stat(type: native.type, values: values)
            }
            publish(StatsReport(seconds: report.timestamp_us / 1_000_000, stats: stats))
        }
    }

    func close() async {
        guard !stopped else { return }
        stopped = true
        audio.isEnabled = false
        localVideo.isEnabled = false
        pc.delegate = nil
        pc.close()
        await capturer.stopCapture()
    }
}
