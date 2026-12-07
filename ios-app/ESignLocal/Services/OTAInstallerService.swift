import Foundation
import Network
import UIKit

final class OTAInstallerService {
    static let shared = OTAInstallerService()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.esignlocal.otaserver")
    private var currentIPAURL: URL?
    private var currentManifestData: Data?
    private var activePort: UInt16 = 0

    func startInstall(record: SignedAppRecord, baseHTTPSURL: String? = nil) throws -> URL {
        let ipaURL = URL(fileURLWithPath: record.signedIPAPath)
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            throw NSError(domain: "ESignLocal", code: 404, userInfo: [NSLocalizedDescriptionKey: "Signed IPA file missing."])
        }

        stopServer()
        let port = try startHTTPServer(ipaURL: ipaURL, record: record, baseHTTPSURL: baseHTTPSURL)
        let manifestHost = (baseHTTPSURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? baseHTTPSURL!
            : "http://127.0.0.1:\(port)"
        let manifestURLString = "\(manifestHost)/manifest.plist"

        var components = URLComponents(string: "itms-services://")!
        components.queryItems = [
            URLQueryItem(name: "action", value: "download-manifest"),
            URLQueryItem(name: "url", value: manifestURLString)
        ]
        return components.url!
    }

    func stopServer() {
        listener?.cancel()
        listener = nil
    }

    private func startHTTPServer(ipaURL: URL, record: SignedAppRecord, baseHTTPSURL: String?) throws -> UInt16 {
        currentIPAURL = ipaURL

        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener

        let sem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0

        listener.stateUpdateHandler = { state in
            if case .ready = state {
                boundPort = listener.port?.rawValue ?? 0
                sem.signal()
            } else if case .failed = state {
                sem.signal()
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + 3)

        guard boundPort > 0 else {
            throw NSError(domain: "ESignLocal", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to bind local OTA server port."])
        }
        activePort = boundPort

        let base = (baseHTTPSURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? baseHTTPSURL!
            : "http://127.0.0.1:\(boundPort)"
        currentManifestData = try buildManifestPlist(
            ipaDownloadURL: "\(base)/app.ipa",
            bundleID: record.bundleID,
            version: record.version,
            title: record.appName
        )

        return boundPort
    }

    private func buildManifestPlist(ipaDownloadURL: String, bundleID: String, version: String, title: String) throws -> Data {
        let manifest: [String: Any] = [
            "items": [[
                "assets": [[
                    "kind": "software-package",
                    "url": ipaDownloadURL
                ]],
                "metadata": [
                    "bundle-identifier": bundleID,
                    "bundle-version": version,
                    "kind": "software",
                    "title": title
                ]
            ]]
        ]
        return try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let firstLine = request.split(separator: "\r\n").first ?? ""
            if firstLine.contains("/manifest.plist"), let manifest = self.currentManifestData {
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: \(manifest.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(manifest)
                connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
            } else if firstLine.contains("/app.ipa"), let ipaURL = self.currentIPAURL, let ipaData = try? Data(contentsOf: ipaURL) {
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(ipaData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(ipaData)
                connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
            } else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
