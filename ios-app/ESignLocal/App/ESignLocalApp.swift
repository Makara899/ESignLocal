import SwiftUI
import UniformTypeIdentifiers

@main
struct ESignLocalApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var refreshManager = AutoRefreshManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .environmentObject(refreshManager)
                .onAppear {
                    refreshManager.requestNotificationPermission()
                    refreshManager.registerBackgroundTasks(appState: appState)
                    refreshManager.scheduleNextBackgroundRefresh()
                    refreshManager.scheduleExpiryNotifications(for: appState.signedApps)
                }
                .onOpenURL { url in
                    Task {
                        if url.pathExtension.lowercased() == "ipa" {
                            await appState.addIPA(from: url)
                        } else if url.pathExtension.lowercased() == "mobiledevicepairing" {
                            try? appState.importPairingFile(from: url)
                        }
                    }
                }
        }
    }
}
