
//
//  Playlist makek
//
//  Created by Todd on 1/16/19.
//

import Foundation

@_exported import RadioQuality

public typealias XMStreamRate = RadioBitrate

extension RadioBitrate {
    public static var current: Self {
        preferred(cellular: Network.ability.networkIsCellular, defaults: .standard)
    }
}

public func Playlist(channelid: String, rate: XMStreamRate = .current) -> String {
    let root = hls_sources[usePrime ? "Live_Primary_HLS" : "Live_Secondary_HLS"] ?? ""
    let source = rate.playlistAddress(channelID: channelid, root: root, template: userX.keyurl)
    return source + userX.consumer + "&token=" + userX.token
}
