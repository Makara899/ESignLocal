import Foundation

final class StorageManager {
    static let shared = StorageManager()

    let rootDirectory: URL
    let importedIPAsDirectory: URL
    let signedIPAsDirectory: URL
    let certificatesDirectory: URL
    let pairingDirectory: URL
    let tweaksDirectory: URL
    let tempDirectory: URL
    let metadataDirectory: URL

    private let fm = FileManager.default

    private init() {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        rootDirectory = docs.appendingPathComponent("ESignLocal", isDirectory: true)
        importedIPAsDirectory = rootDirectory.appendingPathComponent("ImportedIPAs", isDirectory: true)
        signedIPAsDirectory = rootDirectory.appendingPathComponent("SignedIPAs", isDirectory: true)
        certificatesDirectory = rootDirectory.appendingPathComponent("Certificates", isDirectory: true)
        pairingDirectory = rootDirectory.appendingPathComponent("Pairing", isDirectory: true)
        tweaksDirectory = rootDirectory.appendingPathComponent("Tweaks", isDirectory: true)
        tempDirectory = fm.temporaryDirectory.appendingPathComponent("ESignLocalWork", isDirectory: true)
        metadataDirectory = rootDirectory.appendingPathComponent("Metadata", isDirectory: true)

        for dir in [
            rootDirectory,
            importedIPAsDirectory,
            signedIPAsDirectory,
            certificatesDirectory,
            pairingDirectory,
            tweaksDirectory,
            tempDirectory,
            metadataDirectory
        ] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func save<T: Encodable>(_ value: T, to fileName: String) {
        let url = metadataDirectory.appendingPathComponent(fileName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func load<T: Decodable>(_ type: T.Type, from fileName: String) -> T? {
        let url = metadataDirectory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    func makeCleanWorkspace(named name: String = UUID().uuidString) throws -> URL {
        let dir = tempDirectory.appendingPathComponent(name, isDirectory: true)
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
