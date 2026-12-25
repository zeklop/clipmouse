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
        actionButton.isEnabled = false
        scope.stringValue = ""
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
            if clip.expiresAt == nil, clip.preview.localizedStandardContains(query) { return true }
            if let source = clip.sourceBundle, source.localizedStandardContains(query) || appName(source).localizedStandardContains(query) { return true }
            guard clip.expiresAt == nil, let text = clip.text else { return false }
            return text.localizedStandardContains(query)
        }
    }

    // MARK: - UI

    private func buildUI() {
        let field = NSSearchField()
        field.placeholderString = String(localized: "Search clipboard history")
        field.controlSize = .large
        field.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        field.font = .systemFont(ofSize: 17)
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel(String(localized: "search.title"))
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
        table.rowHeight = 56
        table.setAccessibilityLabel(String(localized: "History"))
        table.doubleAction = #selector(chooseRow)
        table.target = self
        table.style = .inset
        table.backgroundColor = .clear
        self.tableView = table

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        let empty = NSTextField(wrappingLabelWithString: "")
        empty.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        empty.font = .preferredFont(forTextStyle: .headline)
        empty.alignment = .center
        empty.maximumNumberOfLines = 0
        empty.preferredMaxLayoutWidth = 280
        empty.lineBreakMode = .byWordWrapping
        empty.isHidden = true
        self.emptyLabel = empty

        let root = NSView(frame: panel.contentView!.bounds)
        let keys = NSTextField(labelWithString: String(localized: "search.keys"))
        keys.textColor = .secondaryLabelColor
        keys.font = .systemFont(ofSize: 12, weight: .medium)
        actionButton.target = self
        actionButton.action = #selector(chooseRow)
        actionButton.image = NSImage(systemSymbolName: "return", accessibilityDescription: nil)
        actionButton.imagePosition = .imageTrailing
        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .regular
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let footer = NSStackView(views: [keys, NSView(), actionButton])
        footer.spacing = 4
        let rule = Interface.separator()
        for view in [footer, rule, scope] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        scope.textColor = .secondaryLabelColor
        scope.font = .systemFont(ofSize: 12, weight: .semibold)
        root.addSubview(emptyIcon)
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyIcon.contentTintColor = .secondaryLabelColor
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
        emptyIcon.isHidden = true
        emptyIcon.setAccessibilityHidden(true)
        field.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(field)
        root.addSubview(scroll)
        root.addSubview(empty)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scope.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 4),
            scope.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: scope.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rule.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            rule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 10),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            empty.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -48),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: 20),
            emptyIcon.bottomAnchor.constraint(equalTo: empty.topAnchor, constant: -10),
            emptyIcon.centerXAnchor.constraint(equalTo: empty.centerXAnchor),
            emptyIcon.widthAnchor.constraint(equalToConstant: 30),
            emptyIcon.heightAnchor.constraint(equalToConstant: 30)
        ])
        panel.contentView = root
        panel.initialFirstResponder = field
    }

    private var emptyLabel: NSTextField!
    private let emptyIcon = NSImageView()
    private let scope = NSTextField(labelWithString: "")
    private let actionButton = NSButton()

    private func updateEmptyState() {
        emptyLabel.isHidden = !filtered.isEmpty
        let recent = searchField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        emptyIcon.isHidden = emptyLabel.isHidden
        emptyIcon.image = NSImage(systemSymbolName: loadingFailed ? "exclamationmark.triangle" :
                                    (recent ? "clipboard" : "magnifyingglass"), accessibilityDescription: nil)
        let heading = recent ? String(localized: "search.recent") : String(localized: "search.matches")
        scope.stringValue = filtered.isEmpty ? "" : String(format: heading, filtered.count)
        actionButton.title = prefs.pasteAutoAfterSelect ? String(localized: "search.paste") : String(localized: "search.copy")
        actionButton.isEnabled = !filtered.isEmpty && tableView.selectedRow >= 0
        emptyIcon.contentTintColor = loadingFailed ? .systemOrange : .secondaryLabelColor
        emptyLabel.stringValue = loadingFailed ? String(localized: "history.failed") : recent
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

    public func tableViewSelectionDidChange(_ notification: Notification) {
        actionButton.isEnabled = filtered.indices.contains(tableView.selectedRow)
    }

    private func select(_ row: Int) {
        guard filtered.indices.contains(row) else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        actionButton.isEnabled = true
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
        guard filtered.indices.contains(row) else { return nil }
        let clip = filtered[row]

        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        var label = clip.displayTitle
        if !query.isEmpty, clip.expiresAt == nil, !label.localizedStandardContains(query),
           clip.kind != .filenames, let text = clip.text, let match = text.localizedStandardRange(of: query) {
            let start = text.index(match.lowerBound, offsetBy: -18, limitedBy: text.startIndex) ?? text.startIndex
            label = (start == text.startIndex ? "" : "…") + ClipboardIO.normalizedPreview(String(text[start...]))
        }
        let id = NSUserInterfaceItemIdentifier("clip-cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? ResultCell ?? ResultCell()
        cell.identifier = id
        cell.toolTip = clip.sourceBundle
        if let image = Interface.sourceIcon(clip) {
            cell.imageView?.contentTintColor = nil
            cell.imageView?.image = image
        } else {
            cell.imageView?.contentTintColor = .secondaryLabelColor
            cell.imageView?.image = NSImage(systemSymbolName: clip.symbolName, accessibilityDescription: nil)
        }
        cell.textField?.attributedStringValue = highlighted(label, query: clip.expiresAt == nil ? query : "",
            mode: clip.kind == .filenames ? .byTruncatingMiddle : .byTruncatingTail)
        cell.detail.attributedStringValue = highlighted(detailLine(clip), query: query)
        cell.time.stringValue = clip.lastUsedAt.formatted(date: Calendar.current.isDateInToday(clip.lastUsedAt)
            ? .omitted : .numeric, time: .shortened)
        return cell
    }

    private func highlighted(_ text: String, query: String, mode: NSLineBreakMode = .byTruncatingTail) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        let result = NSMutableAttributedString(string: text, attributes: [.paragraphStyle: style])
        if !query.isEmpty, let match = text.localizedStandardRange(of: query) {
            result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue,
                                range: NSRange(match, in: text))
        }
        return result
    }

    private final class ResultCell: NSTableCellView {
        let detail = NSTextField(labelWithString: "")
        let time = NSTextField(labelWithString: "")

        init() {
            super.init(frame: .zero)
            let icon = NSImageView()
            imageView = icon
            icon.contentTintColor = .secondaryLabelColor
            icon.imageScaling = .scaleProportionallyDown
            let title = NSTextField(labelWithString: "")
            textField = title
            title.font = .systemFont(ofSize: 14, weight: .medium)
            for label in [detail, time] {
                label.font = .preferredFont(forTextStyle: .callout)
                label.textColor = .secondaryLabelColor
            }
            for label in [title, detail] {
                label.maximumNumberOfLines = 1
                label.cell?.truncatesLastVisibleLine = true
                label.lineBreakMode = .byTruncatingTail
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            time.setContentCompressionResistancePriority(.required, for: .horizontal)
            for view in [icon, title, detail, time] {
                addSubview(view)
                view.translatesAutoresizingMaskIntoConstraints = false
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 32),
                icon.heightAnchor.constraint(equalToConstant: 32),
                title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
                title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                title.bottomAnchor.constraint(equalTo: centerYAnchor),
                detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                detail.trailingAnchor.constraint(equalTo: time.leadingAnchor, constant: -8),
                detail.topAnchor.constraint(equalTo: centerYAnchor, constant: 3),
                time.trailingAnchor.constraint(equalTo: title.trailingAnchor),
                time.firstBaselineAnchor.constraint(equalTo: detail.firstBaselineAnchor)
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    private func detailLine(_ clip: Clip) -> String {
        var parts: [String] = []
        switch clip.kind {
        case .string: parts.append(String(localized: "clip.text"))
        case .filenames: parts.append(String(localized: "clip.files"))
        default: parts.append(clip.kind.rawValue.uppercased())
        }
        if let source = clip.sourceBundle { parts.insert(appName(source), at: 0) }
        return parts.joined(separator: " · ")
    }

    /// Правый клик по строке — контекстное меню (§9 Фаза 3).
    private func handleRightClick(_ event: NSEvent) -> Bool {
        let point = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: point)
        guard row >= 0, row < filtered.count else { return false }
        let clip = filtered[row]

        select(row)
        let menu = contextMenu(for: clip)
        menu.popUp(positioning: nil, at: point, in: tableView)
        return true
    }

    private func contextMenu(for clip: Clip) -> NSMenu {
        let menu = NSMenu()
        if clip.canSaveSnippet {
            let save = NSMenuItem(title: String(localized: "Save as Snippet…"),
                                  action: #selector(saveAsSnippet(_:)), keyEquivalent: "")
            save.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)
            save.target = self
            save.representedObject = clip
            menu.addItem(save)
        }
        let del = NSMenuItem(title: String(localized: "Delete"), action: #selector(deleteClip(_:)), keyEquivalent: "")
        del.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        del.target = self
        del.tag = Int(clip.id)
        menu.addItem(del)
        if let bundle = clip.sourceBundle, !bundle.isEmpty {
            let never = NSMenuItem(
                title: String(format: String(localized: "never.save.from"), appName(bundle)),
                action: #selector(blockSource(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            never.image = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: nil)
            never.target = self
            never.representedObject = bundle
            menu.addItem(never)
        }
        return menu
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
