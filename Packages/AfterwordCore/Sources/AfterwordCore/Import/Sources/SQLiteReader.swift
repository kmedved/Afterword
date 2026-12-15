#if os(macOS)
import Foundation
import SQLite3

/// Minimal read-only SQLite access for importer snapshots. Opens with `immutable=1`, so SQLite never creates
/// `-wal`/`-shm` files or writes anything next to the snapshot.
final class SQLiteReader {
    enum Value: Equatable {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)

        var int: Int64? {
            switch self {
            case .integer(let v): return v
            case .real(let v): return Int64(v)
            case .text(let s): return Int64(s)
            default: return nil
            }
        }

        var double: Double? {
            switch self {
            case .integer(let v): return Double(v)
            case .real(let v): return v
            case .text(let s): return Double(s)
            default: return nil
            }
        }

        var string: String? {
            switch self {
            case .text(let s): return s
            case .integer(let v): return String(v)
            case .real(let v): return String(v)
            default: return nil
            }
        }

        var bool: Bool { (int ?? 0) != 0 }

        /// GRDB stores `UUID` as a 16-byte blob; some apps store it as text.
        var uuidString: String? {
            switch self {
            case .blob(let data) where data.count == 16:
                let b = [UInt8](data)
                return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
                    .uuidString.lowercased()
            case .text(let s):
                return UUID(uuidString: s)?.uuidString.lowercased() ?? s
            default:
                return nil
            }
        }

        var isNull: Bool { self == .null }
    }

    private var db: OpaquePointer?

    init(path: String, immutable: Bool = true) throws {
        let uri = "file:\(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)?mode=ro\(immutable ? "&immutable=1" : "")"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw ImportSourceError.unreadable("database")
        }
    }

    deinit {
        sqlite3_close(db)
    }

    func columns(of table: String) -> Set<String> {
        Set((try? query("PRAGMA table_info(\(table))").compactMap { $0["name"]?.string }) ?? [])
    }

    func tableExists(_ table: String) -> Bool {
        ((try? query("SELECT name FROM sqlite_master WHERE type='table' AND name=?", [table]))?.isEmpty == false)
    }

    func query(_ sql: String, _ bindings: [String] = []) throws -> [[String: Value]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ImportSourceError.unreadable("query")
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        var rows: [[String: Value]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw ImportSourceError.unreadable("step") }
            var row: [String: Value] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, column)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if let bytes = sqlite3_column_blob(statement, column), count > 0 {
                        row[name] = .blob(Data(bytes: bytes, count: count))
                    } else {
                        row[name] = .blob(Data())
                    }
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    /// GRDB/SQLite text dates: `YYYY-MM-DD HH:MM:SS(.SSS)` in UTC.
    static func date(_ value: Value?) -> Date? {
        guard let value else { return nil }
        if let string = value.string, string.count >= 19 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = string.count > 19 ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
            if let date = formatter.date(from: String(string.prefix(23))) { return date }
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.date(from: String(string.prefix(19)))
        }
        return nil
    }
}
#endif
