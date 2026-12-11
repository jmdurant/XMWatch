import CoreGraphics
import Foundation
import MediaPlayer
import WatchKit

@MainActor
final class WatchNowPlayingManager {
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

        // No seek for live radio — disable skip forward/backward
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
                      let cgImage = original.cgImage,
                      cgImage.width > 0, cgImage.height > 0 else {
                    return nil
                }
                // Thread-safe CoreGraphics composite onto a dark background so transparent logos are visible
                let width = cgImage.width
                let height = cgImage.height
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                guard let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else {
                    return original
                }
                let rect = CGRect(x: 0, y: 0, width: width, height: height)
                context.setFillColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1.0)
                context.fill(rect)
                context.draw(cgImage, in: rect)
                guard let composited = context.makeImage() else { return original }
                return UIImage(cgImage: composited, scale: original.scale, orientation: original.imageOrientation)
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
