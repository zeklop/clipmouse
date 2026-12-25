import AppKit

/// Общий вход из меню и поиска. Перед открытием заново проверяем срок хранения.
@MainActor
enum SnippetSaver {
    static var onEditRequest: ((Clip) -> Void)?

    static func save(_ id: Int64, store: ClipStore) {
        Task {
            guard let clip = try? await store.clip(id: id), clip.canSaveSnippet else {
                Toast.show(String(localized: "paste.unavailable"))
                return
            }
            if let expiry = clip.expiresAt {
                let alert = NSAlert()
                alert.messageText = String(localized: "snippet.permanent")
                alert.addButton(withTitle: String(localized: "Cancel"))
                alert.addButton(withTitle: String(localized: "Save as Snippet…"))
                guard alert.runModal() == .alertSecondButtonReturn, expiry > Date() else { return }
            }
            onEditRequest?(clip)
        }
    }
}
