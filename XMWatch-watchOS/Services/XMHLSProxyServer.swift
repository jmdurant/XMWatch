import Foundation
import Network
import StarPlayrRadioKit

@MainActor
final class XMHLSProxyServer {
    static let shared = XMHLSProxyServer()

    private static let headerTerminator = Data("\r\n\r\n".utf8)
    private static let maxHeaderBytes = 65536

    private var listener: NWListener?
    private var activeConnections: [NWConnection] = []
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private let queue = DispatchQueue(label: "com.xmwatch.hlsproxy")
    private(set) var port: UInt16 = 0

    var isRunning: Bool { listener != nil }

    func start() async throws {
        if let listener {
            try await waitUntilReady(listener)
            return
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Bind strictly to loopback so AES-128 keys and authenticated proxy routes are never exposed on LAN.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let nwListener = try NWListener(using: parameters)

        nwListener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.listener === nwListener else { return }
                switch state {
                case .ready:
                    if let assignedPort = nwListener.port?.rawValue {
                        self.port = assignedPort
                        writeDebug("[XMHLSProxy] listening on 127.0.0.1:\(assignedPort)")
                    }
                case .failed(let error):
                    writeDebug("[XMHLSProxy] listener failed: \(error.localizedDescription)")
                    self.stop()
                default:
                    break
                }
            }
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.listener === nwListener else { connection.cancel(); return }
                self.handleNewConnection(connection)
            }
        }

        listener = nwListener
        nwListener.start(queue: queue)

        try await waitUntilReady(nwListener)
    }

    private func waitUntilReady(_ expected: NWListener) async throws {
        for _ in 0..<20 {
            try Task.checkCancellation()
            guard listener === expected else { throw URLError(.cannotConnectToHost) }
            if port != 0 { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        if listener === expected { stop() }
        throw URLError(.cannotConnectToHost)
    }

    func stop() {
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        for connection in activeConnections { connection.cancel() }
        activeConnections.removeAll()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        port = 0
        writeDebug("[XMHLSProxy] stopped")
    }

    // MARK: - Connection Handling

    private func handleNewConnection(_ connection: NWConnection) {
        activeConnections.append(connection)

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                if let connection {
                    Task { @MainActor in self?.removeConnection(connection) }
                }
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveRequest(from: connection, buffer: Data())
    }

    private func receiveRequest(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else {
                    connection.cancel()
                    return
                }
                if error != nil {
                    connection.cancel()
                    self.removeConnection(connection)
                    return
                }

                var accumulated = buffer
                if let data {
                    accumulated.append(data)
                }

                if accumulated.count > Self.maxHeaderBytes {
                    self.sendErrorResponse(status: 431, message: "Request Header Fields Too Large", to: connection)
                    return
                }

                if accumulated.range(of: Self.headerTerminator) != nil || isComplete {
                    guard !accumulated.isEmpty, let request = self.parseHTTPRequest(accumulated) else {
                        self.sendErrorResponse(status: 400, message: "Bad Request", to: connection)
                        return
                    }
                    let loggedPath = request.path.split(separator: "?").first.map(String.init) ?? request.path
                    writeDebug("[XMHLSProxy] \(request.method) \(loggedPath)")
                    self.routeRequest(request, to: connection)
                    return
                }

                self.receiveRequest(from: connection, buffer: accumulated)
            }
        }
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
    }

    private func parseHTTPRequest(_ data: Data) -> HTTPRequest? {
        guard let requestString = String(data: data, encoding: .utf8) else { return nil }
        let lines = requestString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }

        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let cleanPath = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for i in 1..<lines.count {
            let line = lines[i]
            if line.isEmpty { break }
            if let colonIndex = line.firstIndex(of: ":") {
                let key = String(line[line.startIndex..<colonIndex]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        return HTTPRequest(method: method, path: cleanPath, headers: headers)
    }

    // MARK: - SiriusXM Route Handling

    private func routeRequest(_ request: HTTPRequest, to connection: NWConnection) {
        let path = request.path
        let isHead = request.method == "HEAD"

        if path.hasSuffix(".m3u8") {
            handlePlaylistRequest(path: path, isHead: isHead, to: connection)
        } else if path.hasPrefix("/aac/") {
            handleAudioRequest(path: path, rangeHeader: request.headers["range"], isHead: isHead, to: connection)
        } else if path == "/key" {
            handleKeyRequest(isHead: isHead, to: connection)
        } else {
            sendErrorResponse(status: 404, message: "Not Found", to: connection)
        }
    }

    private func trackTask(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.activeTasks.removeValue(forKey: id) }
            await operation()
        }
        activeTasks[id] = task
    }

    private func makeUpstreamRequest(url: URL, rangeHeader: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.timeoutInterval = 15
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let rangeHeader {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        return req
    }

    // MARK: - Playlist Route (/{channelNumber}.m3u8)

    private func handlePlaylistRequest(path: String, isHead: Bool, to connection: NWConnection) {
        trackTask { [weak self] in
            guard let self else { return }

            let filename = (path as NSString).lastPathComponent
            let channelNumber = filename.replacingOccurrences(of: ".m3u8", with: "")

            guard let channelDict = userX.channels[channelNumber] as? NSDictionary,
                  let channelId = channelDict["channelId"] as? String else {
                self.sendErrorResponse(status: 404, message: "Channel not found", to: connection)
                return
            }

            guard XMRadioService.shared.currentChannel?.id == channelId else {
                self.sendErrorResponse(status: 410, message: "Channel changed", to: connection)
                return
            }

            userX.channel = channelId

            guard await XMRadioService.shared.refreshTokenIfNeeded(), !Task.isCancelled else {
                self.sendErrorResponse(status: 503, message: "Session unavailable", to: connection)
                return
            }

            guard self.isRunning, self.port != 0, XMRadioService.shared.currentChannel?.id == channelId else {
                self.sendErrorResponse(status: 410, message: "Channel changed", to: connection)
                return
            }

            let rate = XMStreamRate.current
            let source = Playlist(channelid: channelId, rate: rate)
            guard let url = URL(string: source) else {
                self.sendErrorResponse(status: 502, message: "Bad playlist URL", to: connection)
                return
            }

            do {
                let (data, response) = try await URLSession.shared.data(for: self.makeUpstreamRequest(url: url))
                guard !Task.isCancelled, self.isRunning, self.port != 0,
                      XMRadioService.shared.currentChannel?.id == channelId else {
                    self.sendErrorResponse(status: 410, message: "Channel changed", to: connection)
                    return
                }
                guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                guard let playlistText = String(data: data, encoding: .utf8), !playlistText.isEmpty else {
                    writeDebug("[XMHLSProxy] playlist fetch EMPTY for ch \(channelNumber)")
                    self.sendErrorResponse(status: 502, message: "Failed to fetch playlist", to: connection)
                    return
                }

                writeDebug("[XMHLSProxy] playlist fetched, \(playlistText.count) bytes for ch \(channelNumber)")

                let rewritten = self.rewriteM3U8(playlistText, channelId: channelId, rate: rate)
                if let body = rewritten.data(using: .utf8) {
                    self.sendResponse(
                        status: 200,
                        contentType: "application/vnd.apple.mpegurl",
                        body: body,
                        isHead: isHead,
                        to: connection
                    )
                } else {
                    self.sendErrorResponse(status: 500, message: "Failed to encode playlist", to: connection)
                }
            } catch {
                let code = (error as NSError).code
                writeDebug("[XMHLSProxy] playlist fetch error code=\(code)")
                self.sendErrorResponse(status: 502, message: "Fetch failed", to: connection)
            }
        }
    }

    // MARK: - Audio Route (/aac/{channelId}/{segment} or legacy /aac/{segment})

    private func handleAudioRequest(path: String, rangeHeader: String?, isHead: Bool, to connection: NWConnection) {
        trackTask { [weak self] in
            guard let self else { return }

            let remainder = String(path.dropFirst("/aac/".count))
            guard !remainder.isEmpty,
                  !remainder.contains(".."),
                  !remainder.contains("\\"),
                  !remainder.contains("?"),
                  !remainder.contains("#"),
                  !remainder.hasPrefix("/") else {
                self.sendErrorResponse(status: 400, message: "Invalid segment path", to: connection)
                return
            }

            let channelId: String
            let segment: String
            let rate: XMStreamRate
            let components = remainder.components(separatedBy: "/")
            switch components.count {
            case 3:
                guard let playlistRate = XMStreamRate(rawValue: components[1]) else {
                    self.sendErrorResponse(status: 400, message: "Invalid segment rate", to: connection)
                    return
                }
                channelId = components[0]
                rate = playlistRate
                segment = components[2]
            case 2:
                channelId = components[0]
                rate = .current
                segment = components[1]
            case 1:
                channelId = userX.channel
                rate = .current
                segment = remainder
            default:
                self.sendErrorResponse(status: 400, message: "Invalid segment path", to: connection)
                return
            }
            guard !channelId.isEmpty, !segment.isEmpty else {
                self.sendErrorResponse(status: 400, message: "Invalid segment path", to: connection)
                return
            }

            guard XMRadioService.shared.currentChannel?.id == channelId else {
                self.sendErrorResponse(status: 410, message: "Channel changed", to: connection)
                return
            }

            let endpoint = AudioX(data: segment, channelId: channelId, rate: rate)
            guard let url = URL(string: endpoint) else {
                self.sendErrorResponse(status: 502, message: "Bad audio URL", to: connection)
                return
            }

            do {
                let (audioData, response) = try await URLSession.shared.data(
                    for: self.makeUpstreamRequest(url: url, rangeHeader: rangeHeader)
                )
                guard !Task.isCancelled, self.isRunning else {
                    connection.cancel()
                    self.removeConnection(connection)
                    return
                }
                guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
                    throw URLError(.badServerResponse)
                }

                guard !audioData.isEmpty else {
                    writeDebug("[XMHLSProxy] audio segment EMPTY: \(segment)")
                    self.sendErrorResponse(status: 502, message: "Failed to fetch audio", to: connection)
                    return
                }

                self.sendResponse(
                    status: httpResponse.statusCode,
                    contentType: "audio/aac",
                    contentRange: httpResponse.value(forHTTPHeaderField: "Content-Range"),
                    acceptRanges: httpResponse.value(forHTTPHeaderField: "Accept-Ranges"),
                    body: audioData,
                    isHead: isHead,
                    to: connection
                )
            } catch {
                let code = (error as NSError).code
                writeDebug("[XMHLSProxy] audio fetch error code=\(code)")
                self.sendErrorResponse(status: 502, message: "Fetch failed", to: connection)
            }
        }
    }

    // MARK: - Key Route (/key)

    private func handleKeyRequest(isHead: Bool, to connection: NWConnection) {
        guard let data = Data(base64Encoded: userX.key), data.count == 16 else {
            writeDebug("[XMHLSProxy] key decode FAILED or invalid length")
            sendErrorResponse(status: 404, message: "No key available", to: connection)
            return
        }

        sendResponse(status: 200, contentType: "application/octet-stream", body: data, isHead: isHead, to: connection)
    }

    // MARK: - M3U8 Rewriting

    private func rewriteM3U8(_ content: String, channelId: String, rate: XMStreamRate) -> String {
        let lines = content.components(separatedBy: "\n")
        var result: [String] = []
        result.reserveCapacity(lines.count)

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                result.append(line)
                continue
            }

            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-KEY") {
                    result.append(rewriteKeyTagURI(in: line))
                } else if trimmed.contains("URI=\"http") {
                    result.append(rewriteURIAttributes(in: line))
                } else {
                    result.append(line)
                }
                continue
            }

            // Media segment URI line
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"), let url = URL(string: trimmed) {
                let segName = url.lastPathComponent
                result.append("http://127.0.0.1:\(port)/aac/\(channelId)/\(rate.rawValue)/\(segName)")
            } else {
                let cleanSegment = (trimmed as NSString).lastPathComponent
                result.append("/aac/\(channelId)/\(rate.rawValue)/\(cleanSegment)")
            }
        }

        return result.joined(separator: "\n")
    }

    private func rewriteKeyTagURI(in line: String) -> String {
        let pattern = "URI=\"([^\"]+)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return line }
        let range = NSRange(location: 0, length: (line as NSString).length)
        return regex.stringByReplacingMatches(
            in: line,
            range: range,
            withTemplate: "URI=\"/key\""
        )
    }

    private func rewriteURIAttributes(in line: String) -> String {
        var result = line
        let pattern = "URI=\"(https?://[^\"]+)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return line }
        let nsLine = line as NSString
        let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))

        for match in matches.reversed() {
            guard match.numberOfRanges >= 2 else { continue }
            let urlRange = match.range(at: 1)
            let urlString = nsLine.substring(with: urlRange)
            if let url = URL(string: urlString) {
                let localPath = url.path
                let fullRange = match.range(at: 0)
                result = (result as NSString).replacingCharacters(
                    in: fullRange,
                    with: "URI=\"http://127.0.0.1:\(port)\(localPath)\""
                )
            }
        }

        return result
    }

    // MARK: - HTTP Response Helpers

    private func sendResponse(
        status: Int,
        contentType: String,
        contentRange: String? = nil,
        acceptRanges: String? = nil,
        body: Data,
        isHead: Bool = false,
        to connection: NWConnection
    ) {
        let statusText = HTTPURLResponse.localizedString(forStatusCode: status)
        var header = "HTTP/1.1 \(status) \(statusText)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        if let contentRange {
            header += "Content-Range: \(contentRange)\r\n"
        }
        if let acceptRanges {
            header += "Accept-Ranges: \(acceptRanges)\r\n"
        }
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"

        guard let headerData = header.data(using: .utf8) else {
            connection.cancel()
            removeConnection(connection)
            return
        }

        var fullResponse = headerData
        if !isHead {
            fullResponse.append(body)
        }

        connection.send(
            content: fullResponse,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                Task { @MainActor in
                    self?.removeConnection(connection)
                }
            }
        )
    }

    private func sendErrorResponse(status: Int, message: String, to connection: NWConnection) {
        let body = message.data(using: .utf8) ?? Data()
        sendResponse(status: status, contentType: "text/plain", body: body, to: connection)
    }

    private func removeConnection(_ connection: NWConnection) {
        activeConnections.removeAll { $0 === connection }
    }
}
