import SQLite3
import XCTest

@testable import Whoop

final class WhoopRedundantCopiesTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")
    private var live: URL { directory.appendingPathComponent("sleep.sqlite3") }
    private var rollback: URL {
        directory.appendingPathComponent("migration-backups/sleep-v11-before-v12.sqlite3")
    }
    private var upload: URL { directory.appendingPathComponent("replica/upload.sqlite3") }
    /// The app always holds the live WAL database open during a pass.
    private var writer: OpaquePointer?
    private let later = Date().addingTimeInterval(30 * 24 * 60 * 60)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for name in ["migration-backups", "replica"] {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let rows = """
            CREATE TABLE packet(id TEXT PRIMARY KEY, payload BLOB);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 70000)
                INSERT INTO packet SELECT 'p' || i, randomblob(4) FROM n;
            CREATE TABLE note(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO note VALUES ('same', 'a'), ('edited', 'before'), ('gone', NULL);
            CREATE TABLE revision(day INTEGER PRIMARY KEY, count INTEGER) WITHOUT ROWID;
            INSERT INTO revision VALUES (1, 10), (2, 20);
            """
        try exec(rollback, rows)
        try FileManager.default.copyItem(at: rollback, to: live)
        try exec(
            live,
            """
            PRAGMA journal_mode=WAL;
            UPDATE note SET value='after' WHERE key='edited'; DELETE FROM note WHERE key='gone';
            UPDATE revision SET count=21 WHERE day=2; INSERT INTO packet VALUES ('new', x'01');
            """)
        XCTAssertEqual(sqlite3_open(live.path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "SELECT count(*) FROM note", nil, nil, nil), SQLITE_OK)
    }

    override func tearDownWithError() throws {
        sqlite3_close(writer)
        try FileManager.default.removeItem(at: directory)
    }

    func testEveryUnmatchedRowIsSavedBeforeTheCopyIsRemoved() throws {
        XCTAssertEqual(
            try WhoopRedundantCopies.reclaim(databaseURL: live, now: later), ["sleep-v11-before-v12.sqlite3"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollback.path))

        let saved = WhoopRedundantCopies.savedFiles(backupDirectory: directory.appendingPathComponent("backup"))
        let name = try XCTUnwrap(saved.keys.first)
        XCTAssertEqual(saved.count, 1)
        let rows = directory.appendingPathComponent("rows.sqlite3")
        try WhoopGzip.decode(
            Data(contentsOf: directory.appendingPathComponent("backup/superseded/\(name)"))
        ).write(to: rows)
        XCTAssertEqual(
            try text(rows, "SELECT group_concat(key || '=' || ifnull(value, 'null')) FROM note"),
            "edited=before,gone=null")
        XCTAssertEqual(try text(rows, "SELECT group_concat(day || '=' || count) FROM revision"), "2=20")
        XCTAssertEqual(try text(rows, "SELECT count(*) FROM packet"), "0")
        XCTAssertEqual(
            try text(rows, "SELECT count(*) FROM copy_schema WHERE type='table' AND sql LIKE 'CREATE TABLE%'"), "3")
        XCTAssertEqual(try text(live, "SELECT count(*) FROM packet"), "70001")
    }

    func testAnInterruptedComparisonKeepsTheCopyAndResumes() throws {
        XCTAssertEqual(try WhoopRedundantCopies.reclaim(databaseURL: live, now: later, budget: 0), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollback.path))
        XCTAssertEqual(try WhoopRedundantCopies.reclaim(databaseURL: live, now: later).count, 1)
    }

    func testAnUnreadableCopyIsNeverRemoved() throws {
        let handle = try FileHandle(forWritingTo: rollback)
        try handle.seek(toOffset: 8_192)
        try handle.write(contentsOf: Data(repeating: 0xAA, count: 400_000))
        try handle.close()
        XCTAssertThrowsError(try WhoopRedundantCopies.reclaim(databaseURL: live, now: later))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollback.path))
    }

    func testAnUnreadableRollbackDoesNotBlockTheUpload() throws {
        try FileManager.default.copyItem(at: rollback, to: upload)
        try Data(repeating: 0xAA, count: 4_096).write(to: rollback)
        XCTAssertThrowsError(
            try WhoopRedundantCopies.reclaim(databaseURL: live, now: later, maximumReplicaBytes: 1_000))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollback.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.path))
    }

    /// Stops a real snapshot part-way, as a killed app would.
    func testAnUploadThatNeverCommittedIsRemoved() throws {
        try FileManager.default.removeItem(at: rollback)
        var handle: OpaquePointer?
        let building = directory.appendingPathComponent("building.sqlite3")
        XCTAssertEqual(sqlite3_open(building.path, &handle), SQLITE_OK)
        let destination = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(destination, "PRAGMA cache_size=10", nil, nil, nil), SQLITE_OK)
        let backup = try XCTUnwrap(sqlite3_backup_init(destination, "main", writer, "main"))
        XCTAssertEqual(sqlite3_backup_step(backup, 200), SQLITE_OK)
        for suffix in ["", "-journal"] {
            try FileManager.default.copyItem(atPath: building.path + suffix, toPath: upload.path + suffix)
        }
        sqlite3_backup_finish(backup)
        sqlite3_close(destination)

        // Proof that nothing was stored: SQLite itself recovers it to empty.
        let recovered = directory.appendingPathComponent("recovered.sqlite3")
        for suffix in ["", "-journal"] {
            try FileManager.default.copyItem(atPath: upload.path + suffix, toPath: recovered.path + suffix)
        }
        XCTAssertEqual(try text(recovered, "SELECT count(*) FROM sqlite_master"), "0")
        XCTAssertEqual(
            try WhoopRedundantCopies.reclaim(databaseURL: live, now: later, maximumReplicaBytes: 1_000),
            ["upload.sqlite3"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.path + "-journal"))
    }

    func testRecentRollbacksAndUsableUploadsAreKept() throws {
        try FileManager.default.copyItem(at: rollback, to: upload)
        XCTAssertEqual(try WhoopRedundantCopies.reclaim(databaseURL: live, now: Date()), [])
        XCTAssertEqual(
            try WhoopRedundantCopies.reclaim(databaseURL: live, now: Date(), maximumReplicaBytes: 1_000),
            ["upload.sqlite3"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: rollback.path))
    }

    private func exec(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let database = try XCTUnwrap(handle)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }

    private func text(_ url: URL, _ sql: String) throws -> String? {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let database = try XCTUnwrap(handle)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }
}
