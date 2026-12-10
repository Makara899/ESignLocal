import Foundation
import Security
import CommonCrypto

enum CodeSignError: LocalizedError {
    case invalidMobileProvision(String)
    case p12ImportFailed(OSStatus)
    case missingPrivateKey
    case missingCertificate
    case signingFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidMobileProvision(let msg): return "Invalid provisioning profile: \(msg)"
        case .p12ImportFailed(let status): return "Failed to import .p12 certificate (OSStatus \(status)). Check password."
        case .missingPrivateKey: return "No private key found inside .p12 file."
        case .missingCertificate: return "No X.509 certificate found inside .p12 file."
        case .signingFailed(let msg): return "Code signing failed: \(msg)"
        }
    }
}

struct ParsedProvision {
    let rawData: Data
    let plist: [String: Any]
    let teamName: String
    let teamID: String
    let expirationDate: Date
    let entitlementsData: Data
    let appIDName: String
    let isWildcard: Bool
    let entitlementsKeys: [String]
}

final class CodeSignerService {
    static let shared = CodeSignerService()

    private let csMagicEmbeddedSignature: UInt32 = 0xFADE0CC0
    private let csMagicCodeDirectory: UInt32 = 0xFADE0C02
    private let csMagicRequirements: UInt32 = 0xFADE0C01
    private let csMagicEntitlements: UInt32 = 0xFADE7171
    private let csMagicBlobWrapper: UInt32 = 0xFADE0B01

    private let csSlotCodeDirectory: UInt32 = 0
    private let csSlotRequirements: UInt32 = 2
    private let csSlotEntitlements: UInt32 = 5
    private let csSlotAlternateCodeDirectory: UInt32 = 0x1000
    private let csSlotSignature: UInt32 = 0x10000

    private let cdVersion: UInt32 = 0x20400
    private let pageSize: Int = 4096

    // MARK: - Certificate & Provision Import

    func importCertificate(p12URL: URL, password: String, provisionURL: URL) async throws -> SigningCertificate {
        let p12Access = p12URL.startAccessingSecurityScopedResource()
        let provAccess = provisionURL.startAccessingSecurityScopedResource()
        defer {
            if p12Access { p12URL.stopAccessingSecurityScopedResource() }
            if provAccess { provisionURL.stopAccessingSecurityScopedResource() }
        }

        let p12Data = try Data(contentsOf: p12URL)
        let provData = try Data(contentsOf: provisionURL)

        let provision = try parseMobileProvision(data: provData)
        let identity = try extractIdentity(p12Data: p12Data, password: password)

        var certRef: SecCertificate?
        SecIdentityCopyCertificate(identity.identity, &certRef)
        let commonName = certRef.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? provision.teamName

        let certID = UUID()
        let destP12 = StorageManager.shared.certificatesDirectory.appendingPathComponent("\(certID.uuidString).p12")
        let destProv = StorageManager.shared.certificatesDirectory.appendingPathComponent("\(certID.uuidString).mobileprovision")

        try p12Data.write(to: destP12, options: .atomic)
        try provData.write(to: destProv, options: .atomic)
        KeychainHelper.savePassword(password, for: certID.uuidString)

        return SigningCertificate(
            id: certID,
            displayName: commonName,
            teamName: provision.teamName,
            teamID: provision.teamID,
            commonName: commonName,
            p12FileName: p12URL.lastPathComponent,
            provisionFileName: provisionURL.lastPathComponent,
            p12Path: destP12.path,
            provisionPath: destProv.path,
            issuedAt: Date(),
            expiresAt: provision.expirationDate,
            entitlementsSummary: provision.entitlementsKeys,
            isProvisionedWildcard: provision.isWildcard
        )
    }

    func parseMobileProvision(data: Data) throws -> ParsedProvision {
        guard let str = String(data: data, encoding: .isoLatin1),
              let startRange = str.range(of: "<?xml"),
              let endRange = str.range(of: "</plist>") else {
            throw CodeSignError.invalidMobileProvision("Could not locate embedded XML plist.")
        }

        let xmlString = String(str[startRange.lowerBound..<endRange.upperBound])
        guard let xmlData = xmlString.data(using: .utf8),
              let plist = try PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any] else {
            throw CodeSignError.invalidMobileProvision("Malformed provisioning plist.")
        }

        let teamName = (plist["TeamName"] as? String) ?? "Unknown Team"
        let teamIDs = (plist["TeamIdentifier"] as? [String]) ?? []
        let teamID = teamIDs.first ?? ""
        let expirationDate = (plist["ExpirationDate"] as? Date) ?? Date().addingTimeInterval(7 * 86400)
        let appIDName = (plist["AppIDName"] as? String) ?? "App"
        let entitlements = (plist["Entitlements"] as? [String: Any]) ?? [:]
        let appIdentifier = (entitlements["application-identifier"] as? String) ?? ""
        let isWildcard = appIdentifier.hasSuffix(".*")

        let entData = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        return ParsedProvision(
            rawData: data,
            plist: plist,
            teamName: teamName,
            teamID: teamID,
            expirationDate: expirationDate,
            entitlementsData: entData,
            appIDName: appIDName,
            isWildcard: isWildcard,
            entitlementsKeys: Array(entitlements.keys).sorted()
        )
    }

    // MARK: - Signing Bundle

    func signAppBundle(
        at appURL: URL,
        certificate: SigningCertificate,
        bundleID: String,
        logger: @escaping (String) -> Void
    ) throws {
        let p12Data = try Data(contentsOf: URL(fileURLWithPath: certificate.p12Path))
        let provData = try Data(contentsOf: URL(fileURLWithPath: certificate.provisionPath))
        let password = KeychainHelper.loadPassword(for: certificate.id.uuidString) ?? ""

        let identityBundle = try extractIdentity(p12Data: p12Data, password: password)
        let provision = try parseMobileProvision(data: provData)

        // Adjust entitlements application-identifier if wildcard or preserve profile entitlements
        var entitlements = (provision.plist["Entitlements"] as? [String: Any]) ?? [:]
        if let currentAppID = entitlements["application-identifier"] as? String, currentAppID.hasSuffix(".*") {
            let prefix = provision.teamID.isEmpty ? currentAppID.replacingOccurrences(of: ".*", with: "") : provision.teamID
            entitlements["application-identifier"] = "\(prefix).\(bundleID)"
        }
        let entitlementsData = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)

        // Embed provisioning profile
        let embeddedProvURL = appURL.appendingPathComponent("embedded.mobileprovision")
        try provData.write(to: embeddedProvURL, options: .atomic)

        // Sign nested frameworks, dylibs, and app extensions bottom-up
        let fm = FileManager.default
        let frameworksDir = appURL.appendingPathComponent("Frameworks")
        if fm.fileExists(atPath: frameworksDir.path) {
            let items = (try? fm.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil)) ?? []
            for item in items {
                if item.pathExtension == "dylib" {
                    logger("Signing dylib \(item.lastPathComponent)...")
                    try signMachOBinary(
                        at: item,
                        identifier: item.deletingPathExtension().lastPathComponent,
                        infoPlistData: nil,
                        codeResourcesData: nil,
                        entitlementsData: nil,
                        identity: identityBundle,
                        teamID: provision.teamID
                    )
                } else if item.pathExtension == "framework" {
                    let fwPlistURL = item.appendingPathComponent("Info.plist")
                    let fwPlistData = try? Data(contentsOf: fwPlistURL)
                    let fwPlist = fwPlistData.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
                    let fwExecName = (fwPlist?["CFBundleExecutable"] as? String) ?? item.deletingPathExtension().lastPathComponent
                    let fwExecURL = item.appendingPathComponent(fwExecName)
                    if fm.fileExists(atPath: fwExecURL.path) {
                        logger("Signing framework \(item.lastPathComponent)...")
                        let fwCodeResources = try buildCodeResources(for: item)
                        try signMachOBinary(
                            at: fwExecURL,
                            identifier: (fwPlist?["CFBundleIdentifier"] as? String) ?? fwExecName,
                            infoPlistData: fwPlistData,
                            codeResourcesData: fwCodeResources,
                            entitlementsData: nil,
                            identity: identityBundle,
                            teamID: provision.teamID
                        )
                    }
                }
            }
        }

        // Sign Plugins / AppExtensions if present
        let pluginsDir = appURL.appendingPathComponent("PlugIns")
        if fm.fileExists(atPath: pluginsDir.path) {
            let items = (try? fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil)) ?? []
            for item in items where item.pathExtension == "appex" {
                let extInfoURL = item.appendingPathComponent("Info.plist")
                if let extInfoData = try? Data(contentsOf: extInfoURL),
                   let extInfo = try? PropertyListSerialization.propertyList(from: extInfoData, format: nil) as? [String: Any],
                   let extExec = extInfo["CFBundleExecutable"] as? String {
                    let extBundleID = (extInfo["CFBundleIdentifier"] as? String) ?? "\(bundleID).\(item.deletingPathExtension().lastPathComponent)"
                    let extCodeResources = try buildCodeResources(for: item)
                    logger("Signing extension \(item.lastPathComponent)...")
                    try signMachOBinary(
                        at: item.appendingPathComponent(extExec),
                        identifier: extBundleID,
                        infoPlistData: extInfoData,
                        codeResourcesData: extCodeResources,
                        entitlementsData: entitlementsData,
                        identity: identityBundle,
                        teamID: provision.teamID
                    )
                }
            }
        }

        // Generate main _CodeSignature/CodeResources and sign main executable
        let infoURL = appURL.appendingPathComponent("Info.plist")
        let infoData = try Data(contentsOf: infoURL)
        let infoPlist = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any]
        guard let execName = infoPlist?["CFBundleExecutable"] as? String else {
            throw CodeSignError.signingFailed("Missing CFBundleExecutable in Info.plist")
        }

        let mainExecURL = appURL.appendingPathComponent(execName)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExecURL.path)

        logger("Generating _CodeSignature/CodeResources...")
        let codeResourcesData = try buildCodeResources(for: appURL)

        logger("Signing main binary \(execName)...")
        try signMachOBinary(
            at: mainExecURL,
            identifier: bundleID,
            infoPlistData: infoData,
            codeResourcesData: codeResourcesData,
            entitlementsData: entitlementsData,
            identity: identityBundle,
            teamID: provision.teamID
        )
    }

    // MARK: - CodeResources

    private func buildCodeResources(for bundleURL: URL) throws -> Data {
        let fm = FileManager.default
        let sigDir = bundleURL.appendingPathComponent("_CodeSignature", isDirectory: true)
        try fm.createDirectory(at: sigDir, withIntermediateDirectories: true)

        let infoPlist = (try? Data(contentsOf: bundleURL.appendingPathComponent("Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let execName = infoPlist?["CFBundleExecutable"] as? String

        var files1: [String: Any] = [:]
        var files2: [String: Any] = [:]

        let basePath = bundleURL.standardizedFileURL.path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"

        if let enumerator = fm.enumerator(
            at: bundleURL.standardizedFileURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) {
            while let url = enumerator.nextObject() as? URL {
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(prefix) else { continue }
                let relPath = String(path.dropFirst(prefix.count))

                if relPath.hasPrefix("_CodeSignature/") || relPath == "CodeResources" { continue }
                if relPath == execName || relPath == "Info.plist" { continue }

                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    if let target = try? fm.destinationOfSymbolicLink(atPath: path) {
                        files2[relPath] = ["symlink": target]
                    }
                    continue
                }
                guard values?.isRegularFile == true else { continue }
                let data = try Data(contentsOf: url)
                let sha1 = sha1Digest(data)
                let sha256 = sha256Digest(data)
                files1[relPath] = sha1
                files2[relPath] = ["hash": sha1, "hash2": sha256]
            }
        }

        let rules1: [String: Any] = [
            "^.*": true,
            "^.*\\.lproj/": ["optional": true, "weight": 1000.0],
            "^.*\\.lproj/locversion.plist$": ["omit": true, "weight": 1100.0],
            "^Base\\.lproj/": ["weight": 1010.0],
            "^version.plist$": true
        ]
        let rules2: [String: Any] = [
            ".*\\.dSYM($|/)": ["weight": 11.0],
            "^(.*/)?\\.DS_Store$": ["omit": true, "weight": 2000.0],
            "^.*": true,
            "^.*\\.lproj/": ["optional": true, "weight": 1000.0],
            "^.*\\.lproj/locversion.plist$": ["omit": true, "weight": 1100.0],
            "^Base\\.lproj/": ["weight": 1010.0],
            "^Info\\.plist$": ["omit": true, "weight": 20.0],
            "^PkgInfo$": ["omit": true, "weight": 20.0],
            "^embedded\\.provisionprofile$": ["weight": 20.0],
            "^version\\.plist$": ["weight": 20.0]
        ]

        let root: [String: Any] = [
            "files": files1,
            "files2": files2,
            "rules": rules1,
            "rules2": rules2
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        try plistData.write(to: sigDir.appendingPathComponent("CodeResources"), options: .atomic)
        return plistData
    }

    // MARK: - Mach-O SuperBlob Builder

    private struct IdentityBundle {
        let identity: SecIdentity
        let privateKey: SecKey
        let certificate: SecCertificate
        let certDER: Data
    }

    private func extractIdentity(p12Data: Data, password: String) throws -> IdentityBundle {
        let options: [String: Any] = [kSecImportExportPassphrase as String: password]
        var items: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first else {
            throw CodeSignError.p12ImportFailed(status)
        }

        guard let identityAny = first[kSecImportItemIdentity as String] else {
            throw CodeSignError.missingPrivateKey
        }
        let identity = identityAny as! SecIdentity

        var keyRef: SecKey?
        let keyStatus = SecIdentityCopyPrivateKey(identity, &keyRef)
        guard keyStatus == errSecSuccess, let privateKey = keyRef else {
            throw CodeSignError.missingPrivateKey
        }

        var certRef: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(identity, &certRef)
        guard certStatus == errSecSuccess, let cert = certRef else {
            throw CodeSignError.missingCertificate
        }

        let certDER = SecCertificateCopyData(cert) as Data
        return IdentityBundle(identity: identity, privateKey: privateKey, certificate: cert, certDER: certDER)
    }

    private func signMachOBinary(
        at url: URL,
        identifier: String,
        infoPlistData: Data?,
        codeResourcesData: Data?,
        entitlementsData: Data?,
        identity: IdentityBundle,
        teamID: String
    ) throws {
        try LocalMachOInjector.replaceCodeSignature(in: url) { unsignedSliceData, slice in
            let codeLimit = UInt32(slice.codeSigDataOffset > 0 ? slice.codeSigDataOffset : UInt32(unsignedSliceData.count))
            let hashedRegion = unsignedSliceData.prefix(Int(codeLimit))

            let cdSHA1 = buildCodeDirectory(
                codeBytes: hashedRegion,
                codeLimit: codeLimit,
                identifier: identifier,
                teamID: teamID,
                infoPlistData: infoPlistData,
                codeResourcesData: codeResourcesData,
                entitlementsData: entitlementsData,
                useSHA256: false
            )
            let cdSHA256 = buildCodeDirectory(
                codeBytes: hashedRegion,
                codeLimit: codeLimit,
                identifier: identifier,
                teamID: teamID,
                infoPlistData: infoPlistData,
                codeResourcesData: codeResourcesData,
                entitlementsData: entitlementsData,
                useSHA256: true
            )

            let reqBlob = buildEmptyRequirementsBlob()
            let entBlob = entitlementsData.map { buildEntitlementsBlob($0) }

            let cdHash1 = sha1Digest(cdSHA1)
            let cdHash256 = sha256Digest(cdSHA256).prefix(20)
            let cmsData = try buildCMSSignature(
                codeDirectoryData: cdSHA1,
                cdHashes: [cdHash1, Data(cdHash256)],
                identity: identity
            )
            let sigWrapper = buildBlobWrapper(cmsData)

            var blobs: [(slot: UInt32, data: Data)] = [
                (csSlotCodeDirectory, cdSHA1),
                (csSlotRequirements, reqBlob)
            ]
            if let entBlob {
                blobs.append((csSlotEntitlements, entBlob))
            }
            blobs.append((csSlotAlternateCodeDirectory, cdSHA256))
            blobs.append((csSlotSignature, sigWrapper))

            return buildSuperBlob(blobs)
        }
    }

    private func buildCodeDirectory(
        codeBytes: Data,
        codeLimit: UInt32,
        identifier: String,
        teamID: String,
        infoPlistData: Data?,
        codeResourcesData: Data?,
        entitlementsData: Data?,
        useSHA256: Bool
    ) -> Data {
        let hashSize: UInt8 = useSHA256 ? 32 : 20
        let hashType: UInt8 = useSHA256 ? 2 : 1
        let digest: (Data) -> Data = useSHA256 ? sha256Digest : sha1Digest

        let nCodeSlots = UInt32((Int(codeLimit) + pageSize - 1) / pageSize)
        var nSpecialSlots: UInt32 = 0
        if entitlementsData != nil { nSpecialSlots = 5 }
        else if codeResourcesData != nil { nSpecialSlots = 3 }
        else if infoPlistData != nil { nSpecialSlots = 1 }

        let identBytes = Data(identifier.utf8) + Data([0])
        let teamBytes = teamID.isEmpty ? Data() : (Data(teamID.utf8) + Data([0]))

        let headerLength = 88 // v20400 header size (44 bytes base + execSeg fields)
        let identOffset = UInt32(headerLength)
        let teamOffset = teamBytes.isEmpty ? 0 : identOffset + UInt32(identBytes.count)
        let specialStartOffset = identOffset + UInt32(identBytes.count) + UInt32(teamBytes.count)
        let hashOffset = specialStartOffset + nSpecialSlots * UInt32(hashSize)
        let totalLength = hashOffset + nCodeSlots * UInt32(hashSize)

        var cd = Data()
        cd.appendUInt32BE(csMagicCodeDirectory)
        cd.appendUInt32BE(totalLength)
        cd.appendUInt32BE(cdVersion)
        cd.appendUInt32BE(0) // flags
        cd.appendUInt32BE(hashOffset)
        cd.appendUInt32BE(identOffset)
        cd.appendUInt32BE(nSpecialSlots)
        cd.appendUInt32BE(nCodeSlots)
        cd.appendUInt32BE(codeLimit)
        cd.append(hashSize)
        cd.append(hashType)
        cd.append(0) // platform
        cd.append(12) // pageSizeShift (2^12 = 4096)
        cd.appendUInt32BE(0) // spare2
        cd.appendUInt32BE(0) // scatterOffset
        cd.appendUInt32BE(teamOffset)
        cd.appendUInt32BE(0) // spare3
        cd.appendUInt64BE(0) // codeLimit64
        cd.appendUInt64BE(0) // execSegBase
        cd.appendUInt64BE(UInt64(codeLimit)) // execSegLimit
        cd.appendUInt64BE(1) // execSegFlags (CS_EXECSEG_MAIN_BINARY)

        cd.append(identBytes)
        cd.append(teamBytes)

        // Special slots in reverse order: -nSpecialSlots ... -1
        let zeroHash = Data(count: Int(hashSize))
        if nSpecialSlots > 0 {
            for slot in stride(from: Int(nSpecialSlots), through: 1, by: -1) {
                switch slot {
                case 5:
                    if let ent = entitlementsData {
                        cd.append(digest(buildEntitlementsBlob(ent)))
                    } else {
                        cd.append(zeroHash)
                    }
                case 3:
                    cd.append(codeResourcesData.map(digest) ?? zeroHash)
                case 2:
                    cd.append(digest(buildEmptyRequirementsBlob()))
                case 1:
                    cd.append(infoPlistData.map(digest) ?? zeroHash)
                default:
                    cd.append(zeroHash)
                }
            }
        }

        // Code page hashes
        var offset = 0
        while offset < Int(codeLimit) {
            let end = min(offset + pageSize, Int(codeLimit))
            let page = codeBytes.subdata(in: offset..<end)
            cd.append(digest(page))
            offset = end
        }

        return cd
    }

    private func buildEmptyRequirementsBlob() -> Data {
        var data = Data()
        data.appendUInt32BE(csMagicRequirements)
        data.appendUInt32BE(12)
        data.appendUInt32BE(0)
        return data
    }

    private func buildEntitlementsBlob(_ xmlData: Data) -> Data {
        var data = Data()
        data.appendUInt32BE(csMagicEntitlements)
        data.appendUInt32BE(UInt32(8 + xmlData.count))
        data.append(xmlData)
        return data
    }

    private func buildBlobWrapper(_ payload: Data) -> Data {
        var data = Data()
        data.appendUInt32BE(csMagicBlobWrapper)
        data.appendUInt32BE(UInt32(8 + payload.count))
        data.append(payload)
        return data
    }

    private func buildSuperBlob(_ blobs: [(slot: UInt32, data: Data)]) -> Data {
        let headerSize = 12 + blobs.count * 8
        var runningOffset = headerSize
        var indexData = Data()
        var bodyData = Data()

        for item in blobs {
            indexData.appendUInt32BE(item.slot)
            indexData.appendUInt32BE(UInt32(runningOffset))
            bodyData.append(item.data)
            runningOffset += item.data.count
        }

        var superBlob = Data()
        superBlob.appendUInt32BE(csMagicEmbeddedSignature)
        superBlob.appendUInt32BE(UInt32(runningOffset))
        superBlob.appendUInt32BE(UInt32(blobs.count))
        superBlob.append(indexData)
        superBlob.append(bodyData)
        return superBlob
    }

    // MARK: - CMS SignedData

    private func buildCMSSignature(
        codeDirectoryData: Data,
        cdHashes: [Data],
        identity: IdentityBundle
    ) throws -> Data {
        let sha256Alg = DEREncoder.algorithmIdentifier(oid: "2.16.840.1.101.3.4.2.1")

        let cdDigest = sha256Digest(codeDirectoryData)
        let cdHashesPlist = try PropertyListSerialization.data(
            fromPropertyList: ["cdhashes": cdHashes],
            format: .xml,
            options: 0
        )

        // SignedAttributes
        let attrContentType = DEREncoder.sequence([
            DEREncoder.oid("1.2.840.113549.1.9.3"),
            DEREncoder.set([DEREncoder.oid("1.2.840.113549.1.7.1")])
        ])
        let attrSigningTime = DEREncoder.sequence([
            DEREncoder.oid("1.2.840.113549.1.9.5"),
            DEREncoder.set([DEREncoder.utcTime(Date())])
        ])
        let attrMessageDigest = DEREncoder.sequence([
            DEREncoder.oid("1.2.840.113549.1.9.4"),
            DEREncoder.set([DEREncoder.octetString(cdDigest)])
        ])
        let attrAppleCDHashes = DEREncoder.sequence([
            DEREncoder.oid("1.2.840.113635.100.9.1"),
            DEREncoder.set([DEREncoder.octetString(cdHashesPlist)])
        ])

        let signedAttrsSet = DEREncoder.set([
            attrContentType,
            attrSigningTime,
            attrMessageDigest,
            attrAppleCDHashes
        ])

        let keyAttrs = SecKeyCopyAttributes(identity.privateKey) as? [String: Any]
        let keyType = keyAttrs?[kSecAttrKeyType as String] as? String
        let isEC = (keyType == (kSecAttrKeyTypeECSECPrimeRandom as String)) || (keyType == (kSecAttrKeyTypeEC as String))

        let sigAlgorithm: SecKeyAlgorithm = isEC ? .ecdsaSignatureMessageX962SHA256 : .rsaSignatureMessagePKCS1v15SHA256
        let sigAlgIdentifier = isEC
            ? DEREncoder.algorithmIdentifier(oid: "1.2.840.10045.4.3.2", includeNull: false)
            : DEREncoder.algorithmIdentifier(oid: "1.2.840.113549.1.1.11")

        var signError: Unmanaged<CFError>?
        guard let signatureData = SecKeyCreateSignature(
            identity.privateKey,
            sigAlgorithm,
            signedAttrsSet as CFData,
            &signError
        ) as Data? else {
            let msg = signError?.takeRetainedValue().localizedDescription ?? "SecKeyCreateSignature failed"
            throw CodeSignError.signingFailed(msg)
        }

        guard let issuerAndSerial = DEREncoder.extractIssuerAndSerial(fromX509: identity.certDER) else {
            throw CodeSignError.signingFailed("Unable to parse certificate issuer/serial.")
        }

        // Replace outer SET tag (0x31) with context-specific [0] IMPLICIT (0xA0) for SignerInfo.signedAttrs
        var implicitSignedAttrs = signedAttrsSet
        implicitSignedAttrs[0] = 0xA0

        let signerIdentifier = DEREncoder.sequence([issuerAndSerial.issuer, issuerAndSerial.serial])
        let signerInfo = DEREncoder.sequence([
            DEREncoder.integer(1),
            signerIdentifier,
            sha256Alg,
            implicitSignedAttrs,
            sigAlgIdentifier,
            DEREncoder.octetString(signatureData)
        ])

        let encapContentInfo = DEREncoder.sequence([
            DEREncoder.oid("1.2.840.113549.1.7.1")
        ])

        let certsImplicit = DEREncoder.contextSpecific(tagNumber: 0, constructed: true, content: identity.certDER)

        let signedData = DEREncoder.sequence([
            DEREncoder.integer(1),
            DEREncoder.set([sha256Alg]),
            encapContentInfo,
            certsImplicit,
            DEREncoder.set([signerInfo])
        ])

        return DEREncoder.sequence([
            DEREncoder.oid("1.2.840.113549.1.7.2"),
            DEREncoder.contextSpecific(tagNumber: 0, constructed: true, content: signedData)
        ])
    }

    // MARK: - Digests

    private func sha1Digest(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }

    private func sha256Digest(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }
}

private extension Data {
    mutating func appendUInt32BE(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendUInt64BE(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
