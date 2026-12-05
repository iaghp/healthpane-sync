import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Not thread-safe on its own: `HealthDatabase` is an actor and owns the only connection.
final class SQLiteConnection {
    struct Failure: Error, CustomStringConvertible {
        var code: Int32
        var message: String
        var description: String { "SQLite error \(code): \(message)" }
    }

    private let handle: OpaquePointer
    private var statements: [String: Statement] = [:]

    init(path: String) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close(handle)
            throw Failure(code: code, message: message)
        }
        self.handle = handle
    }

    deinit {
        // Closes once the cached statements below are finalized. An open transaction is rolled back.
        sqlite3_close_v2(handle)
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func statement(_ sql: String) throws -> Statement {
        if let statement = statements[sql] { return statement }
        var pointer: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &pointer, nil))
        let statement = Statement(pointer!, connection: self)
        statements[sql] = statement
        return statement
    }

    var changes: Int { Int(sqlite3_changes(handle)) }

    var lastInsertedRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

    fileprivate func check(_ code: Int32) throws {
        guard code == SQLITE_OK || code == SQLITE_ROW || code == SQLITE_DONE else {
            throw Failure(code: code, message: String(cString: sqlite3_errmsg(handle)))
        }
    }
}

enum SQLValue {
    case int(Int64)
    case double(Double)
    case text(String)
    case uuid(UUID)
    case null

    static func text(_ string: String?) -> SQLValue { string.map(SQLValue.text) ?? .null }
    static func date(_ date: Date) -> SQLValue { .double(date.timeIntervalSince1970) }
}

final class Statement {
    private let handle: OpaquePointer
    private unowned let connection: SQLiteConnection

    fileprivate init(_ handle: OpaquePointer, connection: SQLiteConnection) {
        self.handle = handle
        self.connection = connection
    }

    deinit { sqlite3_finalize(handle) }

    func run(_ values: SQLValue...) throws {
        try start(values)
        defer { sqlite3_reset(handle) }
        while try step() {}
    }

    func forEachRow(_ values: SQLValue..., row: (Statement) throws -> Void) throws {
        try forEachRow(values, row: row)
    }

    func forEachRow(_ values: [SQLValue], row: (Statement) throws -> Void) throws {
        try start(values)
        defer { sqlite3_reset(handle) }
        while try step() { try row(self) }
    }

    func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(handle, column)) }
    func double(_ column: Int32) -> Double { sqlite3_column_double(handle, column) }
    func date(_ column: Int32) -> Date { Date(timeIntervalSince1970: double(column)) }
    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(handle, column) == SQLITE_NULL }

    func text(_ column: Int32) -> String? {
        sqlite3_column_text(handle, column).map { String(cString: $0) }
    }

    func uuid(_ column: Int32) -> UUID {
        var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        if let blob = sqlite3_column_blob(handle, column), sqlite3_column_bytes(handle, column) == 16 {
            withUnsafeMutableBytes(of: &bytes) { $0.copyMemory(from: UnsafeRawBufferPointer(start: blob, count: 16)) }
        }
        return UUID(uuid: bytes)
    }

    private func start(_ values: [SQLValue]) throws {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let int): try connection.check(sqlite3_bind_int64(handle, index, int))
            case .double(let double): try connection.check(sqlite3_bind_double(handle, index, double))
            case .text(let text): try connection.check(sqlite3_bind_text(handle, index, text, -1, transient))
            case .uuid(let uuid):
                try withUnsafeBytes(of: uuid.uuid) {
                    try connection.check(sqlite3_bind_blob(handle, index, $0.baseAddress, 16, transient))
                }
            case .null: try connection.check(sqlite3_bind_null(handle, index))
            }
        }
    }

    private func step() throws -> Bool {
        let code = sqlite3_step(handle)
        try connection.check(code)
        return code == SQLITE_ROW
    }
}

/// Tells SQLite to copy bound text and blobs, since Swift may free them right after binding.
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
