import Foundation
import zlib

enum ZipError: LocalizedError {
    case invalidArchive(String)
    case compressionFailed(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let msg): return "Invalid ZIP archive: \(msg)"
        case .compressionFailed(let msg): return "ZIP compression error: \(msg)"
        case .ioFailed(let msg): return "ZIP I/O error: \(msg)"
        }
    }
}

struct ZipEntryMetadata {
    let name: String
    let compressionMethod: UInt16
    let crc32: UInt32
    let compressedSize: UInt32
    let uncompressedSize: UInt32
    let localHeaderOffset: UInt32
    let unixMode: UInt16
}

final class ZipArchive {
    private static let localFileHeaderSig: UInt32 = 0x04034b50
    private static let centralDirHeaderSig: UInt32 = 0x02014b50
    private static let endOfCentralDirSig: UInt32 = 0x06054b50

    static func unzip(fileAt zipURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        let entries = try parseCentralDirectory(data: data)
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        for entry in entries {
            // Prevent Zip Slip path traversal
            let cleaned = entry.name.replacingOccurrences(of: "\\", with: "/")
            let targetURL = destinationDir.appendingPathComponent(cleaned).standardizedFileURL
            guard targetURL.path.hasPrefix(destinationDir.standardizedFileURL.path) else {
                continue
            }

            if cleaned.hasSuffix("/") {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                continue
            }

            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let payload = try extractEntryData(entry: entry, archiveData: data)
            try payload.write(to: targetURL, options: .atomic)

            // Restore UNIX permissions if present
            let perm = entry.unixMode & 0o777
            if perm != 0 {
                try? fm.setAttributes([.posixPermissions: NSNumber(value: perm)], ofItemAtPath: targetURL.path)
            }
        }
    }

    static func zip(directory sourceDir: URL, to destinationZip: URL) throws {
        let fm = FileManager.default
        let baseDir = sourceDir.standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw ZipError.ioFailed("Cannot enumerate directory \(sourceDir.path)")
        }

        var archiveData = Data()
        var centralDirectory = Data()
        var entryCount: UInt16 = 0

        let basePath = baseDir.path.hasSuffix("/") ? baseDir.path : baseDir.path + "/"

        while let itemURL = enumerator.nextObject() as? URL {
            let fullPath = itemURL.standardizedFileURL.path
            guard fullPath.hasPrefix(basePath) else { continue }
            var relPath = String(fullPath.dropFirst(basePath.count))

            let values = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values.isDirectory == true {
                if !relPath.hasSuffix("/") { relPath += "/" }
                let localOffset = UInt32(archiveData.count)
                appendLocalHeader(
                    to: &archiveData,
                    name: relPath,
                    method: 0,
                    crc: 0,
                    compressedSize: 0,
                    uncompressedSize: 0
                )
                appendCentralHeader(
                    to: &centralDirectory,
                    name: relPath,
                    method: 0,
                    crc: 0,
                    compressedSize: 0,
                    uncompressedSize: 0,
                    localOffset: localOffset,
                    unixMode: 0o040755
                )
                entryCount &+= 1
                continue
            }

            if values.isSymbolicLink == true {
                let target = try fm.destinationOfSymbolicLink(atPath: fullPath)
                let raw = Data(target.utf8)
                let crc = computeCRC32(raw)
                let localOffset = UInt32(archiveData.count)
                appendLocalHeader(
                    to: &archiveData,
                    name: relPath,
                    method: 0,
                    crc: crc,
                    compressedSize: UInt32(raw.count),
                    uncompressedSize: UInt32(raw.count)
                )
                archiveData.append(raw)
                appendCentralHeader(
                    to: &centralDirectory,
                    name: relPath,
                    method: 0,
                    crc: crc,
                    compressedSize: UInt32(raw.count),
                    uncompressedSize: UInt32(raw.count),
                    localOffset: localOffset,
                    unixMode: 0o120777
                )
                entryCount &+= 1
                continue
            }

            guard values.isRegularFile == true else { continue }
            let raw = try Data(contentsOf: itemURL)
            let crc = computeCRC32(raw)
            let attrs = try? fm.attributesOfItem(atPath: fullPath)
            let posix = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
            let unixMode: UInt16 = 0o100000 | (posix & 0o777)

            let deflated = try deflateRaw(raw)
            let useDeflate = deflated.count < raw.count
            let method: UInt16 = useDeflate ? 8 : 0
            let body = useDeflate ? deflated : raw

            let localOffset = UInt32(archiveData.count)
            appendLocalHeader(
                to: &archiveData,
                name: relPath,
                method: method,
                crc: crc,
                compressedSize: UInt32(body.count),
                uncompressedSize: UInt32(raw.count)
            )
            archiveData.append(body)

            appendCentralHeader(
                to: &centralDirectory,
                name: relPath,
                method: method,
                crc: crc,
                compressedSize: UInt32(body.count),
                uncompressedSize: UInt32(raw.count),
                localOffset: localOffset,
                unixMode: unixMode
            )
            entryCount &+= 1
        }

        let cdOffset = UInt32(archiveData.count)
        let cdSize = UInt32(centralDirectory.count)
        archiveData.append(centralDirectory)

        // End of Central Directory Record
        archiveData.appendUInt32LE(endOfCentralDirSig)
        archiveData.appendUInt16LE(0) // disk number
        archiveData.appendUInt16LE(0) // start disk
        archiveData.appendUInt16LE(entryCount)
        archiveData.appendUInt16LE(entryCount)
        archiveData.appendUInt32LE(cdSize)
        archiveData.appendUInt32LE(cdOffset)
        archiveData.appendUInt16LE(0) // comment length

        try archiveData.write(to: destinationZip, options: .atomic)
    }

    // MARK: - Parsing

    private static func parseCentralDirectory(data: Data) throws -> [ZipEntryMetadata] {
        guard data.count >= 22 else {
            throw ZipError.invalidArchive("File too small")
        }

        let minOffset = max(0, data.count - 65557)
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= minOffset {
            if data.readUInt32LE(at: cursor) == endOfCentralDirSig {
                eocdOffset = cursor
                break
            }
            cursor -= 1
        }

        guard let eocd = eocdOffset else {
            throw ZipError.invalidArchive("End of central directory not found")
        }

        let totalEntries = Int(data.readUInt16LE(at: eocd + 10))
        let cdOffset = Int(data.readUInt32LE(at: eocd + 16))
        guard cdOffset >= 0, cdOffset < data.count else {
            throw ZipError.invalidArchive("Invalid central directory offset")
        }

        var entries: [ZipEntryMetadata] = []
        var offset = cdOffset
        for _ in 0..<totalEntries {
            guard offset + 46 <= data.count,
                  data.readUInt32LE(at: offset) == centralDirHeaderSig else {
                throw ZipError.invalidArchive("Corrupt central directory header")
            }

            let method = data.readUInt16LE(at: offset + 10)
            let crc = data.readUInt32LE(at: offset + 16)
            let compSize = data.readUInt32LE(at: offset + 20)
            let uncompSize = data.readUInt32LE(at: offset + 24)
            let nameLen = Int(data.readUInt16LE(at: offset + 28))
            let extraLen = Int(data.readUInt16LE(at: offset + 30))
            let commentLen = Int(data.readUInt16LE(at: offset + 32))
            let extAttr = data.readUInt32LE(at: offset + 38)
            let localOffset = data.readUInt32LE(at: offset + 42)

            let nameStart = offset + 46
            guard nameStart + nameLen <= data.count else {
                throw ZipError.invalidArchive("Truncated entry name")
            }
            let nameData = data.subdata(in: nameStart..<(nameStart + nameLen))
            let name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            let unixMode = UInt16((extAttr >> 16) & 0xFFFF)

            entries.append(
                ZipEntryMetadata(
                    name: name,
                    compressionMethod: method,
                    crc32: crc,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOffset,
                    unixMode: unixMode
                )
            )
            offset = nameStart + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func extractEntryData(entry: ZipEntryMetadata, archiveData: Data) throws -> Data {
        let localOffset = Int(entry.localHeaderOffset)
        guard localOffset + 30 <= archiveData.count,
              archiveData.readUInt32LE(at: localOffset) == localFileHeaderSig else {
            throw ZipError.invalidArchive("Corrupt local file header for \(entry.name)")
        }

        let nameLen = Int(archiveData.readUInt16LE(at: localOffset + 26))
        let extraLen = Int(archiveData.readUInt16LE(at: localOffset + 28))
        let dataStart = localOffset + 30 + nameLen + extraLen
        let dataEnd = dataStart + Int(entry.compressedSize)
        guard dataEnd <= archiveData.count else {
            throw ZipError.invalidArchive("Truncated file payload for \(entry.name)")
        }

        let compressed = archiveData.subdata(in: dataStart..<dataEnd)
        switch entry.compressionMethod {
        case 0:
            return compressed
        case 8:
            return try inflateRaw(compressed, expectedSize: Int(entry.uncompressedSize))
        default:
            throw ZipError.compressionFailed("Unsupported ZIP method \(entry.compressionMethod) for \(entry.name)")
        }
    }

    // MARK: - zlib helpers

    private static func computeCRC32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { ptr -> UInt32 in
            guard let base = ptr.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, base, uInt(data.count)))
        }
    }

    private static func deflateRaw(_ input: Data) throws -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ZipError.compressionFailed("deflateInit2_ failed (\(initStatus))")
        }
        defer { deflateEnd(&stream) }

        var output = Data(count: max(64, input.count + 64))
        let chunkSize = 32768
        var status: Int32 = Z_OK

        input.withUnsafeBytes { inPtr in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)

            repeat {
                if Int(stream.total_out) >= output.count {
                    output.count += chunkSize
                }
                let outCount = output.count
                output.withUnsafeMutableBytes { outPtr in
                    let base = outPtr.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = base.advanced(by: Int(stream.total_out))
                    stream.avail_out = uInt(outCount - Int(stream.total_out))
                    status = deflate(&stream, Z_FINISH)
                }
            } while status == Z_OK
        }

        guard status == Z_STREAM_END else {
            throw ZipError.compressionFailed("deflate failed (\(status))")
        }
        output.count = Int(stream.total_out)
        return output
    }

    private static func inflateRaw(_ input: Data, expectedSize: Int) throws -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ZipError.compressionFailed("inflateInit2_ failed (\(initStatus))")
        }
        defer { inflateEnd(&stream) }

        var output = Data(count: max(expectedSize, input.count * 2, 1024))
        var status: Int32 = Z_OK

        input.withUnsafeBytes { inPtr in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)

            repeat {
                if Int(stream.total_out) >= output.count {
                    output.count += max(expectedSize / 2, 32768)
                }
                let outCount = output.count
                output.withUnsafeMutableBytes { outPtr in
                    let base = outPtr.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = base.advanced(by: Int(stream.total_out))
                    stream.avail_out = uInt(outCount - Int(stream.total_out))
                    status = inflate(&stream, Z_NO_FLUSH)
                }
            } while status == Z_OK
        }

        guard status == Z_STREAM_END else {
            throw ZipError.compressionFailed("inflate failed (\(status))")
        }
        output.count = Int(stream.total_out)
        return output
    }

    // MARK: - Header Writers

    private static func appendLocalHeader(
        to buffer: inout Data,
        name: String,
        method: UInt16,
        crc: UInt32,
        compressedSize: UInt32,
        uncompressedSize: UInt32
    ) {
        let nameData = Data(name.utf8)
        buffer.appendUInt32LE(localFileHeaderSig)
        buffer.appendUInt16LE(20) // version needed
        buffer.appendUInt16LE(0x0800) // UTF-8 filename flag
        buffer.appendUInt16LE(method)
        buffer.appendUInt16LE(0) // mod time
        buffer.appendUInt16LE(0x5421) // mod date
        buffer.appendUInt32LE(crc)
        buffer.appendUInt32LE(compressedSize)
        buffer.appendUInt32LE(uncompressedSize)
        buffer.appendUInt16LE(UInt16(nameData.count))
        buffer.appendUInt16LE(0) // extra length
        buffer.append(nameData)
    }

    private static func appendCentralHeader(
        to buffer: inout Data,
        name: String,
        method: UInt16,
        crc: UInt32,
        compressedSize: UInt32,
        uncompressedSize: UInt32,
        localOffset: UInt32,
        unixMode: UInt16
    ) {
        let nameData = Data(name.utf8)
        buffer.appendUInt32LE(centralDirHeaderSig)
        buffer.appendUInt16LE(0x031E) // version made by: UNIX (3), ZIP 3.0
        buffer.appendUInt16LE(20) // version needed
        buffer.appendUInt16LE(0x0800) // UTF-8 flag
        buffer.appendUInt16LE(method)
        buffer.appendUInt16LE(0) // mod time
        buffer.appendUInt16LE(0x5421) // mod date
        buffer.appendUInt32LE(crc)
        buffer.appendUInt32LE(compressedSize)
        buffer.appendUInt32LE(uncompressedSize)
        buffer.appendUInt16LE(UInt16(nameData.count))
        buffer.appendUInt16LE(0) // extra length
        buffer.appendUInt16LE(0) // comment length
        buffer.appendUInt16LE(0) // disk number start
        buffer.appendUInt16LE(0) // internal attrs
        buffer.appendUInt32LE(UInt32(unixMode) << 16)
        buffer.appendUInt32LE(localOffset)
        buffer.append(nameData)
    }
}

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    mutating func appendUInt16LE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
