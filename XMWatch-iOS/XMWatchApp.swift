import SwiftUI
import StarPlayrRadioKit

@main
struct XMWatchApp: App {
    @State private var radioService = XMRadioService.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("xm_appearance") private var appearance = "system"

    private static var skipStartupForTests: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["XM_SKIP_STARTUP_FOR_TESTS"] == "1"
        #else
        false
        #endif
    }

    init() {
        UserDefaults.standard.register(defaults: [
            "xm_resume_last_channel": true,
            "xm_appearance": "system"
        ])
        if !Self.skipStartupForTests {
            PlaybackConnectivity.shared.start(service: XMRadioService.shared)
            _ = MetaGlassesAudioPlayerController.shared
        }
    }

    private var colorScheme: ColorScheme? {
        switch appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(colorScheme)
                .environment(radioService)
                .task {
                    guard !Self.skipStartupForTests else { return }
                    let region = UserDefaults.standard.string(forKey: "xm_region")
                        ?? (Locale.current.region?.identifier == "CA" ? "CA" : "US")
                    await radioService.configure(region: region)
                    XMWatchShortcuts.updateAppShortcutParameters()
                }
                .onOpenURL { url in
                    Task {
                        if let channelID = XMRadioCatalog.channelID(from: url) {
                            _ = await XMRadioCatalog.play(channelID: channelID)
                        } else {
                            _ = await MetaGlassesAudioPlayerController.shared.handleOpenURL(url)
                        }
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    guard !Self.skipStartupForTests else { return }
                    if newPhase == .active {
                        PlaybackConnectivity.shared.refresh()
                        Task {
                            await radioService.refreshSessionOnForeground()
                        }
                    }
                }
        }
    }
}
