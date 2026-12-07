import Foundation
import Network

enum InstallTransportError: LocalizedError {
    case missingPairingFile
    case loopbackVPNInactive
    case pcCompanionUnreachable(String)
    case serverRejected(String)

    var errorDescription: String? {
        switch self {
        case .missingPairingFile:
            return "No .mobiledevicepairing file imported. Generate one using PC Companion (`python companion.py pair`) and import it in Refresh & Auto."
        case .loopbackVPNInactive:
            return "Loopback VPN (StosVPN / WireGuard loopback) is not active on 127.0.0.1:62078. Turn on your loopback VPN or switch to PC Companion Wi-Fi mode."
        case .pcCompanionUnreachable(let url):
            return "Could not reach PC Companion at \(url). Ensure your iPhone and PC are on the same Wi-Fi and `companion.py daemon` is running."
        case .serverRejected(let msg):
            return "Installer rejected package: \(msg)"
        }
    }
}

final class DevicePairingInstaller {
    static let shared = DevicePairingInstaller()

    func checkLoopbackLockdowndAvailable() async -> Bool {
        await withCheckedContinuation { continuation in
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 62078)
            let connection = NWConnection(to: endpoint, using: .tcp)
            var resumed = false

            let finish: (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                connection.cancel()
                continuation.resume(returning: ok)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed:
                    finish(false)
                default:
                    break
                }
            }

            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                finish(false)
            }
        }
    }

    func verifyLoopbackReady(pairingStatus: PairingStatus) async throws {
        guard pairingStatus.hasPairingFile else {
            throw InstallTransportError.missingPairingFile
        }
        let reachable = await checkLoopbackLockdowndAvailable()
        if !reachable {
            throw InstallTransportError.loopbackVPNInactive
        }
    }

    func installViaPCCompanion(record: SignedAppRecord, companionBaseURL: String) async throws -> String {
        let trimmed = companionBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(trimmed)/api/install") else {
            throw InstallTransportError.pcCompanionUnreachable(companionBaseURL)
        }

        let ipaURL = URL(fileURLWithPath: record.signedIPAPath)
        let ipaData = try Data(contentsOf: ipaURL)

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"bundle_id\"\r\n\r\n\(record.bundleID)\r\n".utf8))
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"ipa\"; filename=\"\(record.signedIPAName)\"\r\n".utf8))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(ipaData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body

        let (respData, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw InstallTransportError.pcCompanionUnreachable(companionBaseURL)
        }

        let respText = String(data: respData, encoding: .utf8) ?? ""
        guard (200..<300).contains(http.statusCode) else {
            throw InstallTransportError.serverRejected("HTTP \(http.statusCode): \(respText)")
        }
        return respText.isEmpty ? "Installed via PC Companion over Wi-Fi" : respText
    }

    func pingPCCompanion(companionBaseURL: String) async -> Bool {
        let trimmed = companionBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(trimmed)/api/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}
