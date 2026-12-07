import Foundation

final class RepoSourceService {
    static let shared = RepoSourceService()

    private struct RawRepoPayload: Decodable {
        let name: String?
        let subtitle: String?
        let apps: [RawApp]?
    }

    private struct RawApp: Decodable {
        let name: String
        let bundleIdentifier: String
        let version: String?
        let versionDate: String?
        let size: Int64?
        let downloadURL: String?
        let localizedDescription: String?
        let iconURL: String?
        let versions: [RawVersion]?

        struct RawVersion: Decodable {
            let version: String
            let date: String?
            let size: Int64?
            let downloadURL: String
            let localizedDescription: String?
        }
    }

    func fetchRepo(urlString: String) async throws -> AppSourceRepo {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw NSError(domain: "ESignLocal", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid repo URL."])
        }

        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "ESignLocal", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to fetch repo JSON."])
        }

        let decoded = try JSONDecoder().decode(RawRepoPayload.self, from: data)
        var entries: [RepoAppEntry] = []

        for app in decoded.apps ?? [] {
            let latest = app.versions?.first
            let dl = app.downloadURL ?? latest?.downloadURL ?? ""
            guard !dl.isEmpty else { continue }
            entries.append(
                RepoAppEntry(
                    name: app.name,
                    bundleIdentifier: app.bundleIdentifier,
                    version: app.version ?? latest?.version ?? "1.0",
                    versionDate: app.versionDate ?? latest?.date,
                    size: app.size ?? latest?.size,
                    downloadURL: dl,
                    localizedDescription: app.localizedDescription ?? latest?.localizedDescription,
                    iconURL: app.iconURL
                )
            )
        }

        return AppSourceRepo(
            id: UUID(),
            name: decoded.name ?? url.host ?? "Custom Source",
            url: url.absoluteString,
            subtitle: decoded.subtitle,
            lastFetchedAt: Date(),
            apps: entries
        )
    }

    func downloadIPA(from urlString: String, suggestedName: String) async throws -> URL {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "ESignLocal", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid IPA download URL."])
        }
        let (tempURL, _) = try await URLSession.shared.download(from: url)
        let cleanName = suggestedName.replacingOccurrences(of: "/", with: "_")
        let dest = StorageManager.shared.tempDirectory.appendingPathComponent("\(cleanName).ipa")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }
}
