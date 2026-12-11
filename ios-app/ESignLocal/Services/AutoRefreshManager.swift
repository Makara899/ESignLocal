import Foundation
import BackgroundTasks
import UserNotifications
import UIKit

@MainActor
final class AutoRefreshManager: ObservableObject {
    static let shared = AutoRefreshManager()
    static let bgTaskIdentifier = "com.esignlocal.autorefresh"

    @Published var isRefreshing = false
    @Published var lastBackgroundAttempt: Date?
    @Published var loopbackReachable = false
    @Published var pcCompanionReachable = false

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func registerBackgroundTasks(appState: AppState) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgTaskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self.scheduleNextBackgroundRefresh()
                let work = Task {
                    await self.refreshExpiringApps(appState: appState, forceAll: false)
                }
                refreshTask.expirationHandler = {
                    work.cancel()
                }
                let ok = await work.value
                refreshTask.setTaskCompleted(success: ok)
            }
        }
    }

    func scheduleNextBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.bgTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    func scheduleExpiryNotifications(for apps: [SignedAppRecord]) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()

        for app in apps where app.autoRefreshEnabled && !app.isExpired {
            let offsets: [(hours: Double, label: String)] = [
                (48, "expires in 48 hours"),
                (24, "expires in 24 hours"),
                (6, "expires in 6 hours — open ESignLocal to refresh")
            ]
            for item in offsets {
                let fireDate = app.expiresAt.addingTimeInterval(-item.hours * 3600)
                guard fireDate > Date() else { continue }
                let content = UNMutableNotificationContent()
                content.title = "Auto-Refresh Reminder: \(app.appName)"
                content.body = "\(app.appName) \(item.label)."
                content.sound = .default

                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let id = "expiry-\(app.id.uuidString)-\(Int(item.hours))"
                center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            }
        }
    }

    func probeTransports(appState: AppState) async {
        loopbackReachable = await DevicePairingInstaller.shared.checkLoopbackLockdowndAvailable()
        pcCompanionReachable = await DevicePairingInstaller.shared.pingPCCompanion(companionBaseURL: appState.pcCompanionURL)
    }

    @discardableResult
    func refreshExpiringApps(appState: AppState, forceAll: Bool) async -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastBackgroundAttempt = Date()
        }

        await probeTransports(appState: appState)
        let thresholdSeconds = TimeInterval(appState.autoRefreshThresholdHours * 3600)

        let targets = appState.signedApps.filter { app in
            guard app.autoRefreshEnabled else { return false }
            return forceAll || app.timeRemaining <= thresholdSeconds
        }

        if targets.isEmpty {
            appState.log("Auto-refresh check: all apps still have sufficient validity remaining.", level: .info)
            return true
        }

        var allSucceeded = true
        for target in targets {
            let ok = await refreshSingleApp(target, appState: appState)
            if !ok { allSucceeded = false }
        }

        scheduleExpiryNotifications(for: appState.signedApps)
        return allSucceeded
    }

    func refreshSingleApp(_ record: SignedAppRecord, appState: AppState) async -> Bool {
        appState.log("Refreshing \(record.appName) (\(record.bundleID))...", level: .info)

        var updatedRecord = record
        guard let sourceIPA = appState.ipaLibrary.first(where: { $0.fileName == record.sourceIPAName || $0.bundleID == record.bundleID }) else {
            return failRefresh(
                updatedRecord,
                reason: "The original IPA is missing; import it again before refreshing.",
                appState: appState
            )
        }

        let certificate: SigningCertificate?
        switch record.signingMethod {
        case .freeAppleID:
            guard let account = AppleIDAuthService.shared.storedAccount else {
                return failRefresh(
                    updatedRecord,
                    reason: "Sign in with the Apple ID previously used to sign this app.",
                    appState: appState
                )
            }
            if let signingTeamID = record.signingTeamID, signingTeamID != account.teamID {
                return failRefresh(
                    updatedRecord,
                    reason: "The signed-in Apple ID belongs to a different Developer team than this app.",
                    appState: appState
                )
            }
            certificate = nil
        case .certificate:
            let availableCertificate = appState.certificates.first(where: {
                $0.id == record.certificateID && !$0.isExpired
            }) ?? record.signingTeamID.flatMap { teamID in
                appState.certificates.first(where: { $0.teamID == teamID && !$0.isExpired })
            }
            guard let availableCertificate else {
                return failRefresh(
                    updatedRecord,
                    reason: "No unexpired signing certificate from the original Developer team is available.",
                    appState: appState
                )
            }
            if let signingTeamID = record.signingTeamID, signingTeamID != availableCertificate.teamID {
                return failRefresh(
                    updatedRecord,
                    reason: "The signing certificate belongs to a different Developer team than this app.",
                    appState: appState
                )
            }
            certificate = availableCertificate
        }

        var options = record.signingOptions ?? SigningOptions()
        options.customAppName = record.appName
        options.customBundleID = record.bundleID
        options.customVersion = record.version
        options.autoRefreshEnabled = record.autoRefreshEnabled

        do {
            let resigned = try await IPAArchiveService.shared.signIPA(
                item: sourceIPA,
                certificate: certificate,
                signingMethod: record.signingMethod,
                pairingStatus: appState.pairingStatus,
                options: options
            ) { msg in
                Task { @MainActor in appState.log(msg, level: .info) }
            }
            updatedRecord.signedIPAPath = resigned.signedIPAPath
            updatedRecord.signedIPAName = resigned.signedIPAName
            updatedRecord.signedAt = Date()
            updatedRecord.expiresAt = resigned.expiresAt
            updatedRecord.certificateID = resigned.certificateID
            updatedRecord.signingTeamID = resigned.signingTeamID
            updatedRecord.signingOptions = options
        } catch {
            return failRefresh(updatedRecord, reason: error.localizedDescription, appState: appState)
        }

        do {
            switch appState.refreshMode {
            case .pcCompanionWiFi:
                let msg = try await DevicePairingInstaller.shared.installViaPCCompanion(
                    record: updatedRecord,
                    companionBaseURL: appState.pcCompanionURL
                )
                updatedRecord.lastRefreshedAt = Date()
                updatedRecord.lastRefreshStatus = msg
                updateRecord(updatedRecord, in: appState)
                appState.log("Refreshed \(record.appName) via PC Companion Wi-Fi.", level: .success)
                return true

            case .onDeviceLoopback:
                let ipaURL = URL(fileURLWithPath: updatedRecord.signedIPAPath)
                try await DevicePairingInstaller.shared.installViaMinimuxer(
                    ipaURL: ipaURL,
                    bundleID: updatedRecord.bundleID,
                    pairingStatus: appState.pairingStatus
                )
                updatedRecord.lastRefreshedAt = Date()
                updatedRecord.lastRefreshStatus = "Installed & refreshed on-device via Minimuxer"
                updateRecord(updatedRecord, in: appState)
                appState.log("Refreshed \(record.appName) directly on iPhone via Minimuxer.", level: .success)
                return true
            }
        } catch {
            updatedRecord.lastRefreshStatus = "Pending: \(error.localizedDescription)"
            updateRecord(updatedRecord, in: appState)
            appState.log("Refresh failed for \(record.appName): \(error.localizedDescription)", level: .error)
            return false
        }
    }

    private func updateRecord(_ updated: SignedAppRecord, in appState: AppState) {
        if let idx = appState.signedApps.firstIndex(where: { $0.id == updated.id }) {
            appState.signedApps[idx] = updated
            appState.saveAll()
        }
    }

    private func failRefresh(_ record: SignedAppRecord, reason: String, appState: AppState) -> Bool {
        var failedRecord = record
        failedRecord.lastRefreshStatus = "Refresh failed: \(reason)"
        updateRecord(failedRecord, in: appState)
        appState.log("Refresh failed for \(record.appName): \(reason)", level: .error)
        return false
    }
}
