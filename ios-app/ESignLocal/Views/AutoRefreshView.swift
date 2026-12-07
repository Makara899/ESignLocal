import SwiftUI
import UniformTypeIdentifiers

struct AutoRefreshView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var refreshManager: AutoRefreshManager
    @State private var showPairingPicker = false

    var body: some View {
        NavigationStack {
            List {
                Section("Auto-Refresh Transport") {
                    Picker("Refresh Mode", selection: $appState.refreshModeRaw) {
                        ForEach(RefreshMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode.rawValue)
                        }
                    }

                    HStack {
                        Label("Loopback Tunnel (127.0.0.1:62078)", systemImage: "network")
                        Spacer()
                        StatusPill(active: refreshManager.loopbackReachable, activeLabel: "Active", inactiveLabel: "Off")
                    }

                    HStack {
                        Label("Device Pairing File", systemImage: "iphone.badge.checkmark")
                        Spacer()
                        StatusPill(active: appState.pairingStatus.hasPairingFile, activeLabel: "Imported", inactiveLabel: "Missing")
                    }

                    HStack {
                        Label("PC Companion Wi-Fi", systemImage: "desktopcomputer")
                        Spacer()
                        StatusPill(active: refreshManager.pcCompanionReachable, activeLabel: "Online", inactiveLabel: "Offline")
                    }

                    HStack {
                        Button("Import .mobiledevicepairing") {
                            showPairingPicker = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()

                        Button(refreshManager.isRefreshing ? "Refreshing..." : "Refresh All Now") {
                            Task {
                                await refreshManager.refreshExpiringApps(appState: appState, forceAll: true)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(refreshManager.isRefreshing || appState.signedApps.isEmpty)
                    }
                }

                Section("Tracked Apps (7-Day Cycle)") {
                    if appState.signedApps.isEmpty {
                        Text("Signed apps will appear here with their 7-day expiration countdown and background auto-refresh status.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($appState.signedApps) { $record in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(record.appName)
                                        .font(.headline)
                                    Spacer()
                                    ExpiryBadge(record: record)
                                }
                                Text("\(record.bundleID) • \(record.signingMethod.rawValue)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("Status: \(record.lastRefreshStatus)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                HStack {
                                    Toggle("Auto-Refresh", isOn: $record.autoRefreshEnabled)
                                        .labelsHidden()
                                    Text("Auto-Refresh")
                                        .font(.caption)
                                    Spacer()
                                    Button("Refresh") {
                                        Task {
                                            _ = await refreshManager.refreshSingleApp(record, appState: appState)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("How Auto-Refresh Works on iPhone") {
                    Text("""
                    • Free Apple ID profiles expire every 7 days (max 3 active apps on stock iOS).
                    • ESignLocal schedules iOS background refresh tasks + local notifications at 48h, 24h, and 6h before expiry.
                    • On-Device Loopback Mode: requires a one-time .mobiledevicepairing file (from PC Companion) + an App Store loopback VPN (e.g., StosVPN) toggled ON during refresh.
                    • PC Companion Wi-Fi Mode: keeps `companion.py daemon` running on Windows so your PC automatically pushes refreshed IPAs over Wi-Fi without touching your iPhone.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Refresh & Auto")
            .refreshable {
                await refreshManager.probeTransports(appState: appState)
            }
            .fileImporter(
                isPresented: $showPairingPicker,
                allowedContentTypes: [UTType(filenameExtension: "mobiledevicepairing") ?? .xml, .data]
            ) { result in
                if case .success(let url) = result {
                    do {
                        try appState.importPairingFile(from: url)
                    } catch {
                        appState.log("Pairing import error: \(error.localizedDescription)", level: .error)
                    }
                }
            }
        }
    }
}

struct StatusPill: View {
    let active: Bool
    let activeLabel: String
    let inactiveLabel: String

    var body: some View {
        Text(active ? activeLabel : inactiveLabel)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((active ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
            .foregroundStyle(active ? .green : .secondary)
    }
}
