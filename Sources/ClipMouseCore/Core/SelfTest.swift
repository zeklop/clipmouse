import AppKit
import Foundation
import SQLite3

/// Режим --selftest: чистые функции и миграции на временной БД.
/// XCTest и swift-testing в среде CLT недоступны (замерено, §1),
/// поэтому тесты живут внутри исполняемого файла.
public enum SelfTest {

    /// Запускает все тесты. Возвращает код выхода: 0 — успех, 1 — провал.
    @discardableResult
    public static func run() async -> Int32 {
        var failures: [String] = []

        func expect(_ name: String, _ condition: Bool) {
            if condition {
                print("ok   \(name)")
            } else {
                failures.append(name)
                print("FAIL \(name)")
            }
        }

        func tempDir() -> String {
            let d = FileManager.default.temporaryDirectory
                .appendingPathComponent("clipmouse-selftest-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            return d.path
        }

        func makeClip(_ s: String, at date: Date = Date()) -> Clip {
            Clip(kind: .string, hash: ClipboardIO.sha256Hex(Data(s.utf8)),
                 preview: ClipboardIO.normalizedPreview(s), text: s, blob: nil,
                 sourceBundle: "test.app", createdAt: date, lastUsedAt: date)
        }

        // MARK: Превью
        expect("превью: схлопывает \\n, \\t и пробелы",
               ClipboardIO.normalizedPreview("a \n\t b   c") == "a b c")
        expect("превью: потолок 200 символов",
               ClipboardIO.normalizedPreview(String(repeating: "x", count: 500)).count <= 201)

        // MARK: Превью богатых типов (ревизия 12)
        expect("превью rtf: текст вместо ярлыка",
               ClipboardIO.richPreview(kind: .rtf, text: "a \n b", blob: Data(count: 10)) == "a b")
        expect("превью rtf: без текста — байтовый ярлык",
               ClipboardIO.richPreview(kind: .rtf, text: nil, blob: Data(count: 10)).hasPrefix("RTF ·"))
        expect("превью rtfd: пустой текст — байтовый ярлык",
               ClipboardIO.richPreview(kind: .rtfd, text: "", blob: Data(count: 3)).hasPrefix("RTFD ·"))

        // MARK: Эвристики секретов (§12)
        expect("секрет: путь — НЕ секрет", SecretHeuristics.check("/Users/example/dev/clipmenu") == nil)
        expect("секрет: hex-40 — НЕ секрет", SecretHeuristics.check(String(repeating: "ab", count: 20)) == nil)
        expect("секрет: ghp_-префикс", SecretHeuristics.check("ghp_16C7e42F291cZv5xE3D4F8b742a4cD9") != nil)
        expect("секрет: AKIA-префикс", SecretHeuristics.check("AKIAIOSFODNN7EXAMPLE") != nil)
        expect("секрет: Луна 16 цифр", SecretHeuristics.check("4111111111111111") != nil)
        expect("секрет: Луна с ошибкой — мимо", SecretHeuristics.check("4111111111111112") == nil)
        expect("секрет: PEM", SecretHeuristics.check("-----BEGIN PRIVATE KEY-----") != nil)
        expect("секрет: обычная фраза — НЕ секрет", SecretHeuristics.check("correct horse battery staple") == nil)
        expect("секрет: энтропия+3 класса", SecretHeuristics.check("Zx9$vkQ2pLm4A") != nil)

        // MARK: Плейсхолдеры сниппетов (Фаза 2)
        expect("плейсхолдеры: clipboard",
               Placeholders.expand("x{clipboard}y", clipboardText: "Z") == "xZy")
        expect("плейсхолдеры: clipboard nil",
               Placeholders.expand("{clipboard}", clipboardText: nil) == "")
        let uuid = Placeholders.expand("{uuid}", clipboardText: nil)
        expect("плейсхолдеры: uuid",
               uuid.count == 36 && uuid.filter { $0 != "-" }.count == 32
                   && uuid.filter { $0 != "-" }.allSatisfy(\.isHexDigit))
        let dated = Placeholders.expand("{date:HH}", clipboardText: nil)
        expect("плейсхолдеры: date HH",
               dated.range(of: "^[0-9]{2}$", options: .regularExpression) != nil)
        expect("плейсхолдеры: без плейсхолдеров",
               Placeholders.expand("plain text", clipboardText: "Q") == "plain text")

        expect("превью: CRLF", ClipboardIO.normalizedPreview("a\r\nb") == "a b")
        expect("секрет: длинный токен с префиксом",
               SecretHeuristics.check("sk-" + String(repeating: "x", count: 300)) != nil)
        expect("секрет: длинный блок", SecretHeuristics.check("-----BEGIN TEST-----" + String(repeating: "x", count: 300)) != nil)
        expect("секрет: карта с пробелами", SecretHeuristics.check("4111 1111 1111 1111") != nil)
        expect("сниппет: содержимое буфера буквально",
               Placeholders.expand("{clipboard}", clipboardText: "{uuid}{date:HH}") == "{uuid}{date:HH}")

        // MARK: ClipStore на временной БД
        do {
            let dir = tempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/guard.sqlite"
            let first = try ClipStore(path: path)
            var marker = makeClip("a\u{0}b")
            try await first.upsert(marker, limit: 10, expireDays: 1)
            marker.sourceBundle = "new.app"
            try await first.upsert(marker, limit: 10, expireDays: 1)
            let savedID = try await first.recent(limit: 1).first?.id ?? -1
            let saved = try await first.clip(id: savedID)
            expect("SQLite: встроенный ноль", saved?.text == marker.text)
            expect("SQLite: источник последнего копирования", saved?.sourceBundle == "new.app")
            await first.close()
            var lock: OpaquePointer?
            sqlite3_open(path, &lock)
            let locked = sqlite3_exec(lock, "PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE", nil, nil, nil)
            expect("SQLite: захвачена блокировка", locked == SQLITE_OK)
            let busy = try? ClipStore(path: path)
            expect("SQLite: занятая база не заменяется пустой", busy == nil)
            await busy?.close()
            sqlite3_exec(lock, "ROLLBACK; PRAGMA user_version=2", nil, nil, nil)
            sqlite3_close(lock)
            let resumed = try ClipStore(path: path)
            expect("SQLite: повтор после ALTER сохраняет данные", try await resumed.count() == 1)
            await resumed.close()

            sqlite3_open(path, &lock)
            sqlite3_exec(lock, "PRAGMA user_version=999", nil, nil, nil)
            sqlite3_close(lock)
            expect("SQLite: неизвестная схема отклонена", (try? ClipStore(path: path)) == nil)

            let suite = "dev.zeklop.clipmouse.test.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else { throw ClipStore.StoreError.missingRow }
            defer { defaults.removePersistentDomain(forName: suite) }
            let prefs = Prefs(defaults: defaults)
            prefs.settingsPane = "security"
            expect("настройки: раздел сохраняется при повторном открытии",
                   Prefs(defaults: defaults).settingsPane == "security")
            var hidden = makeClip("пример скрытой записи")
            hidden.expiresAt = Date().addingTimeInterval(60)
            expect("интерфейс: временная запись показана под маской и со значком замка",
                   hidden.displayTitle == String(localized: "temporary.hidden") && hidden.symbolName == "lock.fill")
            let testBoard = NSPasteboard.withUniqueName()
            defer { testBoard.releaseGlobally() }
            let capture = try ClipStore(path: dir + "/capture.sqlite")
            for n in 1...121 {
                testBoard.clearContents()
                let text = "проверка номер \(min(n, 120))"
                guard testBoard.setString(text, forType: .string),
                      let input = ClipboardIO.read(from: testBoard, prefs: prefs),
                      let item = ClipboardMonitor.filtered(input, sources: ["test"], prefs: prefs),
                      item.text == text, item.expiresAt == nil else { throw ClipStore.StoreError.missingRow }
                try await capture.upsert(item, limit: 200, expireDays: 30)
            }
            expect("изолированный буфер: 120 строк и повтор", try await capture.count() == 120)
            await capture.close()
            testBoard.setData(Data(), forType: ClipboardIO.concealedMarkers[0])
            expect("маркер приватности исключает запись", ClipboardIO.read(from: testBoard, prefs: prefs) == nil)
            defaults.set(["blocked"], forKey: DefaultsKey.securityBlockedSources)
            expect("смена источника: запрещён любой из двух",
                   ClipboardMonitor.filtered(marker, sources: ["blocked","test"], prefs: prefs) == nil)
            defaults.set([], forKey: DefaultsKey.securityBlockedSources)
            expect("снятие блокировки разрешает захват",
                   ClipboardMonitor.filtered(marker, sources: ["blocked"], prefs: prefs)?.sourceBundle == "blocked")
            let token = makeClip("ghp_" + String(repeating: "abc123", count: 6))
            expect("захват: выставлен срок хранения",
                   ClipboardMonitor.filtered(token, sources: [], prefs: prefs)?.expiresAt != nil)

            let store = try ClipStore(path: dir + "/t.sqlite")
            let blob = Clip(kind: .pdf, hash: "pdf", preview: "PDF", text: nil,
                            blob: Data([1, 2, 3]), sourceBundle: nil, createdAt: Date(), lastUsedAt: Date())
            try await store.upsert(blob, limit: 10, expireDays: 1)
            let summary = try await store.recent(limit: 1).first
            expect("список не загружает оригиналы", summary != nil && summary?.blob == nil)
            if let summary {
                expect("выборка по id возвращает оригинал", try await store.clip(id: summary.id)?.blob == blob.blob)
                try await store.delete(id: summary.id)
            }
            let fileURL = Clip(kind: .url, hash: "file", preview: "file", text: "file:///tmp/test%20file",
                               blob: nil, sourceBundle: nil, createdAt: Date(), lastUsedAt: Date())
            let pathClip = Paster.content(fileURL, mode: .posixPath)
            expect("POSIX: декодированный текст", pathClip?.kind == .string && pathClip?.text == "/tmp/test file")
            let filesClip = Clip(kind: .filenames, hash: "files", preview: "files", text: #"["/a","/б"]"#,
                                 blob: nil, sourceBundle: nil, createdAt: Date(), lastUsedAt: Date())
            expect("POSIX: несколько файлов", Paster.content(filesClip, mode: .posixPath)?.text == "/a\n/б")
            expect("текстовый режим не вставляет ярлык PDF", Paster.content(blob, mode: .plain) == nil)


            try await store.upsert(makeClip("первый"), limit: 200, expireDays: 30)
            try await store.upsert(makeClip("второй"), limit: 200, expireDays: 30)
            try await store.upsert(makeClip("первый"), limit: 200, expireDays: 30) // дубль по hash
            expect("upsert: дубль по hash не растит счётчик", (try await store.count()) == 2)

            var clips = try await store.recent(limit: 10)
            expect("recent: порядок по last_used_at", clips.first?.text == "первый")

            guard clips.count == 2 else { throw ClipStore.StoreError.missingRow }
            let id = clips[1].id
            try await store.markUsed(id: id)
            clips = try await store.recent(limit: 10)
            expect("markUsed: поднимает наверх", clips.first?.id == id)

            // ретеншен по числу
            try await store.upsert(makeClip("третий"), limit: 2, expireDays: 30)
            expect("ретеншен: limit=2 оставляет 2", (try await store.count()) == 2)
            let afterLimit = try await store.recent(limit: 10)
            // после markUsed наверху «второй», поэтому выкинут «первый»
            expect("ретеншен: выкинут самый невостребованный",
                   !afterLimit.contains { $0.text == "первый" })

            // ретеншен по времени
            let old = makeClip("древний", at: Date().addingTimeInterval(-90 * 86_400))
            try await store.upsert(old, limit: 200, expireDays: 30)
            let afterExpire = try await store.recent(limit: 10)
            expect("ретеншен: expireDays=30 выкидывает 90-дневный",
                   !afterExpire.contains { $0.text == "древний" })

            // pinned переживает ретеншен: вставляем «свежий по сроку», закрепляем,
            // затем ужесточаем ретеншен — pinned остаётся
            let pinnedClip = makeClip("важный", at: Date().addingTimeInterval(-2 * 86_400))
            try await store.upsert(pinnedClip, limit: 200, expireDays: 30)
            if let row = (try await store.recent(limit: 10)).first(where: { $0.text == "важный" }) {
                try await store.pin(id: row.id, pinned: true)
            }
            try await store.enforceRetention(limit: 200, expireDays: 1)
            let afterPinned = try await store.recent(limit: 10)
            expect("ретеншен: pinned не трогается", afterPinned.contains { $0.text == "важный" })

            // Временные клипы (TTL секретов): round-trip expires_at, purgeExpired
            expect("expires_at: у обычного клипа nil",
                   afterPinned.allSatisfy { $0.expiresAt == nil })
            var secret = makeClip("временный секрет")
            secret.expiresAt = Date().addingTimeInterval(3600)
            try await store.upsert(secret, limit: 200, expireDays: 30)
            let storedSecret = (try await store.recent(limit: 20))
                .first { $0.expiresAt != nil }
            expect("TTL: текст скрыт в списке", storedSecret?.preview == "" && storedSecret?.text != secret.text)
            expect("expires_at: round-trip через recent",
                   storedSecret.map { abs(($0.expiresAt?.timeIntervalSinceNow ?? 0) - 3600) < 5 } == true)
            secret.expiresAt = Date().addingTimeInterval(0.15)
            try await store.upsert(secret, limit: 200, expireDays: 30)
            try await Task.sleep(for: .milliseconds(200))
            expect("TTL: просроченный секрет скрыт до очистки",
                   !(try await store.recent(limit: 20)).contains { $0.expiresAt != nil })
            expect("TTL: очищена одна строка", try await store.purgeExpired() == 1)
            expect("TTL: повторная очистка", try await store.purgeExpired() == 0)

            let longText = makeClip(String(repeating: "abc", count: 3000) + "\u{0}конец")
            try await store.upsert(longText, limit: 200, expireDays: 30)
            try await store.upsert(blob, limit: 200, expireDays: 30)
            let missingDelete: Void? = try? await store.delete(id: -1)
            expect("удаление отсутствующей строки отклонено", missingDelete == nil)
            let oldSnapshot = try await store.clearSnapshot()
            secret.expiresAt = Date().addingTimeInterval(3600)
            try await store.upsert(secret, limit: 200, expireDays: 30)
            let backup = URL(fileURLWithPath: dir).appendingPathComponent("Backups")
            let stale: Void? = try? await store.clearAll(confirming: oldSnapshot, directory: backup)
            expect("очистка: изменения требуют повторного подтверждения", stale == nil)
            let current = try await store.clearSnapshot()
            let denied: Void? = try? await store.clearAll(confirming: current, directory: URL(fileURLWithPath: path))
            expect("очистка: сбой копирования сохраняет историю", denied == nil)
            expect("очистка: исходные строки целы", try await store.count() == current.count)
            try await store.clearAll(confirming: current, directory: backup)
            let files = try FileManager.default.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            guard let file = files.first else { throw ClipStore.StoreError.missingRow }
            let copy = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: file))
            expect("очистка: все обычные записи восстановимы",
                   copy.count == current.count - 1 && copy.allSatisfy { !$0.hash.isEmpty })
            expect("очистка: текст сохранён целиком", copy.contains { $0.text == longText.text })
            expect("очистка: вложение сохранено целиком", copy.contains { $0.blob == blob.blob })
            expect("очистка: без временных записей", copy.allSatisfy { $0.expiresAt == nil && $0.hash != secret.hash })
            expect("очистка: база очищена", try await store.count() == 0)

            try await store.upsert(secret, limit: 200, expireDays: 30)
            let onlyTemporary = try await store.clearSnapshot()
            try await store.clearAll(confirming: onlyTemporary, directory: backup)
            let keptFiles = try FileManager.default.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            expect("очистка только временных записей не создаёт копию",
                   onlyTemporary.count == 1 && keptFiles == files)
            await store.close()

            // MARK: миграция v2 (ревизия 12): лечение превью rtf
            let migPath = dir + "/mig.sqlite"
            var mig: OpaquePointer?
            sqlite3_open(migPath, &mig)
            sqlite3_exec(mig, """
            CREATE TABLE clips (id INTEGER PRIMARY KEY AUTOINCREMENT, hash TEXT NOT NULL UNIQUE,
              kind TEXT NOT NULL, preview TEXT NOT NULL, text TEXT, blob BLOB, source_bundle TEXT,
              created_at REAL NOT NULL, last_used_at REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE folders (id INTEGER PRIMARY KEY, title TEXT NOT NULL, position INTEGER NOT NULL);
            CREATE TABLE snippets (id INTEGER PRIMARY KEY, folder_id INTEGER NOT NULL,
              title TEXT NOT NULL, content TEXT NOT NULL, position INTEGER NOT NULL);
            INSERT INTO clips (hash,kind,preview,text,created_at,last_used_at)
              VALUES ('h1','rtf','RTF · 360 bytes','залеченный текст',1,1);
            INSERT INTO snippets VALUES (8,42,'пример','сохранено',0);
            PRAGMA user_version=1;
            """, nil, nil, nil)
            sqlite3_close(mig)
            let migStore = try ClipStore(path: migPath)
            let healed = try await migStore.recent(limit: 1)
            expect("миграция: rtf-превью заменено текстом", healed.first?.preview == "залеченный текст")

            let recovered = try SnippetStore(path: migPath)
            let groups = try await recovered.grouped()
            expect("миграция: потерянная папка восстановлена",
                   groups.first?.folder.id == 42 && groups.first?.items.first?.content == "сохранено")
            await recovered.close()
            await migStore.close()

            let corruptPath = dir + "/corrupt.sqlite"
            let bytes = Data("это не sqlite".utf8)
            try bytes.write(to: URL(fileURLWithPath: corruptPath))
            expect("повреждение: открытие отклонено", (try? ClipStore(path: corruptPath)) == nil)
            expect("повреждение: исходный файл сохранён",
                   try Data(contentsOf: URL(fileURLWithPath: corruptPath)) == bytes)

            // MARK: SnippetStore: CRUD на той же БД (ревизия 8)
            let snippets = try SnippetStore(path: dir + "/t.sqlite")
            let folderID = try await snippets.insertCategory(title: "Новая категория")
            try await snippets.insertSnippet(folderID: folderID, title: "t1", content: "c1")
            try await snippets.insertSnippet(folderID: folderID, title: "t2", content: "{date:HH}")
            try await snippets.seedInitialIfEmpty()
            let kept = try await snippets.folders()
            expect("посев сохраняет непустую папку", kept.count == 1 && kept.first?.title == "Новая категория")
            let loaded = try await snippets.snippets(folderID: folderID)
            expect("сниппеты: вставка двух", loaded.count == 2 && loaded[1].content == "{date:HH}")
            guard loaded.count == 2 else { throw ClipStore.StoreError.missingRow }
            try await snippets.updateSnippet(id: loaded[0].id, title: "t1b", content: "c1b")
            let afterUpdate = try await snippets.snippets(folderID: folderID)
            expect("сниппеты: правка", afterUpdate.first { $0.id == loaded[0].id }?.title == "t1b")
            try await snippets.deleteSnippet(id: loaded[1].id)
            expect("сниппеты: удаление одного", (try await snippets.snippets(folderID: folderID)).count == 1)
            try await snippets.deleteCategory(id: folderID)
            let afterCategoryDelete = try await snippets.snippets(folderID: folderID)
            let remainingFolders = try await snippets.folders()
            expect("сниппеты: категория удалена вместе с содержимым",
                   afterCategoryDelete.isEmpty && remainingFolders.allSatisfy { $0.id != folderID })
            let orphan = try? await snippets.insertSnippet(folderID: 55, title: "t", content: "c")
            expect("сниппет без папки отклонён", orphan == nil)
            try await snippets.seedInitialIfEmpty()
            expect("сниппеты: посев пустой базы",
                   (try await snippets.folders()).count == 1)
            await snippets.close()
        } catch {
            failures.append("ClipStore: неожиданное исключение \(error)")
            print("FAIL ClipStore: \(error)")
        }

        if failures.isEmpty {
            print("SELFTEST OK")
            return 0
        }
        print("SELFTEST FAILED (\(failures.count)): \(failures.joined(separator: ", "))")
        return 1
    }
}
