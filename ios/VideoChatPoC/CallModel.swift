import Foundation
import Observation
@preconcurrency import WebRTC

@MainActor
@Observable
final class CallModel {
    enum Phase: Equatable {
        case idle, permissions, signaling, waiting, negotiating, connected, disconnected, ending

        var label: String {
            switch self {
            case .idle: "接続していません"
            case .permissions: "カメラとマイクを準備中"
            case .signaling: "シグナリングに接続中"
            case .waiting: "相手の参加を待っています"
            case .negotiating: "メディア経路を確認中"
            case .connected: "接続済み"
            case .disconnected: "接続の回復を待っています"
            case .ending: "通話を終了中"
            }
        }
    }

    @MainActor
    private final class Trial {
        var record: Attempt
        var revision = 0
        let started = ContinuousClock.now
        var ready: ContinuousClock.Instant?
        var connected: ContinuousClock.Instant?
        var peer: MediaPeer?
        var socket: SignalingSocket?
        var receiveTask: Task<Void, Never>?
        var sendTask: Task<Void, Never>?
        var mediaTask: Task<Void, Never>?
        var statsTask: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var finishDeadline: Task<Void, Never>?
        var outbound: AsyncStream<SignalMessage>.Continuation?
        var events: AsyncStream<MediaEvent>.Continuation?
        var localCandidates: [WireCandidate] = []
        var remoteCandidates: [WireCandidate] = []
        var hasSentDescription = false
        var accumulator = StatsAccumulator()
        var statsInFlight = false
        var previousPair: CandidatePair?
        var pairNumber = 0
        var rawPairs: [PairAddresses] = []
        var ending = false
        var cleanedUp = false

        init(record: Attempt) { self.record = record }
    }

    private let store: AttemptStore
    let recording = RecordingControl()
    private var trial: Trial?
    private var latestRaw: AttemptExport.UnmaskedAttempt?
    private(set) var phase = Phase.idle
    private(set) var mode = CallMode.direct
    private(set) var turnConfigured = false
    private(set) var status: String?
    private(set) var logError: String?
    private(set) var localVideo: RTCVideoTrack?
    private(set) var remoteVideo: RTCVideoTrack?
    private(set) var microphoneOn = true
    private(set) var cameraOn = true
    private(set) var changingCamera = false
    private(set) var iceState: IceState?
    private(set) var peerState: PeerState?
    private(set) var metrics = CallMetrics()
    private(set) var connectionMilliseconds: Int?
    private(set) var callMilliseconds: Int?
    private(set) var iceErrorCodes: [Int] = []
    private(set) var attempts: [Attempt] = []
    var hasUnmaskedLatest: Bool { latestRaw != nil }

    init() {
        let base = URL.applicationSupportDirectory.appending(path: "VideoChatPoC/Attempts", directoryHint: .isDirectory)
        store = AttemptStore(directory: base)
    }

    func loadLogs() async {
        do {
            let loaded = try await store.load()
            // An attempt already finished in this process may still be writing its file.
            var merged = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
            for attempt in attempts { merged[attempt.id] = attempt }
            let currentID = trial?.record.id
            attempts = merged.values.filter { $0.id != currentID }.sorted { $0.startedAt > $1.startedAt }
            logError = nil
        } catch {
            logError = "検証ログを読み込めませんでした"
        }
    }

    func export(includeRecentIP: Bool) throws -> Data {
        let export = AttemptExport(attempts: attempts, unmaskedLatestAttempt: includeRecentIP ? latestRaw : nil)
        return try AttemptExport.encoder().encode(export)
    }

    func start(_ settings: CallSettings) -> Bool {
        guard trial == nil else { return false }
        do {
            let url = try settings.validate()
            let record = Attempt(id: UUID(), startedAt: .now, mode: settings.mode, network: settings.network,
                                 profile: settings.profile, turnConfigured: settings.hasTURN)
            let current = Trial(record: record)
            trial = current
            mode = settings.mode
            turnConfigured = settings.hasTURN
            phase = .permissions
            status = nil
            localVideo = nil
            remoteVideo = nil
            microphoneOn = true
            cameraOn = true
            changingCamera = false
            iceState = nil
            peerState = nil
            metrics = CallMetrics()
            iceErrorCodes = []
            connectionMilliseconds = nil
            callMilliseconds = nil
            save(current)
            current.receiveTask = Task { [weak self, weak current] in
                guard let self, let current else { return }
                do {
                    try await self.run(current, settings: settings, url: url)
                } catch is CancellationError {
                    // Termination already owns cleanup.
                } catch {
                    guard self.active(current) else { return }
                    self.finish(current, error: error as? CallError ?? CallError("rtc_setup"))
                }
            }
            return true
        } catch {
            status = (error as? CallError)?.message
            return false
        }
    }

    private func run(_ current: Trial, settings: CallSettings, url: URL) async throws {
        try await MediaPeer.checkPermissions()
        guard active(current) else { return }
        let events = AsyncStream<MediaEvent>.makeStream()
        current.events = events.continuation
        let peer = try MediaPeer(settings: settings) { event in events.continuation.yield(event) }
        current.peer = peer
        recording.bind(to: peer)
        current.mediaTask = Task { [weak self, weak current] in
            for await event in events.stream {
                guard let self, let current, self.active(current) else { return }
                self.handle(event, trial: current)
            }
        }
        try await peer.setCamera(true)
        guard active(current) else { return }
        localVideo = peer.localVideo
        iceState = .new
        peerState = .new
        phase = .signaling
        setDeadline(for: current, seconds: 10, code: "signaling_timeout")
        let socket = SignalingSocket(url: url)
        current.socket = socket
        let messages = AsyncStream<SignalMessage>.makeStream()
        current.outbound = messages.continuation
        current.sendTask = Task { [weak self, weak current] in
            for await message in messages.stream {
                guard let self, let current, self.active(current) else { return }
                do {
                    try await socket.send(message)
                } catch {
                    if self.active(current) {
                        self.finish(current, error: error as? CallError ?? CallError("signaling_connection"))
                    }
                    return
                }
            }
        }
        current.outbound?.yield(SignalMessage(type: "join", roomId: settings.roomID, mode: settings.mode))
        while active(current) {
            let message = try await socket.receive()
            guard active(current) else { return }
            try await receive(message, trial: current, peer: peer)
        }
    }

    private func receive(_ message: SignalMessage, trial current: Trial, peer: MediaPeer) async throws {
        switch message.type {
        case "joined":
            guard phase == .signaling else { throw CallError("signaling_protocol") }
            phase = .waiting
            setDeadline(for: current, seconds: 125, code: "peer_wait_timeout")
        case "ready":
            guard phase == .waiting, let sessionID = message.sessionId, let role = message.role,
                  role == "caller" || role == "callee" else { throw CallError("signaling_protocol") }
            current.ready = .now
            current.record.sessionId = sessionID
            current.record.role = role
            phase = .negotiating
            setDeadline(for: current, seconds: 30, code: "ice_timeout")
            save(current)
            startSampling(current)
            if role == "caller" {
                if peer.createRecordingChannel() { recording.setChannelOpen(true) }
                try await sendSDP("offer", trial: current, peer: peer)
            }
        case "offer", "answer":
            guard current.ready != nil, let sdp = message.sdp else { throw CallError("invalid_sdp") }
            try await peer.remoteDescription(message.type, sdp: sdp)
            for candidate in current.remoteCandidates {
                guard active(current) else { return }
                try await peer.addCandidate(candidate)
            }
            current.remoteCandidates.removeAll()
            if message.type == "offer" { try await sendSDP("answer", trial: current, peer: peer) }
        case "candidate":
            guard current.ready != nil, let sdp = message.candidate, let index = message.sdpMLineIndex else {
                throw CallError("invalid_candidate")
            }
            let candidate = WireCandidate(sdp: sdp, mid: message.sdpMid, index: index)
            if peer.hasRemoteDescription {
                try await peer.addCandidate(candidate)
            } else {
                guard current.remoteCandidates.count < 512 else { throw CallError("invalid_candidate") }
                current.remoteCandidates.append(candidate)
            }
        case "peer-left":
            finish(current, error: CallError("peer_left"))
        case "error":
            throw CallError.server(message.code)
        default:
            throw CallError("signaling_protocol")
        }
    }

    private func sendSDP(_ type: String, trial current: Trial, peer: MediaPeer) async throws {
        guard active(current) else { return }
        let sdp = try await peer.localDescription(type)
        guard active(current) else { return }
        current.outbound?.yield(SignalMessage(type: type, sdp: sdp))
        current.hasSentDescription = true
        for candidate in current.localCandidates { current.outbound?.yield(candidate.message) }
        current.localCandidates.removeAll()
    }

    private func handle(_ event: MediaEvent, trial current: Trial) {
        switch event {
        case .candidate(let candidate):
            if current.hasSentDescription {
                current.outbound?.yield(candidate.message)
            } else {
                current.localCandidates.append(candidate)
            }
        case .remoteVideo(let video):
            remoteVideo = video.track
            current.peer?.updateRecordingVideo(video.track)
        case .recordingChannel(let remote):
            if current.peer?.acceptRecordingChannel(remote.channel) == true { recording.setChannelOpen(true) }
        case .recordingChannelState(let isOpen):
            recording.setChannelOpen(isOpen)
        case .recordingMessage(let message):
            recording.receive(message)
        case .gatherError(let code):
            if !iceErrorCodes.contains(code) {
                iceErrorCodes.append(code)
                current.record.iceErrorCodes = iceErrorCodes
                save(current)
            }
        case .ice(let state):
            iceState = state
            if state == .failed { finish(current, error: CallError("ice_failed")) }
        case .peer(let state):
            peerState = state
            switch state {
            case .connected:
                if let ready = current.ready, current.connected == nil {
                    let now = ContinuousClock.now
                    current.connected = now
                    connectionMilliseconds = Self.milliseconds(ready.duration(to: now))
                    current.record.connectionMilliseconds = connectionMilliseconds
                    current.record.outcome = .success
                    save(current)
                }
                phase = .connected
                recording.setConnected(true)
                current.deadline?.cancel()
                requestSample(current)
            case .disconnected where current.connected != nil:
                phase = .disconnected
                recording.setConnected(false)
                setDeadline(for: current, seconds: 10, code: "media_disconnected")
            case .failed:
                finish(current, error: CallError("ice_failed"))
            default:
                break
            }
        }
    }

    private func active(_ current: Trial) -> Bool { trial === current && !current.ending }

    private func setDeadline(for current: Trial, seconds: Int, code: String) {
        current.deadline?.cancel()
        current.deadline = Task { [weak self, weak current] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let current, self.active(current) else { return }
            self.finish(current, error: CallError(code))
        }
    }

    private func startSampling(_ current: Trial) {
        current.statsTask = Task { [weak self, weak current] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let current, self.active(current) else { return }
                self.requestSample(current)
                if let connected = current.connected {
                    self.callMilliseconds = Self.milliseconds(connected.duration(to: .now))
                }
            }
        }
    }

    private func requestSample(_ current: Trial, final: Bool = false) {
        guard final || !current.statsInFlight else { return }
        current.statsInFlight = true
        current.peer?.statistics { [weak self, weak current] report in
            Task { @MainActor in
                guard let self, let current, self.trial === current, !current.cleanedUp else { return }
                current.statsInFlight = false
                self.consume(report, trial: current)
                if final { self.completeFinish(current) }
            }
        }
    }

    private func consume(_ report: StatsReport, trial current: Trial) {
        metrics = current.accumulator.consume(report)
        let pair = metrics.pair
        current.record.sentBytes = metrics.sentBytes
        current.record.receivedBytes = metrics.receivedBytes
        if let connected = current.connected, !current.ending {
            current.record.callMilliseconds = Self.milliseconds(connected.duration(to: .now))
        }
        if current.previousPair != pair {
            current.previousPair = pair
            let number: Int?
            if let pair {
                current.pairNumber += 1
                number = current.pairNumber
                if pair.local.address != nil || pair.remote.address != nil {
                    current.rawPairs.append(PairAddresses(pairNumber: current.pairNumber,
                                                          localAddress: pair.local.address, remoteAddress: pair.remote.address))
                }
            } else {
                number = nil
            }
            current.record.routes.append(RouteObservation(
                elapsedMilliseconds: Self.milliseconds(current.started.duration(to: .now)),
                pairNumber: number, route: pair?.route,
                local: pair.map { CandidateLog($0.local) }, remote: pair.map { CandidateLog($0.remote) }
            ))
            if !current.ending { save(current) }
        }
        if (mode == .direct && pair?.route == .relay) || (mode == .relay && pair?.route == .p2p) {
            let error = CallError("ice_policy_mismatch")
            if current.ending {
                current.record.outcome = .failure
                current.record.endReason = error.code
                status = error.message
            } else {
                finish(current, error: error)
            }
        }
    }

    func toggleMicrophone() {
        guard let current = trial, active(current), let peer = current.peer else { return }
        microphoneOn.toggle()
        peer.setMicrophone(microphoneOn)
    }

    func toggleCamera() {
        guard let current = trial, active(current), let peer = current.peer, !changingCamera else { return }
        let target = !cameraOn
        changingCamera = true
        Task {
            defer { if self.active(current) { self.changingCamera = false } }
            do {
                try await peer.setCamera(target)
                if active(current) { cameraOn = target }
            } catch {
                if active(current) { status = (error as? CallError ?? CallError("camera_capture")).message }
            }
        }
    }

    func end(background: Bool = false) {
        guard let current = trial, active(current) else { return }
        finish(current, error: CallError(background ? "background" : "user_ended"), immediate: background)
    }

    private func finish(_ current: Trial, error: CallError, immediate: Bool = false) {
        guard active(current) else { return }
        current.ending = true
        recording.endCall()
        current.deadline?.cancel()
        current.statsTask?.cancel()
        current.outbound?.finish()
        current.events?.finish()
        current.receiveTask?.cancel()
        current.sendTask?.cancel()
        current.mediaTask?.cancel()
        current.socket?.close()
        phase = .ending
        status = error.message
        let record = current.record
        current.record.endedAt = .now
        current.record.endReason = error.code
        current.record.nativeErrorCode = error.nativeCode
        if let connected = current.connected {
            callMilliseconds = Self.milliseconds(connected.duration(to: .now))
            current.record.callMilliseconds = callMilliseconds
        }
        if error.code == "ice_policy_mismatch" {
            current.record.outcome = .failure
        } else if record.outcome != .success {
            current.record.outcome = switch error.code {
            case "user_ended": .cancelled
            case "background": .interrupted
            default: .failure
            }
        }

        guard !immediate, current.ready != nil, current.peer != nil else {
            completeFinish(current)
            return
        }
        requestSample(current, final: true)
        current.finishDeadline = Task { [weak self, weak current] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self, let current else { return }
            self.completeFinish(current)
        }
    }

    private func completeFinish(_ current: Trial) {
        guard trial === current, !current.cleanedUp else { return }
        current.cleanedUp = true
        current.finishDeadline?.cancel()
        localVideo = nil
        remoteVideo = nil
        latestRaw = current.rawPairs.isEmpty ? nil : AttemptExport.UnmaskedAttempt(
            attemptId: current.record.id, pairAddresses: current.rawPairs
        )
        attempts.insert(current.record, at: 0)
        save(current)
        Task {
            await current.peer?.close()
            if trial === current {
                trial = nil
                phase = .idle
            }
        }
    }

    private func save(_ current: Trial) {
        current.revision += 1
        let record = current.record
        let revision = current.revision
        Task {
            do {
                try await store.save(record, revision: revision)
            } catch {
                logError = "検証ログを保存できませんでした"
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}
