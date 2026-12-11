import Foundation

public func preflightConfig(location: String = "US") {
    
    if location == "CA" {
        playerDomain = "player.siriusxm.ca"
        root = "\(playerDomain)/rest/v2/experience/modules"
    } else {
        playerDomain = "player.siriusxm.com"
        root = "\(playerDomain)/rest/v2/experience/modules"
    }
    
    appRegion = location
    
    Config()
   
    Network.ability.start()
    
    let logindata = (email:"", pass:"", channels: [:], ids: [:], channel: "", token: "", loggedin: false, gupid: "", consumer: "", key: "", keyurl: "" ) as LoginData
    
    //AutoLogin Routine to save time
    //check for cached data
    let autoUser = UserDefaults.standard.string(forKey: "user") ?? ""
    let autoPass = RadioKeychain.string(forKey: "pass") ?? ""
    let autoGupid = RadioKeychain.string(forKey: "gupid") ?? ""
    let autoChannels = UserDefaults.standard.dictionary(forKey: "channels") ?? Dictionary<String, Any>()
    let autoIds = UserDefaults.standard.dictionary(forKey: "ids") ?? Dictionary<String, Any>()
    
    if autoGupid != "" && !autoChannels.isEmpty {
        
        let autoLoggedin = UserDefaults.standard.bool(forKey: "loggedin")
        
        let autoChannel = UserDefaults.standard.string(forKey: "channel") ?? ""
        let autoToken = RadioKeychain.string(forKey: "token") ?? ""
        let autoConsumer = RadioKeychain.string(forKey: "consumer") ?? ""
        let autoKey = RadioKeychain.string(forKey: "key") ?? ""
        let autoKeyurl = RadioKeychain.string(forKey: "keyurl") ?? ""
        
        userX = logindata
        userX.email = autoUser
        userX.channels = autoChannels
        userX.ids = autoIds
        userX.channel = autoChannel
        userX.token = autoToken
        userX.loggedin = autoLoggedin
        userX.gupid = autoGupid
        userX.consumer = autoConsumer
        userX.key = autoKey
        userX.keyurl = autoKeyurl
        userX.pass = autoPass
    }
    
    restoreCookiesX()
}

public func clearStoredCredentials() {
    RadioKeychain.deleteAllSecrets()
    let defaults = UserDefaults.standard
    for key in ["user", "pass", "email", "gupid", "loggedin", "channel", "token", "key", "keyurl", "consumer", "channels", "ids", "siriusxm", "xm_last_channel"] {
        defaults.removeObject(forKey: key)
    }
    if let cookies = HTTPCookieStorage.shared.cookies {
        for cookie in cookies {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }
    userX = (email: "", pass: "", channels: [:], ids: [:], channel: "", token: "", loggedin: false, gupid: "", consumer: "", key: "", keyurl: "")
    MemBase = [:]
}

func storeCookiesX() {
    let cookiesStorage = HTTPCookieStorage.shared
    let serverBaseUrl = "https://\(root)"

    guard
        let url = URL(string: serverBaseUrl),
        let c = cookiesStorage.cookies(for: url)
    else { return }

    var cookieDict = [String: [String: Any]]()
    for cookie in c {
        guard let props = cookie.properties else { continue }
        var stringProps = [String: Any]()
        for (k, v) in props {
            stringProps[k.rawValue] = v
        }
        cookieDict[cookie.name] = stringProps
    }

    if let data = try? PropertyListSerialization.data(fromPropertyList: cookieDict, format: .binary, options: 0) {
        RadioKeychain.setData(data, forKey: "siriusxm")
        UserDefaults.standard.removeObject(forKey: "siriusxm")
    }
}

func restoreCookiesX() {
    let cookiesStorage = HTTPCookieStorage.shared

    // Migrate legacy UserDefaults cookies to Keychain if present
    if let legacy = UserDefaults.standard.dictionary(forKey: "siriusxm") {
        for (_, cookieProperties) in legacy {
            if let cp = cookieProperties as? [HTTPCookiePropertyKey: Any],
               let cookie = HTTPCookie(properties: cp)
            {
                cookiesStorage.setCookie(cookie)
            }
        }
        storeCookiesX()
        UserDefaults.standard.removeObject(forKey: "siriusxm")
        return
    }

    guard let data = RadioKeychain.data(forKey: "siriusxm"),
          let cookieDictionary = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: [String: Any]]
    else { return }

    for (_, rawProps) in cookieDictionary {
        var props: [HTTPCookiePropertyKey: Any] = [:]
        for (k, v) in rawProps {
            props[HTTPCookiePropertyKey(k)] = v
        }
        if let cookie = HTTPCookie(properties: props) {
            cookiesStorage.setCookie(cookie)
        }
    }
}
