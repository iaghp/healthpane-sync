import Foundation

/// The messages the iPhone and Mac exchange over a direct connection. See docs/direct-link.md.
/// Each message is one frame: a type byte, a 4-byte big-endian body length, then the body.
/// The iPhone sends one request per connection and the Mac answers with one reply.
public enum WireMessage: Sendable, Equatable {
    case pairRequest(Data)
    case pairConfirmation(Data)
    case envelope(Data)
    /// Mac → iPhone: the envelope is stored. The body is a `DeliveryReceipt` signature
    /// the iPhone checks before deleting its copy.
    case accepted(receipt: Data)
    case failed(String)
    /// The body is a `ReportRequest` the iPhone signed: the Mac answers no one else.
    case reportRequest(Data)
    case report(Data)
    case seedRequest(Data)
    case seedPage(Data)
    case kemKeyRequest
    /// Mac → iPhone: the key, which the iPhone checks against the hash in the code it scanned.
    case kemKey(Data)

    /// Bodies larger than this are refused, so a bad peer can't make the other side allocate freely.
    public static let maxBodyBytes = 2_000_000
    public static let headerBytes = 5

    public enum DecodingError: Error, Equatable {
        case unknownType(UInt8)
        case tooLarge(Int)
    }

    var type: UInt8 {
        switch self {
        case .pairRequest: 1
        case .pairConfirmation: 2
        case .envelope: 3
        case .accepted: 4
        case .failed: 5
        case .reportRequest: 6
        case .report: 7
        case .seedRequest: 8
        case .seedPage: 9
        case .kemKeyRequest: 10
        case .kemKey: 11
        }
    }

    var body: Data {
        switch self {
        case .pairRequest(let data), .pairConfirmation(let data), .envelope(let data), .accepted(let data), .report(let data),
             .reportRequest(let data), .seedRequest(let data), .seedPage(let data), .kemKey(let data): data
        case .kemKeyRequest: Data()
        case .failed(let reason): Data(reason.utf8)
        }
    }

    public var encoded: Data {
        var bytes = Data([type])
        let length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: length) { bytes.append(contentsOf: $0) }
        return bytes + body
    }

    public static func header(_ bytes: Data) throws -> (type: UInt8, length: Int) {
        precondition(bytes.count == headerBytes)
        let bytes = Data(bytes)
        let length = Int(bytes[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard length <= maxBodyBytes else { throw DecodingError.tooLarge(length) }
        return (bytes[0], length)
    }

    public init(type: UInt8, body: Data) throws {
        switch type {
        case 1: self = .pairRequest(body)
        case 2: self = .pairConfirmation(body)
        case 3: self = .envelope(body)
        case 4: self = .accepted(receipt: body)
        case 5: self = .failed(String(decoding: body, as: UTF8.self))
        case 6: self = .reportRequest(body)
        case 7: self = .report(body)
        case 8: self = .seedRequest(body)
        case 9: self = .seedPage(body)
        case 10: self = .kemKeyRequest
        case 11: self = .kemKey(body)
        default: throw DecodingError.unknownType(type)
        }
    }
}
