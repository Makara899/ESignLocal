import Foundation

enum DEREncoder {
    static func tlv(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        out.append(encodeLength(content.count))
        out.append(content)
        return out
    }

    static func sequence(_ items: [Data]) -> Data {
        let joined = items.reduce(into: Data()) { $0.append($1) }
        return tlv(tag: 0x30, content: joined)
    }

    static func set(_ items: [Data]) -> Data {
        let sorted = items.sorted { $0.lexicographicallyPrecedes($1) }
        let joined = sorted.reduce(into: Data()) { $0.append($1) }
        return tlv(tag: 0x31, content: joined)
    }

    static func contextSpecific(tagNumber: UInt8, constructed: Bool = true, content: Data) -> Data {
        let tag: UInt8 = (constructed ? 0xA0 : 0x80) | (tagNumber & 0x1F)
        return tlv(tag: tag, content: content)
    }

    static func integer(_ value: UInt64) -> Data {
        var bytes: [UInt8] = []
        var v = value
        repeat {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        } while v > 0
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return tlv(tag: 0x02, content: Data(bytes))
    }

    static func integer(rawUnsigned: Data) -> Data {
        var bytes = [UInt8](rawUnsigned)
        while bytes.count > 1 && bytes.first == 0 {
            bytes.removeFirst()
        }
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return tlv(tag: 0x02, content: Data(bytes))
    }

    static func octetString(_ data: Data) -> Data {
        tlv(tag: 0x04, content: data)
    }

    static func null() -> Data {
        Data([0x05, 0x00])
    }

    static func utcTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(tag: 0x17, content: Data(formatter.string(from: date).utf8))
    }

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        guard parts.count >= 2 else { return tlv(tag: 0x06, content: Data()) }
        var bytes = [UInt8(parts[0] * 40 + parts[1])]
        for arc in parts.dropFirst(2) {
            bytes.append(contentsOf: encodeBase128(arc))
        }
        return tlv(tag: 0x06, content: Data(bytes))
    }

    static func algorithmIdentifier(oid oidStr: String, includeNull: Bool = true) -> Data {
        var items = [oid(oidStr)]
        if includeNull {
            items.append(null())
        }
        return sequence(items)
    }

    private static func encodeBase128(_ value: UInt64) -> [UInt8] {
        var v = value
        var result: [UInt8] = [UInt8(v & 0x7F)]
        v >>= 7
        while v > 0 {
            result.insert(UInt8((v & 0x7F) | 0x80), at: 0)
            v >>= 7
        }
        return result
    }

    private static func encodeLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var bytes: [UInt8] = []
        var len = length
        while len > 0 {
            bytes.insert(UInt8(len & 0xFF), at: 0)
            len >>= 8
        }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    // Minimal X.509 Issuer & SerialNumber extractor from DER Certificate
    static func extractIssuerAndSerial(fromX509 der: Data) -> (issuer: Data, serial: Data)? {
        // Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { [0] version EXPLICIT, serialNumber INTEGER, signature, issuer Name, ... } }
        guard let certSeq = unwrapElement(der, at: 0, expectedTag: 0x30),
              let tbsSeq = unwrapElement(der, at: certSeq.contentStart, expectedTag: 0x30) else {
            return nil
        }

        var cursor = tbsSeq.contentStart
        // Optional [0] version
        if cursor < tbsSeq.end, der[cursor] == 0xA0, let ver = readTLVBounds(der, at: cursor) {
            cursor = ver.end
        }
        // serialNumber INTEGER (0x02)
        guard cursor < tbsSeq.end, der[cursor] == 0x02, let serialBounds = readTLVBounds(der, at: cursor) else {
            return nil
        }
        let serialTLV = der.subdata(in: cursor..<serialBounds.end)
        cursor = serialBounds.end

        // signature AlgorithmIdentifier
        guard cursor < tbsSeq.end, let sigAlg = readTLVBounds(der, at: cursor) else { return nil }
        cursor = sigAlg.end

        // issuer Name
        guard cursor < tbsSeq.end, let issuerBounds = readTLVBounds(der, at: cursor) else { return nil }
        let issuerTLV = der.subdata(in: cursor..<issuerBounds.end)
        return (issuerTLV, serialTLV)
    }

    private struct TLVBounds {
        let contentStart: Int
        let end: Int
    }

    private static func unwrapElement(_ data: Data, at offset: Int, expectedTag: UInt8) -> TLVBounds? {
        guard offset < data.count, data[offset] == expectedTag else { return nil }
        return readTLVBounds(data, at: offset)
    }

    private static func readTLVBounds(_ data: Data, at offset: Int) -> TLVBounds? {
        guard offset + 2 <= data.count else { return nil }
        let lenByte = data[offset + 1]
        var cursor = offset + 2
        let length: Int
        if lenByte < 0x80 {
            length = Int(lenByte)
        } else {
            let numBytes = Int(lenByte & 0x7F)
            guard numBytes > 0, numBytes <= 4, cursor + numBytes <= data.count else { return nil }
            var val = 0
            for i in 0..<numBytes {
                val = (val << 8) | Int(data[cursor + i])
            }
            cursor += numBytes
            length = val
        }
        guard cursor + length <= data.count else { return nil }
        return TLVBounds(contentStart: cursor, end: cursor + length)
    }
}
