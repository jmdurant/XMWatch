import Foundation
import MediaPlayer
import UIKit

@MainActor
final class NowPlayingManager {
    private weak var coordinator: (any PlayerCoordinating)?
    private let commandCenter = MPRemoteCommandCenter.shared()
    private let infoCenter = MPNowPlayingInfoCenter.default()

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    private var artworkTask: Task<Void, Never>?
    private var artworkGeneration = UUID()
    var onTogglePlayback: (() -> Void)?
    var onNextChannel: (() -> Void)?
    var onPreviousChannel: (() -> Void)?
    private var lastArtworkURL: URL?
    private var failedArtworkURL: URL?
    private var lastDonatedChannelID: String?
    private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []

    init(coordinator: any PlayerCoordinating) {
        self.coordinator = coordinator
        setupRemoteCommands()
    }

    isolated deinit {
        artworkTask?.cancel()
        removeRemoteCommands()
    }

    // MARK: - Remote Commands

    private func setupRemoteCommands() {
        commandCenter.playCommand.isEnabled = true
        let playTarget = commandCenter.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPlay?() }
            return .success
        }
        remoteCommandTargets.append((commandCenter.playCommand, playTarget))

        commandCenter.pauseCommand.isEnabled = true
        let pauseTarget = commandCenter.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPause?() }
            return .success
        }
        remoteCommandTargets.append((commandCenter.pauseCommand, pauseTarget))

        commandCenter.togglePlayPauseCommand.isEnabled = true
        let toggleTarget = commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onTogglePlayback?() }
            return .success
        }
        remoteCommandTargets.append((commandCenter.togglePlayPauseCommand, toggleTarget))

        // No seek for live radio
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.isEnabled = false

        // Next/Previous channel
        commandCenter.nextTrackCommand.isEnabled = true
        let nextTarget = commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onNextChannel?() }
            return .success
        }
        remoteCommandTargets.append((commandCenter.nextTrackCommand, nextTarget))

        commandCenter.previousTrackCommand.isEnabled = true
        let prevTarget = commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPreviousChannel?() }
            return .success
        }
        remoteCommandTargets.append((commandCenter.previousTrackCommand, prevTarget))
    }

    private func removeRemoteCommands() {
        for (command, target) in remoteCommandTargets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        remoteCommandTargets.removeAll()
    }

    // MARK: - XM Metadata

    func updateMetadata(title: String, artist: String, channel: XMChannel, artworkURL: URL?) {
        var info = infoCenter.nowPlayingInfo ?? [:]

        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = artist
        info[MPMediaItemPropertyAlbumTitle] = "\(channel.name) - Ch. \(channel.number)"
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        if let appEntityIdentifier =
            XMRadioEntityDonations.nowPlayingIdentifier(for: channel) {
            info[MPNowPlayingInfoPropertyAppEntityIdentifiers] = [
                appEntityIdentifier
            ]
        }

        if artworkURL != lastArtworkURL {
            artworkTask?.cancel()
            artworkTask = nil
            artworkGeneration = UUID()
            lastArtworkURL = artworkURL
            failedArtworkURL = nil
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
        }

        infoCenter.nowPlayingInfo = info

        if channel.id != lastDonatedChannelID {
            lastDonatedChannelID = channel.id
            XMRadioEntityDonations.update(with: channel)
        }

        if let artworkURL,
           artworkURL != failedArtworkURL,
           artworkTask == nil,
           info[MPMediaItemPropertyArtwork] == nil {
            loadArtwork(from: artworkURL)
        }
    }

    private func loadArtwork(from url: URL) {
        guard !UIApplication.shared.systemPrefersReducedResourceUsage else { return }
        let generation = artworkGeneration
        artworkTask = Task {
            defer { if generation == self.artworkGeneration { self.artworkTask = nil } }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                if !Task.isCancelled, generation == self.artworkGeneration, self.lastArtworkURL == url {
                    self.failedArtworkURL = url
                }
                return
            }

            let image: UIImage? = await Task.detached(priority: .utility) {
                guard let original = UIImage(data: data),
                      original.size.width > 0, original.size.height > 0 else {
                    return nil
                }
                // Composite onto a dark background so white/transparent logos are visible
                let size = original.size
                let format = UIGraphicsImageRendererFormat()
                format.scale = original.scale
                format.opaque = true
                let renderer = UIGraphicsImageRenderer(size: size, format: format)
                return renderer.image { ctx in
                    UIColor(white: 0.15, alpha: 1).setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    original.draw(in: CGRect(origin: .zero, size: size))
                }
            }.value

            guard !Task.isCancelled, generation == self.artworkGeneration,
                  self.lastArtworkURL == url else {
                return
            }
            guard let image else {
                self.failedArtworkURL = url
                return
            }

            let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            var info = self.infoCenter.nowPlayingInfo ?? [:]
            info[MPMediaItemPropertyArtwork] = artwork
            self.infoCenter.nowPlayingInfo = info
        }
    }

    // MARK: - Playback State

    func updatePlaybackState(rate: Double) {
        var info = infoCenter.nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        infoCenter.nowPlayingInfo = info
    }

    // MARK: - Teardown

    func invalidate() {
        artworkGeneration = UUID()
        artworkTask?.cancel()
        artworkTask = nil
        lastArtworkURL = nil
        failedArtworkURL = nil
        lastDonatedChannelID = nil
        removeRemoteCommands()
        infoCenter.nowPlayingInfo = nil
    }
}
