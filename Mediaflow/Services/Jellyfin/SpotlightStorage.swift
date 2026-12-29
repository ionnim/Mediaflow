#if !os(tvOS)
import Foundation
import SQLite3

/// No credentials or endpoints. A checkpoint is only a way to resume work after
/// the live session, permissions, server revision and Spotlight state agree.
nonisolated struct SpotlightCheckpoint: Codable, Sendable {
    let scope: [UUID]
    let revisions: [UUID: String]
    var reconciled: Date
    var checked: Date
    var stats: SpotlightLibrary.Statistics
    var token: Data?
    var pending: Int
    var retryAfter: Date?
    var totals: [UUID: Int]?
    var grouped: [UUID: Bool]?
    // Sources whose text was published before a fresh people directory was available.
    var missingDirectories: [UUID]?
    var unavailable: [String: Date]?
    var failures = 0
    var format = currentFormat
    static var currentFormat: String {
        "3.\(Locale.current.identifier).\(Bundle.main.preferredLocalizations.first ?? "")"
    }
}

/// Confined to SpotlightSnapshots. The system can evict this entire cache. No
/// SQLite handles are shared with the UI or with the background session delegate.
nonisolated final class SpotlightStorage {
    private let db: OpaquePointer
    private enum Failure: LocalizedError {
        case cache

        var errorDescription: String? { String(localized: "error.unexpected") }
    }
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ directory: URL) throws {
        let manager = FileManager.default
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.complete
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETE
        #endif
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        #if os(iOS)
        try manager.setAttributes(attributes, ofItemAtPath: directory.path)
        #endif
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(directory.appendingPathComponent("spotlight.sqlite").path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw Failure.cache
        }
        db = handle
        try execute("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS images (k TEXT PRIMARY KEY, bytes BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS confirmed (k TEXT PRIMARY KEY, version TEXT, expires REAL NOT NULL, original INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS queue (k TEXT NOT NULL UNIQUE, entry BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS pages (grant TEXT NOT NULL, start INTEGER NOT NULL, payload BLOB NOT NULL,
            PRIMARY KEY(grant, start)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS state (id INTEGER PRIMARY KEY, value BLOB NOT NULL);
        """)
    }

    deinit { sqlite3_close_v2(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.cache }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw Failure.cache }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    private func update(_ query: OpaquePointer, key: String? = nil, data: Data? = nil) throws {
        sqlite3_reset(query)
        if let key, sqlite3_bind_text(query, 1, key, -1, copy) != SQLITE_OK { throw Failure.cache }
        if let data {
            let code = data.withUnsafeBytes {
                sqlite3_bind_blob(query, key == nil ? 1 : 2, $0.baseAddress, Int32($0.count), copy)
            }
            guard code == SQLITE_OK else { throw Failure.cache }
        }
        guard sqlite3_step(query) == SQLITE_DONE else { throw Failure.cache }
    }

    private func bytes(_ query: OpaquePointer) throws -> Data {
        guard let address = sqlite3_column_blob(query, 0) else { throw Failure.cache }
        return Data(bytes: address, count: Int(sqlite3_column_bytes(query, 0)))
    }

    func image(_ key: String) throws -> Data? {
        try statement("SELECT bytes FROM images WHERE k=?") { query in
            guard sqlite3_bind_text(query, 1, key, -1, copy) == SQLITE_OK,
                  sqlite3_step(query) == SQLITE_ROW else { return nil }
            return try bytes(query)
        }
    }

    func staged(_ grant: UUID, offset: Int) throws -> SpotlightServer.Page? {
        try statement("SELECT payload FROM pages WHERE grant=? AND start=?") { query in
            guard sqlite3_bind_text(query, 1, grant.uuidString, -1, copy) == SQLITE_OK,
                  sqlite3_bind_int64(query, 2, Int64(offset)) == SQLITE_OK,
                  sqlite3_step(query) == SQLITE_ROW else { return nil }
            return try JSONDecoder().decode(SpotlightServer.Page.self, from: bytes(query))
        }
    }

    func stage(_ page: SpotlightServer.Page, grant: UUID) throws {
        try statement("INSERT OR REPLACE INTO pages(grant,start,payload) VALUES(?,?,?)") { query in
            let data = try JSONEncoder().encode(page)
            guard sqlite3_bind_text(query, 1, grant.uuidString, -1, copy) == SQLITE_OK,
                  sqlite3_bind_int64(query, 2, Int64(page.offset)) == SQLITE_OK,
                  data.withUnsafeBytes({ sqlite3_bind_blob(query, 3, $0.baseAddress, Int32($0.count), copy) }) == SQLITE_OK,
                  sqlite3_step(query) == SQLITE_DONE else { throw Failure.cache }
        }
    }

    func dropPages(_ grant: UUID) throws {
        try statement("DELETE FROM pages WHERE grant=?") { try update($0, key: grant.uuidString) }
    }

    func state() throws -> SpotlightCheckpoint? {
        try statement("SELECT value FROM state WHERE id=1") { query in
            guard sqlite3_step(query) == SQLITE_ROW else { return nil }
            return try JSONDecoder().decode(SpotlightCheckpoint.self, from: bytes(query))
        }
    }

    func pending() throws -> [SpotlightCatalog.Entry] {
        try statement("SELECT entry FROM queue ORDER BY rowid") { query in
            let decoder = JSONDecoder()
            var entries = [SpotlightCatalog.Entry]()
            while sqlite3_step(query) == SQLITE_ROW {
                try Task.checkCancellation()
                entries.append(try decoder.decode(SpotlightCatalog.Entry.self, from: bytes(query)))
            }
            return entries
        }
    }

    func invalidate() throws {
        try transaction { try execute("DELETE FROM state; DELETE FROM queue; DELETE FROM confirmed;") }
    }

    private func save(_ value: SpotlightCheckpoint) throws {
        try statement("INSERT OR REPLACE INTO state(id,value) VALUES(1,?)") {
            try update($0, data: JSONEncoder().encode(value))
        }
    }

    // Keep only identifiers, version strings and renewal dates. The marker on the
    // named system index must match before this table can be used to calculate a delta.
    func confirmed(firstOnly: Bool = false) throws -> [String: SpotlightCatalog.Record] {
        let sql = "SELECT k,version,expires,original FROM confirmed"
        return try statement(firstOnly ? sql + " LIMIT 1" : sql) { query in
            var records = [String: SpotlightCatalog.Record]()
            while true {
                try Task.checkCancellation()
                let result = sqlite3_step(query)
                if result == SQLITE_DONE { return records }
                guard result == SQLITE_ROW, let id = sqlite3_column_text(query, 0) else { throw Failure.cache }
                records[String(cString: id)] = .init(
                    version: sqlite3_column_text(query, 1).map { String(cString: $0) },
                    expiration: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(query, 2)),
                    hasOriginal: sqlite3_column_int(query, 3) != 0
                )
            }
        }
    }

    private func replaceVersions(_ records: [String: SpotlightCatalog.Record]) throws {
        try statement("INSERT INTO confirmed(k,version,expires,original) VALUES(?,?,?,?)") { query in
            for (id, record) in records {
                try Task.checkCancellation()
                sqlite3_reset(query)
                guard sqlite3_bind_text(query, 1, id, -1, copy) == SQLITE_OK,
                      sqlite3_bind_text(query, 2, record.version, -1, copy) == SQLITE_OK,
                      sqlite3_bind_double(query, 3, record.expiration.timeIntervalSinceReferenceDate) == SQLITE_OK,
                      sqlite3_bind_int(query, 4, record.hasOriginal ? 1 : 0) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE else { throw Failure.cache }
            }
        }
    }

    func begin(_ value: SpotlightCheckpoint, queue: [SpotlightCatalog.Entry],
               records: [String: SpotlightCatalog.Record]) throws {
        try transaction {
            try execute("DELETE FROM queue; DELETE FROM confirmed;")
            if value.token != nil { try replaceVersions(records) }
            let encoder = JSONEncoder()
            try statement("INSERT INTO queue(k,entry) VALUES(?,?)") { query in
                for entry in queue {
                    try Task.checkCancellation()
                    guard let key = entry.artworkKey else { throw Failure.cache }
                    try update(query, key: key, data: encoder.encode(entry))
                }
            }
            try save(value)
        }
    }

    /// The accepted JPEG, queue removal and counters commit together.
    func commit(_ value: SpotlightCheckpoint?, images: [SpotlightCatalog.Entry]) throws {
        try transaction {
            try statement("INSERT OR REPLACE INTO images(k,bytes) VALUES(?,?)") { insert in
                try statement("DELETE FROM queue WHERE k=?") { remove in
                    for entry in images {
                        guard let key = entry.artworkKey, let bytes = entry.thumbnail else { continue }
                        if !entry.localThumbnail { try update(insert, key: key, data: bytes) }
                        if value != nil { try update(remove, key: key) }
                    }
                }
            }
            if let value {
                if value.token != nil && !images.isEmpty {
                    try statement("UPDATE confirmed SET version=? WHERE k=?") { query in
                        for entry in images {
                            sqlite3_reset(query)
                            guard sqlite3_bind_text(query, 1, entry.version, -1, copy) == SQLITE_OK,
                                  sqlite3_bind_text(query, 2, entry.route.identifier, -1, copy) == SQLITE_OK,
                                  sqlite3_step(query) == SQLITE_DONE else { throw Failure.cache }
                        }
                    }
                }
                try save(value)
            }
        }
    }

    func prune(_ keys: Set<String>) throws {
        var obsolete = [String]()
        try statement("SELECT k FROM images") { query in
            while sqlite3_step(query) == SQLITE_ROW {
                try Task.checkCancellation()
                let key = String(cString: sqlite3_column_text(query, 0))
                if !keys.contains(key) { obsolete.append(key) }
            }
        }
        guard !obsolete.isEmpty else { return }
        try transaction {
            try statement("DELETE FROM images WHERE k=?") { query in
                for key in obsolete { try update(query, key: key) }
            }
        }
    }
}
#endif
