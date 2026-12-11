import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var refreshManager: AutoRefreshManager

    var body: some View {
        TabView {
            LibraryView()
                .tabItem {
                    Label("Library", systemImage: "square.stack.3d.up.fill")
                }

            AutoRefreshView()
                .tabItem {
                    Label("Auto-Refresh", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                }
                .badge(expiringCount)

            CertificatesView()
                .tabItem {
                    Label("Certificates", systemImage: "checkmark.seal.fill")
                }

            SourcesView()
                .tabItem {
                    Label("Sources", systemImage: "globe")
                }

            UpdatesView()
                .tabItem {
                    Label("Updates", systemImage: "arrow.down.circle.fill")
                }

            SettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
        }
        .task {
            await refreshManager.probeTransports(appState: appState)
        }
    }

    private var expiringCount: Int {
        appState.signedApps.filter { $0.needsRefreshSoon }.count
    }
}
