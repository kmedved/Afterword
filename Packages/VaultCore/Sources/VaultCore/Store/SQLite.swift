// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SQLite3

enum SQLValue: Equatable {
    case integer(Int64)
    case blob(Data)
    case text(String)
    case null

    var int64: Int64? { if case .integer(let v) = self { v } else { nil } }
    var blob: Data? { if case .blob(let v) = self { v } else { nil } }
    var text: String? { if case .text(let v) = self { v } else { nil } }
    var isNull: Bool { self == .null }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Minimal wrapper over the system SQLite. Not thread-safe: use one instance
/// from one isolation domain.
final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(url: URL, create: Bool) throws(VaultError) {
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        if create { flags |= SQLITE_OPEN_CREATE }
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, flags, nil)
        guard status == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "status \(status)"
            if let db { sqlite3_close_v2(db) }
            throw .storage("open failed: \(message)")
        }
        handle = db
        // Apple's SQLite keeps -wal/-shm files after close by default. Turn
        // that off so a closed vault is a single file.
        var persistWAL: Int32 = 0
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persistWAL)
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA secure_delete = ON")
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = FULL")
    }

    deinit { close() }

    var isOpen: Bool { handle != nil }

    func close() {
        guard let handle else { return }
        // Fold the WAL back into the main file so a closed vault is one file.
        sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        sqlite3_close_v2(handle)
        self.handle = nil
    }

    func checkpoint() {
        guard let handle else { return }
        sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
    }

    func execute(_ sql: String) throws(VaultError) {
        let db = try requireHandle()
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errorMessage)
            throw .storage(message)
        }
    }

    @discardableResult
    func run(_ sql: String, _ parameters: [SQLValue] = []) throws(VaultError) -> Int {
        let statement = try prepare(sql, parameters)
        defer { sqlite3_finalize(statement) }
        let status = sqlite3_step(statement)
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw try lastError() }
        return Int(sqlite3_changes(try requireHandle()))
    }

    func rows(_ sql: String, _ parameters: [SQLValue] = []) throws(VaultError) -> [[SQLValue]] {
        let statement = try prepare(sql, parameters)
        defer { sqlite3_finalize(statement) }
        var result = [[SQLValue]]()
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw try lastError() }
            let columns = sqlite3_column_count(statement)
            result.append((0 ..< columns).map { column(statement, $0) })
        }
        return result
    }

    func transaction<T>(_ body: () throws(VaultError) -> T) throws(VaultError) -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    var userVersion: Int {
        get throws(VaultError) { Int(try rows("PRAGMA user_version").first?.first?.int64 ?? 0) }
    }

    // MARK: Private

    private func requireHandle() throws(VaultError) -> OpaquePointer {
        guard let handle else { throw .storage("database is closed") }
        return handle
    }

    private func lastError() throws(VaultError) -> VaultError {
        .storage(String(cString: sqlite3_errmsg(try requireHandle())))
    }

    private func prepare(_ sql: String, _ parameters: [SQLValue]) throws(VaultError) -> OpaquePointer {
        let db = try requireHandle()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw try lastError()
        }
        for (offset, value) in parameters.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32 = switch value {
            case .integer(let v): sqlite3_bind_int64(statement, index, v)
            case .text(let v): sqlite3_bind_text(statement, index, v, -1, SQLITE_TRANSIENT)
            case .null: sqlite3_bind_null(statement, index)
            case .blob(let v):
                v.withUnsafeBytes { buffer in
                    // A zero-length blob must still bind as a blob, not NULL.
                    sqlite3_bind_blob(statement, index, buffer.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(buffer.count), SQLITE_TRANSIENT)
                }
            }
            guard status == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw try lastError()
            }
        }
        return statement
    }

    private func column(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(statement, index)))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let pointer = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: pointer, count: count))
        default: return .null
        }
    }
}
