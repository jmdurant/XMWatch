
//
//  Playlist makek
//
//  Created by Todd on 1/16/19.
//

import Foundation

//Cached verison of Playlist
public enum XMStreamRate: String, CaseIterable {
    case standard = "64k", high = "256k"

    public static func preferred(cellular: Bool, defaults: UserDefaults) -> Self {
        let key = cellular ? "xm_cellular_stream_rate" : "xm_wifi_stream_rate"
        return defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? (cellular ? .standard : .high)
    }

    public static var current: Self {
        preferred(cellular: Network.ability.networkIsCellular, defaults: .standard)
    }

    public var label: String { self == .high ? "256 kbps" : "64 kbps" }
}

public func Playlist(channelid: String, rate: XMStreamRate = .current) -> String {
    let bitrate = rate.rawValue

    let size = "medium"
    let underscore = "_"
    let version = "v3"
    let ext = ".m3u8"
    
    let tail = channelid + underscore + bitrate + underscore + size + underscore + version + ext
    var source = userX.keyurl
    
    let primary = String(hls_sources["Live_Primary_HLS"] ?? "")
    let secondary = String(hls_sources["Live_Secondary_HLS"] ?? "")
    
    if usePrime {
        source = source.replacingOccurrences(of: "%Live_Primary_HLS%", with: primary)
    } else {
        source = source.replacingOccurrences(of: "%Live_Primary_HLS%", with: secondary)
    }
    
    source = source.replacingOccurrences(of: "32k",  with: bitrate)
    source = source.replacingOccurrences(of: "key/1", with: tail)
    source += userX.consumer + "&token=" + userX.token
    
	return source
}
