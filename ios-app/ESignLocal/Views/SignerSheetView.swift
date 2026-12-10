import SwiftUI
import UniformTypeIdentifiers

struct SignerSheetView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appleAuth = AppleIDAuthService.shared
    @Environment(\.dismiss) private var dismiss

    let item: IPAItem

    @State private var options = SigningOptions()
    @State private var signingMethod: SigningMethod = .freeAppleID
    @State private var selectedCertID: UUID?
    @State private var showDylibPicker = false
    @State private var isSigning = false
    @State private var signingLogs: [String] = []
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("App Identity") {
                    TextField("App Name", text: $options.customAppName)
                    TextField("Bundle Identifier", text: $options.customBundleID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Version", text: $options.customVersion)
                    TextField("Minimum iOS Version", text: $options.customMinimumOS)
                }

                Section("Signing & Auto-Refresh") {
                    Picker("Signing Mode", selection: $signingMethod) {
                        ForEach(SigningMethod.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    if signingMethod == .freeAppleID {
                        if let acct = appleAuth.storedAccount {
                            Label("Using Apple ID: \(acct.appleID)", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Text("Not signed in with Apple ID yet. Go to the Certificates & ID tab and sign in first.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else if appState.certificates.isEmpty {
                        Text("No .p12 + .mobileprovision certificate imported yet. Add one in the Certificates & ID tab.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Picker("Certificate", selection: $selectedCertID) {
                            ForEach(appState.certificates) { cert in
                                Text("\(cert.displayName) (\(cert.daysRemaining)d)").tag(Optional(cert.id))
                            }
                        }
                    }

                    Toggle("Enable 7-Day Auto-Refresh", isOn: $options.autoRefreshEnabled)
                }

                Section("Tweaks & Modifications") {
                    Toggle("Enable Files App Sharing", isOn: $options.enableFileSharing)
                    Toggle("Remove URL Schemes", isOn: $options.removeURLSchemes)

                    Button("Inject .dylib Tweak...") {
                        showDylibPicker = true
                    }

                    ForEach(options.injectDylibPaths, id: \.self) { path in
                        HStack {
                            Image(systemName: "puzzlepiece.extension.fill")
                                .foregroundStyle(.purple)
                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                .font(.caption)
                            Spacer()
                            Button(role: .destructive) {
                                options.injectDylibPaths.removeAll { $0 == path }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                        }
                    }
                }

                if !signingLogs.isEmpty {
                    Section("Signing Output") {
                        ForEach(signingLogs, id: \.self) { line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("Sign \(item.appName)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSigning ? "Signing..." : "Sign Now") {
                        Task { await runSign() }
                    }
                    .disabled(isSigning || !canSign)
                }
            }
            .onAppear {
                options.customAppName = item.appName
                options.customBundleID = appState.defaultBundleSuffix.isEmpty
                    ? item.bundleID
                    : "\(item.bundleID).\(appState.defaultBundleSuffix)"
                options.customVersion = item.shortVersion
                options.customMinimumOS = item.minimumOSVersion
                selectedCertID = appState.activeCertificate()?.id
            }
            .fileImporter(
                isPresented: $showDylibPicker,
                allowedContentTypes: [UTType(filenameExtension: "dylib") ?? .data],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    for url in urls {
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        let dest = StorageManager.shared.tweaksDirectory.appendingPathComponent(url.lastPathComponent)
                        try? FileManager.default.removeItem(at: dest)
                        if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                            options.injectDylibPaths.append(dest.path)
                        }
                    }
                }
            }
        }
    }

    private var canSign: Bool {
        if signingMethod == .freeAppleID {
            return appleAuth.storedAccount != nil
        }
        return !appState.certificates.isEmpty
    }

    private func runSign() async {
        var cert: SigningCertificate?
        if signingMethod == .certificate {
            guard let certID = selectedCertID,
                  let found = appState.certificates.first(where: { $0.id == certID }) else {
                errorMessage = "Please import and select a .p12 signing certificate first."
                return
            }
            cert = found
        } else if appleAuth.storedAccount == nil {
            errorMessage = "Please sign in with your Apple ID in Certificates & ID first."
            return
        }

        isSigning = true
        errorMessage = nil
        signingLogs.removeAll()
        defer { isSigning = false }

        do {
            let record = try await IPAArchiveService.shared.signIPA(
                item: item,
                certificate: cert,
                signingMethod: signingMethod,
                pairingStatus: appState.pairingStatus,
                options: options
            ) { msg in
                Task { @MainActor in
                    signingLogs.append(msg)
                    appState.log(msg, level: .info)
                }
            }

            appState.signedApps.removeAll { $0.bundleID == record.bundleID }
            appState.signedApps.insert(record, at: 0)
            appState.saveAll()
            AutoRefreshManager.shared.scheduleExpiryNotifications(for: appState.signedApps)
            appState.log("Signed \(record.appName) successfully.", level: .success)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            appState.log("Signing failed: \(error.localizedDescription)", level: .error)
        }
    }
}
