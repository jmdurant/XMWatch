import AVFoundation
import Foundation
import os
import StarPlayrRadioKit

private let log = Logger(subsystem: "com.doctordurant.xmwatch.watchos", category: "RadioService")

@MainActor @Observable
final class XMRadioService {
    static let shared = XMRadioService()

    enum AuthStatus: Equatable {
        case signedOut
        case signingIn
        case ready
    }

    private(set) var status: AuthStatus = .signedOut
    private(set) var channels: [XMChannel] = []
    private(set) var categories: [String] = []
    var currentChannel: XMChannel?
    private(set) var nowPlayingArtist: String?
    private(set) var nowPlayingSong: String?
    private(set) var nowPlayingArtURL: String?
    private(set) var errorMessage: String?
    // Debug text visible in UI
    var debugLog: String = ""

    // Player state — lives here so it survives tab switches
    private(set) var playerController: WatchAVPlayerController?
    private(set) var nowPlayingManager: WatchNowPlayingManager?
    private(set) var isPaused: Bool = true
    private(set) var isBuffering: Bool = false
    private var proxyServer = XMHLSProxyServer.shared
    private var pdtTimer: Task<Void, Never>?
    private var tokenTimer: Task<Void, Never>?
    private var playbackTask: Task<Bool, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var recoveryID: UUID?
    private var refreshTask: Task<Bool, Never>?
    private var playbackGeneration = UUID()
    private var recoveryAttempt = 0
    private(set) var isConfigured = false
    private var hasAttemptedAutoResume = false
    private let httpSession: URLSession
    private let now: () -> Date
    private let configureEnvironment: (String) async -> Void
    private let recoveryWait: (Int) async throws -> Void
    /// True intent to be playing — set when the user starts a channel, cleared
    /// when they pause. Unlike `isPaused`, this is NOT flipped by a stall dropping
    /// the player rate to 0, so recovery uses it to decide whether to keep trying.
    private(set) var userWantsPlayback: Bool = false
    /// True while the recovery loop is actively re-establishing playback.
    private(set) var isReconnecting: Bool = false

    var favoriteChannelNumbers: Set<String> {
        didSet { saveFavorites() }
    }

    private var tokenRefreshTime: Int = 0
    private(set) var metadataPollInterval: TimeInterval = 8
    private static let maxRecoveryAttempts = RadioRecovery.maxAttempts
    private static let maxDebugLogLength = 16_000

    init(httpSession: URLSession = .shared, now: @escaping () -> Date = Date.init,
         configureEnvironment: @escaping (String) async -> Void = { region in
             await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                 DispatchQueue.global(qos: .userInitiated).async {
                     preflightConfig(location: region)
                     continuation.resume()
                 }
             }
         },
         recoveryWait: @escaping (Int) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }) {
        self.httpSession = httpSession
        self.now = now
        self.configureEnvironment = configureEnvironment
        self.recoveryWait = recoveryWait
        let saved = UserDefaults.standard.stringArray(forKey: "xm_favorites") ?? []
        favoriteChannelNumbers = Set(saved)
    }

    // MARK: - Debug helper
    private func dbg(_ msg: String) {
        guard UserDefaults.standard.bool(forKey: "xm_debug_mode") else { return }
        debugLog += "\n" + msg
        if debugLog.count > Self.maxDebugLogLength {
            debugLog = String(debugLog.suffix(Self.maxDebugLogLength))
        }
        log.info("\(msg)")
        writeDebug(msg)
    }

    // MARK: - Async Session (replaces Session() to avoid semaphore deadlocks)
    private func asyncSession(channelId: String) async -> Bool {
        let generation = playbackGeneration
        let timeInterval = now().timeIntervalSince1970
        let intTime = Int(timeInterval * 1000)
        let time = String(intTime)

        let endpoint = "\(http)\(root)/resume?channelId=\(channelId)&contentType=live&timestamp=\(time)&cacheBuster=\(time)"
        let request: [String: Any] = [
            "moduleList": [
                "modules": [
                    ["moduleRequest": [
                        "resultTemplate": "web",
                        "deviceInfo": [
                            "osVersion": "Mac",
                            "platform": "Web",
                            "clientDeviceType": "web",
                            "sxmAppVersion": "3.1802.10011.0",
                            "browser": "Safari",
                            "browserVersion": "11.0.3",
                            "appRegion": appRegion,
                            "deviceModel": "K2WebClient",
                            "player": "html5",
                            "clientDeviceId": "null"
                        ]
                    ]]
                ]
            ]
        ]

        guard let result = await asyncPost(request: request, endpoint: endpoint) else {
            dbg("session POST failed")
            return false
        }

        guard !Task.isCancelled, generation == playbackGeneration else { return false }

        dbg("session HTTP \(result.response.statusCode)")

        guard result.response.statusCode == 200 else { return false }

        let responseDict = result.data as NSDictionary
        guard let modules = responseDict.value(forKeyPath: "ModuleListResponse.moduleList.modules") as? NSArray,
              let module = modules.firstObject as? NSDictionary,
              let infos = module.value(forKeyPath: "moduleResponse.liveChannelData.customAudioInfos") as? NSArray,
              let info = infos.firstObject as? NSDictionary,
              let chunks = info.value(forKeyPath: "chunks.chunks") as? NSArray,
              let chunk = chunks.firstObject as? NSDictionary,
              let key = chunk["key"] as? String,
              let decodedKey = Data(base64Encoded: key), decodedKey.count == 16,
              let keyurl = chunk["keyUrl"] as? String,
              let consumer = module.value(forKeyPath: "moduleResponse.liveChannelData.hlsConsumptionInfo") as? String else {
            dbg("session response missing valid playback keys")
            return false
        }

        // Extract SXMAKTOKEN from cookies
        if let fields = result.response.allHeaderFields as? [String: String],
           let url = result.response.url {
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            HTTPCookieStorage.shared.setCookies(cookies, for: url, mainDocumentURL: URL(string: http + root))

            for cookie in cookies where cookie.name == "SXMAKTOKEN" {
                let t = cookie.value
                if t.count >= 46 {
                    let startIndex = t.index(t.startIndex, offsetBy: 3)
                    let endIndex = t.index(t.startIndex, offsetBy: 45)
                    userX.token = String(t[startIndex...endIndex])
                    RadioKeychain.setString(userX.token, forKey: "token")
                    dbg("token updated")
                }
            }
        }

        // Store validated encryption keys in Keychain
        userX.key = key
        userX.keyurl = keyurl
        userX.consumer = consumer

        RadioKeychain.setString(key, forKey: "key")
        RadioKeychain.setString(keyurl, forKey: "keyurl")
        RadioKeychain.setString(consumer, forKey: "consumer")
        dbg("keys set")

        return true
    }

    /// Full re-login using stored credentials. Recovers a dead session — e.g.
    /// after the app was killed and the auth cookies were lost — without touching
    /// `status` or reloading channels, so playback recovery doesn't bounce the UI
    /// back to the sign-in screen.
    private func reauthenticate(generation: UUID) async -> Bool {
        guard status != .signedOut, generation == playbackGeneration else { return false }
        let user = UserDefaults.standard.string(forKey: "user") ?? ""
        let pass = RadioKeychain.string(forKey: "pass") ?? ""
        guard !user.isEmpty, !pass.isEmpty else {
            dbg("reauth: no stored credentials")
            return false
        }
        dbg("reauth: logging in again")
        let loginReq = LoginX(username: user, pass: pass)
        guard let loginResult = await asyncPost(request: loginReq.request, endpoint: loginReq.endpoint) else {
            dbg("reauth: login POST failed")
            return false
        }
        guard !Task.isCancelled, status != .signedOut, generation == playbackGeneration else { return false }
        let tuple: PostReturnTuple = (
            message: "login",
            success: true,
            data: loginResult.data,
            response: loginResult.response
        )
        let processed = processLogin(username: user, pass: pass, result: tuple)
        dbg("reauth: processLogin \(processed.success)")
        return processed.success
    }

    /// Establish an authenticated session, re-logging-in once if the session
    /// call fails. A failed session is most often a lost/expired auth cookie,
    /// which only a fresh login can restore.
    private func ensureSession(channelId: String) async -> Bool {
        let generation = playbackGeneration
        if await asyncSession(channelId: channelId) { return true }
        guard !Task.isCancelled, generation == playbackGeneration else { return false }
        dbg("session failed — attempting re-login")
        guard await reauthenticate(generation: generation) else { return false }
        guard !Task.isCancelled, generation == playbackGeneration else { return false }
        return await asyncSession(channelId: channelId)
    }

    // MARK: - Async HTTP POST (replaces PostSync to avoid semaphore deadlocks)
    private func asyncPost(request: [String: Any], endpoint: String) async -> (data: [String: Any], response: HTTPURLResponse)? {
        guard let url = URL(string: endpoint) else {
            dbg("POST: bad URL")
            return nil
        }
        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        urlReq.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.httpBody = try? JSONSerialization.data(withJSONObject: request, options: .prettyPrinted)
        urlReq.timeoutInterval = 60
        urlReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        do {
            let (data, response) = try await httpSession.data(for: urlReq)
            guard let httpResp = response as? HTTPURLResponse else {
                dbg("POST: not HTTPURLResponse")
                return nil
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                dbg("POST: JSON parse failed")
                return nil
            }
            return (data: json, response: httpResp)
        } catch {
            dbg("POST error: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Configuration

    func configure(region: String) async {
        dbg("configure: \(region)")
        // preflightConfig sets globals and is synchronous — run off main
        await configureEnvironment(region)

        let autoGupid = RadioKeychain.string(forKey: "gupid") ?? ""
        let autoChannels = UserDefaults.standard.dictionary(forKey: "channels") ?? [:]
        dbg("configure: gupid=\(autoGupid.isEmpty ? "empty" : "present") ch=\(autoChannels.count)")
        if !autoGupid.isEmpty && autoChannels.count > 1 {
            buildChannelList()
            status = .ready
        }
        isConfigured = true
    }

    // MARK: - Login

    func signIn(username: String, password: String) async -> Bool {
        status = .signingIn
        errorMessage = nil
        debugLog = ""
        dbg("signIn start")

        // Step 1: Login
        let loginReq = LoginX(username: username, pass: password)
        dbg("calling login API...")

        guard let loginResult = await asyncPost(request: loginReq.request, endpoint: loginReq.endpoint) else {
            dbg("login POST failed")
            errorMessage = "Network error during login"
            status = .signedOut
            return false
        }

        dbg("login HTTP \(loginResult.response.statusCode)")

        // Process login using RadioKit's processLogin
        let tuple: PostReturnTuple = (
            message: "login",
            success: true,
            data: loginResult.data,
            response: loginResult.response
        )
        let processed = processLogin(username: username, pass: password, result: tuple)
        dbg("processLogin: \(processed.success) - \(processed.message)")

        if !processed.success {
            errorMessage = processed.message
            status = .signedOut
            return false
        }

        // Step 2: Establish session (required before channels API works)
        dbg("establishing session...")
        let sessionOk = await asyncSession(channelId: "siriushits1")
        dbg("session: \(sessionOk)")

        // Step 3: Load channels
        dbg("loading channels...")
        let channelsReq = Channels()
        dbg("ch endpoint: \(channelsReq.endpoint)")

        // Log cookies being sent
        if let url = URL(string: channelsReq.endpoint),
           let cookies = HTTPCookieStorage.shared.cookies(for: url) {
            dbg("cookies: \(cookies.map { $0.name })")
        } else {
            dbg("NO cookies for channels URL!")
        }

        guard let channelsResult = await asyncPost(request: channelsReq.request, endpoint: channelsReq.endpoint) else {
            dbg("channels POST failed")
            clearStoredCredentials()
            errorMessage = "Network error loading channels"
            status = .signedOut
            return false
        }

        dbg("channels HTTP \(channelsResult.response.statusCode)")

        let chTuple: PostReturnTuple = (
            message: "channels",
            success: true,
            data: channelsResult.data,
            response: channelsResult.response
        )
        let chProcessed = processChannels(result: chTuple)
        dbg("processChannels: \(chProcessed.success) - \(chProcessed.message)")

        if !chProcessed.success {
            clearStoredCredentials()
            errorMessage = "Channels failed: HTTP \(channelsResult.response.statusCode) - \(chProcessed.message)"
            status = .signedOut
            return false
        }

        // Step 3: Build channel list
        buildChannelList()
        dbg("channels built: \(channels.count)")
        status = .ready
        return true
    }

    // MARK: - Channels

    @discardableResult
    func loadChannels() async -> Bool {
        let channelsReq = Channels()
        guard let result = await asyncPost(request: channelsReq.request, endpoint: channelsReq.endpoint) else {
            return false
        }

        let tuple: PostReturnTuple = (
            message: "channels",
            success: true,
            data: result.data,
            response: result.response
        )
        let processed = processChannels(result: tuple)
        if processed.success {
            buildChannelList()
        }
        return processed.success
    }

    private func buildChannelList() {
        var built: [XMChannel] = []
        var cats: [String] = []

        for (_, value) in userX.channels {
            guard let dict = value as? [String: Any],
                  let channelId = dict["channelId"] as? String,
                  let number = dict["channelNumber"] as? String,
                  let name = dict["name"] as? String else { continue }

            let category = dict["category"] as? String ?? "Other"
            let mediumImage = normalizedSiriusXMImageURL(dict["mediumImage"] as? String ?? "")

            let channel = XMChannel(
                id: channelId,
                number: number,
                name: name,
                category: category,
                mediumImageURL: mediumImage,
                largeImageURL: mediumImage
            )
            built.append(channel)

            if !cats.contains(category) {
                cats.append(category)
            }
        }

        built.sort { (Int($0.number) ?? 0) < (Int($1.number) ?? 0) }
        channels = built
        categories = cats
    }

    // MARK: - Tune

    func tune(channel: XMChannel) async -> URL? {
        currentChannel = channel

        guard await ensureSession(channelId: channel.id) else {
            dbg("tune: could not establish session")
            return nil
        }
        tokenRefreshTime = currentTimeMs()

        let proxyPort = proxyServer.port
        guard proxyPort != 0 else { return nil }

        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(proxyPort)
        components.path = "/\(channel.number).m3u8"
        return components.url
    }

    // MARK: - Token Refresh

    @discardableResult
    func refreshTokenIfNeeded() async -> Bool {
        guard let channel = currentChannel, userWantsPlayback else { return false }
        if let refreshTask { return await refreshTask.value }
        guard currentTimeMs() - tokenRefreshTime >= 480_000 else { return true }
        let generation = playbackGeneration
        let task = Task { await self.ensureSession(channelId: channel.id) }
        refreshTask = task
        let success = await task.value
        guard generation == playbackGeneration else { return false }
        refreshTask = nil
        if success { tokenRefreshTime = currentTimeMs() }
        return success
    }

    // MARK: - Now Playing

    func updateNowPlaying() async {
        // Failed requests back off; successful responses schedule the next marker boundary.
        metadataPollInterval = 12
        let generation = playbackGeneration
        guard let channel = currentChannel else { return }

        let endpoint = nowPlayingLive(channelid: channel.id)
        dbg("[NPL] fetching for ch \(channel.number) (\(channel.name)) id=\(channel.id)")
        guard let url = URL(string: endpoint) else { return }

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "GET"
        urlReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        urlReq.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.timeoutInterval = 8
        urlReq.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await httpSession.data(for: urlReq)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { return }
            let nplData = try JSONDecoder().decode(NowPlayingLiveStruct.self, from: data)

            guard !Task.isCancelled, generation == playbackGeneration,
                  currentChannel?.id == channel.id,
                  let live = nplData.moduleListResponse.moduleList.modules.first?.moduleResponse.liveChannelData,
                  live.channelID == nil || live.channelID == channel.id else { return }
            processNPL(data: nplData)

            // Use the marker covering the audible wall-clock time, including links/promos.
            let playbackDate = playerController?.player?.currentItem?.currentDate() ?? now()
            let formatter = ISO8601DateFormatter()
            func markerDate(_ value: String) -> Date? {
                if let epoch = Double(value), epoch.isFinite {
                    return Date(timeIntervalSince1970: epoch > 100_000_000_000 ? epoch / 1000 : epoch)
                }
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: value) { return date }
                formatter.formatOptions = [.withInternetDateTime]
                return formatter.date(from: value)
            }
            let markers = live.markerLists?.first(where: { $0.layer == "cut" })?.markers ?? []
            let datedMarkers = markers.compactMap { marker -> (NowPlayingLiveStruct.Marker, Date)? in
                guard let start = markerDate(marker.timestamp.absolute) else { return nil }
                return (marker, start)
            }
            let active = datedMarkers.filter {
                $0.1 <= playbackDate && $0.0.duration > 0 && playbackDate < $0.1.addingTimeInterval($0.0.duration)
            }.max(by: { $0.1 < $1.1 })
            let marker = active?.0
            // Wake at a known song/link boundary instead of sleeping through it.
            // Use the audible timeline, so metadata doesn't jump ahead of buffered audio.
            var boundaries = datedMarkers.map { $0.1 }.filter { $0 > playbackDate }
            if let active { boundaries.append(active.1.addingTimeInterval(active.0.duration)) }
            let untilBoundary = boundaries.min()?.timeIntervalSince(playbackDate) ?? 8
            metadataPollInterval = marker == nil ? 2 : min(8, max(1, untilBoundary))
            let artist = marker?.cut?.artists.first?.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let song = marker?.cut?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newArtist = artist?.isEmpty == false ? artist : nil
            let newSong = song?.isEmpty == false ? song : nil
            var artworkURL: String?
            if let artist = newArtist, let song = newSong,
               let key = sha256(artist + song) {
                artworkURL = MemBase[key] ?? nil
            }
            if nowPlayingArtist != newArtist { nowPlayingArtist = newArtist }
            if nowPlayingSong != newSong { nowPlayingSong = newSong }
            if nowPlayingArtURL != artworkURL { nowPlayingArtURL = artworkURL }
            if currentChannel?.artist != newArtist || currentChannel?.song != newSong || currentChannel?.albumArtURL != artworkURL {
                currentChannel?.artist = newArtist
                currentChannel?.song = newSong
                currentChannel?.albumArtURL = artworkURL
            }
        } catch {
            dbg("[NPL] error: \(error)")
        }
    }

    // MARK: - PDT Cache

    func updatePDTCache() async {
        let endpoint = PDTendpoint()
        guard let url = URL(string: endpoint) else { return }

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "GET"
        urlReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        urlReq.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.timeoutInterval = 30

        let pdtData: [String: Any]
        do {
            let (data, response) = try await httpSession.data(for: urlReq)
            guard let httpResp = response as? HTTPURLResponse,
                  (200..<300).contains(httpResp.statusCode) else { return }
            let decoded = try JSONDecoder().decode(DiscoverChannelList.self, from: data)
            pdtData = processPDT(data: decoded)
        } catch {
            // PDT fetch failed; keep existing channel metadata intact
            return
        }

        for i in channels.indices {
            let number = channels[i].number
            if let info = pdtData[number] as? [String: Any] {
                channels[i].artist = info["artist"] as? String
                channels[i].song = info["song"] as? String
                let image = info["image"] as? String
                channels[i].albumArtURL = (image?.isEmpty == false) ? image : nil
            }
        }
    }

    // MARK: - Playback

    @discardableResult
    func startPlayback(channel: XMChannel) async -> Bool {
        UserDefaults.standard.set("watch", forKey: "xm_playback_device")
        cancelPendingPlayback()
        let generation = playbackGeneration
        currentChannel = channel
        userWantsPlayback = true
        isPaused = false
        isBuffering = true
        playerController?.destruct(deactivateAudioSession: false)
        playerController = nil
        let task = Task { await self.performPlayback(channel: channel, generation: generation) }
        playbackTask = task
        let success = await task.value
        guard generation == playbackGeneration else { return false }
        playbackTask = nil
        if !success { startRecoveryIfNeeded() }
        return success
    }

    private func performPlayback(channel: XMChannel, generation: UUID) async -> Bool {
        guard playbackIsCurrent(generation) else { return false }
        isBuffering = true

        // Save as last played channel for resume-on-open
        UserDefaults.standard.set(channel.number, forKey: "xm_last_channel")

        // Clear stale now playing info from previous channel
        nowPlayingArtist = nil
        nowPlayingSong = nil
        nowPlayingArtURL = nil

        // Start HLS proxy if not running
        if !proxyServer.isRunning || proxyServer.port == 0 {
            do {
                try await proxyServer.start()
            } catch {
                guard playbackIsCurrent(generation) else { return false }
                dbg("proxy start failed: \(error)")
                isBuffering = false
                return false
            }
        }

        // Get proxy URL (establishes/refreshes the session, re-logging-in if needed)
        guard playbackIsCurrent(generation) else { return false }
        guard let proxyURL = await tune(channel: channel) else {
            guard playbackIsCurrent(generation) else { return false }
            dbg("failed to get proxy URL")
            isBuffering = false
            return false
        }

        guard playbackIsCurrent(generation) else { return false }

        guard playerController?.isSuspended != true else { return false }

        // Tear down existing player without deactivating audio session mid-switch
        playerController?.destruct(deactivateAudioSession: false)
        nowPlayingManager?.invalidate()

        // Create new player
        let controller = WatchAVPlayerController(options: PlayerOptions())
        playerController = controller

        controller.onPropertyChange = { [weak self, weak controller] property, value in
            Task { @MainActor in
                guard let self, self.playbackIsCurrent(generation), self.playerController === controller else { return }
                switch property {
                case .pause:
                    if let paused = value as? Bool {
                        self.isPaused = paused
                        self.nowPlayingManager?.updatePlaybackState(rate: paused ? 0.0 : 1.0)
                    }
                case .pausedForCache:
                    if let buffering = value as? Bool {
                        self.isBuffering = buffering
                    }
                default:
                    break
                }
            }
        }

        controller.onPlaybackEnded = { [weak self, weak controller] in
            writeDebug("[RadioService] playback ended")
            Task { @MainActor in
                guard let self, self.playbackIsCurrent(generation), self.playerController === controller else { return }
                self.startRecoveryIfNeeded()
            }
        }

        controller.onPlaybackFailed = { [weak self, weak controller] error in
            writeDebug("[RadioService] playback FAILED: \(error?.localizedDescription ?? "unknown")")
            Task { @MainActor in
                guard let self, self.playbackIsCurrent(generation), self.playerController === controller else { return }
                self.isBuffering = false
                self.startRecoveryIfNeeded()
            }
        }

        controller.onPlaybackStalled = { [weak self, weak controller] in
            writeDebug("[RadioService] playback STALLED, reconnecting")
            Task { @MainActor in
                guard let self, self.playbackIsCurrent(generation), self.playerController === controller else { return }
                self.startRecoveryIfNeeded()
            }
        }

        controller.onPlaybackProgress = { [weak self, weak controller] in
            guard let self, self.playbackIsCurrent(generation), self.playerController === controller else { return }
            self.recoveryAttempt = 0
            if self.isReconnecting { self.isReconnecting = false }
            if self.isBuffering { self.isBuffering = false }
            if self.isPaused {
                self.isPaused = false
                self.nowPlayingManager?.updatePlaybackState(rate: 1)
            }
            self.recoveryTask?.cancel()
            self.recoveryTask = nil
            self.recoveryID = nil
        }

        controller.onMediaLoaded = { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, self.playbackIsCurrent(generation), self.playerController === controller else { return }
                self.isBuffering = false
            }
        }

        // Now playing manager
        let manager = WatchNowPlayingManager(coordinator: controller)
        nowPlayingManager = manager

        manager.onTogglePlayback = { [weak self] in
            self?.togglePlayback()
        }
        manager.onNextChannel = { [weak self] in
            Task { @MainActor in await self?.nextChannel() }
        }
        manager.onPreviousChannel = { [weak self] in
            Task { @MainActor in await self?.previousChannel() }
        }

        manager.onPlay = { [weak self] in self?.resumePlayback() }
        manager.onPause = { [weak self] in self?.pausePlayback() }
        controller.onPauseRequested = { [weak self, weak controller] in
            guard let self, self.playerController === controller else { return }
            self.pausePlayback()
        }

        // The controller starts audio only after session activation succeeds.
        dbg("playing \(proxyURL.absoluteString)")
        controller.play(proxyURL)
        isPaused = false

        // Publish the selected channel while audio activation/loading completes.
        let artURL = (nowPlayingArtURL ?? channel.largeImageURL).isEmpty
            ? nil : URL(string: nowPlayingArtURL ?? channel.largeImageURL)
        manager.updateMetadata(
            title: nowPlayingSong ?? channel.name,
            artist: nowPlayingArtist ?? "",
            channel: channel,
            artworkURL: artURL
        )
        manager.updatePlaybackState(rate: 1.0)

        // Start PDT polling & token refresh
        startPDTPolling()
        startTokenRefresh()

        // Log player state periodically for debugging when debug mode is active
        if UserDefaults.standard.bool(forKey: "xm_debug_mode") {
            Task { @MainActor [weak self, weak controller] in
                for i in 1...5 {
                    try? await Task.sleep(nanoseconds: UInt64(i) * 2_000_000_000)
                    guard let self, let controller,
                          self.playbackIsCurrent(generation),
                          self.playerController === controller else { return }
                    controller.logPlayerState()
                }
            }
        }
        return true
    }

    private func playbackIsCurrent(_ generation: UUID) -> Bool {
        !Task.isCancelled && generation == playbackGeneration && userWantsPlayback
    }

    private func cancelPendingPlayback() {
        playbackGeneration = UUID()
        playbackTask?.cancel()
        playbackTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryID = nil
        refreshTask?.cancel()
        refreshTask = nil
        pdtTimer?.cancel()
        pdtTimer = nil
        tokenTimer?.cancel()
        tokenTimer = nil
        isReconnecting = false
        recoveryAttempt = 0
    }

    func pausePlayback() {
        userWantsPlayback = false
        cancelPendingPlayback()
        playerController?.pause()
        isPaused = true
        isBuffering = false
        nowPlayingManager?.updatePlaybackState(rate: 0)
    }

    func stopForPhoneMode() {
        pausePlayback()
        playerController?.destruct()
        playerController = nil
        nowPlayingManager?.invalidate()
        nowPlayingManager = nil
        proxyServer.stop()
    }

    func resumePlayback() {
        guard !userWantsPlayback, let channel = currentChannel else { return }
        // Record intent immediately, so repeated remote play commands are idempotent.
        userWantsPlayback = true
        let generation = playbackGeneration
        Task { [weak self] in
            guard let self, self.playbackIsCurrent(generation) else { return }
            await self.startPlayback(channel: channel)
        }
    }

    func togglePlayback() {
        if userWantsPlayback { pausePlayback() } else { resumePlayback() }
    }

    func nextChannel() async {
        guard let current = currentChannel else { return }
        guard let idx = channels.firstIndex(where: { $0.id == current.id }) else { return }
        let nextIdx = (idx + 1) % channels.count
        await startPlayback(channel: channels[nextIdx])
    }

    func previousChannel() async {
        guard let current = currentChannel else { return }
        guard let idx = channels.firstIndex(where: { $0.id == current.id }) else { return }
        let prevIdx = idx > 0 ? idx - 1 : channels.count - 1
        await startPlayback(channel: channels[prevIdx])
    }

    private func startPDTPolling() {
        pdtTimer?.cancel()
        pdtTimer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Fetch immediately, then follow the next audible marker boundary.
                await self.updateNowPlaying()
                guard !Task.isCancelled else { return }

                // Update lock screen now playing info
                if let channel = self.currentChannel {
                    let artURLString = self.nowPlayingArtURL ?? channel.largeImageURL
                    let artURL = artURLString.isEmpty ? nil : URL(string: artURLString)
                    self.nowPlayingManager?.updateMetadata(
                        title: self.nowPlayingSong ?? channel.name,
                        artist: self.nowPlayingArtist ?? "",
                        channel: channel,
                        artworkURL: artURL
                    )
                }

                let interval = self.metadataPollInterval
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
    }

    private func startTokenRefresh() {
        tokenTimer?.cancel()
        tokenTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                await self.refreshTokenIfNeeded()
            }
        }
    }

    // MARK: - Session Recovery

    static func recoveryDelay(attempt: Int) -> Int {
        RadioRecovery.delay(attempt: attempt)
    }

    private func startRecoveryIfNeeded() {
        guard recoveryTask == nil, userWantsPlayback, currentChannel != nil,
              playerController?.isSuspended != true else { return }
        let generation = playbackGeneration
        isReconnecting = true
        let recoveryID = UUID()
        self.recoveryID = recoveryID
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.recoveryID == recoveryID {
                    self.recoveryID = nil
                    self.recoveryTask = nil
                }
            }
            while self.playbackIsCurrent(generation) {
                if self.recoveryAttempt >= Self.maxRecoveryAttempts {
                    self.isReconnecting = false
                    self.isBuffering = false
                    self.userWantsPlayback = false
                    self.isPaused = true
                    self.nowPlayingManager?.updatePlaybackState(rate: 0)
                    self.errorMessage = "Unable to reconnect to stream."
                    return
                }
                self.recoveryAttempt += 1
                let delay = Self.recoveryDelay(attempt: self.recoveryAttempt)
                do { try await self.recoveryWait(delay) } catch { return }
                guard self.playbackIsCurrent(generation), let channel = self.currentChannel else { return }
                if self.playerController?.isSuspended == true { continue }
                if await self.performPlayback(channel: channel, generation: generation) { return }
            }
        }
    }

    func refreshSessionOnForeground() async {
        guard userWantsPlayback, currentChannel != nil,
              playbackTask == nil, recoveryTask == nil else { return }
        let generation = playbackGeneration
        await refreshTokenIfNeeded()
        guard playbackIsCurrent(generation), playbackTask == nil,
              playerController?.isSuspended != true else { return }
        if let player = playerController?.player,
           player.currentItem?.status == .failed || player.currentItem?.isPlaybackBufferEmpty == true {
            startRecoveryIfNeeded()
        } else if playerController == nil {
            startRecoveryIfNeeded()
        }
    }

    // MARK: - Resume Last Channel

    func resumeOnceAfterConfiguration() async {
        guard UserDefaults.standard.string(forKey: "xm_playback_device") != "phone" else { return }
        guard !Task.isCancelled, isConfigured, status == .ready, !hasAttemptedAutoResume else { return }
        hasAttemptedAutoResume = true
        guard currentChannel == nil, !userWantsPlayback else { return }
        await resumeLastChannelIfEnabled()
    }

    func resumeLastChannelIfEnabled() async {
        guard UserDefaults.standard.bool(forKey: "xm_resume_last_channel"),
              let lastNumber = UserDefaults.standard.string(forKey: "xm_last_channel"),
              let channel = channels.first(where: { $0.number == lastNumber }) else {
            return
        }
        dbg("resuming last channel: \(channel.name) (Ch. \(channel.number))")
        await startPlayback(channel: channel)
    }

    // MARK: - Sign Out

    func signOut() {
        pausePlayback()
        playerController?.destruct()
        playerController = nil
        nowPlayingManager?.invalidate()
        nowPlayingManager = nil
        proxyServer.stop()
        status = .signedOut
        userWantsPlayback = false
        hasAttemptedAutoResume = false
        channels = []
        categories = []
        currentChannel = nil
        nowPlayingArtist = nil
        nowPlayingSong = nil
        nowPlayingArtURL = nil
        errorMessage = nil

        clearStoredCredentials()
        UserDefaults.standard.removeObject(forKey: "xm_last_channel")
    }

    // MARK: - Favorites

    func toggleFavorite(channelNumber: String) {
        if favoriteChannelNumbers.contains(channelNumber) {
            favoriteChannelNumbers.remove(channelNumber)
        } else {
            favoriteChannelNumbers.insert(channelNumber)
        }
    }

    private func saveFavorites() {
        UserDefaults.standard.set(Array(favoriteChannelNumbers), forKey: "xm_favorites")
    }

    // MARK: - Helpers

    private func currentTimeMs() -> Int {
        Int(now().timeIntervalSince1970 * 1000)
    }
}
