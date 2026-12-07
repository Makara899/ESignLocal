import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    @Published var ipaLibrary: [IPAItem] = []
    @Published var certificates: [SigningCertificate] = []
    @Published var signedApps: [SignedAppRecord] = []
    @Published var sources: [AppSourceRepo] = []
    @Published var logs: [LogEntry] = []
    @Published var pairingStatus = PairingStatus()

    @AppStorage("refreshMode") var refreshModeRaw: String = RefreshMode.onDeviceLoopback.rawValue
    @AppStorage("autoRefreshThresholdHours") var autoRefreshThresholdHours: Int = 48
    @AppStorage("pcCompanionURL") var pcCompanionURL: String = "http://192.168.1.100:8787"
    @AppStorage("anisetteServerURL") var anisetteServerURL: String = ""
    @AppStorage("defaultBundleSuffix") var defaultBundleSuffix: String = ""

    var refreshMode: RefreshMode {
        get { RefreshMode(rawValue: refreshModeRaw) ?? .onDeviceLoopback }
        set { refreshModeRaw = newValue.rawValue }
    }

    let storage = StorageManager.shared

    init() {
        loadAll()
        if sources.isEmpty {
            seedDefaultSourcePlaceholders()
        }
    }

    func log(_ message: String, level: LogEntry.Level = .info) {
        let entry = LogEntry(level: level, message: message)
        logs.insert(entry, at: 0)
        if logs.count > 400 {
            logs.removeLast(logs.count - 400)
        }
    }

    func loadAll() {
        ipaLibrary = storage.load([IPAItem].self, from: "ipa_library.json") ?? []
        certificates = storage.load([SigningCertificate].self, from: "certificates.json") ?? []
        signedApps = storage.load([SignedAppRecord].self, from: "signed_apps.json") ?? []
        sources = storage.load([AppSourceRepo].self, from: "sources.json") ?? []
        pairingStatus = storage.load(PairingStatus.self, from: "pairing_status.json") ?? PairingStatus()
    }

    func saveAll() {
        storage.save(ipaLibrary, to: "ipa_library.json")
        storage.save(certificates, to: "certificates.json")
        storage.save(signedApps, to: "signed_apps.json")
        storage.save(sources, to: "sources.json")
        storage.save(pairingStatus, to: "pairing_status.json")
    }

    func activeCertificate() -> SigningCertificate? {
        certificates.first(where: { !$0.isExpired }) ?? certificates.first
    }

    func addIPA(from sourceURL: URL) async {
        do {
            let item = try await IPAArchiveService.shared.importIPA(from: sourceURL)
            ipaLibrary.removeAll { $0.localPath == item.localPath }
            ipaLibrary.insert(item, at: 0)
            saveAll()
            log("Imported IPA: \(item.appName) (\(item.bundleID) v\(item.shortVersion))", level: .success)
        } catch {
            log("Failed to import IPA: \(error.localizedDescription)", level: .error)
        }
    }

    func deleteIPA(_ item: IPAItem) {
        try? FileManager.default.removeItem(atPath: item.localPath)
        ipaLibrary.removeAll { $0.id == item.id }
        saveAll()
    }

    func importCertificate(p12URL: URL, password: String, provisionURL: URL) async throws {
        let cert = try await CodeSignerService.shared.importCertificate(
            p12URL: p12URL,
            password: password,
            provisionURL: provisionURL
        )
        certificates.insert(cert, at: 0)
        saveAll()
        log("Imported certificate: \(cert.displayName) (Team \(cert.teamID), expires \(cert.expiresAt.formatted(date: .abbreviated, time: .omitted)))", level: .success)
    }

    func deleteCertificate(_ cert: SigningCertificate) {
        try? FileManager.default.removeItem(atPath: cert.p12Path)
        try? FileManager.default.removeItem(atPath: cert.provisionPath)
        KeychainHelper.deletePassword(for: cert.id.uuidString)
        certificates.removeAll { $0.id == cert.id }
        saveAll()
    }

    func importPairingFile(from url: URL) throws {
        let destination = storage.pairingDirectory.appendingPathComponent("device.mobiledevicepairing")
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              plist["DeviceCertificate"] != nil || plist["HostID"] != nil else {
            throw NSError(domain: "ESignLocal", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid .mobiledevicepairing plist file."])
        }

        try data.write(to: destination, options: .atomic)
        let udid = plist["UDID"] as? String
        pairingStatus = PairingStatus(
            hasPairingFile: true,
            pairingFileName: url.lastPathComponent,
            deviceUDID: udid,
            importedAt: Date()
        )
        saveAll()
        log("Imported device pairing file: \(url.lastPathComponent)", level: .success)
    }

    private func seedDefaultSourcePlaceholders() {
        sources = [
            AppSourceRepo(
                id: UUID(),
                name: "AltStore Official Repo",
                url: "https://apps.altstore.io",
                subtitle: "Official AltStore apps feed"
            ),
            AppSourceRepo(
                id: UUID(),
                name: "SideStore Official Repo",
                url: "https://apps.sidestore.io",
                subtitle: "SideStore community apps feed"
            )
        ]
        saveAll()
    }
}
