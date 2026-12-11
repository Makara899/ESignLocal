import SwiftUI

struct UpdatesView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appleAuth = AppleIDAuthService.shared

    @State private var latestRelease: ESignLocalRelease?
    @State private var appUpdates: [AppUpdateCandidate] = []
    @State private var lastCheckedAt: Date?
    @State private var isChecking = false
    @State private var isInstalling = false
    @State private var showSelfUpdateConfirmation = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?

    private let appBundleID = "com.esignlocal.app"

    var body: some View {
        NavigationStack {
            List {
                Section("ESignLocal") {
                    if let latestRelease {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(selfUpdateAvailable ? "Update available: \(latestRelease.version)" : "Latest release: \(latestRelease.version)")
                                    .font(.headline)
                                Text("Installed version: \(installedVersion)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selfUpdateAvailable {
                                Image(systemName: "arrow.down.circle.fill")
                                    .foregroundStyle(.blue)
                            }
                        }

                        Link("View GitHub release", destination: latestRelease.htmlURL)

                        if selfUpdateAvailable {
                            if latestRelease.ipaAsset != nil {
                                Button("Install ESignLocal Update") {
                                    showSelfUpdateConfirmation = true
                                }
                                .disabled(isInstalling)
                            } else {
                                Text("This release has no IPA asset yet.")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    } else if lastCheckedAt != nil {
                        Text("No published ESignLocal release was found.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Check GitHub Releases for an ESignLocal update.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Installed App Updates") {
                    if appUpdates.isEmpty {
                        Text(lastCheckedAt == nil ? "Check your configured app sources for newer versions." : "No updates found for installed apps.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appUpdates) { update in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(update.record.appName)
                                    .font(.headline)
                                Text("v\(update.record.version) → v\(update.entry.version)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(update.sourceName)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                Button(isInstalling ? "Installing..." : "Download, Sign & Install") {
                                    Task { await installAppUpdate(update) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(isInstalling)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section {
                    Button(isChecking ? "Checking..." : "Check for Updates") {
                        Task { await checkForUpdates() }
                    }
                    .disabled(isChecking || isInstalling)

                    if let lastCheckedAt {
                        Text("Last checked \(lastCheckedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Updates")
            .overlay {
                if isInstalling {
                    ProgressView("Preparing update...")
                        .padding()
                        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .confirmationDialog(
                "Install ESignLocal \(latestRelease?.version ?? "")?",
                isPresented: $showSelfUpdateConfirmation,
                titleVisibility: .visible
            ) {
                Button("Sign and Install Update") {
                    Task { await installESignLocalUpdate() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The update can replace this app without deleting its data only when it is signed with the same Apple Developer team as the installed copy. Sign in with that Apple ID or select a certificate from that team.")
            }
            .alert(errorMessage == nil ? "Update" : "Update Error", isPresented: Binding(
                get: { errorMessage != nil || statusMessage != nil },
                set: {
                    if !$0 {
                        errorMessage = nil
                        statusMessage = nil
                    }
                }
            )) {
                Button("OK", role: .cancel) {
                    errorMessage = nil
                    statusMessage = nil
                }
            } message: {
                Text(errorMessage ?? statusMessage ?? "")
            }
        }
    }

    private var installedVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
    }

    private var selfUpdateAvailable: Bool {
        guard let latestRelease else { return false }
        return latestRelease.version.compare(installedVersion, options: .numeric) == .orderedDescending
    }

    private func checkForUpdates() async {
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }

        var failures: [String] = []
        do {
            latestRelease = try await UpdatesService.shared.latestESignLocalRelease()
        } catch {
            failures.append("ESignLocal: \(error.localizedDescription)")
        }

        do {
            appUpdates = try await UpdatesService.shared.availableAppUpdates(
                signedApps: appState.signedApps,
                sources: appState.sources
            )
        } catch {
            failures.append("App sources: \(error.localizedDescription)")
        }

        lastCheckedAt = Date()
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
        }
    }

    private func installAppUpdate(_ update: AppUpdateCandidate) async {
        isInstalling = true
        errorMessage = nil
        defer { isInstalling = false }

        var downloadedIPA: URL?
        defer {
            if let downloadedIPA {
                try? FileManager.default.removeItem(at: downloadedIPA)
            }
        }

        do {
            guard let downloadURL = URL(string: update.entry.downloadURL) else {
                throw NSError(domain: "ESignLocal", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "The app source provided an invalid update URL."
                ])
            }
            let downloaded = try await UpdatesService.shared.downloadIPA(
                from: downloadURL,
                suggestedName: "\(update.entry.name)_\(update.entry.version)"
            )
            downloadedIPA = downloaded
            let importedItem = try await UpdatesService.shared.importIPA(
                from: downloaded,
                expectedBundleID: update.record.bundleID
            )
            let item = try storeImportedIPA(importedItem)

            var options = update.record.signingOptions ?? SigningOptions()
            options.customAppName = update.record.appName
            options.customBundleID = update.record.bundleID
            options.customVersion = ""
            options.autoRefreshEnabled = update.record.autoRefreshEnabled

            let certificate = try signingCertificate(for: update.record)
            var replacement = try await IPAArchiveService.shared.signIPA(
                item: item,
                certificate: certificate,
                signingMethod: update.record.signingMethod,
                pairingStatus: appState.pairingStatus,
                options: options
            ) { message in
                Task { @MainActor in appState.log(message, level: .info) }
            }
            replacement.id = update.record.id
            replacement.sourceIPAName = item.fileName
            replacement.autoRefreshEnabled = update.record.autoRefreshEnabled
            replacement.signingOptions = options
            replaceRecord(replacement)

            do {
                let installMessage = try await install(replacement)
                replacement.lastRefreshedAt = Date()
                replacement.lastRefreshStatus = installMessage
                replaceRecord(replacement)
                appState.log("Updated \(replacement.appName) to v\(replacement.version).", level: .success)
                statusMessage = "\(replacement.appName) was updated to version \(replacement.version)."
            } catch {
                replacement.lastRefreshStatus = "Pending install: \(error.localizedDescription)"
                replaceRecord(replacement)
                throw error
            }
        } catch {
            errorMessage = error.localizedDescription
            appState.log("App update failed: \(error.localizedDescription)", level: .error)
        }
    }

    private func installESignLocalUpdate() async {
        guard let release = latestRelease, let asset = release.ipaAsset else { return }
        isInstalling = true
        errorMessage = nil
        defer { isInstalling = false }

        var downloadedIPA: URL?
        defer {
            if let downloadedIPA {
                try? FileManager.default.removeItem(at: downloadedIPA)
            }
        }

        do {
            let downloaded = try await UpdatesService.shared.downloadIPA(
                from: asset.browserDownloadURL,
                suggestedName: "ESignLocal_\(release.version)"
            )
            downloadedIPA = downloaded
            let importedItem = try await UpdatesService.shared.importIPA(
                from: downloaded,
                expectedBundleID: appBundleID
            )
            let item = try storeImportedIPA(importedItem)

            let existingRecord = appState.signedApps.first { $0.bundleID == appBundleID }
            let signingMethod = existingRecord?.signingMethod
                ?? (appleAuth.storedAccount == nil ? .certificate : .freeAppleID)
            let certificate = try signingCertificate(for: existingRecord, method: signingMethod)

            var options = existingRecord?.signingOptions ?? SigningOptions()
            options.customAppName = item.appName
            options.customBundleID = appBundleID
            options.customVersion = ""
            options.autoRefreshEnabled = false

            let signedUpdate = try await IPAArchiveService.shared.signIPA(
                item: item,
                certificate: certificate,
                signingMethod: signingMethod,
                pairingStatus: appState.pairingStatus,
                options: options
            ) { message in
                Task { @MainActor in appState.log(message, level: .info) }
            }
            _ = try await install(signedUpdate)
            appState.log("Installing ESignLocal \(release.version). The app may close while iOS applies the update.", level: .success)
            statusMessage = "The ESignLocal update was sent to the installer. If the signing team matches, iOS will update the app and preserve its data."
        } catch {
            errorMessage = error.localizedDescription
            appState.log("ESignLocal self-update failed: \(error.localizedDescription)", level: .error)
        }
    }

    private func signingCertificate(
        for record: SignedAppRecord?,
        method: SigningMethod? = nil
    ) throws -> SigningCertificate? {
        let selectedMethod = method ?? record?.signingMethod ?? .freeAppleID
        guard selectedMethod == .certificate else {
            guard let account = appleAuth.storedAccount else {
                throw NSError(domain: "ESignLocal", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Sign in with the Apple ID used for this app before updating."
                ])
            }
            if let signingTeamID = record?.signingTeamID, signingTeamID != account.teamID {
                throw NSError(domain: "ESignLocal", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "The signed-in Apple ID belongs to a different Developer team than this app."
                ])
            }
            return nil
        }

        let selected: SigningCertificate?
        if let record {
            let matchingCertificate = appState.certificates.first(where: {
                $0.id == record.certificateID && !$0.isExpired
            }) ?? record.signingTeamID.flatMap { teamID in
                appState.certificates.first(where: { $0.teamID == teamID && !$0.isExpired })
            }
            guard let matchingCertificate else {
                throw NSError(domain: "ESignLocal", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "No unexpired signing certificate from the original Developer team is available."
                ])
            }
            selected = matchingCertificate
        } else {
            selected = appState.certificates.first { !$0.isExpired }
        }
        guard let selected else {
            throw NSError(domain: "ESignLocal", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "No unexpired signing certificate is available for this update."
            ])
        }
        if let signingTeamID = record?.signingTeamID, signingTeamID != selected.teamID {
            throw NSError(domain: "ESignLocal", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "The signing certificate belongs to a different Developer team than this app."
            ])
        }
        return selected
    }

    private func install(_ record: SignedAppRecord) async throws -> String {
        if appState.refreshMode == .pcCompanionWiFi {
            return try await DevicePairingInstaller.shared.installViaPCCompanion(
                record: record,
                companionBaseURL: appState.pcCompanionURL
            )
        }

        try await DevicePairingInstaller.shared.installViaMinimuxer(
            ipaURL: URL(fileURLWithPath: record.signedIPAPath),
            bundleID: record.bundleID,
            pairingStatus: appState.pairingStatus
        )
        return "Installed via Minimuxer"
    }

    private func replaceRecord(_ record: SignedAppRecord) {
        if let index = appState.signedApps.firstIndex(where: { $0.id == record.id }) {
            appState.signedApps[index] = record
            appState.saveAll()
            AutoRefreshManager.shared.scheduleExpiryNotifications(for: appState.signedApps)
        }
    }

    private func storeImportedIPA(_ item: IPAItem) throws -> IPAItem {
        if let existing = appState.ipaLibrary.first(where: {
            $0.bundleID == item.bundleID && $0.shortVersion == item.shortVersion
        }) {
            try FileManager.default.removeItem(atPath: item.localPath)
            return existing
        }

        appState.ipaLibrary.insert(item, at: 0)
        appState.saveAll()
        return item
    }
}
