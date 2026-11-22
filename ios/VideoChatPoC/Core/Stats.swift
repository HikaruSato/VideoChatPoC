import Darwin
import Foundation

enum IPFamily: String, Codable, Sendable {
    case ipv4, ipv6

    init?(address: String) {
        let literal = address.split(separator: "%", maxSplits: 1).first.map(String.init) ?? address
        guard literal != "0.0.0.0", literal != "::" else { return nil }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, literal, &ipv4) == 1 {
            self = .ipv4
            return
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, literal, &ipv6) == 1 else { return nil }
        let isMapped = withUnsafeBytes(of: &ipv6) { bytes in
            bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 255 && bytes[11] == 255
        }
        self = isMapped ? .ipv4 : .ipv6
    }

    var label: String { self == .ipv4 ? "IPv4" : "IPv6" }
}

enum RouteKind: String, Codable, Sendable {
    case p2p, relay
    var label: String { self == .p2p ? "P2P" : "TURN" }
}

struct CandidateMetric: Equatable, Sendable {
    let type: String?
    let address: String?
    let family: IPFamily?
    let protocolName: String?
    let relayProtocol: String?

    init(stat: Stat?) {
        let type = stat?.text("candidateType")
        self.type = ["host", "srflx", "prflx", "relay"].first { $0 == type }
        let candidates = [stat?.text("address"), stat?.text("ip")].compactMap { $0 }
        self.address = candidates.first { IPFamily(address: $0) != nil }
        self.family = address.flatMap { IPFamily(address: $0) }
        let proto = stat?.text("protocol")?.lowercased()
        self.protocolName = ["udp", "tcp"].first { $0 == proto }
        let relay = stat?.text("relayProtocol")?.lowercased()
        self.relayProtocol = ["udp", "tcp", "tls"].first { $0 == relay }
    }
}

struct CandidatePair: Equatable, Sendable {
    let id: String
    let local: CandidateMetric
    let remote: CandidateMetric

    var route: RouteKind? {
        if local.type == "relay" || remote.type == "relay" { return .relay }
        if local.type != nil && remote.type != nil { return .p2p }
        return nil
    }

    var familyLabel: String {
        guard let local = local.family, let remote = remote.family else { return "不明" }
        return local == remote ? local.label : "混在"
    }
}

enum StatValue: Sendable {
    case text(String)
    case number(Double)
}

struct Stat: Sendable {
    let type: String
    let values: [String: StatValue]

    func text(_ key: String) -> String? {
        if case let .text(value) = values[key] { return value }
        return nil
    }

    func number(_ key: String) -> Double? {
        if case let .number(value) = values[key], value.isFinite { return value }
        return nil
    }

    func unsigned(_ key: String) -> UInt64? {
        number(key).flatMap(UInt64.init(exactly:))
    }
}

struct StatsReport: Sendable {
    let seconds: Double
    let stats: [String: Stat]
}

struct VideoMetric: Sendable {
    let width: UInt64?
    let height: UInt64?
    let fps: Double?

    init?(_ stat: Stat?) {
        guard let stat else { return nil }
        width = stat.unsigned("frameWidth")
        height = stat.unsigned("frameHeight")
        fps = stat.number("framesPerSecond")
    }
}

struct CallMetrics: Sendable {
    var pair: CandidatePair?
    var sentBytes: UInt64?
    var receivedBytes: UInt64?
    var sentBitsPerSecond: Double?
    var receivedBitsPerSecond: Double?
    var rttMilliseconds: Double?
    var incomingLossPercent: Double?
    var audioJitterMilliseconds: Double?
    var videoJitterMilliseconds: Double?
    var sentVideo: VideoMetric?
    var receivedVideo: VideoMetric?
}

struct StatsAccumulator {
    private struct Counter {
        private var previous: [String: UInt64] = [:]
        private var previousIDs: Set<String> = []
        private(set) var total: UInt64?

        mutating func update(_ values: [String: UInt64], elapsed: Double?) -> Double? {
            var interval: UInt64 = 0
            let ids = Set(values.keys)
            var complete = !ids.isEmpty && previousIDs == ids
            for (id, value) in values {
                let delta: UInt64
                if let baseline = previous[id], value >= baseline {
                    delta = value - baseline
                } else {
                    // New or restarted counter. Its absolute value contributes to the total.
                    delta = value
                    complete = false
                }
                interval += delta
            }
            if !values.isEmpty { total = (total ?? 0) + interval }
            // Keep values for temporarily missing IDs to avoid recounting on return.
            previous.merge(values) { _, new in new }
            previousIDs = ids
            guard complete, let elapsed, elapsed > 0 else { return nil }
            return Double(interval) * 8 / elapsed
        }
    }

    private var previousReport: StatsReport?
    private var sent = Counter()
    private var received = Counter()
    private var latest: CallMetrics?

    mutating func consume(_ report: StatsReport) -> CallMetrics {
        if let previousReport, report.seconds <= previousReport.seconds, let latest { return latest }
        let stats = report.stats
        let rtp = stats.filter { $0.value.type == "inbound-rtp" || $0.value.type == "outbound-rtp" }
        let transportIDs = Set(rtp.values.compactMap { $0.text("transportId") })
        let transports = stats.filter { id, stat in
            stat.type == "transport" && (transportIDs.isEmpty || transportIDs.contains(id))
        }
        let selectedIDs = Set(transports.values.compactMap { $0.text("selectedCandidatePairId") })
        let allSelected = transports.values.allSatisfy { $0.text("selectedCandidatePairId") != nil }
        let pair: Stat? = allSelected && selectedIDs.count == 1 ? selectedIDs.first.flatMap { stats[$0] } : nil
        var metrics = CallMetrics()
        if let pair, pair.type == "candidate-pair", let id = selectedIDs.first {
            let local = pair.text("localCandidateId").flatMap { stats[$0] }
            let remote = pair.text("remoteCandidateId").flatMap { stats[$0] }
            metrics.pair = CandidatePair(
                id: id,
                local: CandidateMetric(stat: local?.type == "local-candidate" ? local : nil),
                remote: CandidateMetric(stat: remote?.type == "remote-candidate" ? remote : nil)
            )
            metrics.rttMilliseconds = pair.number("currentRoundTripTime").map { $0 * 1000 }
        }

        let elapsed = previousReport.map { report.seconds - $0.seconds }
        metrics.sentBitsPerSecond = sent.update(transports.compactMapValues { $0.unsigned("bytesSent") }, elapsed: elapsed)
        metrics.receivedBitsPerSecond = received.update(transports.compactMapValues { $0.unsigned("bytesReceived") }, elapsed: elapsed)
        metrics.sentBytes = sent.total
        metrics.receivedBytes = received.total

        let inbound = rtp.filter { $0.value.type == "inbound-rtp" && Self.isMedia($0.value) }
        let outgoing = rtp.values.filter { $0.type == "outbound-rtp" }
        let audio = inbound.values.filter { $0.text("kind") == "audio" }
            .max { ($0.number("packetsReceived") ?? 0) < ($1.number("packetsReceived") ?? 0) }
        let video = inbound.values.filter { $0.text("kind") == "video" }
            .max { ($0.number("packetsReceived") ?? 0) < ($1.number("packetsReceived") ?? 0) }
        let sentVideo = outgoing.filter { $0.text("kind") == "video" }
            .max { ($0.number("packetsSent") ?? 0) < ($1.number("packetsSent") ?? 0) }
        metrics.audioJitterMilliseconds = audio?.number("jitter").map { $0 * 1000 }
        metrics.videoJitterMilliseconds = video?.number("jitter").map { $0 * 1000 }
        metrics.sentVideo = VideoMetric(sentVideo)
        metrics.receivedVideo = VideoMetric(video)
        metrics.incomingLossPercent = incomingLoss(inbound)

        previousReport = report
        latest = metrics
        return metrics
    }

    private static func isMedia(_ stat: Stat) -> Bool {
        stat.text("kind") == "audio" || stat.text("kind") == "video"
    }

    private func incomingLoss(_ inbound: [String: Stat]) -> Double? {
        guard let previousReport, !inbound.isEmpty else { return nil }
        var received = 0.0
        var lost = 0.0
        for (id, current) in inbound {
            guard let previous = previousReport.stats[id],
                  let nowReceived = current.number("packetsReceived"),
                  let oldReceived = previous.number("packetsReceived"), nowReceived >= oldReceived,
                  let nowLost = current.number("packetsLost"),
                  let oldLost = previous.number("packetsLost") else { return nil }
            received += nowReceived - oldReceived
            lost += nowLost - oldLost
        }
        let expected = received + lost
        return expected > 0 ? max(0, lost) / expected * 100 : nil
    }
}
