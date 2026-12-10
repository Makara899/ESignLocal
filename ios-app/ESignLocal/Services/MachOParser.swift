import Foundation

enum MachOError: LocalizedError {
    case invalidBinary(String)
    case unsupportedArchitecture(String)
    case insufficientHeaderSpace

    var errorDescription: String? {
        switch self {
        case .invalidBinary(let msg): return "Invalid Mach-O binary: \(msg)"
        case .unsupportedArchitecture(let msg): return "Unsupported Mach-O architecture: \(msg)"
        case .insufficientHeaderSpace: return "Insufficient Mach-O load-command padding to inject dylib."
        }
    }
}

struct MachOSlice {
    let archOffset: Int
    let archSize: Int
    let cpuType: UInt32
    let cpuSubType: UInt32
    let headerSize: Int
    let ncmds: UInt32
    let sizeofcmds: UInt32
    let linkeditCmdOffset: Int?
    let linkeditVMSize: UInt64
    let linkeditFileOffset: UInt64
    let linkeditFileSize: UInt64
    let codeSigCmdOffset: Int?
    let codeSigDataOffset: UInt32
    let codeSigDataSize: UInt32
    let dylibs: [String]
}

final class LocalMachOInjector {
    static let mhMagic64: UInt32 = 0xFEEDFACF
    static let fatMagic: UInt32 = 0xCAFEBABE
    static let fatCigam: UInt32 = 0xBEBAFECA

    static let lcSegment64: UInt32 = 0x19
    static let lcLoadDylib: UInt32 = 0x0C
    static let lcLoadWeakDylib: UInt32 = 0x80000018
    static let lcCodeSignature: UInt32 = 0x1D

    static func parseSlices(data: Data) throws -> [MachOSlice] {
        guard data.count >= 32 else {
            throw MachOError.invalidBinary("File smaller than Mach-O header")
        }

        let magic = data.readUInt32LE(at: 0)
        if magic == mhMagic64 {
            return [try parseSingle64(data: data, offset: 0, size: data.count)]
        }

        let beMagic = data.readUInt32BE(at: 0)
        if beMagic == fatMagic || magic == fatCigam {
            let nfat = Int(data.readUInt32BE(at: 4))
            var slices: [MachOSlice] = []
            for i in 0..<nfat {
                let archHeader = 8 + i * 20
                guard archHeader + 20 <= data.count else {
                    throw MachOError.invalidBinary("Truncated FAT header")
                }
                let archOffset = Int(data.readUInt32BE(at: archHeader + 8))
                let archSize = Int(data.readUInt32BE(at: archHeader + 12))
                guard archOffset + archSize <= data.count else {
                    throw MachOError.invalidBinary("FAT slice out of bounds")
                }
                slices.append(try parseSingle64(data: data, offset: archOffset, size: archSize))
            }
            return slices
        }

        throw MachOError.unsupportedArchitecture("Only 64-bit Mach-O and FAT universal binaries are supported.")
    }

    static func replaceCodeSignature(
        in url: URL,
        buildSignature: (_ unsignedSliceData: Data, _ slice: MachOSlice) throws -> Data
    ) throws {
        var fileData = try Data(contentsOf: url)
        let slices = try parseSlices(data: fileData)

        if slices.count == 1 && slices[0].archOffset == 0 {
            let updated = try applySignatureToSlice(
                sliceData: fileData,
                slice: slices[0],
                buildSignature: buildSignature
            )
            try updated.write(to: url, options: .atomic)
            return
        }

        // FAT universal binary: sign each slice and rebuild FAT container
        var fatOut = Data()
        fatOut.appendUInt32BE(fatMagic)
        fatOut.appendUInt32BE(UInt32(slices.count))

        var updatedSlices: [(cpuType: UInt32, cpuSubType: UInt32, align: UInt32, data: Data)] = []
        for (index, slice) in slices.enumerated() {
            let rawSlice = fileData.subdata(in: slice.archOffset..<(slice.archOffset + slice.archSize))
            let rebased = try parseSingle64(data: rawSlice, offset: 0, size: rawSlice.count)
            let signedSlice = try applySignatureToSlice(
                sliceData: rawSlice,
                slice: rebased,
                buildSignature: buildSignature
            )
            let alignOffset = 8 + index * 20 + 16
            let align = fileData.readUInt32BE(at: alignOffset)
            updatedSlices.append((slice.cpuType, slice.cpuSubType, align, signedSlice))
        }

        var currentOffset = 8 + updatedSlices.count * 20
        var slicePayloads = Data()
        for item in updatedSlices {
            let alignment = 1 << min(Int(item.align), 16)
            let pad = (alignment - (currentOffset % alignment)) % alignment
            if pad > 0 {
                slicePayloads.append(Data(count: pad))
                currentOffset += pad
            }
            fatOut.appendUInt32BE(item.cpuType)
            fatOut.appendUInt32BE(item.cpuSubType)
            fatOut.appendUInt32BE(UInt32(currentOffset))
            fatOut.appendUInt32BE(UInt32(item.data.count))
            fatOut.appendUInt32BE(item.align)
            slicePayloads.append(item.data)
            currentOffset += item.data.count
        }
        fatOut.append(slicePayloads)
        try fatOut.write(to: url, options: .atomic)
    }

    static func injectDylib(at loadPath: String, into url: URL) throws {
        var fileData = try Data(contentsOf: url)
        let slices = try parseSlices(data: fileData)

        for slice in slices {
            if slice.dylibs.contains(loadPath) {
                continue
            }
            let cmdStart = slice.archOffset + slice.headerSize + Int(slice.sizeofcmds)
            let pathData = Data(loadPath.utf8) + Data([0])
            let rawCmdSize = 24 + pathData.count
            let alignedCmdSize = (rawCmdSize + 7) & ~7

            // Check that padding after load commands doesn't overwrite first section
            guard cmdStart + alignedCmdSize <= slice.archOffset + slice.archSize else {
                throw MachOError.insufficientHeaderSpace
            }
            let paddingSlice = fileData.subdata(in: cmdStart..<(cmdStart + alignedCmdSize))
            guard paddingSlice.allSatisfy({ $0 == 0 }) else {
                throw MachOError.insufficientHeaderSpace
            }

            var cmd = Data()
            cmd.appendUInt32LE(lcLoadDylib)
            cmd.appendUInt32LE(UInt32(alignedCmdSize))
            cmd.appendUInt32LE(24) // name offset
            cmd.appendUInt32LE(2)  // timestamp
            cmd.appendUInt32LE(0x00010000) // current version 1.0.0
            cmd.appendUInt32LE(0x00010000) // compat version 1.0.0
            cmd.append(pathData)
            if cmd.count < alignedCmdSize {
                cmd.append(Data(count: alignedCmdSize - cmd.count))
            }

            fileData.replaceSubrange(cmdStart..<(cmdStart + alignedCmdSize), with: cmd)
            fileData.writeUInt32LE(slice.ncmds + 1, at: slice.archOffset + 16)
            fileData.writeUInt32LE(slice.sizeofcmds + UInt32(alignedCmdSize), at: slice.archOffset + 20)
        }

        try fileData.write(to: url, options: .atomic)
    }

    // MARK: - Private

    private static func applySignatureToSlice(
        sliceData: Data,
        slice: MachOSlice,
        buildSignature: (_ unsignedSliceData: Data, _ slice: MachOSlice) throws -> Data
    ) throws -> Data {
        var working = sliceData

        // Strip existing signature bytes if LC_CODE_SIGNATURE was at the end of __LINKEDIT
        let codeLimit: Int
        if slice.codeSigCmdOffset != nil, slice.codeSigDataOffset > 0, Int(slice.codeSigDataOffset) <= working.count {
            codeLimit = Int(slice.codeSigDataOffset)
            working = working.subdata(in: 0..<codeLimit)
        } else {
            codeLimit = working.count
        }

        // Align codeLimit to 16 bytes before appending signature
        let alignedOffset = (codeLimit + 15) & ~15
        if alignedOffset > working.count {
            working.append(Data(count: alignedOffset - working.count))
        }

        // Ensure LC_CODE_SIGNATURE exists (insert if missing)
        var activeSlice = try parseSingle64(data: working, offset: 0, size: working.count)
        if activeSlice.codeSigCmdOffset == nil {
            let cmdInsertOffset = activeSlice.headerSize + Int(activeSlice.sizeofcmds)
            let cmdSize = 16
            let zeroCheck = working.subdata(in: cmdInsertOffset..<(cmdInsertOffset + cmdSize))
            guard zeroCheck.allSatisfy({ $0 == 0 }) else {
                throw MachOError.insufficientHeaderSpace
            }
            var sigCmd = Data()
            sigCmd.appendUInt32LE(lcCodeSignature)
            sigCmd.appendUInt32LE(UInt32(cmdSize))
            sigCmd.appendUInt32LE(UInt32(alignedOffset))
            sigCmd.appendUInt32LE(0)
            working.replaceSubrange(cmdInsertOffset..<(cmdInsertOffset + cmdSize), with: sigCmd)
            working.writeUInt32LE(activeSlice.ncmds + 1, at: 16)
            working.writeUInt32LE(activeSlice.sizeofcmds + UInt32(cmdSize), at: 20)
            activeSlice = try parseSingle64(data: working, offset: 0, size: working.count)
        }

        // Measure signature size first with placeholder zeros, then update __LINKEDIT & LC_CODE_SIGNATURE
        let initialSig = try buildSignature(working, activeSlice)
        let sigSize = initialSig.count

        if let csOffset = activeSlice.codeSigCmdOffset {
            working.writeUInt32LE(UInt32(alignedOffset), at: csOffset + 8)
            working.writeUInt32LE(UInt32(sigSize), at: csOffset + 12)
        }
        if let leOffset = activeSlice.linkeditCmdOffset {
            let newLinkeditFileSize = UInt64(alignedOffset + sigSize) - activeSlice.linkeditFileOffset
            let pageAlignedVMSize = ((newLinkeditFileSize + 0x3FFF) / 0x4000) * 0x4000
            working.writeUInt64LE(max(activeSlice.linkeditVMSize, pageAlignedVMSize), at: leOffset + 32)
            working.writeUInt64LE(newLinkeditFileSize, at: leOffset + 48)
        }

        // Recompute signature over finalized Mach-O header & load commands
        let finalizedSlice = try parseSingle64(data: working, offset: 0, size: working.count)
        let finalSig = try buildSignature(working, finalizedSlice)
        if finalSig.count != sigSize, let csOffset = finalizedSlice.codeSigCmdOffset, let leOffset = finalizedSlice.linkeditCmdOffset {
            working.writeUInt32LE(UInt32(finalSig.count), at: csOffset + 12)
            let newLinkeditFileSize = UInt64(alignedOffset + finalSig.count) - finalizedSlice.linkeditFileOffset
            working.writeUInt64LE(newLinkeditFileSize, at: leOffset + 48)
            let reSigned = try buildSignature(working, finalizedSlice)
            working.append(reSigned)
        } else {
            working.append(finalSig)
        }

        return working
    }

    private static func parseSingle64(data: Data, offset: Int, size: Int) throws -> MachOSlice {
        guard offset + 32 <= data.count, data.readUInt32LE(at: offset) == mhMagic64 else {
            throw MachOError.invalidBinary("Expected 64-bit Mach-O header")
        }

        let cpuType = data.readUInt32LE(at: offset + 4)
        let cpuSubType = data.readUInt32LE(at: offset + 8)
        let ncmds = data.readUInt32LE(at: offset + 16)
        let sizeofcmds = data.readUInt32LE(at: offset + 20)
        let headerSize = 32

        var cursor = offset + headerSize
        let endOfCmds = min(offset + size, cursor + Int(sizeofcmds))

        var linkeditOffset: Int?
        var linkeditVMSize: UInt64 = 0
        var linkeditFileOff: UInt64 = 0
        var linkeditFileSize: UInt64 = 0
        var codeSigOffset: Int?
        var codeSigDataOffset: UInt32 = 0
        var codeSigDataSize: UInt32 = 0
        var dylibs: [String] = []

        for _ in 0..<ncmds {
            guard cursor + 8 <= endOfCmds else { break }
            let cmd = data.readUInt32LE(at: cursor)
            let cmdSize = Int(data.readUInt32LE(at: cursor + 4))
            guard cmdSize >= 8, cursor + cmdSize <= endOfCmds else { break }

            if cmd == lcSegment64, cmdSize >= 72 {
                let segNameData = data.subdata(in: (cursor + 8)..<(cursor + 24))
                let segName = String(data: segNameData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                if segName == "__LINKEDIT" {
                    linkeditOffset = cursor
                    linkeditVMSize = data.readUInt64LE(at: cursor + 32)
                    linkeditFileOff = data.readUInt64LE(at: cursor + 40)
                    linkeditFileSize = data.readUInt64LE(at: cursor + 48)
                }
            } else if cmd == lcCodeSignature, cmdSize >= 16 {
                codeSigOffset = cursor
                codeSigDataOffset = data.readUInt32LE(at: cursor + 8)
                codeSigDataSize = data.readUInt32LE(at: cursor + 12)
            } else if (cmd == lcLoadDylib || cmd == lcLoadWeakDylib), cmdSize >= 24 {
                let strOffset = Int(data.readUInt32LE(at: cursor + 8))
                if strOffset < cmdSize {
                    let strSlice = data.subdata(in: (cursor + strOffset)..<(cursor + cmdSize))
                    if let name = String(data: strSlice.prefix(while: { $0 != 0 }), encoding: .utf8) {
                        dylibs.append(name)
                    }
                }
            }

            cursor += cmdSize
        }

        return MachOSlice(
            archOffset: offset,
            archSize: size,
            cpuType: cpuType,
            cpuSubType: cpuSubType,
            headerSize: headerSize,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            linkeditCmdOffset: linkeditOffset,
            linkeditVMSize: linkeditVMSize,
            linkeditFileOffset: linkeditFileOff,
            linkeditFileSize: linkeditFileSize,
            codeSigCmdOffset: codeSigOffset,
            codeSigDataOffset: codeSigDataOffset,
            codeSigDataSize: codeSigDataSize,
            dylibs: dylibs
        )
    }
}

private extension Data {
    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<8 {
            result |= UInt64(self[offset + i]) << (i * 8)
        }
        return result
    }

    mutating func writeUInt32LE(_ value: UInt32, at offset: Int) {
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8((value >> 8) & 0xFF)
        self[offset + 2] = UInt8((value >> 16) & 0xFF)
        self[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    mutating func writeUInt64LE(_ value: UInt64, at offset: Int) {
        for i in 0..<8 {
            self[offset + i] = UInt8((value >> (i * 8)) & 0xFF)
        }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
