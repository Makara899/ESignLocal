import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NavigationStack {
            Form {
                Section("Auto-Refresh Schedule") {
                    Stepper("Refresh \(appState.autoRefreshThresholdHours)h before expiry", value: $appState.autoRefreshThresholdHours, in: 6...144, step: 6)
                    TextField("PC Companion LAN URL", text: $appState.pcCompanionURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Anisette Server URL (optional)", text: $appState.anisetteServerURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Signing Defaults") {
                    TextField("Default Bundle ID Suffix (optional)", text: $appState.defaultBundleSuffix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Activity Logs (\(appState.logs.count))") {
                    if appState.logs.isEmpty {
                        Text("No logs yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.logs.prefix(60)) { log in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("[\(log.level.rawValue)] \(log.timestamp.formatted(date: .omitted, time: .standard))")
                                    .font(.caption2.bold())
                                    .foregroundStyle(color(for: log.level))
                                Text(log.message)
                                    .font(.system(.caption2, design: .monospaced))
                            }
                        }
                        Button("Clear Logs", role: .destructive) {
                            appState.logs.removeAll()
                        }
                    }
                }
            }
            .navigationTitle("Settings")
        }
    }

    private func color(for level: LogEntry.Level) -> Color {
        switch level {
        case .info: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
