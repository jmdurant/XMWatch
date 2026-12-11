import Foundation

public func Config()  {
    let region = appRegion.isEmpty ? "US" : appRegion
    let endpoint = http + root + "/get/configuration?result-template=html5&app-region=\(region)"
    let sources_key = "hls_sources"
    let relative_urls = "relativeUrls"
    var success = false

    func readCache() {
        if let hls = UserDefaults.standard.dictionary(forKey: sources_key) as? [String: String] {
            hls_sources = hls
            success = true
        }
    }

    // Seed hls_sources from cache immediately so cold-launch playback doesn't race the network fetch.
    if hls_sources.isEmpty {
        readCache()
    }
    
    GetAsync(endpoint: endpoint) { (config) in
        guard let config = config else { return }
        configuration(config: config)
    }
    
    /* get patterns and encrpytion keys */
    func configuration(config: NSDictionary) {
        guard
            let s = config.value( forKeyPath: "ModuleListResponse.moduleList.modules" ),
            let p = s as? NSArray, let x = p.firstObject as? NSDictionary,
            let customAudioInfos = x.value( forKeyPath: "moduleResponse.configuration.components" ) as? NSArray
            else { readCache(); return }
        
        for i in customAudioInfos {
            if let a = i as? NSDictionary, let name = a["name"] as? String, name == relative_urls, let streamUrls = a.value( forKeyPath: "settings.relativeUrls" ) as? NSArray, let streamRoots = streamUrls.firstObject as? NSArray {
                
                for j in streamRoots {
                    if let b = j as? NSDictionary, let streamName = b["name"] as? String, let streamUrl = b["url"] as? String {
                        hls_sources[streamName] = streamUrl
                        success = true
                    }
                }
            }
        }
        
        success ? UserDefaults.standard.set(hls_sources, forKey: sources_key ) : readCache()
    }
}
