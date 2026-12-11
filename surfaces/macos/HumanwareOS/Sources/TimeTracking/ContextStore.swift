import Foundation

/// The `context` table. Rows are written by `TagLog`, which owns the rules; the store
/// only reads and writes them. `end_ts` is NULL while a tag runs.
extension ActivityStore {
    private static let contextColumns = "id, start_ts, end_ts, device, category, detail, note, source"

    func insert(_ tag: ContextTag) throws -> ContextTag {
        try run("""
            INSERT INTO context (start_ts, end_ts, device, category, detail, note, source)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, [format(tag.start), tag.end.map(format), tag.device, tag.category, tag.detail, tag.note, tag.source])
        var inserted = tag
        inserted.id = try query("SELECT last_insert_rowid()", [], map: { Int64($0[0] ?? "") ?? 0 }).first ?? 0
        return inserted
    }

    func updateContextEnd(id: Int64, to end: Date) throws {
        try run("UPDATE context SET end_ts = ? WHERE id = ?", [format(end), id])
    }

    func runningContext(device: String) throws -> ContextTag? {
        try query("SELECT \(Self.contextColumns) FROM context WHERE end_ts IS NULL AND device = ? ORDER BY id DESC LIMIT 1",
                  [device], map: contextTag).first
    }

    /// Every tag, oldest first.
    public func tags() throws -> [ContextTag] {
        try query("SELECT \(Self.contextColumns) FROM context ORDER BY id", [], map: contextTag)
    }

    /// The most recently started distinct category/detail pairs, newest first.
    func recentTags(limit: Int) throws -> [TagChoice] {
        try query("""
            SELECT category, detail FROM context GROUP BY category, detail
            ORDER BY MAX(CAST(strftime('%s', start_ts) AS INTEGER)) DESC, MAX(id) DESC LIMIT ?
            """, [Int64(limit)], map: { TagChoice(category: $0[0] ?? "", detail: $0[1]) })
    }

    /// The `context` table as CSV for tags that overlap `from..<to`, header first; a running
    /// tag overlaps everything after its start. Same conventions as the activity export.
    public func exportContextCSV(from: Date, to: Date) throws -> String {
        let columns = ["id", "start_ts", "end_ts", "device", "category", "detail", "note", "source"]
        let rows = try query("""
            SELECT \(columns.joined(separator: ", ")) FROM context
            WHERE (end_ts IS NULL OR CAST(strftime('%s', end_ts) AS INTEGER) >= ?) AND CAST(strftime('%s', start_ts) AS INTEGER) < ?
            ORDER BY CAST(strftime('%s', start_ts) AS INTEGER), id
            """, [Int64(from.timeIntervalSince1970), Int64(to.timeIntervalSince1970)], map: { $0 })
        return CSV.record(columns) + rows.map(CSV.record).joined()
    }

    private func contextTag(_ row: [String?]) -> ContextTag {
        ContextTag(id: Int64(row[0] ?? "") ?? 0, start: parse(row[1]), end: row[2].map { parse($0) },
                   device: row[3] ?? "", category: row[4] ?? "", detail: row[5], note: row[6], source: row[7] ?? "")
    }
}
