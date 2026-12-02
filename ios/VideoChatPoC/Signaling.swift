import Foundation
import Security

struct CallSettings {
    var server = ""
    var room = ""
    var mode = CallMode.direct
    var stun = "stun:stun.cloudflare.com:3478"
    var turn = ""
    var turnUser = ""
    var turnPassword = ""
    var network = NetworkScenario.unspecified
    var profile = NetworkProfile.unspecified

    static func generateRoom() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CallError("room_generation_failed")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    var roomID: String { room.trimmed.lowercased() }
    var hasValidRoomID: Bool { roomID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }
    var stunURLs: [String] { stun.splitURLs }
    var turnURLs: [String] { mode == .direct ? [] : turn.splitURLs }
    var hasTURN: Bool { !turnURLs.isEmpty }
    var hasTURNCredentials: Bool { hasTURN && !turnUser.trimmed.isEmpty && !turnPassword.isEmpty }

    var webInvitation: String? {
        guard mode == .direct, hasValidRoomID, let signaling = try? signalingURL(),
              var page = URLComponents(url: signaling, resolvingAgainstBaseURL: false),
              page.scheme?.lowercased() == "wss" else { return nil }
        page.scheme = "https"
        page.path = "/"
        guard let url = page.url else { return nil }
        return """
        このURLをブラウザで開いてください。
        \(url.absoluteString)

        ルームID \(roomID)
        ルームIDを入力し、カメラとマイクを許可して「通話開始」を押してください。
        """
    }

    func validate() throws -> URL {
        let url = try signalingURL()
        guard hasValidRoomID else { throw CallError("invalid_room") }
        guard !stunURLs.isEmpty, stunURLs.allSatisfy({ Self.validICEURL($0, schemes: ["stun", "stuns"]) }) else {
            throw CallError("invalid_stun")
        }
        if mode == .relay && !hasTURNCredentials { throw CallError("missing_turn") }
        if hasTURN {
            guard hasTURNCredentials, turnURLs.allSatisfy({ Self.validICEURL($0, schemes: ["turn", "turns"]) }) else {
                throw CallError("invalid_turn")
            }
        }
        return url
    }

    private func signalingURL() throws -> URL {
        guard var components = URLComponents(string: server.trimmed),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            throw CallError("invalid_server")
        }
        if components.path.isEmpty || components.path == "/" { components.path = "/ws" }
        guard components.path == "/ws", let url = components.url else { throw CallError("invalid_server") }
        if components.scheme?.lowercased() == "wss" { return url }
        if components.scheme?.lowercased() == "ws", Self.localHost(host) { return url }
        throw CallError("wss_required")
    }

    private static func localHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard IPFamily(address: host) == .ipv4, parts.count == 4 else { return false }
        return parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    private static func validICEURL(_ value: String, schemes: Set<String>) -> Bool {
        guard let separator = value.firstIndex(of: ":"), schemes.contains(String(value[..<separator])),
              let url = URLComponents(string: "ice://" + String(value[value.index(after: separator)...])),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil, url.path.isEmpty else { return false }
        if let port = url.port, !(1...65535).contains(port) { return false }
        return url.query == nil || (schemes.contains("turn") && ["transport=udp", "transport=tcp"].contains(url.query))
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var splitURLs: [String] { split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) }
}

struct CallError: Error, Sendable {
    let code: String
    let nativeCode: Int?

    init(_ code: String, nativeCode: Int? = nil) {
        self.code = code
        self.nativeCode = nativeCode
    }

    var message: String {
        let description = switch code {
        case "invalid_server": "シグナリングURLを確認してください"
        case "wss_required": "外部接続には wss:// が必要です"
        case "invalid_room", "invalid_join": "32桁のルームIDを入力してください"
        case "room_generation_failed": "ルームIDを生成できませんでした"
        case "invalid_stun": "STUN URLを確認してください"
        case "missing_turn": "Mode CにはTURN設定が必要です"
        case "invalid_turn": "TURN URL、ユーザー名、パスワードを確認してください"
        case "camera_permission": "設定でカメラの使用を許可してください"
        case "microphone_permission": "設定でマイクの使用を許可してください"
        case "camera_unavailable": "利用できるカメラがありません"
        case "camera_capture": "カメラを起動できませんでした"
        case "rtc_setup": "映像・音声の送受信を準備できませんでした"
        case "signaling_connection": "シグナリングに接続できません"
        case "signaling_timeout", "join_timeout": "シグナリング接続がタイムアウトしました"
        case "peer_wait_timeout": "相手の参加がタイムアウトしました"
        case "room_full": "このルームにはすでに2台が参加しています"
        case "mode_mismatch": "相手と同じモードを選んでください"
        case "ice_failed": "ICE接続に失敗しました"
        case "ice_policy_mismatch": "選択された経路が検証モードと一致しません"
        case "ice_timeout": "メディア接続がタイムアウトしました"
        case "media_disconnected": "メディア接続が回復しませんでした"
        case "peer_left": "相手が通話を終了しました"
        case "background": "バックグラウンド移行で通話を終了しました"
        case "user_ended": "通話を終了しました"
        case "process_interrupted": "前回の試行が途中で中断されました"
        case "invalid_sdp", "invalid_candidate", "rtc_negotiation": "メディアのネゴシエーションに失敗しました"
        default: "シグナリングエラー"
        }
        let detail = nativeCode.map { "\(code)/\($0)" } ?? code
        return "\(description) (\(detail))"
    }

    static func server(_ code: String?) -> Self {
        let known: Set<String> = ["invalid_join", "room_full", "mode_mismatch", "join_timeout",
                                  "peer_wait_timeout", "invalid_sdp", "invalid_candidate",
                                  "invalid_message", "already_joined", "not_joined", "peer_not_ready"]
        return Self(code.flatMap { known.contains($0) ? $0 : nil } ?? "signaling_protocol")
    }
}

struct SignalMessage: Codable {
    let type: String
    var roomId: String?
    var mode: CallMode?
    var role: String?
    var sessionId: UUID?
    var sdp: String?
    var candidate: String?
    var sdpMid: String?
    var sdpMLineIndex: Int32?
    var code: String?

    private enum CodingKeys: CodingKey {
        case type, roomId, mode, role, sessionId, sdp, candidate, sdpMid, sdpMLineIndex, code
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(roomId, forKey: .roomId)
        try container.encodeIfPresent(mode, forKey: .mode)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(sessionId, forKey: .sessionId)
        try container.encodeIfPresent(sdp, forKey: .sdp)
        try container.encodeIfPresent(candidate, forKey: .candidate)
        if candidate != nil { try container.encode(sdpMid, forKey: .sdpMid) }
        try container.encodeIfPresent(sdpMLineIndex, forKey: .sdpMLineIndex)
        try container.encodeIfPresent(code, forKey: .code)
    }
}

@MainActor
final class SignalingSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        session = URLSession(configuration: .ephemeral)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 256 * 1024
        task.resume()
    }

    func send(_ message: SignalMessage) async throws {
        do {
            let data = try JSONEncoder().encode(message)
            try await task.send(.string(String(decoding: data, as: UTF8.self)))
        } catch {
            throw CallError("signaling_connection", nativeCode: (error as NSError).code)
        }
    }

    func receive() async throws -> SignalMessage {
        let frame: URLSessionWebSocketTask.Message
        do {
            frame = try await task.receive()
        } catch {
            throw CallError("signaling_connection", nativeCode: (error as NSError).code)
        }
        guard case let .string(text) = frame,
              let message = try? JSONDecoder().decode(SignalMessage.self, from: Data(text.utf8)) else {
            throw CallError("signaling_protocol")
        }
        return message
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
}
