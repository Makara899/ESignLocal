import Foundation

struct ESignLocalRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let htmlURL: URL
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case assets
    }

    var version: String {
        tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
    }

    var ipaAsset: Asset? {
        assets.first { $0.name.lowercased().hasSuffix(".ipa") }
    }
}

struct AppUpdateCandidate: Identifiable {
    let record: SignedAppRecord
    let entry: RepoAppEntry
    let sourceName: String

    var id: UUID { record.id }
}

enum UpdatesServiceError: LocalizedError {
    case invalidReleaseResponse
    case invalidIPAResponse
    case appIdentityMismatch(expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .invalidReleaseResponse:
            return "GitHub returned an invalid ESignLocal release response."
        case .invalidIPAResponse:
            return "The IPA download did not return a valid HTTP response."
        case .appIdentityMismatch(let expected, let actual):
            return "The downloaded IPA is for \(actual), not the expected app \(expected)."
        }
    }
}

final class UpdatesService {
    static let shared = UpdatesService()

    private let releaseURL = URL(string: "https://api.github.com/repos/Makara899/ESignLocal/releases/latest")

    func latestESignLocalRelease() async throws -> ESignLocalRelease? {
        guard let releaseURL else {
            throw UpdatesServiceError.invalidReleaseResponse
        }
        var request = URLRequest(url: releaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ESignLocal", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdatesServiceError.invalidReleaseResponse
        }
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(
                domain: "ESignLocal",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "GitHub release check failed (HTTP \(http.statusCode))."]
            )
        }
        return try JSONDecoder().decode(ESignLocalRelease.self, from: data)
    }

    func availableAppUpdates(
        signedApps: [SignedAppRecord],
        sources: [AppSourceRepo]
    ) async throws -> [AppUpdateCandidate] {
        var updatesByRecordID: [UUID: AppUpdateCandidate] = [:]

        for source in sources {
            let refreshedSource = try await RepoSourceService.shared.fetchRepo(urlString: source.url)
            for record in signedApps {
                guard let entry = refreshedSource.apps.first(where: {
                    $0.bundleIdentifier.caseInsensitiveCompare(record.bundleID) == .orderedSame
                }), entry.version.compare(record.version, options: .numeric) == .orderedDescending else {
                    continue
                }

                let candidate = AppUpdateCandidate(record: record, entry: entry, sourceName: refreshedSource.name)
                if let existing = updatesByRecordID[record.id],
                   existing.entry.version.compare(entry.version, options: .numeric) != .orderedAscending {
                    continue
                }
                updatesByRecordID[record.id] = candidate
            }
        }

        return updatesByRecordID.values.sorted { $0.record.appName < $1.record.appName }
    }

    func downloadIPA(from url: URL, suggestedName: String) async throws -> URL {
        let (temporaryURL, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw UpdatesServiceError.invalidIPAResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw NSError(
                domain: "ESignLocal",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "IPA download failed (HTTP \(http.statusCode))."]
            )
        }

        let safeName = suggestedName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let destination = StorageManager.shared.tempDirectory
            .appendingPathComponent("\(UUID().uuidString)_\(safeName).ipa")
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return destination
    }

    func requireBundleID(_ item: IPAItem, expected: String) throws {
        guard item.bundleID.caseInsensitiveCompare(expected) == .orderedSame else {
            throw UpdatesServiceError.appIdentityMismatch(expected: expected, actual: item.bundleID)
        }
    }

    func importIPA(from sourceURL: URL, expectedBundleID: String) async throws -> IPAItem {
        let item = try await IPAArchiveService.shared.importIPA(from: sourceURL)
        do {
            try requireBundleID(item, expected: expectedBundleID)
            return item
        } catch {
            try FileManager.default.removeItem(atPath: item.localPath)
            throw error
        }
    }
}
