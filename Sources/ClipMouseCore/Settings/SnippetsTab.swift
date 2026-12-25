import AppKit

/// Вкладка Snippets (ревизия 16): master-detail — слева категории,
/// справа сниппеты выбранной категории; весь CRUD живёт здесь.
/// Ревизия 18: редактирование без внешних диалогов — категории
/// переименовываются прямо в таблице (даблклик или «+»), сниппеты правятся
/// в панели-редакторе справа вместо списка; правый клик по клипу в меню
/// и в поиске открывает редактор с предзаполнением (beginSnippetAdd
/// в SettingsWindowController). Подтверждения удалений — алерты (деструктив).
@MainActor
final class SnippetsTab: NSObject {

    let root: NSView

    private let store: SnippetStore
    private var folders: [SnippetStore.Folder] = []
    private var snippets: [SnippetStore.Snippet] = []
    private var observer: NSObjectProtocol?

    // Список: левая колонка категорий и правая колонка сниппетов
    private let categoriesTable = NSTableView()
    private let snippetsTable = NSTableView()
    private let snippetsScroll = NSScrollView()
    private let snippetsHeader = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: String(localized: "Add a category first."))
    private let noSnippetsLabel = NSTextField(labelWithString: String(localized: "No snippets yet"))
    private let listStack = NSStackView()
    private let emptyIcon = Interface.symbol("text.quote", color: .secondaryLabelColor, size: 34)
    private let editHint = NSTextField(labelWithString: String(localized: "snippet.edit.hint"))
    private let countLabel = NSTextField(labelWithString: "")
    private let catAddButton = NSButton(title: String(localized: "folder.add"), target: nil, action: nil)
    private let catRemoveButton = NSButton(title: "−", target: nil, action: nil)
    private let snipAddButton = NSButton(title: String(localized: "+ Add"), target: nil, action: nil)
    private let snipEditButton = NSButton(title: String(localized: "Edit…"), target: nil, action: nil)
    private let snipRemoveButton = NSButton(title: "−", target: nil, action: nil)

    // Редактор (ревизия 18): правая колонка в режимах .add/.edit
    private let editorStack = NSStackView()
    private let editorHeader = NSTextField(labelWithString: "")
    private let titleField = NSTextField()
    private let contentScroll = NSScrollView()
    private let contentText = NSTextView()
    private let insertPopup = NSPopUpButton()
    private let saveButton = NSButton(title: String(localized: "Save"), target: nil, action: nil)
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)

    /// Состояние правой колонки: список сниппетов или редактор.
    private enum Mode { case list, add, edit(SnippetStore.Snippet) }
    private var mode: Mode = .list
    private var saving = false {
        didSet {
            titleField.isEditable = !saving
            contentText.isEditable = !saving
            cancelButton.isEnabled = !saving
            insertPopup.isEnabled = !saving
            if case .add = mode { categoriesTable.isEnabled = !saving }
            catAddButton.isEnabled = categoriesTable.isEnabled
            refreshSaveEnabled()
        }
    }

    init(store: SnippetStore) {
        self.store = store
        self.root = NSView()
        super.init()
        configureTables()

        root.translatesAutoresizingMaskIntoConstraints = false
        for label in [emptyLabel, noSnippetsLabel] {
            label.font = .preferredFont(forTextStyle: .headline)
            label.textColor = .labelColor
            label.alignment = .center
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.isHidden = true
        }
        let catHeader = NSTextField(labelWithString: String(localized: "Categories"))
        for header in [catHeader, snippetsHeader, editorHeader] {
            header.font = .systemFont(ofSize: header === catHeader ? 14 : 20, weight: .semibold)
            header.usesSingleLineMode = true
            header.lineBreakMode = .byTruncatingTail
            header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let catScroll = NSScrollView()
        catScroll.documentView = categoriesTable
        snippetsScroll.documentView = snippetsTable
        for list in [catScroll, snippetsScroll] {
            list.hasVerticalScroller = true
            list.borderType = .noBorder
            list.drawsBackground = false
        }
        catAddButton.setAccessibilityLabel(String(localized: "folder.new"))
        catAddButton.target = self
        catAddButton.action = #selector(addCategory)
        for (button, symbol) in [(catAddButton, "folder.badge.plus"), (catRemoveButton, "trash"),
                                 (snipAddButton, "plus"), (snipEditButton, "pencil"), (snipRemoveButton, "trash")] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = symbol == "trash" || symbol == "pencil" ? .imageOnly : .imageLeading
            button.bezelStyle = .rounded
        }
        snipRemoveButton.toolTip = String(localized: "snippet.remove")
        snipEditButton.toolTip = String(localized: "Edit…")
        snipEditButton.setAccessibilityLabel(String(localized: "Edit Snippet"))
        catAddButton.isBordered = false
        catAddButton.contentTintColor = .controlAccentColor
        catRemoveButton.isBordered = false
        catRemoveButton.contentTintColor = .secondaryLabelColor
        let left = NSStackView()
        let right = NSStackView()
        for column in [left, right, listStack, editorStack] {
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 12
            column.translatesAutoresizingMaskIntoConstraints = false
        }
        let categoryTools = NSStackView(views: [catAddButton, NSView(), catRemoveButton])
        countLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        countLabel.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [snippetsHeader, countLabel, NSView(), snipAddButton])
        heading.spacing = 8
        snipAddButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let snippetTools = NSStackView(views: [editHint, NSView(), snipEditButton, snipRemoveButton])
        editHint.font = .preferredFont(forTextStyle: .callout)
        editHint.textColor = .secondaryLabelColor
        let folderTitle = NSStackView(views: [catHeader, NSView()])
        folderTitle.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 0, right: 12)
        categoryTools.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        left.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 16, right: 0)
        fill(left, with: [folderTitle, catScroll, categoryTools])
        let results = NSView()
        results.addSubview(snippetsScroll)
        snippetsScroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            snippetsScroll.leadingAnchor.constraint(equalTo: results.leadingAnchor),
            snippetsScroll.trailingAnchor.constraint(equalTo: results.trailingAnchor),
            snippetsScroll.topAnchor.constraint(equalTo: results.topAnchor),
            snippetsScroll.bottomAnchor.constraint(equalTo: results.bottomAnchor)
        ])
        results.addSubview(emptyIcon)
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyIcon.centerXAnchor.constraint(equalTo: results.centerXAnchor).isActive = true
        emptyIcon.bottomAnchor.constraint(equalTo: results.centerYAnchor, constant: -4).isActive = true
        for label in [emptyLabel, noSnippetsLabel] {
            results.addSubview(label)
            label.translatesAutoresizingMaskIntoConstraints = false
            label.topAnchor.constraint(equalTo: results.centerYAnchor, constant: 12).isActive = true
            label.centerXAnchor.constraint(equalTo: results.centerXAnchor).isActive = true
            label.widthAnchor.constraint(equalTo: results.widthAnchor, constant: -36).isActive = true
        }
        fill(listStack, with: [heading, results, snippetTools])
        listStack.setCustomSpacing(16, after: heading)
        buildEditor()
        fill(right, with: [listStack, editorStack])
        let sidebar = NSGlassEffectView()
        sidebar.cornerRadius = 20
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.contentView = left
        root.addSubview(sidebar)
        root.addSubview(right)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            sidebar.widthAnchor.constraint(equalToConstant: 188),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            right.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 24),
            right.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            right.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            right.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)
        ])

        catRemoveButton.setAccessibilityLabel(String(localized: "Delete the category and its snippets"))
        snipRemoveButton.setAccessibilityLabel(String(localized: "snippet.remove"))
        catRemoveButton.target = self
        catRemoveButton.action = #selector(removeCategory)
        catRemoveButton.toolTip = String(localized: "Delete the category and its snippets")
        snipAddButton.target = self
        snipAddButton.action = #selector(addSnippet)
        snipEditButton.target = self
        snipEditButton.action = #selector(editSelected)
        snipRemoveButton.target = self
        snipRemoveButton.action = #selector(deleteSelected)

        // правый клик по клипу и прочие мутации обновляют обе таблицы
        observer = NotificationCenter.default.addObserver(
            forName: .snippetsDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.reload() }
        }
        Task { [weak self] in await self?.reload() }
    }

    // deinit не снимает observer: не-Sendable из deinit нельзя (Swift 6),
    // объект живёт вместе с окном настроек, блок держит weak self

    private func fill(_ stack: NSStackView, with views: [NSView]) {
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func buildEditor() {
        editorStack.isHidden = true
        titleField.controlSize = .large
        titleField.font = .systemFont(ofSize: 16, weight: .medium)
        titleField.setAccessibilityLabel(String(localized: "Title"))
        contentText.setAccessibilityLabel(String(localized: "Content"))
        contentText.textContainerInset = NSSize(width: 10, height: 14)
        insertPopup.setAccessibilityLabel(String(localized: "Insert placeholder…"))
        titleField.placeholderString = String(localized: "Title")
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.delegate = self

        let titleCaption = caption(String(localized: "Title"))
        let contentCaption = caption(String(localized: "Content"))

        contentText.isRichText = false
        contentText.font = .systemFont(ofSize: 14)
        contentText.isVerticallyResizable = true
        contentText.isHorizontallyResizable = false
        contentText.autoresizingMask = [.width]
        contentText.textContainer?.widthTracksTextView = true
        contentText.delegate = self
        contentScroll.documentView = contentText
        contentScroll.hasVerticalScroller = true
        contentScroll.borderType = .noBorder
        contentScroll.drawsBackground = false
        contentText.drawsBackground = false
        contentScroll.translatesAutoresizingMaskIntoConstraints = false
        contentScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true

        // Список плейсхолдеров: выбор пункта вставляет токен в позицию курсора
        insertPopup.addItem(withTitle: String(localized: "Insert placeholder…"))
        for token in ["{clipboard}", "{uuid}", "{date:HH:mm}", "{date:yyyy-MM-dd}",
                      "{date:dd.MM.yyyy}", "{date:yyyy-MM-dd HH:mm}"] {
            insertPopup.addItem(withTitle: token)
        }
        insertPopup.controlSize = .regular
        insertPopup.item(at: 0)?.image = NSImage(systemSymbolName: "curlybraces", accessibilityDescription: nil)
        for (index, symbol) in ["clipboard", "number", "clock", "calendar", "calendar", "calendar.badge.clock"].enumerated() {
            insertPopup.item(at: index + 1)?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        insertPopup.target = self
        insertPopup.action = #selector(insertPlaceholder(_:))

        saveButton.target = self
        saveButton.action = #selector(saveEditor)
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelEditor)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [NSView(), cancelButton, saveButton])
        let tools = NSStackView(views: [contentCaption, NSView(), insertPopup])
        let notice = caption(String(localized: "snippet.storage"))
        notice.maximumNumberOfLines = 0
        notice.lineBreakMode = .byWordWrapping
        let paper = NSBox()
        paper.titlePosition = .noTitle
        paper.contentViewMargins = NSSize(width: 0, height: 0)
        if let page = paper.contentView {
            page.addSubview(contentScroll)
            NSLayoutConstraint.activate([
                contentScroll.topAnchor.constraint(equalTo: page.topAnchor, constant: 4),
                contentScroll.bottomAnchor.constraint(equalTo: page.bottomAnchor, constant: -4),
                contentScroll.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 4),
                contentScroll.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -4)
            ])
        }
        paper.heightAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        fill(editorStack, with: [editorHeader, titleCaption, titleField, tools, paper, notice, buttons])
        editorStack.setCustomSpacing(6, after: titleCaption)
        editorStack.setCustomSpacing(6, after: tools)
    }

    private func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .preferredFont(forTextStyle: .callout)
        label.textColor = .secondaryLabelColor
        label.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        label.alignment = .left
        return label
    }

    /// Вход в редактор извне: правый клик по клипу в меню/поиске —
    /// предзаполненное добавление в выбранную категорию.
    func beginAdd(title: String, content: String) {
        guard canDiscard() else { return }
        setMode(.add)
        titleField.stringValue = title
        contentText.string = content
        refreshSaveEnabled()
    }

    private func setMode(_ new: Mode) {
        mode = new
        categoriesTable.isEnabled = true
        switch new {
        case .list:
            titleField.stringValue = ""
            contentText.string = ""
            editorStack.isHidden = true
            listStack.isHidden = false
        case .add:
            editorHeader.stringValue = String(localized: "Add Snippet")
            titleField.stringValue = ""
            contentText.string = ""
            enterEditor()
        case .edit(let snippet):
            categoriesTable.isEnabled = false
            editorHeader.stringValue = String(localized: "Edit Snippet")
            titleField.stringValue = snippet.title
            contentText.string = snippet.content
            enterEditor()
        }
        updateChrome()
    }

    private func enterEditor() {
        listStack.isHidden = true
        editorStack.isHidden = false
        insertPopup.selectItem(at: 0)
        refreshSaveEnabled()
        titleField.window?.makeFirstResponder(titleField)
    }

    @objc private func addSnippet() {
        setMode(.add)
    }

    @objc private func editSelected() {
        guard let snippet = selectedSnippet() else { return }
        setMode(.edit(snippet))
    }

    private var hasDraft: Bool {
        switch mode {
        case .list: false
        case .add: !titleField.stringValue.isEmpty || !contentText.string.isEmpty
        case .edit(let original): titleField.stringValue != original.title || contentText.string != original.content
        }
    }

    func canDiscard() -> Bool {
        guard !saving else {
            Toast.show(String(localized: "snippet.busy"))
            return false
        }
        guard hasDraft else { return true }
        return Self.discardAlert().runModal() == .alertSecondButtonReturn
    }

    static func discardAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "snippet.replace")
        alert.addButton(withTitle: String(localized: "snippet.keep")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(localized: "snippet.discard")).hasDestructiveAction = true
        return alert
    }

    @objc private func cancelEditor() {
        guard !saving, canDiscard() else { return }
        setMode(.list)
    }

    /// Save активна только при непустых заголовке и контенте
    /// (для добавления — и при выбранной категории).
    private func refreshSaveEnabled() {
        guard !saving else { saveButton.isEnabled = false; return }
        let titleOK = !titleField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        let contentOK = !contentText.string.isEmpty
        switch mode {
        case .add:
            saveButton.isEnabled = titleOK && contentOK && selectedFolder() != nil
        case .edit:
            saveButton.isEnabled = titleOK && contentOK
        case .list:
            saveButton.isEnabled = false
        }
    }

    @objc private func insertPlaceholder(_ sender: NSPopUpButton) {
        guard sender.indexOfSelectedItem > 0, let token = sender.titleOfSelectedItem else { return }
        contentText.insertText(token, replacementRange: contentText.selectedRange())
        sender.selectItem(at: 0)
        contentText.window?.makeFirstResponder(contentText)
        refreshSaveEnabled()
    }

    @objc private func saveEditor() {
        let title = titleField.stringValue.trimmingCharacters(in: .whitespaces)
        let content = contentText.string
        guard !title.isEmpty, !content.isEmpty else { return }
        let store = store
        guard saveButton.isEnabled else { return }
        saving = true
        let current = mode
        let destination = selectedFolder()
        Task { @MainActor [weak self] in
            defer { self?.saving = false }
            do {
                switch current {
                case .add:
                    guard let folder = destination else { return }
                    _ = try await store.insertSnippet(folderID: folder.id, title: title, content: content)
                case .edit(let snippet):
                    try await store.updateSnippet(id: snippet.id, title: title, content: content)
                case .list:
                    return
                }
                NotificationCenter.default.post(name: .snippetsDidChange, object: nil)
                self?.setMode(.list)
            } catch {
                Toast.show(String(localized: "change.failed"))
                Log.store.error("save snippet: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Таблицы

    private func configureTables() {
        let catCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
        catCol.resizingMask = .autoresizingMask
        categoriesTable.addTableColumn(catCol)
        categoriesTable.headerView = nil
        categoriesTable.rowHeight = 36
        categoriesTable.setAccessibilityLabel(String(localized: "Categories"))
        snippetsTable.setAccessibilityLabel(String(localized: "Snippets"))
        for table in [categoriesTable, snippetsTable] {
            table.style = .inset
            table.backgroundColor = .clear
            table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        }
        categoriesTable.delegate = self
        categoriesTable.dataSource = self

        let titleCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
        titleCol.resizingMask = .autoresizingMask
        snippetsTable.headerView = nil
        snippetsTable.addTableColumn(titleCol)
        snippetsTable.rowHeight = 60
        snippetsTable.delegate = self
        snippetsTable.dataSource = self
        snippetsTable.target = self
        snippetsTable.doubleAction = #selector(editSelected)
    }

    // MARK: - Данные

    /// Перечитывает категории и сниппеты, сохраняя выделение по id;
    /// если прошлого выделения нет — выделяет первую категорию
    /// (ревизия 18: правая колонка не пустует при входе).
    func reload() async {
        let loaded: [SnippetStore.Folder]
        do {
            loaded = try await store.folders()
        } catch {
            Log.store.error("folders: \(error.localizedDescription, privacy: .public)")
            loaded = []
            Toast.show(String(localized: "snippets.failed"))
        }
        // За время чтения пользователь мог выбрать другую папку.
        let previous = selectedFolder()?.id
        folders = loaded
        self.categoriesTable.reloadData()
        if let previous, let idx = self.folders.firstIndex(where: { $0.id == previous }) {
            self.categoriesTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        } else if !self.folders.isEmpty {
            self.categoriesTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        } else {
            self.categoriesTable.deselectAll(nil)
        }
        await self.loadSnippets()
        self.updateChrome()
    }

    private func loadSnippets() async {
        guard let folder = selectedFolder() else {
            snippets = []
            snippetsTable.reloadData()
            snippetsHeader.stringValue = String(localized: "Snippets")
            return
        }
        do {
            let loaded = try await store.snippets(folderID: folder.id)
            guard selectedFolder()?.id == folder.id else { return }
            snippets = loaded
        } catch {
            guard selectedFolder()?.id == folder.id else { return }
            Toast.show(String(localized: "snippets.failed"))
            Log.store.error("snippets: \(error.localizedDescription, privacy: .public)")
            snippets = []
        }
        snippetsHeader.stringValue =
            String(format: String(localized: "snippets.in.folder"), folder.title)
        snippetsTable.reloadData()
    }

    private func selectedFolder() -> SnippetStore.Folder? {
        let row = categoriesTable.selectedRow
        guard row >= 0, row < folders.count else { return nil }
        return folders[row]
    }

    private func selectedSnippet() -> SnippetStore.Snippet? {
        let row = snippetsTable.selectedRow
        guard snippets.indices.contains(row), snippets[row].folderID == selectedFolder()?.id else { return nil }
        return snippets[row]
    }

    /// Пустое состояние и доступность кнопок по текущему выбору.
    private func updateChrome() {
        catAddButton.isEnabled = categoriesTable.isEnabled
        let hasFolders = selectedFolder() != nil
        let hasSnippets = !snippets.isEmpty
        editHint.isHidden = !hasSnippets
        emptyIcon.isHidden = hasFolders && hasSnippets
        emptyIcon.image = NSImage(systemSymbolName: hasFolders ? "text.quote" : "folder.badge.plus", accessibilityDescription: nil)
        countLabel.stringValue = "(\(snippets.count))"
        countLabel.isHidden = !hasFolders
        emptyLabel.isHidden = hasFolders
        // ревизия 19: пустое состояние «категория есть, сниппетов нет»
        noSnippetsLabel.isHidden = !(hasFolders && !hasSnippets)
        snippetsScroll.isHidden = !hasFolders || !hasSnippets
        catRemoveButton.isEnabled = hasFolders && editorStack.isHidden
        snipAddButton.isEnabled = hasFolders
        snipEditButton.isEnabled = selectedSnippet() != nil
        snipRemoveButton.isEnabled = selectedSnippet() != nil
        // в режиме добавления категория-приёмник — выделенная слева:
        // смена выделения меняет доступность Save
        if case .add = mode { refreshSaveEnabled() }
    }

    // MARK: - Категории

    /// «+»: категория создаётся сразу и переименовывается прямо в строке.
    @objc private func addCategory() {
        let store = store
        Task { @MainActor [weak self] in
            guard let self, self.categoriesTable.isEnabled else { return }
            guard let id = try? await store.insertCategory(title: String(localized: "New Category")) else {
                Toast.show(String(localized: "change.failed"))
                return
            }
            NotificationCenter.default.post(name: .snippetsDidChange, object: nil)
            await self.reload()
            if let idx = self.folders.firstIndex(where: { $0.id == id }) {
                self.categoriesTable.selectRowIndexes(IndexSet(integer: idx),
                                                      byExtendingSelection: false)
                self.categoriesTable.editColumn(0, row: idx, with: nil, select: true)
            }
        }
    }

    @objc private func removeCategory() {
        guard let folder = selectedFolder() else { return }
        let alert = NSAlert()
        alert.messageText = String(format: String(localized: "delete.category"), folder.title)
        alert.informativeText = String(format: String(localized: "delete.category.snippets"),
                                       snippets.count)
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let store = store
        Task { @MainActor in
            do { try await store.deleteCategory(id: folder.id) }
            catch { Toast.show(String(localized: "change.failed")); return }
            NotificationCenter.default.post(name: .snippetsDidChange, object: nil)
        }
    }

    // MARK: - Сниппеты (удаление; добавление/правка — в редакторе)

    @objc private func deleteSelected() {
        guard let snippet = selectedSnippet() else { return }
        let alert = NSAlert()
        alert.messageText = String(format: String(localized: "snippet.delete.confirm"),
                                   snippet.title)
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let store = store
        Task { @MainActor in
            do { try await store.deleteSnippet(id: snippet.id) }
            catch { Toast.show(String(localized: "change.failed")); return }
            NotificationCenter.default.post(name: .snippetsDidChange, object: nil)
        }
    }
}

// MARK: - NSTableView

extension SnippetsTab: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView == categoriesTable ? folders.count : snippets.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView == categoriesTable {
            guard row < folders.count else { return nil }
            return categoryCell(text: folders[row].title)
        }
        guard row < snippets.count else { return nil }
        let snippet = snippets[row]
        let cell = NSTableCellView()
        let title = NSTextField(labelWithString: snippet.title)
        title.font = .preferredFont(forTextStyle: .headline)
        let summary = ClipboardIO.normalizedPreview(snippet.content)
        let preview = NSTextField(labelWithString: summary)
        let glyph: NSImageView
        if summary.contains("{date:") {
            glyph = Interface.symbol("calendar", color: .systemOrange)
        } else if summary.contains("{clipboard}") {
            glyph = Interface.symbol("clipboard", color: .systemBlue)
        } else if summary.contains("{uuid}") {
            glyph = Interface.symbol("number", color: .systemIndigo)
        } else {
            glyph = Interface.symbol("text.quote", color: .secondaryLabelColor)
        }
        glyph.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(glyph)
        preview.font = .preferredFont(forTextStyle: .callout)
        preview.textColor = .secondaryLabelColor
        cell.textField = title
        let lines = NSStackView()
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 3
        lines.translatesAutoresizingMaskIntoConstraints = false
        for label in [title, preview] {
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
        }
        fill(lines, with: [title, preview])
        cell.addSubview(lines)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            glyph.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 26),
            lines.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 12),
            lines.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            lines.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func categoryCell(text: String) -> NSTableCellView {
        let cell = NSTableCellView()
        let field = NSTextField(labelWithString: text)
        let icon = Interface.symbol("folder.fill", color: .systemBlue, size: 15)
        icon.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(icon)
        field.font = .preferredFont(forTextStyle: .body)
        field.toolTip = text
        field.lineBreakMode = .byTruncatingTail
        field.isEditable = true
        field.isSelectable = true
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        cell.textField = field
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool {
        tableView == categoriesTable
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView else { return }
        if table == categoriesTable {
            // До завершения чтения нельзя править записи из предыдущей папки.
            snipEditButton.isEnabled = false
            snipRemoveButton.isEnabled = false
            catRemoveButton.isEnabled = false
            Task { @MainActor [weak self] in
                await self?.loadSnippets()
                self?.updateChrome()
            }
        } else {
            updateChrome()
        }
    }
}

// MARK: - Делегаты полей редактора и переименования категории

extension SnippetsTab: NSTextFieldDelegate, NSTextViewDelegate {

    /// Живая валидация Save по полю заголовка.
    public func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSTextField === titleField { refreshSaveEnabled() }
    }

    /// Коммит переименования категории при завершении правки строки.
    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field !== titleField else { return }
        let row = categoriesTable.row(for: field)
        guard row >= 0, row < folders.count else { return }
        let old = folders[row].title
        let new = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !new.isEmpty, new != old else {
            field.stringValue = old
            return
        }
        let id = folders[row].id
        let store = store
        Task { @MainActor in
            do { try await store.updateCategory(id: id, title: new) }
            catch { Toast.show(String(localized: "change.failed")); return }
            NotificationCenter.default.post(name: .snippetsDidChange, object: nil)
        }
    }

    /// Живая валидация Save по контенту.
    public func textDidChange(_ notification: Notification) {
        refreshSaveEnabled()
    }
}
