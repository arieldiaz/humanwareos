import Foundation
import SQLite3

public struct StoreError: Error, CustomStringConvertible {
    public let description: String
}

/// The one SQLite file per Mac. Both tables of the storage spec are created: the
/// tracker writes `activity` and the tag log (`TagLog`) writes `context`. WAL with `synchronous=FULL` keeps every
/// committed sample across a crash or power loss, and the tracker writes the open
/// span's end at every sample, so a crash costs at most one sample.
///
/// Used from one thread (the main thread in the app); each export opens its own connection.
public final class ActivityStore {
    private var db: OpaquePointer?
    private let timeZone: TimeZone

    /// `directory` is created when missing. `timeZone` sets the offset written into timestamps.
    public init(directory: URL, timeZone: TimeZone = .current) throws {
        self.timeZone = timeZone
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = TimeTrackingLocation.databaseURL(in: directory).path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close(db)
            throw StoreError(description: "open \(path): \(message)")
        }
        sqlite3_busy_timeout(db, 2000)
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA synchronous=FULL")
        try run("""
            CREATE TABLE IF NOT EXISTS activity (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                start_ts TEXT NOT NULL,
                end_ts TEXT NOT NULL,
                device TEXT NOT NULL,
                state TEXT NOT NULL,
                app_bundle_id TEXT,
                app_name TEXT,
                window_title TEXT,
                url TEXT,
                domain TEXT
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS context (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                start_ts TEXT NOT NULL,
                end_ts TEXT,
                device TEXT NOT NULL,
                category TEXT NOT NULL,
                detail TEXT,
                note TEXT,
                source TEXT
            )
            """)
    }

    deinit { sqlite3_close(db) }

    // MARK: Writing

    /// Inserts a span and returns it with its new `id`.
    public func insert(_ span: ActivitySpan) throws -> ActivitySpan {
        try run("""
            INSERT INTO activity (start_ts, end_ts, device, state, app_bundle_id, app_name, window_title)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, [format(span.start), format(span.end), span.device, span.state.rawValue,
                  span.bundleId, span.appName, span.windowTitle])
        var inserted = span
        inserted.id = sqlite3_last_insert_rowid(db)
        return inserted
    }

    public func updateEnd(id: Int64, to end: Date) throws {
        try run("UPDATE activity SET end_ts = ? WHERE id = ?", [format(end), id])
    }

    public func delete(id: Int64) throws {
        try run("DELETE FROM activity WHERE id = ?", [id])
    }

    // MARK: Reading

    /// Every span, oldest first.
    public func spans() throws -> [ActivitySpan] {
        try query("""
            SELECT id, start_ts, end_ts, device, state, app_bundle_id, app_name, window_title
            FROM activity ORDER BY id
            """, [], map: { row in
            ActivitySpan(id: Int64(row[0] ?? "") ?? 0, start: parse(row[1]), end: parse(row[2]), device: row[3] ?? "",
                         state: ActivityState(rawValue: row[4] ?? "") ?? .active,
                         bundleId: row[5], appName: row[6], windowTitle: row[7])
        })
    }

    /// The `activity` table as CSV for spans that overlap `from..<to`, header first.
    /// Timestamps are compared as instants, so offsets from different time zones sort correctly.
    public func exportActivityCSV(from: Date, to: Date) throws -> String {
        let columns = ["id", "start_ts", "end_ts", "device", "state", "app_bundle_id", "app_name", "window_title", "url", "domain"]
        let rows = try query("""
            SELECT \(columns.joined(separator: ", ")) FROM activity
            WHERE CAST(strftime('%s', end_ts) AS INTEGER) >= ? AND CAST(strftime('%s', start_ts) AS INTEGER) < ?
            ORDER BY CAST(strftime('%s', start_ts) AS INTEGER), id
            """, [Int64(from.timeIntervalSince1970), Int64(to.timeIntervalSince1970)], map: { $0 })
        return CSV.record(columns) + rows.map(CSV.record).joined()
    }

    // MARK: Timestamps

    /// ISO 8601 with a numeric offset, whole seconds: `2026-12-10T15:46:03-05:00`.
    func format(_ date: Date) -> String { formatter().string(from: date) }
    func parse(_ text: String?) -> Date { text.flatMap { formatter().date(from: $0) } ?? Date(timeIntervalSince1970: 0) }

    private func formatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        return f
    }

    // MARK: SQLite plumbing

    /// Runs `body` as one transaction: all of its writes land or none do.
    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// A single text value for tests and diagnostics, such as a pragma.
    func scalar(_ sql: String) throws -> String? {
        try query(sql, [], map: { $0[0] }).first ?? nil
    }

    private func bind(_ statement: OpaquePointer?, _ values: [Any?]) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let text as String: sqlite3_bind_text(statement, index, text, -1, transient)
            case let number as Int64: sqlite3_bind_int64(statement, index, number)
            default: sqlite3_bind_null(statement, index)
            }
        }
    }

    func run(_ sql: String, _ values: [Any?] = []) throws {
        _ = try query(sql, values, map: { $0 })
    }

    func query<T>(_ sql: String, _ values: [Any?], map: ([String?]) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError(description: "prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }
        bind(statement, values)
        var result: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                let count = sqlite3_column_count(statement)
                result.append(map((0..<count).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) }
                }))
            } else if code == SQLITE_DONE {
                return result
            } else {
                throw StoreError(description: "step: \(String(cString: sqlite3_errmsg(db)))")
            }
        }
    }
}
