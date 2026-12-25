import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Хранилище истории (§4): actor поверх sqlite3, FULLMUTEX, WAL.
/// Вставка — только upsert, иначе повтор того же текста роняет на UNIQUE.
public actor ClipStore {

    enum StoreError: Error {
        case sqlite(Int32, String)
        case incompatibleSchema, staleSnapshot, missingRow
    }

    private var db: OpaquePointer?

    init(path: String) throws {
        let handle = try Self.openRaw(path)
        do {
            try Self.transaction(handle) { try Self.migrate(handle) }
        } catch {
            sqlite3_close(handle)
            throw error
        }
        db = handle
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        // -wal/-shm несут свежие записи до чекпойнта и создаются SQLite
        // с umask: закрываем права на уже существующие (новые накрывает
        // umask(0o077) в main.swift) — ревью публикации 2026-08-16
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: path + suffix)
        }
    }

    /// Стандартное расположение (§2): ~/Library/Application Support/ClipMouse/
    /// каталог 0700, файл 0600, флаг NSURLIsExcludedFromBackupKey.
    public static func defaultDatabasePath() -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("ClipMouse/clipmouse.sqlite").path
    }

    public static func openDefault() throws -> ClipStore {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: defaultDatabasePath()).deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? (dir as NSURL).setResourceValue(true, forKey: .isExcludedFromBackupKey)
        return try ClipStore(path: defaultDatabasePath())
    }

    /// Явное закрытие соединения на выходе приложения.
    public func close() {
        if db != nil {
            sqlite3_close_v2(db)
            db = nil
        }
    }

    // MARK: - Статические SQL-примитивы (используются и из init)

    static func openRaw(_ path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
            let code = sqlite3_errcode(handle)
            sqlite3_close(handle)
            throw StoreError.sqlite(code, msg)
        }
        do {
            try exec(handle, "PRAGMA busy_timeout=2000; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
            return handle
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    static func transaction(_ db: OpaquePointer?, _ body: () throws -> Void) throws {
        try exec(db, "BEGIN IMMEDIATE")
        do {
            try body()
            try exec(db, "COMMIT")
        } catch {
            try? exec(db, "ROLLBACK")
            throw error
        }
    }

    private static func migrate(_ db: OpaquePointer?) throws {
        let v = try userVersion(db)
        guard v <= 4 else { throw StoreError.incompatibleSchema }
        if v < 1 {
            try exec(db, """
            CREATE TABLE clips (
              id            INTEGER PRIMARY KEY AUTOINCREMENT,
              hash          TEXT    NOT NULL UNIQUE,
              kind          TEXT    NOT NULL,
              preview       TEXT    NOT NULL,
              text          TEXT,
              blob          BLOB,
              source_bundle TEXT,
              created_at    REAL    NOT NULL,
              last_used_at  REAL    NOT NULL,
              pinned        INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX idx_clips_recent ON clips(pinned DESC, last_used_at DESC);
            CREATE TABLE folders  (id INTEGER PRIMARY KEY, title TEXT NOT NULL, position INTEGER NOT NULL);
            CREATE TABLE snippets (id INTEGER PRIMARY KEY, folder_id INTEGER NOT NULL,
                                   title TEXT NOT NULL, content TEXT NOT NULL, position INTEGER NOT NULL);
            """)
            try exec(db, "PRAGMA user_version=1;")
        }
        if v < 2 {
            try healRichPreviews(db)
            try exec(db, "PRAGMA user_version=2;")
        }
        if v < 3 {
            // Временные клипы (секреты §12): NULL — обычный клип,
            // дата — момент автоудаления
            let columns = try prepare(db, "SELECT 1 FROM pragma_table_info('clips') WHERE name='expires_at'")
            defer { sqlite3_finalize(columns) }
            let exists = try next(columns)
            sqlite3_reset(columns)
            if !exists { try exec(db, "ALTER TABLE clips ADD COLUMN expires_at REAL;") }
            try exec(db, "PRAGMA user_version=3;")
        }
        if v < 4 {
            // Сохраняем осиротевшие сниппеты с исходным идентификатором папки.
            try exec(db, """
            INSERT INTO folders(id,title,position)
              SELECT DISTINCT folder_id, 'Recovered ' || folder_id, 2147483647 FROM snippets
              WHERE folder_id NOT IN (SELECT id FROM folders);
            CREATE TABLE snippets_v4 (
              id INTEGER PRIMARY KEY, folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
              title TEXT NOT NULL, content TEXT NOT NULL, position INTEGER NOT NULL);
            INSERT INTO snippets_v4 SELECT id,folder_id,title,content,position FROM snippets;
            DROP TABLE snippets;
            ALTER TABLE snippets_v4 RENAME TO snippets;
            CREATE INDEX idx_snippets_folder ON snippets(folder_id,position);
            PRAGMA user_version=4;
            """)
        }
    }

    /// Ревизия 12: rtf/rtfd-клипы сохраняли в preview байтовый ярлык
    /// («RTF · N bytes»), хотя буфер отдавал и plain text. Заменяем ярлык
    /// нормализованным текстом, чтобы история показывала содержимое.
    private static func healRichPreviews(_ db: OpaquePointer?) throws {
        let stmt = try prepare(db, """
        SELECT id, text FROM clips
        WHERE kind IN ('rtf','rtfd') AND text IS NOT NULL AND text != '';
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [(Int64, String)] = []
        while try Self.next(stmt) {
            guard let t = Self.text(stmt, 1) else { continue }
            rows.append((sqlite3_column_int64(stmt, 0), t))
        }
        for (id, text) in rows {
            let preview = ClipboardIO.normalizedPreview(text)
            let upd = try prepare(db, """
            UPDATE clips SET preview = ?1 WHERE id = ?2 AND preview != ?1;
            """)
            sqlite3_bind_text(upd, 1, preview, Int32(preview.utf8.count), SQLITE_TRANSIENT)
            sqlite3_bind_int64(upd, 2, id)
            defer { sqlite3_finalize(upd) }
            try done(upd)
        }
    }

    private static func userVersion(_ db: OpaquePointer?) throws -> Int {
        let stmt = try prepare(db, "PRAGMA user_version;")
        defer { sqlite3_finalize(stmt) }
        guard try next(stmt) else { throw StoreError.incompatibleSchema }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    static func failure(_ db: OpaquePointer?) -> StoreError {
        .sqlite(sqlite3_extended_errcode(db), String(cString: sqlite3_errmsg(db)))
    }

    static func next(_ stmt: OpaquePointer) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw failure(sqlite3_db_handle(stmt))
        }
    }

    static func done(_ stmt: OpaquePointer, requireChange: Bool = false) throws {
        let db = sqlite3_db_handle(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure(db) }
        if requireChange && sqlite3_changes(db) == 0 { throw StoreError.missingRow }
    }

    static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(stmt, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, column))), as: UTF8.self)
    }

    static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "неизвестная ошибка"
            sqlite3_free(err)
            throw StoreError.sqlite(sqlite3_extended_errcode(db), msg)
        }
    }

    static func prepare(_ db: OpaquePointer?, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.failure(db)
        }
        return stmt
    }

    // MARK: - Изолированные обёртки

    private func exec(_ sql: String) throws {
        try Self.exec(db, sql)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        try Self.prepare(db, sql)
    }

    // MARK: - Биндинги

    private func bind(_ stmt: OpaquePointer, _ idx: Int32, _ text: String?) {
        if let text {
            sqlite3_bind_text(stmt, idx, text, Int32(text.utf8.count), SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindBlob(_ stmt: OpaquePointer, _ idx: Int32, _ data: Data?) {
        if let data, !data.isEmpty {
            data.withUnsafeBytes { buf in
                _ = sqlite3_bind_blob(stmt, idx, buf.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindDate(_ stmt: OpaquePointer, _ idx: Int32, _ date: Date) {
        sqlite3_bind_double(stmt, idx, date.timeIntervalSince1970)
    }

    // MARK: - Операции

    /// Upsert (§4) + enforceRetention после каждой вставки.
    /// Конфликт по hash обновляет и expires_at: повторное копирование
    /// секрета продлевает TTL, обычный клип (NULL) не затрагивается.
    func upsert(_ clip: Clip, limit: Int, expireDays: Int) throws {
        let stmt = try prepare("""
        INSERT INTO clips (hash,kind,preview,text,blob,source_bundle,created_at,last_used_at,expires_at)
        VALUES (?,?,?,?,?,?,?,?,?)
        ON CONFLICT(hash) DO UPDATE SET last_used_at = excluded.last_used_at,
                                        expires_at = excluded.expires_at,
                                        source_bundle = excluded.source_bundle,
                                        kind = excluded.kind, preview = excluded.preview,
                                        text = excluded.text, blob = excluded.blob;
        """)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, clip.hash)
        bind(stmt, 2, clip.kind.rawValue)
        bind(stmt, 3, clip.preview)
        bind(stmt, 4, clip.text)
        bindBlob(stmt, 5, clip.blob)
        bind(stmt, 6, clip.sourceBundle)
        bindDate(stmt, 7, clip.createdAt)
        bindDate(stmt, 8, clip.lastUsedAt)
        if let expiresAt = clip.expiresAt {
            bindDate(stmt, 9, expiresAt)
        } else {
            sqlite3_bind_null(stmt, 9)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.failure(db)
        }
        try enforceRetention(limit: limit, expireDays: expireDays)
    }

    /// Ретеншен по числу и по времени, что раньше (§8.3). pinned не трогает;
    /// исключение — истёкшие временные клипы (expires_at), они удаляются
    /// безусловно: смысл секрета в гарантированном исчезновении.
    public func applyHistorySettings() throws {
        let prefs = Prefs()
        try enforceRetention(limit: prefs.historyLimit, expireDays: prefs.historyExpireDays)
    }

    func enforceRetention(limit: Int, expireDays: Int) throws {
        let stmt = try prepare("""
        DELETE FROM clips WHERE
          (expires_at IS NOT NULL AND expires_at < ?3)
          OR (pinned = 0 AND (
            id NOT IN (SELECT id FROM clips WHERE pinned = 0 ORDER BY last_used_at DESC LIMIT ?1)
            OR last_used_at < ?2
          ));
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(max(limit, 1)))
        sqlite3_bind_double(stmt, 2, Date().addingTimeInterval(-Double(expireDays) * 86_400).timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.failure(db)
        }
    }

    /// Удаление истёкших временных клипов (TTL секретов). Возвращает
    /// число удалённых строк; зовётся монитором периодически и на старте.
    @discardableResult
    func purgeExpired() throws -> Int {
        let stmt = try prepare("""
        DELETE FROM clips WHERE expires_at IS NOT NULL AND expires_at < ?1;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.failure(db)
        }
        return Int(sqlite3_changes(db))
    }

    /// Оригинал читается только для действия с конкретным клипом.
    func clip(id: Int64) throws -> Clip? {
        let stmt = try prepare("""
        SELECT id,kind,preview,text,blob,source_bundle,created_at,last_used_at,pinned,expires_at,hash
        FROM clips WHERE id=?1 AND (expires_at IS NULL OR expires_at > ?2)
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        bindDate(stmt, 2, Date())
        return try Self.next(stmt) ? try rowToClip(stmt) : nil
    }

    func recent(limit: Int, forMenu: Bool = false) throws -> [Clip] {
        let stmt = try prepare("""
        SELECT id,kind,CASE WHEN expires_at IS NULL THEN preview ELSE '' END,
               CASE WHEN expires_at IS NULL THEN substr(text,1,?3) WHEN text IS NOT NULL THEN '•' END,
               NULL,source_bundle,created_at,last_used_at,pinned,expires_at,hash
        FROM clips WHERE expires_at IS NULL OR expires_at > ?2 ORDER BY pinned DESC, last_used_at DESC LIMIT ?1;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(max(limit, 0)))
        bindDate(stmt, 2, Date())
        sqlite3_bind_int(stmt, 3, forMenu ? 1 : 4096)
        var out: [Clip] = []
        while try Self.next(stmt) {
            out.append(try rowToClip(stmt))
        }
        return out
    }

    func count() throws -> Int {
        let stmt = try prepare("SELECT count(*) FROM clips;")
        defer { sqlite3_finalize(stmt) }
        guard try Self.next(stmt) else { throw StoreError.incompatibleSchema }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func delete(id: Int64) throws {
        let stmt = try prepare("DELETE FROM clips WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try Self.done(stmt, requireChange: true)
    }

    struct ClearEntry: Sendable, Equatable {
        let id: Int64
        let lastUse: Double
        let expiry: Double?
    }

    func clearSnapshot() throws -> [ClearEntry] {
        let stmt = try prepare("SELECT id,last_used_at,expires_at FROM clips ORDER BY id")
        defer { sqlite3_finalize(stmt) }
        var entries: [ClearEntry] = []
        while try Self.next(stmt) {
            entries.append(ClearEntry(id: sqlite3_column_int64(stmt, 0), lastUse: sqlite3_column_double(stmt, 1),
                                      expiry: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)))
        }
        return entries
    }

    /// Между подтверждением и удалением история могла измениться.
    /// При любой ошибке записи или несовпадении снимка отменяем очистку.
    func clearAll(confirming snapshot: [ClearEntry], directory: URL) throws {
        guard !snapshot.isEmpty else { return }
        let regular = snapshot.filter { $0.expiry == nil }.count
        try Self.transaction(db) {
            guard try clearSnapshot() == snapshot else { throw StoreError.staleSnapshot }
            if regular > 0 {
                let fm = FileManager.default
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                let tmp = directory.appendingPathComponent(UUID().uuidString)
                defer { try? fm.removeItem(at: tmp) }
                try Data("[".utf8).write(to: tmp, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
                try writeBackup(to: tmp, expected: regular)
                let name = "purge-\(Int64(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString).json"
                try fm.moveItem(at: tmp, to: directory.appendingPathComponent(name))
            }
            try exec("DELETE FROM clips")
        }
        let fm = FileManager.default
        guard regular > 0, let files = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let copies = files.filter { $0.hasPrefix("purge-") && $0.hasSuffix(".json") }
            .map { directory.appendingPathComponent($0) }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast >
                      (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        for old in copies.dropFirst(3) { try? fm.removeItem(at: old) }
    }

    private func writeBackup(to url: URL, expected: Int) throws {
        let stmt = try prepare("""
        SELECT id,kind,preview,text,blob,source_bundle,created_at,last_used_at,pinned,expires_at,hash
        FROM clips WHERE expires_at IS NULL ORDER BY id
        """)
        defer { sqlite3_finalize(stmt) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        let encoder = JSONEncoder()
        var count = 0
        while try Self.next(stmt) {
            let clip = try rowToClip(stmt)
            if count > 0 { try file.write(contentsOf: Data(",".utf8)) }
            try file.write(contentsOf: encoder.encode(clip))
            count += 1
        }
        guard count == expected else { throw StoreError.staleSnapshot }
        try file.write(contentsOf: Data("]".utf8))
        try file.synchronize()
        try file.close()
    }

    func markUsed(id: Int64) throws {
        let stmt = try prepare("UPDATE clips SET last_used_at = ?1 WHERE id = ?2;")
        defer { sqlite3_finalize(stmt) }
        bindDate(stmt, 1, Date())
        sqlite3_bind_int64(stmt, 2, id)
        try Self.done(stmt, requireChange: true)
    }

    func pin(id: Int64, pinned: Bool) throws {
        let stmt = try prepare("UPDATE clips SET pinned = ?1 WHERE id = ?2;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, pinned ? 1 : 0)
        sqlite3_bind_int64(stmt, 2, id)
        try Self.done(stmt, requireChange: true)
    }

    private func rowToClip(_ stmt: OpaquePointer) throws -> Clip {
        func text(_ i: Int32) -> String? {
            Self.text(stmt, i)
        }
        var blob: Data?
        if let p = sqlite3_column_blob(stmt, 4), sqlite3_column_bytes(stmt, 4) > 0 {
            blob = Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 4)))
        }
        guard let kindRaw = text(1),
              let kind = Clip.Kind(rawValue: kindRaw),
              let preview = text(2) else {
            throw StoreError.incompatibleSchema
        }
        // expires_at: SQLite отдаёт NULL как 0.0 — отличаем по типу колонки
        var expiresAt: Date? = nil
        if sqlite3_column_type(stmt, 9) != SQLITE_NULL {
            expiresAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
        }
        return Clip(id: sqlite3_column_int64(stmt, 0), kind: kind, hash: text(10) ?? "", preview: preview,
                    text: text(3), blob: blob, sourceBundle: text(5),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                    lastUsedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
                    pinned: sqlite3_column_int64(stmt, 8) != 0,
                    expiresAt: expiresAt)
    }
}
