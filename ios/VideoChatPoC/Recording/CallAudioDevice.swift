import AVFoundation
import Foundation
import OSLog
@preconcurrency import WebRTC

/// Runs the voice-processing audio unit on WebRTC's audio-device thread.
final class CallAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    private let session = AVAudioSession.sharedInstance()
    private let callbackLock = NSLock()
    private var callbackDelegate: RTCAudioDeviceDelegate?
    private var unit: AUAudioUnit?
    private var observations: [NSObjectProtocol] = []
    private var interrupted = false
    private var sessionActive = false
    private var bufferDuration: TimeInterval = 0.01
    private let tap: CallAudioTap
    private let logger = Logger(subsystem: "VideoChatPoC", category: "CallAudio")

    private(set) var isPlaying = false
    private(set) var isRecording = false
    private(set) var deviceInputSampleRate = 48_000.0
    var deviceOutputSampleRate: Double { deviceInputSampleRate }
    var inputIOBufferDuration: TimeInterval { bufferDuration }
    var outputIOBufferDuration: TimeInterval { bufferDuration }
    var inputNumberOfChannels: Int { 1 }
    var outputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { session.inputLatency }
    var outputLatency: TimeInterval { session.outputLatency }
    var isInitialized: Bool { audioDelegate != nil }
    var isPlayoutInitialized: Bool { isInitialized }
    var isRecordingInitialized: Bool { isInitialized }

    private var audioDelegate: RTCAudioDeviceDelegate? {
        get { callbackLock.withLock { callbackDelegate } }
        set { callbackLock.withLock { callbackDelegate = newValue } }
    }

    init(tap: CallAudioTap) { self.tap = tap }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        guard !isInitialized else { return true }
        audioDelegate = delegate
        subscribe()
        return true
    }

    func terminateDevice() -> Bool {
        isPlaying = false
        isRecording = false
        stopHardware()
        deactivateSession()
        audioDelegate = nil
        observations.forEach(NotificationCenter.default.removeObserver)
        observations.removeAll()
        interrupted = false
        return true
    }

    func initializePlayout() -> Bool { isInitialized }
    func initializeRecording() -> Bool { isInitialized }

    func startPlayout() -> Bool {
        isPlaying = true
        guard rebuildIfNeeded(force: true) else { isPlaying = false; return false }
        return true
    }

    func startRecording() -> Bool {
        isRecording = true
        guard rebuildIfNeeded(force: true) else { isRecording = false; return false }
        return true
    }

    func stopPlayout() -> Bool {
        isPlaying = false
        return rebuildIfNeeded(force: true)
    }

    func stopRecording() -> Bool {
        isRecording = false
        return rebuildIfNeeded(force: true)
    }

    private func stopHardware() {
        guard let unit else { return }
        if unit.isRunning { unit.stopHardware() }
        if unit.renderResourcesAllocated { unit.deallocateRenderResources() }
        self.unit = nil
        audioDelegate?.notifyAudioInputInterrupted()
        audioDelegate?.notifyAudioOutputInterrupted()
    }

    private func deactivateSession() {
        guard sessionActive else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        sessionActive = false
    }

    private func rebuildIfNeeded(force: Bool) -> Bool {
        guard let delegate = audioDelegate else { return false }
        guard !interrupted, isPlaying || isRecording else {
            stopHardware()
            if !interrupted { deactivateSession() }
            return true
        }
        if !force, unit?.isRunning == true, deviceInputSampleRate == session.sampleRate,
           bufferDuration == session.ioBufferDuration {
            delegate.notifyAudioInputParametersChange()
            delegate.notifyAudioOutputParametersChange()
            return true
        }

        stopHardware()
        do {
            if !sessionActive {
                try session.setCategory(.playAndRecord, mode: .voiceChat,
                                        options: [.defaultToSpeaker, .allowBluetoothHFP])
                try? session.setPreferredSampleRate(delegate.preferredInputSampleRate)
                try? session.setPreferredIOBufferDuration(delegate.preferredInputIOBufferDuration)
                try session.setActive(true)
                sessionActive = true
            }
            let sampleRate = session.sampleRate
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                                            channels: 1, interleaved: true) else { return false }
            let device = try AUAudioUnit(componentDescription: AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0, componentFlagsMask: 0
            ))
            device.isInputEnabled = isRecording
            device.isOutputEnabled = isPlaying
            device.maximumFramesToRender = 4096
            deviceInputSampleRate = sampleRate
            bufferDuration = session.ioBufferDuration
            let tap = self.tap

            if isRecording {
                try device.outputBusses[1].setFormat(format)
                let deliver = delegate.deliverRecordedData
                let render = device.renderBlock
                let copyInput: RTCAudioDeviceRenderRecordedDataBlock = { flags, time, bus, frames, list, _ in
                    let result = render(flags, time, frames, bus, list, nil)
                    if result == noErr {
                        tap.capture(list.pointee.mBuffers, frames: frames, rate: sampleRate,
                                    time: time.pointee, side: .local)
                    }
                    return result
                }
                device.inputHandler = { flags, time, frames, bus in
                    _ = deliver(flags, time, bus, frames, nil, nil, copyInput)
                }
            }
            if isPlaying {
                try device.inputBusses[0].setFormat(format)
                let getPlayout = delegate.getPlayoutData
                device.outputProvider = { flags, time, frames, bus, list in
                    let result = getPlayout(flags, time, bus, frames, list)
                    if result == noErr {
                        tap.capture(list.pointee.mBuffers, frames: frames, rate: sampleRate,
                                    time: time.pointee, side: .remote)
                    }
                    return result
                }
            }
            delegate.notifyAudioInputParametersChange()
            delegate.notifyAudioOutputParametersChange()
            try device.allocateRenderResources()
            do {
                try device.startHardware()
            } catch {
                device.deallocateRenderResources()
                throw error
            }
            unit = device
            return true
        } catch {
            logger.error("Voice audio setup failed: \((error as NSError).code)")
            deactivateSession()
            return false
        }
    }

    private func subscribe() {
        let center = NotificationCenter.default
        observations = [
            center.addObserver(forName: AVAudioSession.routeChangeNotification,
                               object: session, queue: nil) { [weak self] _ in
                self?.onDeviceThread { _ = $0.rebuildIfNeeded(force: false) }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification,
                               object: session, queue: nil) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let event = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                self?.onDeviceThread { device in
                    device.interrupted = event == .began
                    device.sessionActive = false
                    _ = device.rebuildIfNeeded(force: true)
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                               object: session, queue: nil) { [weak self] _ in
                self?.onDeviceThread { device in
                    device.sessionActive = false
                    _ = device.rebuildIfNeeded(force: true)
                }
            },
        ]
    }

    private func onDeviceThread(_ action: @escaping @Sendable (CallAudioDevice) -> Void) {
        audioDelegate?.dispatchAsync { [weak self] in
            guard let self, self.isInitialized else { return }
            action(self)
        }
    }
}

final class CallAudioTap: @unchecked Sendable {
    private let lock = NSLock()
    private var destination: CallMovieWriter?
    private var microphoneOn = true

    func route(to writer: CallMovieWriter?) { lock.withLock { destination = writer } }
    func enableMicrophone(_ on: Bool) { lock.withLock { microphoneOn = on } }

    func capture(_ buffer: AudioBuffer, frames: UInt32, rate: Double,
                 time: AudioTimeStamp, side: CallMovieWriter.Side) {
        guard lock.try() else { return }
        let target = side == .remote || microphoneOn ? destination : nil
        lock.unlock()
        guard let target, let pcm = buffer.mData else { return }
        let count = min(Int(frames), Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size)
        guard count > 0 else { return }
        let hostTime = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : mach_absolute_time()
        target.captureAudio(pcm, frames: count, rate: rate, hostTime: hostTime, side: side)
    }
}
