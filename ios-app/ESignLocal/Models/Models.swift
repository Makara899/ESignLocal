import Foundation

enum SigningMethod: String, Codable, CaseIterable, Identifiable {
    case certificate = "Certificate (.p12)"
    case freeAppleID = "Free Apple ID (7-Day Auto-Refresh)"

    var id: String { rawValue }
}

enum RefreshMode: String, Codable, CaseIterable, Identifiable {
    case onDeviceLoopback = "On-Device Loopback VPN"
    case pcCompanionWiFi = "PC Companion (Wi-Fi LAN)"

    var id: String { rawValue }
}

struct IPAItem: Identifiable, Codable, Hashable {
    let id: UUID
    var fileName: String
    var appName: String
    var bundleID: String
    var version: String
    var shortVersion: String
    var minimumOSVersion: String
    var fileSizeBytes: Int64
    var importedAt: Date
    var localPath: String
    var iconBase64: String?

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }
}

struct SigningCertificate: Identifiable, Codable, Hashable {
    let id: UUID
    var displayName: String
    var teamName: String
    var teamID: String
    var commonName: String
    var p12FileName: String
    var provisionFileName: String
    var p12Path: String
    var provisionPath: String
    var issuedAt: Date?
    var expiresAt: Date
    var entitlementsSummary: [String]
    var isProvisionedWildcard: Bool

    var isExpired: Bool {
        expiresAt <= Date()
    }

    var daysRemaining: Int {
        Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0
    }
}

struct SigningOptions: Codable, Hashable {
    var customAppName: String = ""
    var customBundleID: String = ""
    var customVersion: String = ""
    var customMinimumOS: String = ""
    var removeURLSchemes: Bool = false
    var enableFileSharing: Bool = true
    var injectDylibPaths: [String] = []
    var autoRefreshEnabled: Bool = true
}

struct SignedAppRecord: Identifiable, Codable, Hashable {
    var id: UUID
    var appName: String
    var bundleID: String
    var version: String
    var signedIPAName: String
    var signedIPAPath: String
    var sourceIPAName: String
    var signingMethod: SigningMethod
    var certificateID: UUID?
    var signingTeamID: String?
    var signedAt: Date
    var expiresAt: Date
    var lastRefreshedAt: Date?
    var autoRefreshEnabled: Bool
    var lastRefreshStatus: String
    var signingOptions: SigningOptions?

    var isExpired: Bool {
        expiresAt <= Date()
    }

    var timeRemaining: TimeInterval {
        expiresAt.timeIntervalSinceNow
    }

    var daysRemaining: Int {
        max(0, Int(ceil(timeRemaining / 86400)))
    }

    var hoursRemaining: Int {
        max(0, Int(ceil(timeRemaining / 3600)))
    }

    var needsRefreshSoon: Bool {
        timeRemaining <= 48 * 3600
    }
}

struct AppSourceRepo: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var url: String
    var subtitle: String?
    var lastFetchedAt: Date?
    var apps: [RepoAppEntry] = []
}

struct RepoAppEntry: Identifiable, Codable, Hashable {
    var id: String { "\(bundleIdentifier)-\(version)" }
    var name: String
    var bundleIdentifier: String
    var version: String
    var versionDate: String?
    var size: Int64?
    var downloadURL: String
    var localizedDescription: String?
    var iconURL: String?
}

struct PairingStatus: Codable, Equatable {
    var hasPairingFile: Bool = false
    var pairingFileName: String?
    var deviceUDID: String?
    var importedAt: Date?
}

struct LogEntry: Identifiable, Hashable {
    let id = UUID()
    let timestamp = Date()
    let level: Level
    let message: String

    enum Level: String {
        case info = "INFO"
        case success = "OK"
        case warning = "WARN"
        case error = "ERR"
    }
}
