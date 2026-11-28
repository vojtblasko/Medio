import Foundation
import SQLite3

/// Indexed, bounded storage for per-file analysis. The cache never grows with a
/// server catalogue; SQLite keeps the rest on disk, rather than in preferences.
final class MediaAnalysisStorage: @unchecked Sendable {
    static let shared = MediaAnalysisStorage()
    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Medio/media-analysis.sqlite3")
    }
    let databaseURL: URL
    private let lock = NSRecursiveLock()
    private var database: OpaquePointer?
    private let cache = NSCache<NSString, NSData>()
    init(databaseURL: URL = MediaAnalysisStorage.defaultURL) {
        self.databaseURL = databaseURL
        cache.countLimit = 128
        cache.totalCostLimit = 2 * 1_024 * 1_024
    }
    deinit { if let database { sqlite3_close(database) } }

    func data(forKey key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if let saved = cache.object(forKey: key as NSString) { return saved as Data }
        let database = try open()
        let statement = try prepare("SELECT value FROM records WHERE key = ?", database: database)
        defer { sqlite3_finalize(statement) }
        bind(key, statement: statement, index: 1)
        let status = sqlite3_step(statement)
        guard status == SQLITE_ROW else {
            if status != SQLITE_DONE { throw failure(database) }
            return nil
        }
        let data = bytes(statement, column: 0)
        cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }
    func set(_ value: Data, forKey key: String) throws {
        lock.lock(); defer { lock.unlock() }
        let database = try open()
        try write(value, key: key, database: database)
        cache.setObject(value as NSData, forKey: key as NSString, cost: value.count)
    }
    /// Streams matching keys through an indexed range in one transaction. It
    /// never materializes all descendants of a large moved folder in Swift.
    func transfer(prefix: String, from old: String, to new: String, copying: Bool,
                  transform: (Data, String) throws -> Data = { value, _ in value }) throws {
        guard old != new else { return }
        guard !new.hasPrefix(old + "/") else { throw CategorizationError.invalid("Cannot move analysis into its own folder.") }
        lock.lock(); defer { lock.unlock() }
        let database = try open()
        let exact = prefix + old, lower = exact + "/", upper = exact + "0"
        try execute("BEGIN IMMEDIATE", database: database)
        do {
            let statement = try prepare("SELECT key, value FROM records WHERE key = ? OR (key >= ? AND key < ?) ORDER BY key", database: database)
            do {
                defer { sqlite3_finalize(statement) }
                bind(exact, statement: statement, index: 1); bind(lower, statement: statement, index: 2); bind(upper, statement: statement, index: 3)
                var status = sqlite3_step(statement)
                while status == SQLITE_ROW {
                    guard let raw = sqlite3_column_text(statement, 0) else { throw failure(database) }
                    let key = String(cString: raw)
                    let target = prefix + new + key.dropFirst(exact.count)
                    try write(transform(bytes(statement, column: 1), target), key: target, database: database)
                    status = sqlite3_step(statement)
                }
                guard status == SQLITE_DONE else { throw failure(database) }
            }
            if !copying {
                let statement = try prepare("DELETE FROM records WHERE key = ? OR (key >= ? AND key < ?)", database: database)
                defer { sqlite3_finalize(statement) }
                bind(exact, statement: statement, index: 1); bind(lower, statement: statement, index: 2); bind(upper, statement: statement, index: 3)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(database) }
            }
            try execute("COMMIT", database: database)
            cache.removeAllObjects()
        } catch {
            try? execute("ROLLBACK", database: database)
            cache.removeAllObjects()
            throw error
        }
    }
    private func open() throws -> OpaquePointer {
        if let database { return database }
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opened: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let opened else {
            let error = failure(opened)
            if let opened { sqlite3_close(opened) }
            throw error
        }
        do {
            sqlite3_busy_timeout(opened, 2_000)
            try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-2048; PRAGMA mmap_size=0; CREATE TABLE IF NOT EXISTS records (key TEXT PRIMARY KEY NOT NULL, value BLOB NOT NULL) WITHOUT ROWID;", database: opened)
            database = opened
            return opened
        } catch { sqlite3_close(opened); throw error }
    }
    private func write(_ data: Data, key: String, database: OpaquePointer) throws {
        let statement = try prepare("INSERT INTO records(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", database: database)
        defer { sqlite3_finalize(statement) }
        bind(key, statement: statement, index: 1)
        if data.isEmpty { sqlite3_bind_zeroblob(statement, 2, 0) }
        else { _ = data.withUnsafeBytes { buffer in sqlite3_bind_blob(statement, 2, buffer.baseAddress, Int32(buffer.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) } }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(database) }
    }
    private func bytes(_ statement: OpaquePointer, column: Int32) -> Data {
        let length = Int(sqlite3_column_bytes(statement, column))
        guard length > 0, let pointer = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: pointer, count: length)
    }
    private func bind(_ value: String, statement: OpaquePointer, index: Int32) {
        _ = sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    private func prepare(_ sql: String, database: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure(database) }
        return statement
    }
    private func execute(_ sql: String, database: OpaquePointer) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure(database) }
    }
    private func failure(_ database: OpaquePointer?) -> NSError {
        let description = database.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open media analysis storage."
        return NSError(domain: "MediaAnalysisStorage", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
