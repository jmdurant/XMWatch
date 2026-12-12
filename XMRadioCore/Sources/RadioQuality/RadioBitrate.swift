import Foundation

public enum RadioBitrate: String, CaseIterable, Codable, Sendable {
    case standard = "64k", high = "256k"

    public static func preferred(cellular: Bool, defaults: UserDefaults) -> Self {
        let key = cellular ? "xm_cellular_stream_rate" : "xm_wifi_stream_rate"
        return defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? (cellular ? .standard : .high)
    }

    public var label: String { self == .high ? "256 kbps" : "64 kbps" }
}

extension RadioBitrate {
    public func segmentDirectory(channelID: String) -> String {
        "/AAC_Data/\(channelID)/HLS_\(channelID)_\(rawValue)_v3/"
    }

    /// Resolve the provider's key template without altering a channel ID or
    /// CDN name that happens to contain the characters "32k".
    public func playlistAddress(channelID: String, root: String, template: String) -> String {
        let file = "\(channelID)_\(rawValue)_medium_v3.m3u8"
        var path = template
        for rate in ["32k", "64k", "256k"] {
            path = path.replacingOccurrences(of: "_\(rate)_v3/key/1", with: "_\(rawValue)_v3/\(file)")
        }
        if path.hasSuffix("/key/1") { path = String(path.dropLast(5)) + file }
        return path.replacingOccurrences(of: "%Live_Primary_HLS%", with: root)
    }
}
