import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers
@preconcurrency import WebRTC

@main
struct VideoChatPoCApp: App {
    @State private var model = CallModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .task { await model.loadLogs() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { model.end(background: true) }
                }
        }
    }
}

private struct RootView: View {
    let model: CallModel
    @AppStorage("signalingServer") private var lastServer = "ws://localhost:8080/ws"
    @State private var settings = CallSettings()
    @State private var formError: String?
    @State private var showDebug = false
    @State private var didCopyWebInvitation = false

    var body: some View {
        NavigationStack {
            Group {
                if model.phase == .idle {
                    connection
                } else {
                    CallView(model: model)
                }
            }
            .navigationTitle(model.phase == .idle ? "VideoChat PoC" : "通話")
            .navigationBarTitleDisplayMode(model.phase == .idle ? .large : .inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("デバッグ", systemImage: "waveform.path.ecg") { showDebug = true }
                }
            }
            .navigationDestination(isPresented: $showDebug) { DebugView(model: model) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { RecordingStatus(control: model.recording) }
        .onAppear {
            if settings.server.isEmpty { settings.server = lastServer }
        }
        .onChange(of: settings.webInvitation) { _, _ in didCopyWebInvitation = false }
    }

    private var connection: some View {
        Form {
            Section("接続") {
                TextField("ws://192.168.1.10:8080/ws", text: $settings.server)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityLabel("シグナリングサーバーURL")
                TextField("ルームID", text: $settings.room)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                HStack {
                    Button("ルームIDを生成", systemImage: "key") {
                        do {
                            settings.room = try CallSettings.generateRoom()
                            formError = nil
                        } catch {
                            formError = (error as? CallError)?.message
                        }
                    }
                    Spacer()
                    if !settings.roomID.isEmpty {
                        ShareLink(item: settings.roomID) { Label("IDを共有", systemImage: "square.and.arrow.up") }
                    }
                }
                .buttonStyle(.borderless)
                Picker("検証モード", selection: $settings.mode) {
                    ForEach(CallMode.allCases) { Text($0.label).tag($0) }
                }
                if let invitation = settings.webInvitation {
                    Button("Web招待をコピー", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = invitation
                        didCopyWebInvitation = true
                    }
                    if didCopyWebInvitation {
                        Text("Web招待文をコピーしました。").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if settings.hasValidRoomID {
                    Text("Web招待には公開WSSのURLとMode Aを使います。").font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("検証条件") {
                Picker("回線", selection: $settings.network) {
                    ForEach(NetworkScenario.allCases) { Text($0.label).tag($0) }
                }
                Picker("アドレス構成", selection: $settings.profile) {
                    ForEach(NetworkProfile.allCases) { Text($0.label).tag($0) }
                }
            }

            Section("ICEサーバー") {
                TextField("STUN URL", text: $settings.stun, axis: .vertical)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("STUN URL")
                if settings.mode != .direct {
                    TextField("TURN URL", text: $settings.turn, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("TURNユーザー名", text: $settings.turnUser)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("TURNパスワード", text: $settings.turnPassword)
                }
                if settings.mode == .fallback && !settings.hasTURN {
                    Text("TURN未設定のため、直接接続のみ試します。").foregroundStyle(.secondary)
                }
            }

            Section {
                Button {
                    formError = nil
                    if model.start(settings) { lastServer = settings.server }
                } label: {
                    Label("通話開始", systemImage: "video.fill").frame(maxWidth: .infinity)
                }
                .disabled(settings.mode == .relay && !settings.hasTURNCredentials)
                if settings.mode == .relay && !settings.hasTURNCredentials {
                    Text("Mode CにはTURN設定が必要です。").foregroundStyle(.secondary)
                }
                if let status = formError ?? model.status {
                    Text(status).font(.footnote)
                }
            }

            Section("録画") {
                NavigationLink {
                    RecordingsView(control: model.recording)
                } label: {
                    Label("録画を見る", systemImage: "film")
                }
                if model.recording.saving {
                    ProgressView("録画を保存中")
                } else if let notice = model.recording.notice {
                    Text(notice).font(.footnote)
                }
            }
        }
    }
}

private struct CallView: View {
    let model: CallModel

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.phase.label).font(.headline)
                        Text(model.mode.label + (model.mode == .fallback && !model.turnConfigured ? " · TURN未設定" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(routeLabel)
                        .font(.subheadline.monospaced()).padding(8)
                        .background(.thinMaterial, in: Capsule())
                        .accessibilityLabel("接続方式 \(routeLabel)")
                }

                ZStack(alignment: .bottomTrailing) {
                    tile(model.remoteVideo, placeholder: "相手の映像を待っています")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    tile(model.cameraOn ? model.localVideo : nil,
                         placeholder: model.cameraOn ? "自分" : "カメラOFF",
                         mirrored: true)
                        .frame(width: min(geometry.size.width * 0.32, 150), height: min(geometry.size.width * 0.40, 180))
                        .padding(10)
                }

                if let status = model.status {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                if model.recording.saving {
                    ProgressView("録画を保存中").font(.footnote)
                } else if let notice = model.recording.notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }

                HStack(spacing: 20) {
                    callButton(model.microphoneOn ? "マイクON" : "マイクOFF",
                               icon: model.microphoneOn ? "mic.fill" : "mic.slash.fill") { model.toggleMicrophone() }
                        .disabled(model.localVideo == nil || model.phase == .ending)
                    callButton(model.cameraOn ? "カメラON" : "カメラOFF",
                               icon: model.cameraOn ? "video.fill" : "video.slash.fill") { model.toggleCamera() }
                        .disabled(model.localVideo == nil || model.changingCamera || model.phase == .ending)
                    callButton("録画", icon: "record.circle", tint: .red) { model.recording.request() }
                        .disabled(!model.recording.available || model.recording.stage != .idle || model.recording.saving)
                    callButton("終了", icon: "phone.down.fill", tint: .red) { model.end() }
                        .disabled(model.phase == .ending)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    private var routeLabel: String {
        guard let pair = model.metrics.pair else { return "経路不明" }
        return "\(pair.route?.label ?? "不明") · \(pair.familyLabel)"
    }

    private func tile(_ track: RTCVideoTrack?, placeholder: String, mirrored: Bool = false) -> some View {
        ZStack {
            Color(white: 0.10)
            if let track {
                VideoRenderer(track: track)
                    .scaleEffect(x: mirrored ? -1 : 1, y: 1)
            } else {
                Text(placeholder).font(.caption).foregroundStyle(.white.opacity(0.75))
            }
        }
        .clipShape(.rect(cornerRadius: 12))
        .accessibilityLabel(mirrored ? "自分の映像" : "相手の映像")
    }

    private func callButton(_ label: String, icon: String, tint: Color = .accentColor,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.title3)
                    .frame(width: 49, height: 49)
                    .background(tint.opacity(0.17), in: Circle())
                Text(label).font(.caption)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint)
    }
}

private struct VideoRenderer: UIViewRepresentable {
    let track: RTCVideoTrack

    @MainActor final class Coordinator {
        var track: RTCVideoTrack?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let renderer = RTCMTLVideoView(frame: .zero)
        renderer.videoContentMode = .scaleAspectFit
        return renderer
    }

    func updateUIView(_ renderer: RTCMTLVideoView, context: Context) {
        guard context.coordinator.track !== track else { return }
        context.coordinator.track?.remove(renderer)
        track.add(renderer)
        context.coordinator.track = track
    }

    static func dismantleUIView(_ renderer: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(renderer)
        coordinator.track = nil
    }
}

private struct JSONShare: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("videochat-attempts.json")
    }
}

private struct DebugView: View {
    let model: CallModel
    @State private var showExport = false

    var body: some View {
        List {
            Section("接続状態") {
                line("ICE Connection", model.iceState?.rawValue)
                line("PeerConnection", model.peerState?.rawValue)
                line("通信経路", model.metrics.pair?.route?.label)
                line("IPファミリー", model.metrics.pair?.familyLabel)
                line("接続時間", duration(model.connectionMilliseconds))
                line("通話時間", duration(model.callMilliseconds))
                if !model.iceErrorCodes.isEmpty {
                    line("STUN / TURNエラー", model.iceErrorCodes.map(String.init).joined(separator: ", "))
                }
            }
            candidateSection("ローカル候補", model.metrics.pair?.local)
            candidateSection("リモート候補", model.metrics.pair?.remote)
            Section("通信品質・通信量") {
                line("送信ビットレート", metric(model.metrics.sentBitsPerSecond.map { $0 / 1000 }, "kbps"))
                line("受信ビットレート", metric(model.metrics.receivedBitsPerSecond.map { $0 / 1000 }, "kbps"))
                line("RTT（ICE）", metric(model.metrics.rttMilliseconds, "ms"))
                line("受信パケット損失率", metric(model.metrics.incomingLossPercent, "%"))
                line("受信音声ジッター", metric(model.metrics.audioJitterMilliseconds, "ms"))
                line("受信映像ジッター", metric(model.metrics.videoJitterMilliseconds, "ms"))
                line("送信バイト", model.metrics.sentBytes.map { "\($0) B" })
                line("受信バイト", model.metrics.receivedBytes.map { "\($0) B" })
                line("送信映像", video(model.metrics.sentVideo))
                line("受信映像", video(model.metrics.receivedVideo))
            }
            Section("検証ログ") {
                Button("JSONを共有", systemImage: "square.and.arrow.up") { showExport = true }
                    .disabled(model.attempts.isEmpty)
                if let error = model.logError { Text(error).foregroundStyle(.red) }
                if model.attempts.isEmpty { Text("試行ログはまだありません。").foregroundStyle(.secondary) }
                ForEach(model.attempts) { attempt in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(attempt.mode.label) · \(attempt.outcome.label)").font(.subheadline.bold())
                        Text(attempt.startedAt.formatted(date: .abbreviated, time: .standard))
                        Text(CallError(attempt.endReason, nativeCode: attempt.nativeErrorCode).message)
                        if let route = attempt.routes.last(where: { $0.route != nil })?.route {
                            Text(route.label)
                        }
                    }
                    .foregroundStyle(.secondary)
                    .font(.caption)
                }
            }
        }
        .navigationTitle("デバッグ")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showExport) { ExportView(model: model) }
    }

    private func candidateSection(_ title: String, _ candidate: CandidateMetric?) -> some View {
        Section(title) {
            line("候補種別", candidate?.type)
            line("IPアドレス", candidate?.address)
            line("IPファミリー", candidate?.family?.label)
            line("プロトコル", candidate?.protocolName?.uppercased())
            if let relayProtocol = candidate?.relayProtocol {
                line("TURN接続プロトコル", relayProtocol.uppercased())
            }
        }
    }

    private func line(_ label: String, _ value: String?) -> some View {
        LabeledContent(label, value: value ?? "不明").textSelection(.enabled)
    }

    private func duration(_ ms: Int?) -> String? { metric(ms.map { Double($0) / 1_000 }, "秒") }

    private func metric(_ value: Double?, _ unit: String) -> String? {
        value.map { $0.formatted(.number.precision(.fractionLength(0...2))) + " " + unit }
    }

    private func video(_ value: VideoMetric?) -> String? {
        guard let value else { return nil }
        let size = if let width = value.width, let height = value.height { "\(width)×\(height)" } else { "解像度不明" }
        return size + " · " + (metric(value.fps, "fps") ?? "fps不明")
    }
}

private struct ExportView: View {
    let model: CallModel
    @State private var includeIP = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.hasUnmaskedLatest {
                        Toggle("最新試行の生IPを含める", isOn: $includeIP)
                    }
                    if let data = try? model.export(includeRecentIP: includeIP) {
                        ShareLink(item: JSONShare(data: data), preview: SharePreview("videochat-attempts.json")) {
                            Label(includeIP ? "JSONを共有（生IPを含む）" : "JSONを共有（IPをマスク）",
                                  systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Text("JSONを生成できませんでした")
                    }
                }
            }
            .navigationTitle("検証ログを書き出す")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}
