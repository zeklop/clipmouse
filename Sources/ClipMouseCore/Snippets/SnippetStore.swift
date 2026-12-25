import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Сниппеты (§9 Фаза 2): те же таблицы folders/snippets в общей БД,
/// своё соединение (WAL это разрешает).
/// Пять сниппетов из папки «ВСТАВКА» заносятся первичным посевом —
/// парсер CoreData XML не пишется (план Фазы 2).
public actor SnippetStore {

    public struct Folder: Identifiable, Sendable, Equatable {
        public let id: Int64
        public let title: String
    }

    public struct Snippet: Identifiable, Sendable, Equatable {
        public let id: Int64
        public let folderID: Int64
        public let title: String
        public let content: String
    }

    private var db: OpaquePointer?

    public init(path: String) throws {
        db = try ClipStore.openRaw(path)
    }

    public func close() {
        if db != nil {
            sqlite3_close_v2(db)
            db = nil
        }
    }

    // MARK: - Первичный посев

    /// Демо-сниппеты: один раз в пустую БД. Личные значения автора
    /// (телефон, t.me) убраны перед публикацией — чужим установкам
    /// они не нужны (ревью публикации 2026-08-16).
    public func seedInitialIfEmpty() throws {
        guard try folders().isEmpty else { return }
        try ClipStore.transaction(db) {
            try ClipStore.exec(db, """
        INSERT INTO folders (id, title, position) VALUES (1, 'Examples', 0);
        INSERT INTO snippets (folder_id, title, content, position) VALUES
          (1, 'Time',          '{date:HH:mm}', 0),
          (1, 'UUID',          '{uuid}',        1),
          (1, 'From clipboard','{clipboard}',   2),
          (1, 'Thanks!',       'Thanks!',       3),
          (1, 'ClipMouse',     'ClipMouse — clipboard, snippets & keep-awake', 4);
        """)
        }
        Log.store.info("выполнен первичный посев сниппетов (5 шт., папка Examples)")
    }

    // MARK: - Чтение

    func grouped() throws -> [(folder: Folder, items: [Snippet])] {
        let stmt = try ClipStore.prepare(db, """
        SELECT f.id,f.title,s.id,s.title,s.content FROM folders f
        LEFT JOIN snippets s ON s.folder_id=f.id ORDER BY f.position,f.id,s.position,s.id
        """)
        defer { sqlite3_finalize(stmt) }
        var groups: [(folder: Folder, items: [Snippet])] = []
        while try ClipStore.next(stmt) {
            let id = sqlite3_column_int64(stmt, 0)
            if groups.last?.folder.id != id {
                groups.append((Folder(id: id, title: ClipStore.text(stmt, 1) ?? ""), []))
            }
            if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                groups[groups.count - 1].items.append(Snippet(id: sqlite3_column_int64(stmt, 2), folderID: id,
                    title: ClipStore.text(stmt, 3) ?? "", content: ClipStore.text(stmt, 4) ?? ""))
            }
        }
        return groups
    }

    public func folders() throws -> [Folder] {
        let stmt = try ClipStore.prepare(db, "SELECT id, title FROM folders ORDER BY position;")
        defer { sqlite3_finalize(stmt) }
        var out: [Folder] = []
        while try ClipStore.next(stmt) {
            out.append(Folder(id: sqlite3_column_int64(stmt, 0),
                              title: ClipStore.text(stmt, 1) ?? ""))
        }
        return out
    }

    public func snippets(folderID: Int64) throws -> [Snippet] {
        let stmt = try ClipStore.prepare(db, """
        SELECT id, folder_id, title, content FROM snippets
        WHERE folder_id = ?1 ORDER BY position;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderID)
        var out: [Snippet] = []
        while try ClipStore.next(stmt) {
            out.append(Snippet(id: sqlite3_column_int64(stmt, 0),
                               folderID: sqlite3_column_int64(stmt, 1),
                               title: ClipStore.text(stmt, 2) ?? "",
                               content: ClipStore.text(stmt, 3) ?? ""))
        }
        return out
    }

    // MARK: - Управление (ревизия 8: меню категорий и сниппетов)

    public func insertCategory(title: String) throws -> Int64 {
        let stmt = try ClipStore.prepare(db, "INSERT INTO folders (title, position) VALUES (?1, (SELECT COALESCE(MAX(position), -1) + 1 FROM folders));")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, title, Int32(title.utf8.count), SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ClipStore.failure(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    /// Переименование категории (ревизия 18: инлайн в таблице).
    public func updateCategory(id: Int64, title: String) throws {
        let stmt = try ClipStore.prepare(db, "UPDATE folders SET title = ?1 WHERE id = ?2;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, title, Int32(title.utf8.count), SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, id)
        try ClipStore.done(stmt, requireChange: true)
    }

    /// Удаляет категорию вместе со сниппетами.
    public func deleteCategory(id: Int64) throws {
        let stmt = try ClipStore.prepare(db, "DELETE FROM folders WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try ClipStore.done(stmt, requireChange: true)
    }

    @discardableResult
    public func insertSnippet(folderID: Int64, title: String, content: String) throws -> Int64 {
        let stmt = try ClipStore.prepare(db, """
        INSERT INTO snippets (folder_id, title, content, position)
        VALUES (?1, ?2, ?3, (SELECT COALESCE(MAX(position), -1) + 1 FROM snippets WHERE folder_id = ?1));
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderID)
        sqlite3_bind_text(stmt, 2, title, Int32(title.utf8.count), SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, content, Int32(content.utf8.count), SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ClipStore.failure(db)
        }
        return sqlite3_last_insert_rowid(db)
    }

    public func updateSnippet(id: Int64, title: String, content: String) throws {
        let stmt = try ClipStore.prepare(db, "UPDATE snippets SET title = ?1, content = ?2 WHERE id = ?3;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, title, Int32(title.utf8.count), SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, content, Int32(content.utf8.count), SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, id)
        try ClipStore.done(stmt, requireChange: true)
    }

    public func deleteSnippet(id: Int64) throws {
        let stmt = try ClipStore.prepare(db, "DELETE FROM snippets WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try ClipStore.done(stmt, requireChange: true)
    }
}
