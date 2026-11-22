import Foundation
import Testing
@testable import VideoChatPoCCore

private func stat(_ type: String, _ text: [String: String] = [:], _ values: [String: Double] = [:]) -> Stat {
    Stat(type: type, values: text.mapValues(StatValue.text).merging(values.mapValues(StatValue.number)) { _, number in number })
}

private func report(at time: Double, address: String? = "2001:db8::1",
                    remoteType: String = "srflx", selected: String? = "pair",
                    sent: Double = 100, received: Double = 200,
                    packets: Double = 100, lost: Double = 2) -> StatsReport {
    var local = ["candidateType": "host", "protocol": "udp"]
    local["address"] = address
    var transport: [String: String] = [:]
    transport["selectedCandidatePairId"] = selected
    return StatsReport(seconds: time, stats: [
        "bundle": stat("transport", transport, ["bytesSent": sent, "bytesReceived": received]),
        "pair": stat("candidate-pair", ["localCandidateId": "local", "remoteCandidateId": "remote", "state": "succeeded"],
                     ["currentRoundTripTime": 0.025, "bytesSent": 9000]),
        "other": stat("candidate-pair", ["localCandidateId": "local", "remoteCandidateId": "remote", "state": "succeeded",
                                       "nominated": "true"]),
        "local": stat("local-candidate", local),
        "remote": stat("remote-candidate", ["candidateType": remoteType, "protocol": "udp", "address": address ?? "peer.local"]),
        "audio": stat("inbound-rtp", ["transportId": "bundle", "kind": "audio"],
                      ["packetsReceived": packets, "packetsLost": lost, "jitter": 0.010]),
        "video": stat("inbound-rtp", ["transportId": "bundle", "kind": "video"],
                      ["packetsReceived": packets, "packetsLost": lost, "jitter": 0.021, "frameWidth": 640, "frameHeight": 480]),
        "remote-audio": stat("remote-inbound-rtp", ["transportId": "bundle", "kind": "audio"],
                             ["packetsLost": 40, "bytesSent": 3000]),
    ])
}

@Test func selectedPairIsRequired() {
    var stats = StatsAccumulator()
    let missing = stats.consume(report(at: 1, selected: nil))
    #expect(missing.pair == nil)
    #expect(missing.rttMilliseconds == nil)
    #expect(stats.consume(report(at: 2, selected: "missing")).pair == nil)
    #expect(stats.consume(report(at: 3)).pair?.id == "pair")
}

@Test func identifiesCandidateFamilyAndRelayWithoutGuessing() {
    var stats = StatsAccumulator()
    let direct6 = stats.consume(report(at: 1))
    #expect(direct6.pair?.route == .p2p)
    #expect(direct6.pair?.local.family == .ipv6)
    #expect(direct6.pair?.remote.family == .ipv6)
    let direct4 = stats.consume(report(at: 2, address: "192.0.2.1"))
    #expect(direct4.pair?.route == .p2p)
    #expect(direct4.pair?.local.family == .ipv4)
    let relay = stats.consume(report(at: 3, address: nil, remoteType: "relay"))
    #expect(relay.pair?.route == .relay)
    #expect(relay.pair?.remote.family == nil)
    #expect(relay.pair?.remote.address == nil)
    #expect(stats.consume(report(at: 4, remoteType: "unrecognized")).pair?.route == nil)
    #expect(IPFamily(address: "::ffff:192.0.2.1") == .ipv4)
    #expect(IPFamily(address: "fe80::1%en0") == .ipv6)
    #expect(IPFamily(address: "host.local") == nil)
    #expect(IPFamily(address: "0.0.0.0") == nil)
}

@Test func bundleCountersAndRtpQualityAreCountedOnce() throws {
    var stats = StatsAccumulator()
    let first = stats.consume(report(at: 10))
    #expect(first.sentBytes == 100)
    #expect(first.sentBitsPerSecond == nil)
    #expect(first.incomingLossPercent == nil)
    let next = stats.consume(report(at: 11, sent: 300, received: 450, packets: 110, lost: 3))
    #expect(next.sentBytes == 300)
    #expect(next.receivedBytes == 450)
    #expect(next.sentBitsPerSecond == 1600)
    #expect(next.receivedBitsPerSecond == 2000)
    #expect(abs(try #require(next.incomingLossPercent) - 100.0 / 11) < 0.001)
    #expect(next.rttMilliseconds == 25)
    #expect(next.audioJitterMilliseconds == 10)
    #expect(next.videoJitterMilliseconds == 21)
    #expect(next.receivedVideo?.width == 640)
    let duplicate = stats.consume(report(at: 11, sent: 9))
    #expect(duplicate.sentBytes == 300)
    let reset = stats.consume(report(at: 12, sent: 30, received: 40))
    #expect(reset.sentBytes == 330)
    #expect(reset.receivedBytes == 490)
    #expect(reset.sentBitsPerSecond == nil)
    #expect(reset.incomingLossPercent == nil)
}

@Test func missingTransportSampleDoesNotRecountAndRatesResume() {
    var stats = StatsAccumulator()
    _ = stats.consume(report(at: 1))
    #expect(stats.consume(StatsReport(seconds: 2, stats: [:])).sentBytes == 100)
    let resumed = stats.consume(report(at: 3, sent: 180))
    #expect(resumed.sentBytes == 180)
    #expect(resumed.sentBitsPerSecond == nil)
    #expect(stats.consume(report(at: 4, sent: 200)).sentBitsPerSecond == 160)
}

@Test func persistentAndStandardExportCannotContainRawAddresses() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AttemptStore(directory: root)
    let address = "2001:db8::6789"
    var stats = StatsAccumulator()
    let pair = try #require(stats.consume(report(at: 1, address: address)).pair)
    let observation = RouteObservation(elapsedMilliseconds: 100, pairNumber: 1, route: pair.route,
                                       local: CandidateLog(pair.local), remote: CandidateLog(pair.remote))
    var row = Attempt(id: UUID(), startedAt: .now, mode: .direct, network: .differentWiFi,
                      profile: .dualStack, turnConfigured: false)
    let checkpoint = row
    row.outcome = .success
    row.endedAt = .now
    row.routes = [observation]
    try await store.save(row, revision: 2)
    try await store.save(checkpoint, revision: 1)
    let loaded = try #require(try await store.load().first)
    #expect(loaded.outcome == .success)
    #expect(loaded.routes.first?.local?.addressMasked == true)
    let persistent = try String(contentsOf: root.appending(path: row.id.uuidString + ".json"), encoding: .utf8)
    #expect(!persistent.contains(address))
    let redacted = AttemptExport(attempts: [loaded])
    #expect(!String(decoding: try AttemptExport.encoder().encode(redacted), as: UTF8.self).contains(address))
    let explicit = AttemptExport(attempts: [loaded], unmaskedLatestAttempt: .init(
        attemptId: row.id, pairAddresses: [.init(pairNumber: 1, localAddress: address, remoteAddress: nil)]))
    #expect(String(decoding: try AttemptExport.encoder().encode(explicit), as: UTF8.self).contains(address))
}
