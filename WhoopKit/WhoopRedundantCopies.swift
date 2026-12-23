import Foundation
import OSLog
import SQLite3

/// Reclaims full database copies the app left beside the live database: the
/// rollback taken before a schema upgrade, and a cloud snapshot that outgrew
/// the hosted limit.
///
/// A copy is removed only after every one of its rows was compared with the
/// live database. Rows that are missing or differ are first saved to
/// `backup/superseded/<copy>.sqlite3.gz`, so no stored value disappears. Work
/// is split into rowid ranges and resumes where the previous pass stopped.
enum WhoopRedundantCopies {
    static let directoryName = "superseded"
    /// A fresh rollback stays available while a new schema proves itself.
    static let rollbackRetention: TimeInterval = 7 * 24 * 60 * 60
    private static let step: Int64 = 1 << 16
    private static let maximumSavedBytes: Int64 = 256 << 20
    private static let logger = Logger(subsystem: "whoop", category: "RedundantCopies")

    /// Compares for at most `budget` seconds; returns the copies removed.
    @discardableResult
    static func reclaim(
        databaseURL: URL, now: Date, budget: TimeInterval = 10,
        maximumReplicaBytes: Int64 = WhoopReplicaSyncPolicy.maximumSourceBytes
    ) throws -> [String] {
        let deadline = Date().addingTimeInterval(budget)
        let upload = WhoopReplicaSyncPolicy.snapshotURL(databaseURL: databaseURL)
        var removed: [String] = []
        var failure: Error?
        for copy in candidates(databaseURL: databaseURL, now: now, maximumReplicaBytes: maximumReplicaBytes) {
            do {
                let unfinished = copy == upload && wasNeverCommitted(copy)
                guard try unfinished || compare(copy: copy, databaseURL: databaseURL, deadline: deadline)
                else { break }
                // The marker goes first so an interrupted removal is never resumed as an upload.
                try? FileManager.default.removeItem(at: copy.appendingPathExtension("checkpoint"))
                try WhoopReplicaSnapshotter.removeArtifacts(at: copy)
                removed.append(copy.lastPathComponent)
                logger.info("Removed redundant copy \(copy.lastPathComponent, privacy: .public)")
            } catch {
                // One unreadable copy must not keep the others.
                failure = error
            }
        }
        if let failure { throw failure }
        return removed
    }

    /// A snapshot killed part-way leaves its rollback journal behind. SQLite
    /// itself would roll such a file back to empty, so it holds no data.
    private static func wasNeverCommitted(_ copy: URL) -> Bool {
        size(URL(fileURLWithPath: copy.path + "-journal")) > 0
            && !FileManager.default.fileExists(atPath: copy.appendingPathExtension("checkpoint").path)
    }

    static func savedFiles(backupDirectory: URL) -> [String: Int64] {
        let directory = backupDirectory.appendingPathComponent(directoryName)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Dictionary(
            uniqueKeysWithValues: names.filter { !$0.hasPrefix(".") && $0.hasSuffix(".gz") }
                .map { ($0, size(directory.appendingPathComponent($0))) })
    }

    static func candidates(databaseURL: URL, now: Date, maximumReplicaBytes: Int64) -> [URL] {
        let manager = FileManager.default
        let root = databaseURL.deletingLastPathComponent()
        let rollbacks = root.appendingPathComponent("migration-backups")
        var result = ((try? manager.contentsOfDirectory(at: rollbacks, includingPropertiesForKeys: nil)) ?? [])
            .filter { url in
                let name = url.lastPathComponent
                guard name.hasPrefix("sleep-v"), name.contains("-before-v"), name.hasSuffix(".sqlite3"),
                    let modified = try? manager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
                else { return false }
                return now.timeIntervalSince(modified) >= rollbackRetention
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let upload = WhoopReplicaSyncPolicy.snapshotURL(databaseURL: databaseURL)
        if manager.fileExists(atPath: upload.path), size(databaseURL) > maximumReplicaBytes {
            result.append(upload)
        }
        return result
    }

    // MARK: Comparison

    /// True once every row of `copy` is known to be live or saved.
    private static func compare(copy: URL, databaseURL: URL, deadline: Date) throws -> Bool {
        let manager = FileManager.default
        // The copy is read as immutable, which would ignore rows still in a WAL.
        guard size(URL(fileURLWithPath: copy.path + "-wal")) == 0 else {
            throw WhoopDailyExport.Failure.sqlite("copy has unmerged writes")
        }
        let directory = databaseURL.deletingLastPathComponent()
            .appendingPathComponent(WhoopChunkBackup.directoryName)
            .appendingPathComponent(directoryName)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let identity = try fingerprint(copy)
        let name = copy.deletingPathExtension().lastPathComponent + "-" + identity
        let working = directory.appendingPathComponent(".\(name).sqlite3")
        let saved = directory.appendingPathComponent("\(name).sqlite3.gz")

        if !manager.fileExists(atPath: saved.path) {
            let database = try open(working)
            var closed = false
            defer { if !closed { sqlite3_close(database) } }
            try attach(copy, as: "old", options: "immutable=1", to: database)
            try attach(databaseURL, as: "live", options: "mode=ro", to: database)
            try run(
                database, "CREATE TABLE IF NOT EXISTS progress(tbl TEXT PRIMARY KEY, next INTEGER, done INTEGER)")
            let schemaVersion = try integer(database, "PRAGMA old.user_version") ?? 0
            try run(
                database,
                """
                CREATE TABLE IF NOT EXISTS copy_schema AS
                SELECT type, name, tbl_name, sql, \(schemaVersion) AS user_version
                FROM old.sqlite_master
                """)
            for table in try names(database, "SELECT name FROM old.sqlite_master WHERE type='table' ORDER BY name")
            where !table.hasPrefix("sqlite_") && table != WhoopChunkBackup.trackingTable {
                guard try save(table: table, database: database, deadline: deadline) else { return false }
            }
            guard sqlite3_close(database) == SQLITE_OK else { throw WhoopDailyExport.Failure.sqlite("close") }
            closed = true
            // Compression holds the file in memory; keep the copy rather than risk a termination loop.
            guard size(working) <= maximumSavedBytes else {
                throw WhoopDailyExport.Failure.sqlite("too many unmatched rows")
            }
            _ = try WhoopGzip.compressFile(at: working, to: saved)
        }
        try WhoopReplicaSnapshotter.removeArtifacts(at: working)
        return try fingerprint(copy) == identity
    }

    /// Saves each range's unmatched rows and its progress in one transaction.
    private static func save(table: String, database: OpaquePointer, deadline: Date) throws -> Bool {
        let quoted = quote(table)
        let literal = table.replacingOccurrences(of: "'", with: "''")
        let done = "SELECT done FROM progress WHERE tbl='\(literal)'"
        if try integer(database, done) == 1 { return true }
        let columns = try names(database, "SELECT name FROM pragma_table_info('\(literal)', 'old')")
        let liveColumns = Set(try names(database, "SELECT name FROM pragma_table_info('\(literal)', 'live')"))
        let comparable = !columns.isEmpty && liveColumns.isSuperset(of: columns)
        let definition =
            try names(database, "SELECT sql FROM old.sqlite_master WHERE type='table' AND name='\(literal)'").first
            ?? ""
        let finish = "INSERT OR REPLACE INTO progress VALUES ('\(literal)', NULL, 1)"

        if definition.uppercased().contains("WITHOUT ROWID") {
            let list = columns.map(quote).joined(separator: ", ")
            let except = comparable ? " EXCEPT SELECT \(list) FROM live.\(quoted)" : ""
            try transaction(
                database,
                [
                    "CREATE TABLE IF NOT EXISTS main.\(quoted) AS SELECT \(list) FROM old.\(quoted) WHERE 0",
                    "INSERT INTO main.\(quoted) SELECT \(list) FROM old.\(quoted)\(except)", finish,
                ])
            return true
        }

        let match = columns.map { "l.\(quote($0)) IS o.\(quote($0))" }.joined(separator: " AND ")
        let unmatched =
            comparable ? " AND NOT EXISTS (SELECT 1 FROM live.\(quoted) l WHERE l.rowid = o.rowid AND \(match))" : ""
        try run(
            database,
            "CREATE TABLE IF NOT EXISTS main.\(quoted) AS SELECT rowid AS _rowid, * FROM old.\(quoted) WHERE 0")
        guard let last = try integer(database, "SELECT MAX(rowid) FROM old.\(quoted)"),
            let first = try integer(database, "SELECT MIN(rowid) FROM old.\(quoted)")
        else {
            try run(database, finish)
            return true
        }
        var next = try integer(database, "SELECT next FROM progress WHERE tbl='\(literal)'") ?? first
        while next <= last {
            guard Date() < deadline else { return false }
            let end = next + step
            try transaction(
                database,
                [
                    """
                    INSERT INTO main.\(quoted) SELECT o.rowid, o.* FROM old.\(quoted) o
                    WHERE o.rowid >= \(next) AND o.rowid < \(end)\(unmatched)
                    """,
                    "INSERT OR REPLACE INTO progress VALUES ('\(literal)', \(end), 0)",
                ])
            next = end
        }
        try run(database, finish)
        return true
    }

    // MARK: Files and SQLite

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    /// A copy replaced between passes gets a new name and starts over.
    private static func fingerprint(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let modified = attributes[.modificationDate] as? Date, let bytes = attributes[.size] as? NSNumber
        else { throw WhoopDailyExport.Failure.sqlite("copy attributes") }
        return "\(Int64(modified.timeIntervalSince1970))-\(bytes.int64Value)"
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw WhoopDailyExport.Failure.sqlite("open superseded rows")
        }
        sqlite3_busy_timeout(handle, 2_000)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        return handle
    }

    private static func attach(_ url: URL, as name: String, options: String, to database: OpaquePointer) throws {
        let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        try run(
            database, "ATTACH DATABASE 'file:\(path.replacingOccurrences(of: "'", with: "''"))?\(options)' AS \(name)")
    }

    private static func transaction(_ database: OpaquePointer, _ statements: [String]) throws {
        try run(database, "BEGIN")
        do {
            for statement in statements { try run(database, statement) }
            try run(database, "COMMIT")
        } catch {
            _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private static func run(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw WhoopDailyExport.Failure.sqlite(String(cString: sqlite3_errmsg(database)))
        }
    }

    private static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func names(_ database: OpaquePointer, _ sql: String) throws -> [String] {
        var values: [String] = []
        try each(database, sql) { row in
            if let text = sqlite3_column_text(row, 0) { values.append(String(cString: text)) }
        }
        return values
    }

    private static func integer(_ database: OpaquePointer, _ sql: String) throws -> Int64? {
        var value: Int64?
        try each(database, sql) { row in
            if sqlite3_column_type(row, 0) != SQLITE_NULL { value = sqlite3_column_int64(row, 0) }
        }
        return value
    }

    private static func each(_ database: OpaquePointer, _ sql: String, _ body: (OpaquePointer) -> Void) throws {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw WhoopDailyExport.Failure.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(prepared) }
        while true {
            switch sqlite3_step(prepared) {
            case SQLITE_ROW: body(prepared)
            case SQLITE_DONE: return
            default: throw WhoopDailyExport.Failure.sqlite(String(cString: sqlite3_errmsg(database)))
            }
        }
    }
}
