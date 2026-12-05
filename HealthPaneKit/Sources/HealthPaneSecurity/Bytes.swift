import Foundation

extension Data {
    mutating func append(uuid: UUID) {
        Swift.withUnsafeBytes(of: uuid.uuid) { append(contentsOf: $0) }
    }

    mutating func append<Integer: FixedWidthInteger>(bigEndian value: Integer) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func append(lengthPrefixed bytes: Data) {
        append(bigEndian: UInt16(bytes.count))
        append(bytes)
    }
}

struct ByteReader {
    private let bytes: Data
    private(set) var offset: Int

    init(_ bytes: Data) {
        self.bytes = Data(bytes)
        self.offset = 0
    }

    var isAtEnd: Bool { offset == bytes.count }

    mutating func read(count: Int) throws -> Data {
        guard count >= 0, bytes.count - offset >= count else { throw EnvelopeError.malformed("truncated") }
        defer { offset += count }
        return bytes.subdata(in: offset..<offset + count)
    }

    @discardableResult
    mutating func expect(_ magic: Data, versions: ClosedRange<UInt8>) throws -> UInt8 {
        guard try read(count: magic.count) == magic else { throw EnvelopeError.malformed("wrong kind of message") }
        let found = try readByte()
        guard versions.contains(found) else { throw EnvelopeError.unsupportedVersion(found) }
        return found
    }

    mutating func expect(_ magic: Data, version: UInt8) throws {
        guard try read(count: magic.count) == magic else { throw EnvelopeError.malformed("wrong kind of message") }
        let found = try readByte()
        guard found == version else { throw EnvelopeError.unsupportedVersion(found) }
    }

    mutating func readLengthPrefixed() throws -> Data {
        try read(count: Int(try readInteger() as UInt16))
    }

    mutating func readByte() throws -> UInt8 {
        try read(count: 1)[0]
    }

    mutating func readUInt32() throws -> UInt32 {
        try readInteger()
    }

    mutating func readUInt64() throws -> UInt64 {
        try readInteger()
    }

    mutating func readUUID() throws -> UUID {
        let raw = try read(count: 16)
        return raw.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    private mutating func readInteger<Integer: FixedWidthInteger>() throws -> Integer {
        let raw = try read(count: MemoryLayout<Integer>.size)
        return Integer(bigEndian: raw.withUnsafeBytes { $0.loadUnaligned(as: Integer.self) })
    }
}
