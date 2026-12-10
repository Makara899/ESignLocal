import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showImporter = false
    @State private var selectedIPAForSigning: IPAItem?
    @State private var showURLDownloadAlert = false
    @State private var ipaDownloadURL = ""
    @State private var isDownloading = false
    @State private var isInstalling = false
    @State private var installStatusMessage: String?
    @State private var shareURL: URL?

    var body: some View {
        NavigationStack {
            List {
                if appState.ipaLibrary.isEmpty && appState.signedApps.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 42))
                                .foregroundStyle(.blue)
                            Text("No IPA Files Yet")
                                .font(.headline)
                            Text("Import .ipa files from Files, iCloud Drive, or a Repo Source to sign, inject tweaks, and install onto your iPhone.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("Import .ipa File") {
                                showImporter = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                }

                if !appState.ipaLibrary.isEmpty {
                    Section("Imported IPAs (\(appState.ipaLibrary.count))") {
                        ForEach(appState.ipaLibrary) { item in
                            HStack(spacing: 12) {
                                IPAAvatarView(base64: item.iconBase64, fallbackText: item.appName)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.appName)
                                        .font(.headline)
                                    Text("\(item.bundleID) • v\(item.shortVersion)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text("\(item.formattedSize) • iOS \(item.minimumOSVersion)+")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Button("Sign") {
                                    selectedIPAForSigning = item
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    appState.deleteIPA(item)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if !appState.signedApps.isEmpty {
                    Section("Signed IPAs Ready to Install") {
                        ForEach(appState.signedApps) { record in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(record.appName)
                                            .font(.headline)
                                        Text("\(record.bundleID) • v\(record.version)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ExpiryBadge(record: record)
                                }
                                HStack(spacing: 10) {
                                    Button("Install") {
                                        Task { await installSignedApp(record) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                    Button("Share IPA") {
                                        shareURL = URL(fileURLWithPath: record.signedIPAPath)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("ESignLocal")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showImporter = true
                        } label: {
                            Label("Import from Files", systemImage: "folder")
                        }
                        Button {
                            showURLDownloadAlert = true
                        } label: {
                            Label("Download IPA from URL", systemImage: "link")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .archive, .data],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    Task {
                        for url in urls {
                            await appState.addIPA(from: url)
                        }
                    }
                }
            }
            .alert("Download IPA from URL", isPresented: $showURLDownloadAlert) {
                TextField("https://example.com/app.ipa", text: $ipaDownloadURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Download") {
                    Task { await downloadFromURL() }
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $selectedIPAForSigning) { item in
                SignerSheetView(item: item)
            }
            .sheet(item: $shareURL) { url in
                ActivityShareSheet(items: [url])
            }
            .overlay {
                if isDownloading {
                    ProgressView("Downloading IPA...")
                        .padding()
                        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if isInstalling {
                    ProgressView("Installing onto iPhone...")
                        .padding()
                        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .alert("Install Status", isPresented: Binding(
                get: { installStatusMessage != nil },
                set: { if !$0 { installStatusMessage = nil } }
            )) {
                Button("OK", role: .cancel) { installStatusMessage = nil }
            } message: {
                Text(installStatusMessage ?? "")
            }
        }
    }

    private func downloadFromURL() async {
        let raw = ipaDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        isDownloading = true
        defer { isDownloading = false }
        do {
            let fileURL = try await RepoSourceService.shared.downloadIPA(from: raw, suggestedName: "downloaded_\(Int(Date().timeIntervalSince1970))")
            await appState.addIPA(from: fileURL)
        } catch {
            appState.log("URL download failed: \(error.localizedDescription)", level: .error)
        }
    }

    private func installSignedApp(_ record: SignedAppRecord) async {
        isInstalling = true
        defer { isInstalling = false }

        if appState.refreshMode == .pcCompanionWiFi {
            do {
                let msg = try await DevicePairingInstaller.shared.installViaPCCompanion(
                    record: record,
                    companionBaseURL: appState.pcCompanionURL
                )
                appState.log("PC Companion install: \(msg)", level: .success)
                installStatusMessage = "Installed \(record.appName) via PC Companion Wi-Fi."
            } catch {
                appState.log("PC Companion install failed: \(error.localizedDescription)", level: .error)
                installStatusMessage = "Install failed: \(error.localizedDescription)"
            }
            return
        }

        do {
            try await DevicePairingInstaller.shared.installViaMinimuxer(
                ipaURL: URL(fileURLWithPath: record.signedIPAPath),
                bundleID: record.bundleID,
                pairingStatus: appState.pairingStatus
            )
            appState.log("Installed \(record.appName) directly onto iPhone via Minimuxer.", level: .success)
            installStatusMessage = "\(record.appName) has been installed on your iPhone!"
        } catch {
            appState.log("On-device install failed: \(error.localizedDescription)", level: .error)
            installStatusMessage = "Install failed: \(error.localizedDescription)"
        }
    }
}

struct IPAAvatarView: View {
    let base64: String?
    let fallbackText: String

    var body: some View {
        if let base64, let data = Data(base64Encoded: base64), let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11))
        } else {
            RoundedRectangle(cornerRadius: 11)
                .fill(Color.blue.opacity(0.15))
                .frame(width: 48, height: 48)
                .overlay {
                    Text(String(fallbackText.prefix(2)).uppercased())
                        .font(.headline)
                        .foregroundStyle(.blue)
                }
        }
    }
}

struct ExpiryBadge: View {
    let record: SignedAppRecord

    var body: some View {
        let color: Color = record.isExpired ? .red : (record.needsRefreshSoon ? .orange : .green)
        let label = record.isExpired ? "Expired" : "\(record.daysRemaining)d left"
        Text(label)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
