import SwiftUI
import StarPlayrRadioKit

@main
struct XMWatchApp: App {
    @State private var radioService = XMRadioService.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        UserDefaults.standard.register(defaults: [
            "xm_resume_last_channel": true
        ])
        PlaybackConnectivity.shared.start(service: XMRadioService.shared)
    }

    var body: some Scene {
        WindowGroup {
            XMContentView()
                .environment(radioService)
                .task {
                    let region = UserDefaults.standard.string(forKey: "xm_region")
                        ?? (Locale.current.region?.identifier == "CA" ? "CA" : "US")
                    await radioService.configure(region: region)
                    XMWatchShortcuts.updateAppShortcutParameters()
                }
                .onOpenURL { url in
                    Task {
                        if let channelID = XMRadioCatalog.channelID(from: url) {
                            _ = await XMRadioCatalog.play(channelID: channelID)
                        }
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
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
