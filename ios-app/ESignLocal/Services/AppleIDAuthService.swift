import Foundation
import UIKit
import AltSign
import RemoteAnisette

enum AppleAuthError: LocalizedError {
    case notSignedIn
    case missingTwoFactorCode
    case missingTeam
    case missingDeviceUDID
    case signingFailed(String)
    case requestFailed(stage: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Please sign in with your Apple ID in the Certificates / Apple ID tab first."
        case .missingTwoFactorCode:
            return "Two-factor authentication code was cancelled."
        case .missingTeam:
            return "No Apple Developer team found for this Apple ID."
        case .missingDeviceUDID:
            return "Device UDID unavailable. Import your .mobiledevicepairing file and turn on StosVPN first."
        case .signingFailed(let msg):
            return msg
        case .requestFailed(let stage, let reason):
            return "Apple ID sign-in failed during \(stage): \(reason)"
        }
    }
}

struct StoredAppleAccount: Codable, Equatable {
    var appleID: String
    var accountName: String
    var teamID: String
    var teamName: String
    var isFreeTeam: Bool
    var certificateSerial: String?
    var lastAuthenticatedAt: Date
}

@MainActor
final class AppleIDAuthService: ObservableObject {
    static let shared = AppleIDAuthService()

    static let presetAnisetteServers: [(name: String, url: String)] = [
        ("SideStore Official", "https://ani.sidestore.io"),
        ("SideStore (.app)", "https://ani.sidestore.app"),
        ("SideStore (.xyz)", "https://ani.846969.xyz"),
        ("nythepegasus", "https://ani.npeg.us"),
        ("iDH Server", "https://ani.idevicehacked.com")
    ]

    @Published var storedAccount: StoredAppleAccount?
    @Published var anisetteServerURL: String {
        didSet {
            UserDefaults.standard.set(anisetteServerURL, forKey: "anisetteServerURL")
        }
    }

    private var cachedAccount: ALTAccount?
    private var cachedSession: ALTAppleAPISession?
    private var cachedTeam: ALTTeam?

    private let accountKey = "apple_id_password"
    private let certPasswordKey = "apple_dev_p12_password"
    private let appleAPIXcodeVersion = "26.0"

    private var anisetteUserURL: URL {
        StorageManager.shared.metadataDirectory.appendingPathComponent("anisette_user.json")
    }

    private var devP12URL: URL {
        StorageManager.shared.certificatesDirectory.appendingPathComponent("apple_dev.p12")
    }

    private init() {
        let savedServer = UserDefaults.standard.string(forKey: "anisetteServerURL")
        self.anisetteServerURL = (savedServer?.isEmpty == false) ? savedServer! : "https://ani.sidestore.io"
        self.storedAccount = StorageManager.shared.load(StoredAppleAccount.self, from: "apple_account.json")
    }

    func signOut() {
        if let email = storedAccount?.appleID {
            KeychainHelper.deletePassword(for: "\(accountKey):\(email)")
        }
        KeychainHelper.deletePassword(for: certPasswordKey)
        try? FileManager.default.removeItem(at: devP12URL)
        try? FileManager.default.removeItem(at: StorageManager.shared.metadataDirectory.appendingPathComponent("apple_account.json"))
        storedAccount = nil
        cachedAccount = nil
        cachedSession = nil
        cachedTeam = nil
    }

    // MARK: - Anisette

    func fetchALTAnisetteData(forceReprovision: Bool = false) async throws -> ALTAnisetteData {
        let serverURL = URL(string: anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? URL(string: "https://ani.sidestore.io")!

        var user: AnisetteUser?
        if !forceReprovision,
           let data = try? Data(contentsOf: anisetteUserURL),
           let decoded = try? JSONDecoder().decode(AnisetteUser.self, from: data),
           decoded.url.host == serverURL.host,
           decoded.adiPB != nil {
            user = decoded
        }

        if user == nil {
            let provisioned = try await AnisetteUser.provision(url: serverURL)
            if let encoded = try? JSONEncoder().encode(provisioned) {
                try? encoded.write(to: anisetteUserURL, options: .atomic)
            }
            user = provisioned
        }

        guard let activeUser = user else {
            throw AnisetteError.missingAdiPb
        }

        let headers: [String: String]
        do {
            headers = try await activeUser.fetchHeaders()
        } catch {
            // Reprovision once if adiPB expired on the Anisette server
            let fresh = try await AnisetteUser.provision(url: serverURL)
            if let encoded = try? JSONEncoder().encode(fresh) {
                try? encoded.write(to: anisetteUserURL, options: .atomic)
            }
            headers = try await fresh.fetchHeaders()
        }

        let routingStr = headers["X-Apple-I-MD-RINFO"] ?? "17106176"
        let clientInfo = headers["X-MMe-Client-Info"] ?? activeUser.client_info
        let compatibleClientInfo = clientInfo.replacingOccurrences(
            of: "<macOS;",
            with: "<Mac OS X;",
            options: .caseInsensitive
        )
        return ALTAnisetteData(
            machineID: headers["X-Apple-I-MD-M"] ?? "",
            oneTimePassword: headers["X-Apple-I-MD"] ?? "",
            localUserID: headers["X-Apple-I-MD-LU"] ?? activeUser.localUserID,
            routingInfo: UInt64(routingStr) ?? 17106176,
            deviceUniqueIdentifier: headers["X-Mme-Device-Id"] ?? activeUser.deviceID,
            deviceSerialNumber: headers["X-Apple-I-SRL-NO"] ?? activeUser.serial,
            deviceDescription: compatibleClientInfo,
            date: Date(),
            locale: Locale.current,
            timeZone: TimeZone.current
        )
    }

    // MARK: - Sign In

    func signIn(
        appleID: String,
        password: String,
        twoFactorHandler: @escaping () async -> String?
    ) async throws -> StoredAppleAccount {
        let email = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let anisette: ALTAnisetteData
        do {
            anisette = try await fetchALTAnisetteData()
        } catch {
            throw AppleAuthError.requestFailed(stage: "Anisette server", reason: error.localizedDescription)
        }

        let authentication: (ALTAccount, ALTAppleAPISession)
        do {
            authentication = try await authenticateAsync(
                appleID: email,
                password: password,
                anisetteData: anisette,
                twoFactorHandler: twoFactorHandler
            )
        } catch {
            throw AppleAuthError.requestFailed(stage: "Apple authentication", reason: error.localizedDescription)
        }

        let (account, session) = authentication
        let teams: [ALTTeam]
        do {
            teams = try await fetchTeamsAsync(for: account, session: session)
        } catch {
            throw AppleAuthError.requestFailed(stage: "Developer team lookup", reason: error.localizedDescription)
        }
        guard let team = teams.first else {
            throw AppleAuthError.missingTeam
        }

        KeychainHelper.savePassword(password, for: "\(accountKey):\(email)")
        cachedAccount = account
        cachedSession = session
        cachedTeam = team

        let cert = try? await ensureDevelopmentCertificate(team: team, session: session)

        let stored = StoredAppleAccount(
            appleID: account.appleID,
            accountName: account.name.isEmpty ? account.appleID : account.name,
            teamID: team.identifier,
            teamName: team.name,
            isFreeTeam: team.type == .free,
            certificateSerial: cert?.serialNumber,
            lastAuthenticatedAt: Date()
        )
        self.storedAccount = stored
        StorageManager.shared.save(stored, to: "apple_account.json")
        return stored
    }

    func getActiveSession(twoFactorHandler: (() async -> String?)? = nil) async throws -> (ALTAccount, ALTAppleAPISession, ALTTeam) {
        if let cachedAccount, let cachedSession, let cachedTeam,
           let stored = storedAccount,
           Date().timeIntervalSince(stored.lastAuthenticatedAt) < 1800 {
            return (cachedAccount, cachedSession, cachedTeam)
        }

        guard let stored = storedAccount,
              let password = KeychainHelper.loadPassword(for: "\(accountKey):\(stored.appleID)") else {
            throw AppleAuthError.notSignedIn
        }

        let anisette = try await fetchALTAnisetteData()
        let (account, session) = try await authenticateAsync(
            appleID: stored.appleID,
            password: password,
            anisetteData: anisette,
            twoFactorHandler: twoFactorHandler
        )
        let teams = try await fetchTeamsAsync(for: account, session: session)
        guard let team = teams.first(where: { $0.identifier == stored.teamID }) ?? teams.first else {
            throw AppleAuthError.missingTeam
        }

        cachedAccount = account
        cachedSession = session
        cachedTeam = team

        var updated = stored
        updated.lastAuthenticatedAt = Date()
        self.storedAccount = updated
        StorageManager.shared.save(updated, to: "apple_account.json")

        return (account, session, team)
    }

    // MARK: - Device, Certificate & Provisioning Profile

    func ensureDeviceRegistered(udid: String, team: ALTTeam, session: ALTAppleAPISession) async throws {
        let existing = try await fetchDevicesAsync(for: team, types: .iPhone, session: session)
        if existing.contains(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
            return
        }
        _ = try await registerDeviceAsync(
            name: UIDevice.current.name,
            identifier: udid,
            type: .iPhone,
            team: team,
            session: session
        )
    }

    func ensureDevelopmentCertificate(team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        let remoteCerts = try await fetchCertificatesAsync(for: team, session: session)

        if FileManager.default.fileExists(atPath: devP12URL.path),
           let p12Data = try? Data(contentsOf: devP12URL),
           let p12Password = KeychainHelper.loadPassword(for: certPasswordKey),
           let localCert = try? ALTCertificate(p12Data: p12Data, password: p12Password),
           remoteCerts.contains(where: { $0.serialNumber == localCert.serialNumber }) {
            return localCert
        }

        do {
            let newCert = try await addCertificateAsync(
                machineName: "ESignLocal-\(UIDevice.current.name)",
                to: team,
                session: session
            )
            try saveLocalCertificate(newCert)
            return newCert
        } catch {
            // Free Apple IDs have a strict limit on concurrent dev certificates; revoke oldest if needed
            let nsErr = error as NSError
            if nsErr.domain == ALTAppleAPIErrorDomain && nsErr.code == ALTAppleAPIError.tooManyCertificates.rawValue,
               let oldest = remoteCerts.sorted(by: { $0.creationDate < $1.creationDate }).first {
                _ = try await revokeCertificateAsync(oldest, for: team, session: session)
                let retried = try await addCertificateAsync(
                    machineName: "ESignLocal-\(UIDevice.current.name)",
                    to: team,
                    session: session
                )
                try saveLocalCertificate(retried)
                return retried
            }
            throw error
        }
    }

    func fetchOrCreateProvisioningProfile(
        bundleID: String,
        appName: String,
        udid: String,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTProvisioningProfile {
        try await ensureDeviceRegistered(udid: udid, team: team, session: session)

        let existingIDs = try await ALTAppleAPI.shared.fetchAppIDs(for: team, session: session)
        let targetAppID: ALTAppID
        if let found = existingIDs.first(where: { $0.bundleIdentifier == bundleID }) {
            targetAppID = found
        } else {
            targetAppID = try await ALTAppleAPI.shared.addAppID(
                withName: appName,
                bundleIdentifier: bundleID,
                team: team,
                session: session
            )
        }

        return try await ALTAppleAPI.shared.fetchProvisioningProfile(
            for: targetAppID,
            deviceType: .iPhone,
            team: team,
            session: session
        )
    }

    func signBundleWithFreeAppleID(
        appURL: URL,
        bundleID: String,
        appName: String,
        udid: String,
        logger: @escaping (String) -> Void
    ) async throws -> Date {
        logger("Authenticating Apple ID via Anisette...")
        let (_, session, team) = try await getActiveSession()

        logger("Ensuring Apple Development certificate...")
        let cert = try await ensureDevelopmentCertificate(team: team, session: session)

        logger("Registering App ID & fetching provisioning profile...")
        let profile = try await fetchOrCreateProvisioningProfile(
            bundleID: bundleID,
            appName: appName,
            udid: udid,
            team: team,
            session: session
        )

        logger("Signing app bundle with AltSign (ldid)...")
        let signer = ALTSigner(team: team, certificate: cert)
        try await signAppAsync(signer: signer, appURL: appURL, profiles: [profile])
        return profile.expirationDate
    }

    // MARK: - Private Helpers

    private func saveLocalCertificate(_ cert: ALTCertificate) throws {
        let pass = UUID().uuidString
        let p12 = try cert.encryptedP12Data(password: pass)
        try p12.write(to: devP12URL, options: .atomic)
        KeychainHelper.savePassword(pass, for: certPasswordKey)
    }

    private func authenticateAsync(
        appleID: String,
        password: String,
        anisetteData: ALTAnisetteData,
        twoFactorHandler: (() async -> String?)?
    ) async throws -> (ALTAccount, ALTAppleAPISession) {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.authenticate(
                appleID: appleID,
                password: password,
                anisetteData: anisetteData,
                xcodeVersion: appleAPIXcodeVersion,
                verificationHandler: { codeCallback in
                    Task {
                        let code = await twoFactorHandler?()
                        codeCallback(code)
                    }
                },
                completionHandler: { account, session, error in
                    if let account, let session {
                        continuation.resume(returning: (account, session))
                    } else {
                        continuation.resume(throwing: error ?? AppleAuthError.notSignedIn)
                    }
                }
            )
        }
    }

    private func fetchTeamsAsync(for account: ALTAccount, session: ALTAppleAPISession) async throws -> [ALTTeam] {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let teams {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: error ?? AppleAuthError.missingTeam)
                }
            }
        }
    }

    private func fetchDevicesAsync(for team: ALTTeam, types: ALTDeviceType, session: ALTAppleAPISession) async throws -> [ALTDevice] {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchDevices(for: team, types: types, session: session) { devices, error in
                if let devices {
                    continuation.resume(returning: devices)
                } else {
                    continuation.resume(throwing: error ?? ALTAppleAPIError.unknown())
                }
            }
        }
    }

    private func registerDeviceAsync(name: String, identifier: String, type: ALTDeviceType, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTDevice {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.registerDevice(name: name, identifier: identifier, type: type, team: team, session: session) { device, error in
                if let device {
                    continuation.resume(returning: device)
                } else {
                    continuation.resume(throwing: error ?? ALTAppleAPIError.unknown())
                }
            }
        }
    }

    private func fetchCertificatesAsync(for team: ALTTeam, session: ALTAppleAPISession) async throws -> [ALTX509Certificate] {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certs, error in
                if let certs {
                    continuation.resume(returning: certs)
                } else {
                    continuation.resume(throwing: error ?? ALTAppleAPIError.unknown())
                }
            }
        }
    }

    private func addCertificateAsync(machineName: String, to team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.addCertificate(machineName: machineName, to: team, session: session) { cert, error in
                if let cert {
                    continuation.resume(returning: cert)
                } else {
                    continuation.resume(throwing: error ?? ALTAppleAPIError.unknown())
                }
            }
        }
    }

    private func revokeCertificateAsync(_ cert: ALTX509Certificate, for team: ALTTeam, session: ALTAppleAPISession) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.revoke(cert, for: team, session: session) { ok, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ok)
                }
            }
        }
    }

    private func signAppAsync(signer: ALTSigner, appURL: URL, profiles: [ALTProvisioningProfile]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = signer.signApp(at: appURL, provisioningProfiles: profiles) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? AppleAuthError.signingFailed("ALTSigner failed"))
                }
            }
        }
    }
}
