import SwiftUI
import UniformTypeIdentifiers

struct CertificatesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showImportSheet = false

    var body: some View {
        NavigationStack {
            List {
                if appState.certificates.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 38))
                                .foregroundStyle(.orange)
                            Text("No Signing Certificates")
                                .font(.headline)
                            Text("Import your Apple .p12 certificate and .mobileprovision profile to sign and refresh IPAs on-device.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("Import .p12 + .mobileprovision") {
                                showImportSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                } else {
                    Section("Installed Certificates") {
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
            .navigationTitle("Certificates")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImportSheet = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                }
            }
            .sheet(isPresented: $showImportSheet) {
                ImportCertificateSheet()
            }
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
