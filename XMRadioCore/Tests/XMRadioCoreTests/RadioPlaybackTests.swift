import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import XMRadioCore

private func configurationData(settings: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["ModuleListResponse": ["messages": [["code": 100]],
        "moduleList": ["modules": [["moduleResponse": ["configuration": ["components": [
            ["name": "relativeUrls", "settings": settings]
        ]]]]]]]])
}

@Test func configurationSupportsLiveSettingsArrayAndCachedShape() throws {
    let rows = [["name": "Live_Primary_HLS", "url": "https://radio.example.com"]]
    let live = try configurationData(settings: [["relativeUrls": rows, "platform": "Web"]])
    #expect(try RadioAPI.primaryHLSRoot(data: live, status: 200).host == "radio.example.com")
    let cached = try configurationData(settings: ["relativeUrls": [rows]])
    #expect(try RadioAPI.primaryHLSRoot(data: cached, status: 200).scheme == "https")
    let unsafe = try configurationData(settings: [["relativeUrls": [["name": "Live_Primary_HLS", "url": "http://radio.example.com"]]]])
    #expect(throws: RadioAPIError.malformedResponse) { try RadioAPI.primaryHLSRoot(data: unsafe, status: 200) }
}

@Test func planMatchesApplePlaylistAndSegmentLocations() throws {
    let session = RadioSession(key: Data(repeating: 1, count: 16),
        keyURLTemplate: "%Live_Primary_HLS%/AAC_Data/hits/HLS_hits_32k_v3/key/1",
        consumptionQuery: "?fixture=account")
    let plan = try RadioPlaybackPlan(session: session, primaryRoot: URL(string: "https://radio.example.com/")!,
        channelID: "hits", token: "token+&fixture")
    #expect(plan.playlistURL.path == "/AAC_Data/hits/HLS_hits_256k_v3/hits_256k_medium_v3.m3u8")
    #expect(plan.segmentBaseURL.path == "/AAC_Data/hits/HLS_hits_256k_v3")
    let cellular = try RadioPlaybackPlan(session: session, primaryRoot: URL(string: "https://radio.example.com/")!,
        channelID: "hits", token: "fixture", bitrate: .standard)
    #expect(cellular.playlistURL.path == "/AAC_Data/hits/HLS_hits_64k_v3/hits_64k_medium_v3.m3u8")
    #expect(cellular.segmentBaseURL.path == "/AAC_Data/hits/HLS_hits_64k_v3")
    let query = URLComponents(url: plan.playlistURL, resolvingAgainstBaseURL: false)?.queryItems
    #expect(query?.first { $0.name == "token" }?.value == "token+&fixture")
    let encoded = try JSONEncoder().encode(plan)
    let restored = try JSONDecoder().decode(RadioPlaybackPlan.self, from: encoded)
    #expect(restored.key == session.key)
    #expect(restored.playlistURL == plan.playlistURL)
    #expect(throws: RadioAPIError.malformedResponse) {
        try RadioPlaybackPlan(session: session, primaryRoot: URL(string: "https://radio.example.com")!,
            channelID: "../another", token: "fixture")
    }
    let wrongHost = RadioSession(key: session.key, keyURLTemplate: "https://another.example.com/key/1", consumptionQuery: "")
    #expect(throws: RadioAPIError.malformedResponse) {
        try RadioPlaybackPlan(session: wrongHost, primaryRoot: URL(string: "https://radio.example.com")!, channelID: "hits", token: "fixture")
    }
}

@Test func savedCookiesKeepScopeAndRejectAnotherRegion() throws {
    var jar = RadioCookieJar()
    let origin = URL(string: "https://player.siriusxm.com/rest/v2/auth")!
    jar.receive(HTTPURLResponse(url: origin, statusCode: 200, httpVersion: nil,
        headerFields: ["Set-Cookie": "AUTH=fixture; Secure; Path=/, API=v2; Secure; Path=/rest/v2"])!)
    let saved = try JSONDecoder().decode([RadioSavedCookie].self, from: JSONEncoder().encode(jar.snapshot()))
    let restored = try RadioCookieJar(snapshot: saved, region: .us)
    #expect(restored.header(for: URL(string: "https://player.siriusxm.com/rest/v4/get")!) == "AUTH=fixture")
    #expect(restored.header(for: URL(string: "http://player.siriusxm.com/rest/v4/get")!) == nil)
    #expect(throws: RadioAPIError.malformedResponse) { try RadioCookieJar(snapshot: saved, region: .canada) }
    let expired = RadioSavedCookie(name: "AUTH", value: "expired", domain: "player.siriusxm.com", path: "/", secure: true,
        expiry: Date(timeIntervalSince1970: 0))
    #expect(try RadioCookieJar(snapshot: [expired], region: .us).count == 0)
}

@Test func independentNetworkPreferencesSurviveReload() throws {
    let suite = "radio.quality.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(RadioBitrate.preferred(cellular: false, defaults: defaults) == .high)
    #expect(RadioBitrate.preferred(cellular: true, defaults: defaults) == .standard)
    defaults.set("64k", forKey: "xm_wifi_stream_rate")
    defaults.set("256k", forKey: "xm_cellular_stream_rate")
    let reloaded = try #require(UserDefaults(suiteName: suite))
    #expect(RadioBitrate.preferred(cellular: false, defaults: reloaded) == .standard)
    #expect(RadioBitrate.preferred(cellular: true, defaults: reloaded) == .high)
    defaults.set("invalid", forKey: "xm_cellular_stream_rate")
    #expect(RadioBitrate.preferred(cellular: true, defaults: defaults) == .standard)
}

@Test func tuningPreservesChannelAndCDNWhenChangingRenditions() throws {
    for rate in RadioBitrate.allCases {
        let session = RadioSession(key: Data(repeating: 1, count: 16),
            keyURLTemplate: "%Live_Primary_HLS%/AAC_Data/32khits/HLS_32khits_64k_v3/key/1",
            consumptionQuery: "?test=1")
        let plan = try RadioPlaybackPlan(session: session, primaryRoot: URL(string: "https://cdn32k.example.com/")!,
            channelID: "32khits", token: "test", bitrate: rate)
        #expect(plan.playlistURL.host == "cdn32k.example.com")
        #expect(plan.playlistURL.deletingLastPathComponent().path == plan.segmentBaseURL.path)
        #expect(plan.playlistURL.lastPathComponent == "32khits_\(rate.rawValue)_medium_v3.m3u8")
    }
}

@Test func radioRecoveryHasABoundedBudgetAndResetsOnProgress() {
    var recovery = RadioRecovery()
    let delays = (1...20).compactMap { _ in recovery.nextDelay() }
    #expect(delays == [2, 4, 8, 16] + Array(repeating: 30, count: 16))
    #expect(recovery.nextDelay() == nil)
    recovery.reset()
    #expect(recovery.nextDelay() == 2)
}
