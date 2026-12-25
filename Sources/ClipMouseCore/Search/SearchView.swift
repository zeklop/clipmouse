import AppKit

/// Контроллер панели поиска (§9 Фаза 3).
/// Пустой запрос — вся история; непустой — фильтр localizedStandardRange
/// по первым 4096 символам. Единственное окно на полный список.
/// Правый клик по строке: Save as Snippet / Delete / Never save from "<App>".
@MainActor
public final class SearchController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, NSSearchFieldDelegate {

    private let store: ClipStore
    private let monitor: ClipboardMonitor
    private let prefs: Prefs
    private var filtered: [Clip] = []
    private var generation = 0
    private var loadingFailed = false
    private var appNames: [String: String] = [:]

    private func appName(_ bundle: String) -> String {
        if let name = appNames[bundle] { return name }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)?
            .deletingPathExtension().lastPathComponent ?? bundle
        appNames[bundle] = name
        return name
    }
    private let panel = SearchPanel()
    private var searchField: NSSearchField!
    private var tableView: NSTableView!
    private var items: [Clip] = []
    private var targetApp: NSRunningApplication?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var clipsObserver: NSObjectProtocol?

    public var isVisible: Bool { panel.isVisible }

    public init(store: ClipStore, monitor: ClipboardMonitor, prefs: Prefs) {
        self.store = store
        self.monitor = monitor
        self.prefs = prefs
        super.init()
        buildUI()
        panel.delegate = self
        clipsObserver = NotificationCenter.default.addObserver(
            forName: .clipsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return }
                Task { @MainActor in await self.reload() }
            }
        }
    }

    // MARK: - Показ/скрытие

    public func toggle() {
        if panel.isVisible { hide() } else { show() }
    }

    private func show() {
        // Цель вставки — фронтальное приложение до нас (§9 Фаза 3)
        let front = NSWorkspace.shared.frontmostApplication
        targetApp = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        windowDidBecomeKey()

        // Глобальный клик мимо — закрыть; правый клик по таблице —
        // контекстное меню Delete / Never save from (§9 Фаза 3)
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self else { return event }
            if event.window === self.panel {
                if event.type == .rightMouseDown, self.handleRightClick(event) {
                    return nil
                }
                return event
            }
            self.hide()
            return event
        }
    }

    public func hide() {
        endSession()
        panel.orderOut(nil)
    }

    public func windowWillClose(_ notification: Notification) { endSession() }

    public func windowDidResignKey(_ notification: Notification) {
        if panel.isVisible && globalMonitor != nil { hide() }
    }

    private func endSession() {
        generation += 1
        targetApp = nil
        filtered.removeAll()
        items.removeAll()
        tableView.reloadData()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func windowDidBecomeKey() {
        searchField.stringValue = ""
        panel.makeFirstResponder(searchField)
        Task { @MainActor in await reload() }
    }

    private func reload() async {
        generation += 1
        let request = generation
        let result = try? await store.recent(limit: prefs.historyLimit)
        guard generation == request, panel.isVisible else { return }
        loadingFailed = result == nil
        items = result ?? []
        applyFilter(keepSelection: true)
    }

    private func matchingItems() -> [Clip] {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return items }
        // матч по превью, первым 4096 символам текста или источнику:
        // «Telegram» покажет всё из ru.keepcoder.Telegram (ревизия 8)
        return items.filter { clip in
            if clip.preview.localizedStandardContains(query) { return true }
            if let source = clip.sourceBundle, source.localizedStandardContains(query) || appName(source).localizedStandardContains(query) { return true }
            guard clip.expiresAt == nil, let text = clip.text else { return false }
            return text.localizedStandardContains(query)
        }
    }

    // MARK: - UI

    private func buildUI() {
        let field = NSSearchField()
        field.placeholderString = String(localized: "Search clipboard history")
        field.delegate = self
        self.searchField = field

        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clip"))
        column.width = 520
        column.resizingMask = .autoresizingMask
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        panel.contentMinSize = NSSize(width: 350, height: 220)
        table.addTableColumn(column)
        table.headerView = nil
        table.delegate = self
        table.dataSource = self
        table.usesAlternatingRowBackgroundColors = false
        table.rowHeight = 38
        table.doubleAction = #selector(chooseRow)
        table.target = self
        table.style = .fullWidth
        self.tableView = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        let empty = NSTextField(labelWithString: String(localized: "No clips"))
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        empty.maximumNumberOfLines = 0
        empty.lineBreakMode = .byWordWrapping
        empty.isHidden = true
        self.emptyLabel = empty

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 440))
        field.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(field)
        root.addSubview(scroll)
        root.addSubview(empty)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            empty.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -24),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        panel.contentView = root
    }

    private var emptyLabel: NSTextField!

    private func updateEmptyState() {
        emptyLabel.isHidden = !filtered.isEmpty
        emptyLabel.stringValue = loadingFailed ? String(localized: "history.failed") : searchField.stringValue.isEmpty
            ? String(localized: "No clips yet") : String(localized: "Nothing found")
    }

    // MARK: - Действия

    public func controlTextDidChange(_ obj: Notification) {
        applyFilter(keepSelection: false)
    }

    private func applyFilter(keepSelection: Bool) {
        let row = tableView.selectedRow
        let id = keepSelection && filtered.indices.contains(row) ? filtered[row].id : nil
        filtered = matchingItems()
        tableView.reloadData()
        updateEmptyState()
        guard !filtered.isEmpty else { return }
        let index = filtered.firstIndex { $0.id == id } ?? (keepSelection ? min(max(row, 0), filtered.count - 1) : 0)
        select(index)
    }

    private func select(_ row: Int) {
        guard filtered.indices.contains(row) else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            chooseRow()
        case #selector(NSResponder.moveDown(_:)): select(tableView.selectedRow + 1)
        case #selector(NSResponder.moveUp(_:)): select(tableView.selectedRow - 1)
        case #selector(NSResponder.cancelOperation(_:)): hide()
        default: return false
        }
        return true
    }

    @objc private func chooseRow() {
        let row = tableView.selectedRow
        guard row >= 0, row < filtered.count else { return }
        let clip = filtered[row]
        let mods = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let mode: Paster.PasteMode
        if mods.contains(.option) {
            mode = .plain
        } else if mods.contains(.command) {
            mode = .posixPath
        } else {
            mode = .rich
        }
        let target = targetApp
        hide()
        Paster.select(clip.id, mode: mode, into: target, store: store, monitor: monitor,
                      auto: prefs.pasteAutoAfterSelect)
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let list = filtered
        guard row < list.count else { return nil }
        let clip = list[row]

        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        var label = clip.displayTitle
        if !query.isEmpty, clip.expiresAt == nil, !label.localizedStandardContains(query),
           clip.kind != .filenames, let text = clip.text, let match = text.localizedStandardRange(of: query) {
            let start = text.index(match.lowerBound, offsetBy: -18, limitedBy: text.startIndex) ?? text.startIndex
            label = (start == text.startIndex ? "" : "…") + ClipboardIO.normalizedPreview(String(text[start...]))
        }
        let titleText = NSMutableAttributedString(string: label)
        if !query.isEmpty, clip.expiresAt == nil, let range = label.localizedStandardRange(of: query) {
            titleText.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(range, in: label))
        }
        let breakMode: NSLineBreakMode = clip.kind == .filenames ? .byTruncatingMiddle : .byTruncatingTail
        if let cell = tableView.makeView(withIdentifier: .init("clip-cell"), owner: self) as? NSTableCellView {
            cell.toolTip = clip.sourceBundle
            cell.textField?.attributedStringValue = titleText
            cell.textField?.lineBreakMode = breakMode
            (cell.subviews.last as? NSTextField)?.stringValue = detailLine(clip)
            return cell
        }
        let cell = NSTableCellView()
        cell.toolTip = clip.sourceBundle
        cell.identifier = NSUserInterfaceItemIdentifier("clip-cell")
        let title = NSTextField(labelWithAttributedString: titleText)
        title.font = .systemFont(ofSize: 12)
        title.textColor = .labelColor
        title.lineBreakMode = breakMode
        cell.textField = title
        title.maximumNumberOfLines = 1
        let detail = NSTextField(labelWithString: detailLine(clip))
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail

        cell.addSubview(title)
        cell.addSubview(detail)
        title.translatesAutoresizingMaskIntoConstraints = false
        detail.translatesAutoresizingMaskIntoConstraints = false
        cell.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 5),
            detail.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
        ])
        return cell
    }

    private func detailLine(_ clip: Clip) -> String {
        var parts: [String] = []
        switch clip.kind {
        case .string: parts.append(String(localized: "clip.text"))
        case .filenames: parts.append(String(localized: "clip.files"))
        default: parts.append(clip.kind.rawValue.uppercased())
        }
        if clip.expiresAt != nil { parts.append(String(localized: "temporary.label")) }
        if let source = clip.sourceBundle { parts.append(appName(source)) }
        parts.append(clip.lastUsedAt.formatted(date: .numeric, time: .shortened))
        return parts.joined(separator: " · ")
    }

    /// Правый клик по строке — контекстное меню (§9 Фаза 3).
    private func handleRightClick(_ event: NSEvent) -> Bool {
        let point = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: point)
        guard row >= 0, row < filtered.count else { return false }
        let clip = filtered[row]

        let menu = NSMenu()
        if clip.canSaveSnippet {
            let save = NSMenuItem(title: String(localized: "Save as Snippet…"),
                                  action: #selector(saveAsSnippet(_:)), keyEquivalent: "")
            save.target = self
            save.representedObject = clip
            menu.addItem(save)
        }
	        let del = NSMenuItem(title: String(localized: "Delete"), action: #selector(deleteClip(_:)), keyEquivalent: "")
        del.target = self
        del.tag = Int(clip.id)
        menu.addItem(del)
        if let bundle = clip.sourceBundle, !bundle.isEmpty {
	            let never = NSMenuItem(
	                title: String(format: String(localized: "never.save.from"), appName(bundle)),
	                action: #selector(blockSource(_:)), keyEquivalent: "")
            never.target = self
            never.representedObject = bundle
            menu.addItem(never)
        }
        // point уже в координатах tableView — без повторного конверта
        // (двойной конверт уводил меню в низ экрана)
        menu.popUp(positioning: nil, at: point, in: tableView)
        return true
    }

    @objc private func saveAsSnippet(_ sender: NSMenuItem) {
        guard let clip = sender.representedObject as? Clip else { return }
        SnippetSaver.save(clip.id, store: store)
    }

    @objc private func deleteClip(_ sender: NSMenuItem) {
        let id = Int64(sender.tag)
        let store = store
        Task { @MainActor in
            do { try await store.delete(id: id) }
            catch { Toast.show(String(localized: "change.failed")); return }
            NotificationCenter.default.post(name: .clipsDidChange, object: nil)
        }
    }

    /// Дописывает bundle id в security.blockedSources, действует без
    /// перезапуска (§9 Фаза 3).
    @objc private func blockSource(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? String else { return }
        let current = prefs.blockedSources
        guard !current.contains(bundle) else { return }
        prefs.setBlockedSources(current + [bundle])
        NotificationCenter.default.post(name: .blockedSourcesDidChange, object: nil)
        Log.monitor.notice("источник добавлен в чёрный список: \(bundle, privacy: .private)")
    }
}
