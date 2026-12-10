import SwiftUI
import UniformTypeIdentifiers

struct CertificatesView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appleAuth = AppleIDAuthService.shared
    @State private var showImportSheet = false
    @State private var showAppleLoginSheet = false

    var body: some View {
        NavigationStack {
            List {
                Section("Free Apple ID (7-Day On-Device Signing)") {
                    if let account = appleAuth.storedAccount {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(account.appleID, systemImage: "person.crop.circle.badge.checkmark")
                                    .font(.headline)
                                Spacer()
                                Text(account.isFreeTeam ? "Free ID (7d)" : "Paid Team")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.blue.opacity(0.15), in: Capsule())
                                    .foregroundStyle(.blue)
                            }
                            Text("Team: \(account.teamName) (\(account.teamID))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let serial = account.certificateSerial {
                                Text("Dev Cert Serial: \(serial)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            HStack {
                                Button("Re-Authenticate") {
                                    showAppleLoginSheet = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("Sign Out", role: .destructive) {
                                    appleAuth.signOut()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.top, 4)
                        }
                        .padding(.vertical, 4)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Sign in with your Apple ID to automatically generate 7-day signing certificates & provisioning profiles on-device (like SideStore).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Sign In with Apple ID") {
                                showAppleLoginSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 6)
                    }
                }

                if appState.certificates.isEmpty {
                    Section("Custom .p12 + .mobileprovision") {
                        VStack(spacing: 10) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(.orange)
                            Text("Optional: Import .p12 Certificate")
                                .font(.subheadline.bold())
                            Text("If you have a paid 1-year .p12 + .mobileprovision, import it here instead of using a Free Apple ID.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("Import .p12 + .mobileprovision") {
                                showImportSheet = true
                            }
                            .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                } else {
                    Section("Imported .p12 Certificates") {
                        ForEach(appState.certificates) { cert in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(cert.displayName)
                                        .font(.headline)
                                    Spacer()
                                    Text(cert.isExpired ? "Expired" : "\(cert.daysRemaining)d left")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background((cert.isExpired ? Color.red : Color.green).opacity(0.15), in: Capsule())
                                        .foregroundStyle(cert.isExpired ? .red : .green)
                                }
                                Text("Team: \(cert.teamName) (\(cert.teamID))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("Expires: \(cert.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                if cert.isProvisionedWildcard {
                                    Label("Wildcard App ID supported", systemImage: "checkmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.blue)
                                }
                            }
                            .padding(.vertical, 4)
                            .swipeActions {
                                Button(role: .destructive) {
                                    appState.deleteCertificate(cert)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Certificates & ID")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Sign In with Apple ID") {
                            showAppleLoginSheet = true
                        }
                        Button("Import .p12 + .mobileprovision") {
                            showImportSheet = true
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                }
            }
            .sheet(isPresented: $showImportSheet) {
                ImportCertificateSheet()
            }
            .sheet(isPresented: $showAppleLoginSheet) {
                AppleIDLoginSheet()
            }
        }
    }
}

struct AppleIDLoginSheet: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appleAuth = AppleIDAuthService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var appleID = ""
    @State private var password = ""
    @State private var isSigningIn = false
    @State private var errorMessage: String?

    @State private var show2FAPrompt = false
    @State private var twoFactorCode = ""
    @State private var twoFactorContinuation: CheckedContinuation<String?, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section("Apple ID Credentials") {
                    TextField("Apple ID (Email)", text: $appleID)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                }

                Section("Anisette Server") {
                    Picker("Preset", selection: $appleAuth.anisetteServerURL) {
                        ForEach(AppleIDAuthService.presetAnisetteServers, id: \.url) { item in
                            Text("\(item.name) (\(item.url))").tag(item.url)
                        }
                    }
                    TextField("Custom Anisette URL", text: $appleAuth.anisetteServerURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }

                Section {
                    Text("Your credentials are sent directly to Apple's authentication servers using SideStore's AltSign & RemoteAnisette protocol and stored in your iPhone's Keychain for 7-day auto-refresh.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Apple ID Sign In")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSigningIn ? "Signing In..." : "Sign In") {
                        Task { await performSignIn() }
                    }
                    .disabled(isSigningIn || appleID.isEmpty || password.isEmpty)
                }
            }
            .onAppear {
                if let existing = appleAuth.storedAccount?.appleID {
                    appleID = existing
                }
            }
            .alert("Two-Factor Authentication", isPresented: $show2FAPrompt) {
                TextField("6-digit code", text: $twoFactorCode)
                    .keyboardType(.numberPad)
                Button("Verify") {
                    let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
                    twoFactorCode = ""
                    twoFactorContinuation?.resume(returning: code.isEmpty ? nil : code)
                    twoFactorContinuation = nil
                }
                Button("Cancel", role: .cancel) {
                    twoFactorCode = ""
                    twoFactorContinuation?.resume(returning: nil)
                    twoFactorContinuation = nil
                }
            } message: {
                Text("Enter the 6-digit verification code sent to your trusted Apple device or phone number.")
            }
        }
    }

    private func performSignIn() async {
        isSigningIn = true
        errorMessage = nil
        defer { isSigningIn = false }

        do {
            let stored = try await appleAuth.signIn(
                appleID: appleID,
                password: password,
                twoFactorHandler: {
                    await withCheckedContinuation { continuation in
                        self.twoFactorContinuation = continuation
                        self.show2FAPrompt = true
                    }
                }
            )
            appState.log("Signed in as \(stored.appleID) (Team \(stored.teamID)).", level: .success)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            appState.log("Apple ID sign-in failed: \(error.localizedDescription)", level: .error)
        }
    }
}

struct ImportCertificateSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var p12URL: URL?
    @State private var provisionURL: URL?
    @State private var password = ""
    @State private var pickingP12 = false
    @State private var pickingProvision = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Certificate Files") {
                    Button {
                        pickingP12 = true
                    } label: {
                        HStack {
                            Text(".p12 File")
                            Spacer()
                            Text(p12URL?.lastPathComponent ?? "Select...")
                                .foregroundStyle(.secondary)
                        }
                    }

                    SecureField("P12 Password (leave empty if none)", text: $password)

                    Button {
                        pickingProvision = true
                    } label: {
                        HStack {
                            Text(".mobileprovision File")
                            Spacer()
                            Text(provisionURL?.lastPathComponent ?? "Select...")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("Import Certificate")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        Task { await performImport() }
                    }
                    .disabled(p12URL == nil || provisionURL == nil)
                }
            }
            .fileImporter(
                isPresented: $pickingP12,
                allowedContentTypes: [UTType.pkcs12, UTType(filenameExtension: "p12") ?? .data]
            ) { res in
                if case .success(let url) = res { p12URL = url }
            }
            .fileImporter(
                isPresented: $pickingProvision,
                allowedContentTypes: [UTType(filenameExtension: "mobileprovision") ?? .data]
            ) { res in
                if case .success(let url) = res { provisionURL = url }
            }
        }
    }

    private func performImport() async {
        guard let p12URL, let provisionURL else { return }
        do {
            try await appState.importCertificate(p12URL: p12URL, password: password, provisionURL: provisionURL)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
