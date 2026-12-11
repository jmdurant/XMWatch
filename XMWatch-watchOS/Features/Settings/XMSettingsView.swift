import SwiftUI
import StarPlayrRadioKit

struct XMSettingsView: View {
    @Environment(XMRadioService.self) private var radioService

    @State private var selectedRegion = UserDefaults.standard.string(forKey: "xm_region") ?? appRegion
    @State private var resumeLastChannel = UserDefaults.standard.bool(forKey: "xm_resume_last_channel")
    @State private var debugMode = UserDefaults.standard.bool(forKey: "xm_debug_mode")

    @AppStorage("xm_wifi_stream_rate") private var wifiRate = XMStreamRate.high
    @AppStorage("xm_cellular_stream_rate") private var cellularRate = XMStreamRate.standard

    var body: some View {
        List {
            Section("Playback") {
                Picker("Wi-Fi Quality", selection: $wifiRate) {
                    ForEach(XMStreamRate.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Cellular Quality", selection: $cellularRate) {
                    ForEach(XMStreamRate.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Resume Last Channel", isOn: $resumeLastChannel)
                    .onChange(of: resumeLastChannel) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: "xm_resume_last_channel")
                    }
            }

            Section("Region") {
                Picker("Region", selection: $selectedRegion) {
                    Text("United States").tag("US")
                    Text("Canada").tag("CA")
                }
                .onChange(of: selectedRegion) { _, newValue in
                    UserDefaults.standard.set(newValue, forKey: "xm_region")
                    Task {
                        await radioService.configure(region: newValue)
                    }
                }
            }

            Section("Debug") {
                Toggle("Debug Mode", isOn: $debugMode)
                    .onChange(of: debugMode) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: "xm_debug_mode")
                    }
            }

            Section("Account") {
                if let email = UserDefaults.standard.string(forKey: "email"), !email.isEmpty {
                    LabeledContent("Email", value: email)
                }

                if let user = UserDefaults.standard.string(forKey: "user"), !user.isEmpty {
                    LabeledContent("Username", value: user)
                }

                Button(role: .destructive) {
                    radioService.signOut()
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .navigationTitle("Settings")
    }
}
