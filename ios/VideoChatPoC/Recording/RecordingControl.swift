import Foundation
import Observation
import UIKit
@preconcurrency import WebRTC

struct RecordingMessage: Codable, Sendable {
    static let channelLabel = "videochat-recording-v1"
    enum Action: String, Codable { case hello, request, allow, decline, started, stop, stopped }
    let action: Action
    var id: UUID?
}

// Callbacks carry this reference to the main actor so it can attach its delegate.
struct RemoteRecordingChannel: @unchecked Sendable {
    let channel: RTCDataChannel
}

final class RecordingChannelDelegate: NSObject, RTCDataChannelDelegate, Sendable {
    private let publish: @Sendable (MediaEvent) -> Void

    init(publish: @escaping @Sendable (MediaEvent) -> Void) { self.publish = publish }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState != .connecting {
            publish(.recordingChannelState(dataChannel.readyState == .open))
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, buffer.data.count <= 256,
              let message = try? JSONDecoder().decode(RecordingMessage.self, from: buffer.data) else { return }
        publish(.recordingMessage(message))
    }
}

@MainActor
@Observable
final class RecordingControl {
    enum Stage: Equatable {
        case idle, requesting(UUID), incoming(UUID), waitingForRemote(UUID)
        case local(UUID), remote(UUID), stoppingRemote(UUID)

        var status: String? {
            switch self {
            case .idle: nil
            case .requesting: "相手の録画許可を待っています"
            case .incoming: "相手が通話の録画を希望しています"
            case .waitingForRemote: "録画を許可しました。相手が開始します"
            case .local: "録画中・このiPhoneに保存"
            case .remote: "相手が録画中"
            case .stoppingRemote: "相手に録画停止を通知しました"
            }
        }

        var emphasizesRecording: Bool {
            switch self {
            case .waitingForRemote, .local, .remote, .stoppingRemote: true
            default: false
            }
        }

        var canStop: Bool {
            switch self {
            case .requesting, .waitingForRemote, .local, .remote: true
            default: false
            }
        }
    }

    private weak var peer: MediaPeer?
    private var connected = false
    private var channelOpen = false
    private var supported = false
    private var pending: Task<Void, Never>?
    private var writer: CallMovieWriter?
    private(set) var stage = Stage.idle
    private(set) var saving = false
    private(set) var notice: String?
    private(set) var lastSaved: URL?

    var available: Bool { connected && channelOpen && supported }

    func bind(to peer: MediaPeer) {
        self.peer = peer
        if !saving { notice = nil }
    }

    func setConnected(_ value: Bool) {
        connected = value
        if !value { endRecording() }
    }

    func setChannelOpen(_ value: Bool) {
        guard channelOpen != value else { return }
        channelOpen = value
        if value {
            _ = send(.hello)
        } else {
            supported = false
            endRecording()
        }
    }

    func request() {
        guard available, stage == .idle, !saving else { return }
        let id = UUID()
        guard send(.request, id) else { notice = "録画の要求を送信できませんでした。"; return }
        notice = nil
        setStage(.requesting(id), timeout: 25)
    }

    func answer(allow: Bool) {
        guard case .incoming(let id) = stage else { return }
        guard allow, available else {
            _ = send(.decline, id)
            setStage(.idle)
            return
        }
        setStage(.waitingForRemote(id), timeout: 10)
        if !send(.allow, id) {
            setStage(.idle)
            notice = "録画の許可を送信できませんでした。"
        }
    }

    func stop() {
        switch stage {
        case .requesting(let id), .waitingForRemote(let id), .remote(let id):
            if send(.stop, id) {
                setStage(.stoppingRemote(id), timeout: 10)
            } else {
                notice = "録画の停止を確認できませんでした。"
            }
        case .local(let id):
            stopLocal(id)
        default: break
        }
    }

    func receive(_ message: RecordingMessage) {
        if message.action == .hello {
            if !supported {
                supported = true
                _ = send(.hello)
            }
            return
        }
        guard available, let id = message.id else { return }
        switch (message.action, stage) {
        case (.request, .idle) where !saving:
            notice = nil
            setStage(.incoming(id), timeout: 25)
        case (.request, _):
            _ = send(.decline, id)
        case (.allow, .requesting(id)):
            startLocal(id)
        case (.decline, .requesting(id)):
            setStage(.idle)
            notice = "相手が録画を許可しませんでした。"
        case (.decline, .stoppingRemote(id)):
            setStage(.idle)
        case (.started, .waitingForRemote(id)):
            setStage(.remote(id))
        case (.stop, .local(id)):
            stopLocal(id)
        case (.stop, .incoming(id)), (.stop, .requesting(id)):
            setStage(.idle)
            _ = send(.stopped, id)
        case (.stop, .waitingForRemote(id)), (.stop, .remote(id)), (.stop, .stoppingRemote(id)):
            setStage(.idle)
            _ = send(.stopped, id)
        case (.stopped, .waitingForRemote(id)), (.stopped, .remote(id)), (.stopped, .stoppingRemote(id)):
            setStage(.idle)
        default: break
        }
    }

    func endCall() {
        endRecording()
        connected = false
        channelOpen = false
        supported = false
        peer = nil
    }

    private func endRecording() {
        if case .local(let id) = stage {
            stopLocal(id)
        } else {
            switch stage {
            case .requesting(let id), .waitingForRemote(let id), .remote(let id), .stoppingRemote(let id):
                _ = send(.stop, id)
            case .incoming(let id):
                _ = send(.decline, id)
            default: break
            }
            setStage(.idle)
        }
    }

    private func startLocal(_ id: UUID) {
        guard let peer else { return }
        do {
            let writer = try CallMovieWriter { [weak self] in
                Task { @MainActor in
                    guard let self, self.stage == .local(id) else { return }
                    self.stopLocal(id)
                }
            }
            guard send(.started, id) else {
                writer.discard()
                throw RecordingFileError.unavailable
            }
            self.writer = writer
            peer.attachRecorder(writer)
            setStage(.local(id))
        } catch {
            _ = send(.stopped, id)
            setStage(.idle)
            notice = error.localizedDescription
        }
    }

    private func stopLocal(_ id: UUID) {
        peer?.detachRecorder()
        _ = send(.stopped, id)
        setStage(.idle)
        guard let writer else { return }
        self.writer = nil
        saving = true
        let background = RecordingBackgroundLease()
        Task {
            defer {
                saving = false
                background.end()
            }
            do {
                lastSaved = try await writer.finish()
                notice = "録画をこのiPhoneに保存しました。"
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func setStage(_ value: Stage, timeout: Int? = nil) {
        pending?.cancel()
        pending = nil
        stage = value
        guard let timeout else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, stage == value else { return }
            switch stage {
            case .requesting(let id), .waitingForRemote(let id):
                _ = send(.stop, id)
            case .incoming(let id):
                _ = send(.decline, id)
            case .stoppingRemote(let id):
                _ = send(.stop, id)
                notice = "録画の停止を確認できませんでした。"
                return
            default: break
            }
            setStage(.idle)
            notice = "録画の確認がタイムアウトしました。"
        }
    }

    private func send(_ action: RecordingMessage.Action, _ id: UUID? = nil) -> Bool {
        peer?.sendRecordingMessage(RecordingMessage(action: action, id: id)) ?? false
    }
}

@MainActor
private final class RecordingBackgroundLease {
    private var task: UIBackgroundTaskIdentifier = .invalid

    init() {
        task = UIApplication.shared.beginBackgroundTask(withName: "Finish call recording") { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        let previous = task
        task = .invalid
        UIApplication.shared.endBackgroundTask(previous)
    }
}
