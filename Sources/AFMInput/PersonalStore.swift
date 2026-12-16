import Foundation
import SQLite3

final class PersonalStore {
    struct Row {
        let kind: String
        let key: String
        let value: String?

        init(_ kind: String, _ key: String, _ value: String?) {
            self.kind = kind
            self.key = key
            self.value = value
        }
    }
    private var database: OpaquePointer?
    private let writer = DispatchQueue(label: "com.gnawlrak.liquid.personal-ranking", qos: .utility)

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &database, flags, nil) == SQLITE_OK else {
            throw StoreError.open
        }
        sqlite3_busy_timeout(database, 750)
        try execute("PRAGMA journal_mode=WAL")
        try execute("CREATE TABLE IF NOT EXISTS learning (section TEXT, entry TEXT, contents BLOB NOT NULL, PRIMARY KEY(section,entry)) WITHOUT ROWID")
    }

    deinit { sqlite3_close(database) }

    private enum StoreError: Error { case open, query, malformed }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.query }
    }

    func load() throws -> [Row] {
        var rows: [Row] = []
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT section,entry,contents FROM learning", -1, &statement, nil) == SQLITE_OK else { throw StoreError.query }
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW,
                  let section = sqlite3_column_text(statement, 0),
                  let entry = sqlite3_column_text(statement, 1),
                  let data = sqlite3_column_blob(statement, 2) else { throw StoreError.malformed }
            let value = try JSONDecoder().decode(String.self, from: Data(bytes: data, count: Int(sqlite3_column_bytes(statement, 2))))
            rows.append(Row(String(cString: section), String(cString: entry), value))
        }
    }

    func persist(_ values: [Row]) {
        guard !values.isEmpty else { return }
        writer.async { [self] in
            do {
                try execute("BEGIN IMMEDIATE")
                var upsert: OpaquePointer?
                var erase: OpaquePointer?
                defer { sqlite3_finalize(upsert); sqlite3_finalize(erase) }
                let sql = "INSERT OR REPLACE INTO learning(section, entry, contents) VALUES(?, ?, ?)"
                guard sqlite3_prepare_v2(database, sql, -1, &upsert, nil) == SQLITE_OK,
                      sqlite3_prepare_v2(database, "DELETE FROM learning WHERE section=? AND entry=?", -1, &erase, nil) == SQLITE_OK else { throw StoreError.query }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                let encoder = JSONEncoder()
                for row in values {
                    let statement = row.value == nil ? erase : upsert
                    guard sqlite3_reset(statement) == SQLITE_OK,
                          sqlite3_bind_text(statement, 1, row.kind, -1, transient) == SQLITE_OK,
                          sqlite3_bind_text(statement, 2, row.key, -1, transient) == SQLITE_OK else { throw StoreError.query }
                    if let value = row.value {
                        let data = try encoder.encode(value)
                        let result = data.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), transient) }
                        guard result == SQLITE_OK else { throw StoreError.query }
                    }
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.query }
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                NSLog("Liquid: learning database write failed (%d)", sqlite3_errcode(database))
            }
        }
    }

    func flush() { writer.sync {} }
}
