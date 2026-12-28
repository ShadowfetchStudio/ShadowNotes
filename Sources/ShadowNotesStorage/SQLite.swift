import Foundation
import SQLite3

public struct StorageError: Error, LocalizedError, Equatable {
    public var code: String
    public var message: String
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }

    public static func notFound(_ what: String) -> StorageError { StorageError("not_found", "\(what) could not be found.") }
    public static let diskFull = StorageError("disk_full", "Your disk is full. Free up some space and retry the operation.")
}

public enum SQLValue: Equatable {
    case null, int(Int64), double(Double), text(String), blob(Data)
}

public protocol SQLBindable { var sqlValue: SQLValue { get } }
extension Int: SQLBindable { public var sqlValue: SQLValue { .int(Int64(self)) } }
extension Int64: SQLBindable { public var sqlValue: SQLValue { .int(self) } }
extension Double: SQLBindable { public var sqlValue: SQLValue { .double(self) } }
extension String: SQLBindable { public var sqlValue: SQLValue { .text(self) } }
extension Data: SQLBindable { public var sqlValue: SQLValue { .blob(self) } }
extension Bool: SQLBindable { public var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension UUID: SQLBindable { public var sqlValue: SQLValue { .text(uuidString) } }
extension Date: SQLBindable { public var sqlValue: SQLValue { .double(timeIntervalSince1970) } }
extension SQLValue: SQLBindable { public var sqlValue: SQLValue { self } }

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct Row {
    let stmt: OpaquePointer
    let columns: [String: Int32]

    private func index(_ name: String) -> Int32 {
        guard let i = columns[name] else { preconditionFailure("No column named \(name)") }
        return i
    }
    public func isNull(_ name: String) -> Bool { sqlite3_column_type(stmt, index(name)) == SQLITE_NULL }
    public func int(_ name: String) -> Int { Int(sqlite3_column_int64(stmt, index(name))) }
    public func int64(_ name: String) -> Int64 { sqlite3_column_int64(stmt, index(name)) }
    public func double(_ name: String) -> Double { sqlite3_column_double(stmt, index(name)) }
    public func bool(_ name: String) -> Bool { sqlite3_column_int64(stmt, index(name)) != 0 }
    public func string(_ name: String) -> String {
        guard let c = sqlite3_column_text(stmt, index(name)) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: c, count: Int(sqlite3_column_bytes(stmt, index(name)))), as: UTF8.self)
    }
    public func optString(_ name: String) -> String? { isNull(name) ? nil : string(name) }
    public func optInt(_ name: String) -> Int? { isNull(name) ? nil : int(name) }
    public func optDouble(_ name: String) -> Double? { isNull(name) ? nil : double(name) }
    public func date(_ name: String) -> Date { Date(timeIntervalSince1970: double(name)) }
    public func optDate(_ name: String) -> Date? { isNull(name) ? nil : date(name) }
    public func uuid(_ name: String) -> UUID { UUID(uuidString: string(name)) ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) }
    public func optUUID(_ name: String) -> UUID? { optString(name).flatMap(UUID.init(uuidString:)) }
    public func data(_ name: String) -> Data? {
        let i = index(name)
        guard let bytes = sqlite3_column_blob(stmt, i) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, i)))
    }
}

/// Thin wrapper over the system SQLite. Not thread-safe by itself; `Store` serializes access.
public final class Database {
    private var handle: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]
    private var transactionDepth = 0
    public let path: String
    var onTransactionCommit: (() -> Void)?
    var onTransactionRollback: (() -> Void)?
    public var isInTransaction: Bool { transactionDepth > 0 }
    public var isOpen: Bool { handle != nil }

    public init(path: String, readOnly: Bool = false) throws {
        self.path = path
        let flags = (readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)) | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            handle = nil
            throw StorageError("database_open_failed", "The notebook database could not be opened (\(message)).")
        }
        // Earlier libraries can contain both composed and decomposed tags.
        // Match Swift's String identity on both the writer and search reader
        // without rewriting an existing library or changing the schema.
        let collation = sqlite3_create_collation(handle, "SN_UNICODE", SQLITE_UTF8, nil) { _, na, a, nb, b in
            let left = String(decoding: UnsafeRawBufferPointer(start: a, count: Int(na)), as: UTF8.self)
            let right = String(decoding: UnsafeRawBufferPointer(start: b, count: Int(nb)), as: UTF8.self)
            if left == right { return 0 }
            return left < right ? -1 : 1
        }
        guard collation == SQLITE_OK else { throw error(collation) }
        // Mixed symbol searches cannot use unicode61. Match their snippets'
        // Unicode comparison on both the writer and the read-only connection.
        let contains = sqlite3_create_function_v2(handle, "sn_contains", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, args in
            guard let args, let text = sqlite3_value_text(args[0]), let term = sqlite3_value_text(args[1]) else {
                sqlite3_result_int(context, 0)
                return
            }
            let body = String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_value_bytes(args[0]))), as: UTF8.self)
            let needle = String(decoding: UnsafeBufferPointer(start: term, count: Int(sqlite3_value_bytes(args[1]))), as: UTF8.self)
            let match = body.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive])
            sqlite3_result_int(context, match == nil ? 0 : 1)
        }, nil, nil, nil)
        guard contains == SQLITE_OK else { throw error(contains) }
        sqlite3_busy_timeout(handle, 5_000)
        if !readOnly {
            try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        }
    }

    deinit { close() }

    public func close() {
        for (_, stmt) in cache { sqlite3_finalize(stmt) }
        cache.removeAll()
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    private func error(_ rc: Int32) -> StorageError {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed"
        if rc == SQLITE_FULL { return .diskFull }
        if rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB {
            return StorageError("database_corrupt", "The notebook database appears damaged (\(message)). Preserve the entire library folder. Restore a trusted backup into a separate folder.")
        }
        return StorageError("database_error", "Database error: \(message)")
    }

    public func exec(_ sql: String) throws {
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        if let cached = cache[sql] { sqlite3_reset(cached); sqlite3_clear_bindings(cached); return cached }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw error(rc) }
        if cache.count > 200 { for (_, s) in cache { sqlite3_finalize(s) }; cache.removeAll() }
        cache[sql] = stmt
        return stmt
    }

    private func bind(_ stmt: OpaquePointer, _ params: [SQLBindable?]) throws {
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch p?.sqlValue ?? .null {
            case .null: rc = sqlite3_bind_null(stmt, idx)
            case .int(let v): rc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let v):
                guard let bytes = Int32(exactly: v.utf8.count) else { throw error(SQLITE_TOOBIG) }
                rc = sqlite3_bind_text(stmt, idx, v, bytes, SQLITE_TRANSIENT)
            case .blob(let v): rc = v.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            }
            guard rc == SQLITE_OK else { throw error(rc) }
        }
    }

    public func run(_ sql: String, _ params: [SQLBindable?] = []) throws {
        let stmt = try prepare(sql)
        try bind(stmt, params)
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { rc = sqlite3_step(stmt) }
        sqlite3_reset(stmt)
        guard rc == SQLITE_DONE else { throw error(rc) }
    }

    public func query<T>(_ sql: String, _ params: [SQLBindable?] = [], _ map: (Row) throws -> T) throws -> [T] {
        let stmt = try prepare(sql)
        try bind(stmt, params)
        var columns: [String: Int32] = [:]
        for i in 0..<sqlite3_column_count(stmt) { columns[String(cString: sqlite3_column_name(stmt, i))] = i }
        let row = Row(stmt: stmt, columns: columns)
        var out: [T] = []
        defer { sqlite3_reset(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { out.append(try map(row)) } else if rc == SQLITE_DONE { break } else { throw error(rc) }
        }
        return out
    }

    public func first<T>(_ sql: String, _ params: [SQLBindable?] = [], _ map: (Row) throws -> T) throws -> T? {
        try query(sql, params, map).first
    }

    public func scalarInt(_ sql: String, _ params: [SQLBindable?] = []) throws -> Int {
        let stmt = try prepare(sql)
        try bind(stmt, params)
        defer { sqlite3_reset(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return Int(sqlite3_column_int64(stmt, 0)) }
        if rc == SQLITE_DONE { return 0 }
        throw error(rc)
    }

    var totalChanges: Int64? { handle.map { sqlite3_total_changes64($0) } }

    public var changes: Int { Int(sqlite3_changes(handle)) }

    /// Pin related reads to one WAL snapshot without reserving the writer.
    /// A surrounding transaction already provides a consistent view of its own edits.
    func readSnapshot<T>(_ body: () throws -> T) throws -> T {
        if isInTransaction { return try body() }
        return try transaction(begin: "BEGIN DEFERRED", body)
    }

    /// Runs `body` atomically. Nested calls use savepoints so inner failures roll back only their part.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try transaction(begin: "BEGIN IMMEDIATE", body)
    }

    private func transaction<T>(begin: String, _ body: () throws -> T) throws -> T {
        let name = "sp\(transactionDepth)"
        try exec(transactionDepth == 0 ? begin : "SAVEPOINT \(name)")
        let outermost = transactionDepth == 0
        transactionDepth += 1
        var committed = false
        defer {
            transactionDepth -= 1
            if outermost {
                if committed { onTransactionCommit?() } else { onTransactionRollback?() }
            }
        }
        do {
            let result = try body()
            try exec(outermost ? "COMMIT" : "RELEASE \(name)")
            committed = true
            return result
        } catch {
            try? exec(outermost ? "ROLLBACK" : "ROLLBACK TO \(name); RELEASE \(name)")
            throw error
        }
    }
}

enum JSON {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
    static func string<T: Encodable>(_ value: T) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
    static func decode<T: Decodable>(_ type: T.Type, _ string: String) throws -> T { try decoder.decode(type, from: Data(string.utf8)) }
}
