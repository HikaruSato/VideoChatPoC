import Foundation

enum CallMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case direct = "A", fallback = "B", relay = "C"
    var id: Self { self }

    var label: String {
        switch self {
        case .direct: "A · P2P Only"
        case .fallback: "B · P2P + TURN"
        case .relay: "C · TURN Only"
        }
    }
}

enum NetworkScenario: String, Codable, CaseIterable, Identifiable, Sendable {
    case unspecified, sameWiFi, differentWiFi, wifiAndCellular, cellular, other
    var id: Self { self }
    var label: String {
        switch self {
        case .unspecified: "未指定"
        case .sameWiFi: "同じWi-Fi"
        case .differentWiFi: "別のWi-Fi"
        case .wifiAndCellular: "Wi-Fiとモバイル"
        case .cellular: "モバイル同士"
        case .other: "その他"
        }
    }
}

enum NetworkProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case unspecified, dualStack, ipv4Only, other
    var id: Self { self }
    var label: String {
        switch self {
        case .unspecified: "未指定"
        case .dualStack: "デュアルスタック"
        case .ipv4Only: "IPv4のみ"
        case .other: "その他"
        }
    }
}

enum AttemptOutcome: String, Codable, Sendable {
    case success, failure, cancelled, interrupted
    var label: String {
        switch self {
        case .success: "成功"
        case .failure: "失敗"
        case .cancelled: "取消"
        case .interrupted: "中断"
        }
    }
}

struct CandidateLog: Codable, Equatable, Sendable {
    let type: String?
    let family: IPFamily?
    let protocolName: String?
    let relayProtocol: String?
    let addressMasked: Bool

    init(_ candidate: CandidateMetric) {
        type = candidate.type
        family = candidate.family
        protocolName = candidate.protocolName
        relayProtocol = candidate.relayProtocol
        addressMasked = candidate.address != nil
    }
}

struct RouteObservation: Codable, Equatable, Sendable {
    let elapsedMilliseconds: Int
    let pairNumber: Int?
    let route: RouteKind?
    let local: CandidateLog?
    let remote: CandidateLog?
}

struct PairAddresses: Encodable, Sendable {
    let pairNumber: Int
    let localAddress: String?
    let remoteAddress: String?
}

struct Attempt: Codable, Identifiable, Sendable {
    let id: UUID
    let startedAt: Date
    let mode: CallMode
    let network: NetworkScenario
    let profile: NetworkProfile
    let turnConfigured: Bool
    var sessionId: UUID?
    var role: String?
    var outcome: AttemptOutcome = .interrupted
    var endReason = "process_interrupted"
    var nativeErrorCode: Int?
    var connectionMilliseconds: Int?
    var callMilliseconds: Int?
    var sentBytes: UInt64?
    var receivedBytes: UInt64?
    var iceErrorCodes: [Int] = []
    var routes: [RouteObservation] = []
    var endedAt: Date?
}

struct AttemptExport: Encodable {
    struct UnmaskedAttempt: Encodable {
        let attemptId: UUID
        let pairAddresses: [PairAddresses]
    }

    let schemaVersion = 1
    let attempts: [Attempt]
    var unmaskedLatestAttempt: UnmaskedAttempt?

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

actor AttemptStore {
    private let directory: URL
    private var savedRevisions: [UUID: Int] = [:]

    init(directory: URL) { self.directory = directory }

    func save(_ attempt: Attempt, revision: Int) throws {
        guard revision > (savedRevisions[attempt.id] ?? -1) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try AttemptExport.encoder().encode(attempt)
        try data.write(to: directory.appendingPathComponent(attempt.id.uuidString).appendingPathExtension("json"),
                       options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if attempt.endedAt == nil {
            savedRevisions[attempt.id] = revision
        } else {
            // Also reject a delayed checkpoint after an attempt has ended.
            savedRevisions[attempt.id] = .max
        }
    }

    func load() throws -> [Attempt] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try files.filter { $0.pathExtension == "json" }
            .map { try decoder.decode(Attempt.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt > $1.startedAt }
    }
}
