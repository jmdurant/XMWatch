//PlayList
import Foundation

public func AudioX(data: String, channelId: String, rate: XMStreamRate = .current) -> String {
    guard
        let hls_prime = hls_sources["Live_Primary_HLS"],
        let hls_second = hls_sources["Live_Secondary_HLS"]
        else { return "" }
            
    let rootUrl = rate.segmentDirectory(channelID: channelId)
    let hls: String
        
    usePrime ? (hls = hls_prime) : (hls = hls_second)
    
    let prefix = "\(hls)\(rootUrl)"
    let suffix = "\(userX.consumer)&token=\(userX.token)"
    let endpoint = "\(prefix)\(data)\(suffix)"
    return endpoint
}
