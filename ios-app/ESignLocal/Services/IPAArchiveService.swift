import Foundation
import UIKit

enum IPAError: LocalizedError {
    case missingPayloadApp
    case missingInfoPlist
    case invalidInfoPlist
    case missingExecutable(String)

    var errorDescription: String? {
        switch self {
        case .missingPayloadApp: return "IPA does not contain a Payload/*.app bundle."
        case .missingInfoPlist: return "App bundle is missing Info.plist."
        case .invalidInfoPlist: return "Could not parse Info.plist."
        case .missingExecutable(let name): return "Main executable '\(name)' was not found in app bundle."
        }
    }
}

final class IPAArchiveService {
    static let shared = IPAArchiveService()
    private let fm = FileManager.default

    func importIPA(from sourceURL: URL) async throws -> IPAItem {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let fileName = sourceURL.lastPathComponent
        let destURL = StorageManager.shared.importedIPAsDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(fileName)")
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: sourceURL, to: destURL)

        let workDir = try StorageManager.shared.makeCleanWorkspace(named: "inspect_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: workDir) }

        try ZipArchive.unzip(fileAt: destURL, to: workDir)
        let appURL = try locateAppBundle(in: workDir)
        let infoURL = appURL.appendingPathComponent("Info.plist")
        guard fm.fileExists(atPath: infoURL.path) else { throw IPAError.missingInfoPlist }

        let infoData = try Data(contentsOf: infoURL)
        guard let plist = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any] else {
            throw IPAError.invalidInfoPlist
        }

        let bundleID = (plist["CFBundleIdentifier"] as? String) ?? "unknown.bundle"
        let displayName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        let version = (plist["CFBundleVersion"] as? String) ?? "1"
        let shortVersion = (plist["CFBundleShortVersionString"] as? String) ?? version
        let minOS = (plist["MinimumOSVersion"] as? String) ?? "14.0"

        let attrs = try fm.attributesOfItem(atPath: destURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let iconBase64 = extractIconBase64(from: appURL, infoPlist: plist)

        return IPAItem(
            id: UUID(),
            fileName: fileName,
            appName: displayName,
            bundleID: bundleID,
            version: version,
            shortVersion: shortVersion,
            minimumOSVersion: minOS,
            fileSizeBytes: fileSize,
            importedAt: Date(),
            localPath: destURL.path,
            iconBase64: iconBase64
        )
    }

    func signIPA(
        item: IPAItem,
        certificate: SigningCertificate?,
        signingMethod: SigningMethod,
        pairingStatus: PairingStatus,
        options: SigningOptions,
        logger: @escaping (String) -> Void
    ) async throws -> SignedAppRecord {
        let workDir = try StorageManager.shared.makeCleanWorkspace(named: "sign_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: workDir) }

        logger("Unpacking \(item.fileName)...")
        try ZipArchive.unzip(fileAt: URL(fileURLWithPath: item.localPath), to: workDir)
        let appURL = try locateAppBundle(in: workDir)

        let infoURL = appURL.appendingPathComponent("Info.plist")
        let infoData = try Data(contentsOf: infoURL)
        guard var plist = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any] else {
            throw IPAError.invalidInfoPlist
        }

        var finalAppName = item.appName
        var finalBundleID = item.bundleID
        var finalVersion = item.shortVersion

        if !options.customAppName.trimmingCharacters(in: .whitespaces).isEmpty {
            finalAppName = options.customAppName.trimmingCharacters(in: .whitespaces)
            plist["CFBundleDisplayName"] = finalAppName
            plist["CFBundleName"] = finalAppName
        }

        if !options.customBundleID.trimmingCharacters(in: .whitespaces).isEmpty {
            finalBundleID = options.customBundleID.trimmingCharacters(in: .whitespaces)
            plist["CFBundleIdentifier"] = finalBundleID
        }

        if !options.customVersion.trimmingCharacters(in: .whitespaces).isEmpty {
            finalVersion = options.customVersion.trimmingCharacters(in: .whitespaces)
            plist["CFBundleShortVersionString"] = finalVersion
            plist["CFBundleVersion"] = finalVersion
        }

        if !options.customMinimumOS.trimmingCharacters(in: .whitespaces).isEmpty {
            plist["MinimumOSVersion"] = options.customMinimumOS.trimmingCharacters(in: .whitespaces)
        }

        if options.removeURLSchemes {
            plist.removeValue(forKey: "CFBundleURLTypes")
        }

        if options.enableFileSharing {
            plist["UIFileSharingEnabled"] = true
            plist["LSSupportsOpeningDocumentsInPlace"] = true
        }

        let updatedPlistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try updatedPlistData.write(to: infoURL, options: .atomic)

        guard let execName = plist["CFBundleExecutable"] as? String else {
            throw IPAError.invalidInfoPlist
        }
        let mainExecURL = appURL.appendingPathComponent(execName)
        guard fm.fileExists(atPath: mainExecURL.path) else {
            throw IPAError.missingExecutable(execName)
        }

        // Inject optional .dylib tweaks
        if !options.injectDylibPaths.isEmpty {
            let frameworksDir = appURL.appendingPathComponent("Frameworks", isDirectory: true)
            try fm.createDirectory(at: frameworksDir, withIntermediateDirectories: true)
            for dylibPath in options.injectDylibPaths {
                let dylibURL = URL(fileURLWithPath: dylibPath)
                guard fm.fileExists(atPath: dylibURL.path) else { continue }
                let target = frameworksDir.appendingPathComponent(dylibURL.lastPathComponent)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.copyItem(at: dylibURL, to: target)
                logger("Injecting dylib \(dylibURL.lastPathComponent)...")
                try LocalMachOInjector.injectDylib(
                    at: "@executable_path/Frameworks/\(dylibURL.lastPathComponent)",
                    into: mainExecURL
                )
            }
        }

        // Sign bundle
        var computedExpiry = Date().addingTimeInterval(7 * 86400)
        let signingTeamID: String?
        switch signingMethod {
        case .freeAppleID:
            let udid: String
            if let savedUDID = pairingStatus.deviceUDID, !savedUDID.isEmpty {
                udid = savedUDID
            } else {
                udid = try await DevicePairingInstaller.shared.fetchDeviceUDID(pairingStatus: pairingStatus)
            }
            computedExpiry = try await AppleIDAuthService.shared.signBundleWithFreeAppleID(
                appURL: appURL,
                bundleID: finalBundleID,
                appName: finalAppName,
                udid: udid,
                logger: logger
            )
            signingTeamID = await AppleIDAuthService.shared.storedAccount?.teamID
        case .certificate:
            guard let certificate else {
                throw NSError(domain: "ESignLocal", code: 400, userInfo: [NSLocalizedDescriptionKey: "Please select a .p12 certificate."])
            }
            try CodeSignerService.shared.signAppBundle(
                at: appURL,
                certificate: certificate,
                bundleID: finalBundleID,
                logger: logger
            )
            computedExpiry = certificate.expiresAt
            signingTeamID = certificate.teamID
        }

        // Repackage IPA
        let safeName = finalAppName.replacingOccurrences(of: "/", with: "_")
        let signedFileName = "\(safeName)_\(finalVersion)_signed.ipa"
        let signedIPAURL = StorageManager.shared.signedIPAsDirectory.appendingPathComponent("\(UUID().uuidString.prefix(6))_\(signedFileName)")

        logger("Packing signed IPA...")
        try ZipArchive.zip(directory: workDir, to: signedIPAURL)
        logger("Signed IPA saved: \(signedIPAURL.lastPathComponent)")

        let now = Date()

        return SignedAppRecord(
            id: UUID(),
            appName: finalAppName,
            bundleID: finalBundleID,
            version: finalVersion,
            signedIPAName: signedFileName,
            signedIPAPath: signedIPAURL.path,
            sourceIPAName: item.fileName,
            signingMethod: signingMethod,
            certificateID: certificate?.id,
            signingTeamID: signingTeamID,
            signedAt: now,
            expiresAt: computedExpiry,
            lastRefreshedAt: now,
            autoRefreshEnabled: options.autoRefreshEnabled,
            lastRefreshStatus: "Signed & Ready",
            signingOptions: options
        )
    }

    private func locateAppBundle(in workDir: URL) throws -> URL {
        let payloadDir = workDir.appendingPathComponent("Payload", isDirectory: true)
        guard fm.fileExists(atPath: payloadDir.path) else {
            throw IPAError.missingPayloadApp
        }
        let contents = try fm.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil)
        guard let appURL = contents.first(where: { $0.pathExtension == "app" }) else {
            throw IPAError.missingPayloadApp
        }
        return appURL
    }

    private func extractIconBase64(from appURL: URL, infoPlist: [String: Any]) -> String? {
        var candidates: [String] = []
        if let icons = infoPlist["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            candidates.append(contentsOf: files.reversed())
        }
        if let iconFile = infoPlist["CFBundleIconFile"] as? String {
            candidates.append(iconFile)
        }
        candidates.append(contentsOf: ["AppIcon60x60@3x", "AppIcon60x60@2x", "AppIcon76x76@2x", "Icon-60@3x", "Icon"])

        let allFiles = (try? fm.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil)) ?? []
        for candidate in candidates {
            if let match = allFiles.first(where: {
                $0.lastPathComponent.hasPrefix(candidate) && $0.pathExtension.lowercased() == "png"
            }), let data = try? Data(contentsOf: match) {
                return data.base64EncodedString()
            }
        }
        return nil
    }
}
