import AppKit
import ServiceManagement

@MainActor
public final class SettingsWindowController: NSObject, NSToolbarDelegate {
    public enum Tab: String, CaseIterable {
        case general, snippets, security, about

        var id: NSToolbarItem.Identifier { .init(rawValue) }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .snippets: "text.quote"
            case .security: "lock.shield"
            case .about: "info.circle"
            }
        }
    }

    private let store: ClipStore
    private let snippetsStore: SnippetStore
    private let prefs: Prefs
    private var window: NSWindow?
    private var tabView: NSTabView?
    private var snippetsTab: SnippetsTab?

    // General
    private var loginSwitch: NSSwitch!
    private var mouseSwitch: NSSwitch!
    private var autoPasteSwitch: NSSwitch!
    private var keepLastField: NSTextField!
    private var expireDaysField: NSTextField!
    private var inlineCountField: NSTextField!
    private var durationPopup: NSPopUpButton!
    private var batteryField: NSTextField!

    // Security
    private var blockedTable: NSTableView!
    private var blockedData: [(bundle: String, name: String, icon: NSImage?)] = []
    private var addButton: NSButton!
    private var secretsSwitch: NSSwitch!
    private var secretTTLField: NSTextField!
    private var blockedScrollHeight: NSLayoutConstraint!

    private var blockedObserver: NSObjectProtocol?

    private static let durations: [(String, Int)] =
        [(String(localized: "30 min"), 1800), (String(localized: "1 hour"), 3600),
         (String(localized: "2 hours"), 7200), (String(localized: "5 hours"), 18_000)]

    public init(store: ClipStore, snippetsStore: SnippetStore, prefs: Prefs) {
        self.store = store
        self.snippetsStore = snippetsStore
        self.prefs = prefs
        super.init()
        blockedObserver = NotificationCenter.default.addObserver(forName: .blockedSourcesDidChange,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, self.window != nil { self.reloadBlocked() }
            }
        }
    }

    func canQuit() -> Bool {
        snippetsTab?.canDiscard() ?? true
    }

    public func show(tab: Tab? = nil) {
        if window == nil { build() }
        window?.makeFirstResponder(nil)
        syncFromPrefs()
        if let snippetsTab {
            Task { @MainActor in await snippetsTab.reload() }
        }
        select(tab ?? prefs.settingsPane.flatMap(Tab.init(rawValue:)) ?? .general)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Ревизия 18: инлайн-редактор вместо диалогов — открыть таб Snippets
    /// и начать добавление с предзаполнением (правый клик по клипу
    /// в меню и в поиске). Категория-приёмник — выделенная слева.
    public func beginSnippetAdd(title: String, content: String) {
        show(tab: .snippets)
        snippetsTab?.beginAdd(title: title, content: content)
    }

    // MARK: - Сборка

    private func build() {
        let tabView = NSTabView()
        tabView.tabViewType = .noTabsNoBorder

        let general = NSTabViewItem(identifier: Tab.general.rawValue)
        general.label = String(localized: "General")
        general.view = hosted(buildGeneralTab())
        tabView.addTabViewItem(general)

        let snippetsItem = NSTabViewItem(identifier: Tab.snippets.rawValue)
        snippetsItem.label = String(localized: "Snippets")
        let snippetsTab = SnippetsTab(store: snippetsStore)
        self.snippetsTab = snippetsTab
        snippetsItem.view = hosted(snippetsTab.root)
        tabView.addTabViewItem(snippetsItem)

        let security = NSTabViewItem(identifier: Tab.security.rawValue)
        security.label = String(localized: "Security")
        security.view = hosted(buildSecurityTab())
        tabView.addTabViewItem(security)

        let about = NSTabViewItem(identifier: Tab.about.rawValue)
        about.label = String(localized: "About")
        about.view = hosted(buildAboutTab())
        tabView.addTabViewItem(about)

        self.tabView = tabView
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 506),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = tabView
        let toolbar = NSToolbar(identifier: "settings")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.allowsDisplayModeCustomization = false
        toolbar.displayMode = .iconAndLabel
        w.toolbarStyle = .preference
        w.toolbar = toolbar
        w.center()
        window = w
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Tab.allCases.map(\.id)
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                        willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = Tab(rawValue: id.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = tabView?.tabViewItems.first { $0.identifier as? String == tab.rawValue }?.label ?? ""
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: item.label)
        item.isBordered = false
        item.target = self
        item.action = #selector(changePane)
        return item
    }

    @objc private func changePane(_ sender: NSToolbarItem) {
        if let tab = Tab(rawValue: sender.itemIdentifier.rawValue) { select(tab) }
    }

    private func select(_ tab: Tab) {
        window?.makeFirstResponder(nil)
        tabView?.selectTabViewItem(withIdentifier: tab.rawValue)
        window?.toolbar?.selectedItemIdentifier = tab.id
        window?.title = tabView?.selectedTabViewItem?.label ?? ""
        prefs.settingsPane = tab.rawValue
        window?.recalculateKeyViewLoop()
    }

    /// NSTabView сайзит view таба фреймом, а auto-layout-вью с констрейнтами,
    /// ссылающимися на неё саму (scroll: document.width == scroll.width),
    /// схлопывается в ноль. Поэтому контент каждого таба заворачиваем
    /// в frame-based контейнер: контейнер тянется фреймом, контент —
    /// autoresizingMask.
    private func hosted(_ content: NSView) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 604, height: 410))
        content.translatesAutoresizingMaskIntoConstraints = true
        content.frame = container.bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
        return container
    }

    /// Документ скролла — flipped: когда контент короче видимой области,
    /// он прижат к верху, а не к низу (иначе дыра сверху).
    private final class FlippedDoc: NSView {
        override var isFlipped: Bool { true }
    }

    /// Вертикальный стек в скролле — паттерн дотабового окна настроек.
    /// Ширина документа равна ширине скролла, чтобы полноширинные
    /// контролы можно было прижать к документу.
    private func makeScrollStack(alignment: NSLayoutConstraint.Attribute = .leading)
        -> (scroll: NSScrollView, stack: NSStackView, document: NSView) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = alignment
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 32, bottom: 22, right: 32)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedDoc()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        // Фрейм скролла ведёт hosted-контейнер (autoresizing), не auto-layout
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        return (scroll, stack, document)
    }

    private func group(_ title: String, symbol: String, color: NSColor,
                       action: NSButton? = nil, rows: [NSView], in stack: NSStackView) {
        func append(_ view: NSView) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -64).isActive = true
        }
        if !stack.arrangedSubviews.isEmpty {
            let rule = Interface.separator()
            append(rule)
            stack.setCustomSpacing(16, after: rule)
        }
        let icon = Interface.symbol(symbol, color: color)
        icon.widthAnchor.constraint(equalToConstant: 26).isActive = true
        let heading = NSStackView(views: [icon, Interface.heading(title), NSView()])
        heading.alignment = .centerY
        if let action { heading.addArrangedSubview(action) }
        append(heading)
        let body = NSStackView()
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 10
        body.edgeInsets = NSEdgeInsets(top: 0, left: 34, bottom: 0, right: 0)
        append(body)
        for row in rows {
            body.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -34).isActive = true
        }
        stack.setCustomSpacing(18, after: body)
    }

    private func hint(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .preferredFont(forTextStyle: .callout)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func row(_ caption: String, _ control: NSControl, detail: String? = nil,
                     range: String? = nil, unit: String? = nil) -> NSStackView {
        let title = NSTextField(wrappingLabelWithString: caption)
        let labels = NSStackView(views: [title])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        if let detail { labels.addArrangedSubview(hint(detail)) }
        let line = NSStackView(views: [labels])
        labels.setContentHuggingPriority(.init(1), for: .horizontal)
        line.addArrangedSubview(NSView())
        line.spacing = 10
        line.alignment = .centerY
        line.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        if let range {
            let limits = NSTextField(labelWithString: range)
            limits.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            limits.textColor = .secondaryLabelColor
            line.addArrangedSubview(limits)
        }
        line.addArrangedSubview(control)
        control.setAccessibilityLabel([caption, unit].compactMap { $0 }.joined(separator: ", "))
        control.setAccessibilityHelp(detail ?? range)
        if let unit {
            let suffix = NSTextField(labelWithString: unit)
            suffix.widthAnchor.constraint(equalToConstant: 36).isActive = true
            line.addArrangedSubview(suffix)
        }
        return line
    }

    private func numberField(value: Int) -> NSTextField {
        let field = NSTextField(string: String(value))
        field.delegate = self
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.widthAnchor.constraint(equalToConstant: 66).isActive = true
        return field
    }

    private func toggle(_ action: Selector) -> NSSwitch {
        let control = NSSwitch()
        control.target = self
        control.action = action
        return control
    }

    private func buildGeneralTab() -> NSView {
        let (scroll, stack, _) = makeScrollStack()
        loginSwitch = toggle(#selector(toggleLogin))
        mouseSwitch = toggle(#selector(toggleMouse))
        autoPasteSwitch = toggle(#selector(toggleAutoPaste))
        group(String(localized: "settings.behavior"), symbol: "cursorarrow.click", color: .systemIndigo, rows: [
            row(String(localized: "Launch at Login"), loginSwitch),
            row(String(localized: "Middle mouse button → right ⌘"), mouseSwitch),
            row(String(localized: "Paste immediately after selecting (⌘V)"), autoPasteSwitch,
                detail: String(localized: "settings.paste.hint"))
        ], in: stack)

        keepLastField = numberField(value: prefs.historyLimit)
        expireDaysField = numberField(value: prefs.historyExpireDays)
        inlineCountField = numberField(value: prefs.menuInlineCount)
        let clear = NSButton(title: String(localized: "Clear All History…"), target: self,
                             action: #selector(clearHistory))
        clear.hasDestructiveAction = true
        clear.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        clear.imagePosition = .imageLeading
        group(String(localized: "History"), symbol: "clock.arrow.circlepath", color: .systemBlue, action: clear, rows: [
            row(String(localized: "Keep last (10…500)"), keepLastField, range: "10–500", unit: String(localized: "unit.items")),
            row(String(localized: "Delete after days (1…365)"), expireDaysField, range: "1–365",
                unit: String(localized: "unit.days")),
            row(String(localized: "Show in menu (5…30)"), inlineCountField, range: "5–30", unit: String(localized: "unit.items"))
        ], in: stack)

        durationPopup = NSPopUpButton()
        for (label, _) in Self.durations { durationPopup.addItem(withTitle: label) }
        durationPopup.target = self
        durationPopup.action = #selector(durationChanged)
        batteryField = numberField(value: prefs.awakeBatteryThreshold)
        group(String(localized: "settings.awake"), symbol: "cup.and.saucer.fill", color: .systemOrange, rows: [
            row(String(localized: "Icon toggle duration"), durationPopup),
            row(String(localized: "Turn off below battery % (5…100)"), batteryField, range: "5–100", unit: "%")
        ], in: stack)
        return scroll
    }

    private let noBlockedApps = NSTextField(labelWithString: String(localized: "security.none"))

    private func buildSecurityTab() -> NSView {
        let (scroll, stack, _) = makeScrollStack()
        blockedTable = makeBlockedTable()
        blockedTable.setAccessibilityLabel(String(localized: "security.blocked.header"))
        let list = NSScrollView()
        list.documentView = blockedTable
        list.hasVerticalScroller = true
        list.drawsBackground = false
        blockedTable.backgroundColor = .clear
        blockedScrollHeight = list.heightAnchor.constraint(equalToConstant: 120)
        blockedScrollHeight.isActive = true
        noBlockedApps.textColor = .secondaryLabelColor
        let apps = NSStackView(views: [list, noBlockedApps])
        apps.orientation = .vertical
        apps.alignment = .leading
        list.widthAnchor.constraint(equalTo: apps.widthAnchor).isActive = true
        addButton = NSButton(title: String(localized: "+ Add running app…"), target: self,
                             action: #selector(addBlockedApp))
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addButton.imagePosition = .imageLeading
        group(String(localized: "security.blocked.header"), symbol: "hand.raised.fill", color: .systemIndigo, action: addButton, rows: [
            hint(String(localized: "security.blocked.hint")), apps
        ], in: stack)

        secretsSwitch = toggle(#selector(toggleSecrets))
        secretTTLField = numberField(value: prefs.secretTTLMinutes)
        group(String(localized: "security.secrets.header"), symbol: "lock.shield.fill", color: .systemGreen, rows: [
            row(String(localized: "security.secrets.toggle"), secretsSwitch),
            row(String(localized: "security.ttl"), secretTTLField,
                range: "5–1440", unit: String(localized: "unit.minutes")),
            hint(String(localized: "security.secrets.hint"))
        ], in: stack)
        return scroll
    }

    private func makeBlockedTable() -> NSTableView {
        let table = NSTableView()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 42
        table.style = .fullWidth
        return table
    }

    // MARK: - Таб About

    private func buildAboutTab() -> NSView {
        let (scroll, stack, _) = makeScrollStack(alignment: .centerX)
        stack.spacing = 8
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 76).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 76).isActive = true
        icon.setAccessibilityHidden(true)
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(Interface.heading(String(localized: "ClipMouse"), size: 26))
        stack.addArrangedSubview(NSTextField(labelWithString: String(localized: "about.tagline")))
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let github = NSButton(title: String(localized: "GitHub"), target: self, action: #selector(openRepo))
        github.bezelStyle = .rounded
        github.controlSize = .small
        github.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)
        github.imagePosition = .imageTrailing
        let info = NSStackView(views: [
            hint(String(format: String(localized: "about.version"), version) + "  ·  " + String(localized: "MIT License")),
            github
        ])
        stack.addArrangedSubview(info)
        stack.setCustomSpacing(16, after: info)
        let shortcuts: [(String, String, String)] = [
            ("clock.arrow.circlepath", String(localized: "about.shortcuts.history"), "⇧⌘V"),
            ("text.quote", String(localized: "about.shortcuts.snippets"), "⇧⌘B"),
            ("gearshape", String(localized: "about.shortcuts.settings"), "⌘,"),
            ("text.alignleft", String(localized: "about.shortcuts.plain"), String(localized: "about.keys.plain")),
            ("folder", String(localized: "about.shortcuts.posix"), String(localized: "about.keys.posix")),
            ("doc.badge.plus", String(localized: "about.shortcuts.saveSnippet"), String(localized: "about.keys.save")),
            ("cup.and.saucer", String(localized: "about.shortcuts.awake"), String(localized: "about.keys.awake"))
        ]
        let rows = shortcuts.map { symbol, description, shortcut in
            let icon = Interface.symbol(symbol, color: .secondaryLabelColor, size: 13)
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let row = NSStackView(views: [icon, NSTextField(labelWithString: description), NSView(), Interface.key(shortcut)])
            row.alignment = .centerY
            return row
        }
        group(String(localized: "about.shortcuts.header"), symbol: "keyboard", color: .systemIndigo, rows: rows, in: stack)
        return scroll
    }

    // MARK: - Синхронизация

    private func syncFromPrefs() {
        loginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
        mouseSwitch.state = prefs.mouseEnabled ? .on : .off
        autoPasteSwitch.state = prefs.pasteAutoAfterSelect ? .on : .off
        keepLastField.stringValue = String(prefs.historyLimit)
        expireDaysField.stringValue = String(prefs.historyExpireDays)
        inlineCountField.stringValue = String(prefs.menuInlineCount)
        batteryField.stringValue = String(prefs.awakeBatteryThreshold)
        secretsSwitch.state = prefs.temporarySecretsEnabled ? .on : .off
        secretTTLField.isEnabled = prefs.temporarySecretsEnabled
        secretTTLField.stringValue = String(prefs.secretTTLMinutes)
        if let idx = Self.durations.firstIndex(where: { $0.1 == prefs.awakeDefaultDuration }) {
            durationPopup.selectItem(at: idx)
        }
        reloadBlocked()
    }

    private func reloadBlocked() {
        blockedData = prefs.blockedSources.map { bundle in
            var name = bundle
            var icon: NSImage?
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                name = (url.lastPathComponent as NSString).deletingPathExtension
                icon = NSWorkspace.shared.icon(forFile: url.path)
                icon?.size = NSSize(width: 26, height: 26)
            }
            return (bundle, name, icon)
        }
        blockedTable.reloadData()
        noBlockedApps.isHidden = !blockedData.isEmpty
        blockedTable.enclosingScrollView?.isHidden = blockedData.isEmpty
        let pitch = blockedTable.rowHeight + blockedTable.intercellSpacing.height
        blockedScrollHeight.constant = min(180, max(pitch, CGFloat(blockedData.count) * pitch))
    }

    // MARK: - Действия

    @objc private func openRepo() {
        NSWorkspace.shared.open(URL(string: "https://github.com/zeklop/clipmouse")!)
    }

    @objc private func toggleLogin() {
        let on = loginSwitch.state == .on
        do {
            if on {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    loginSwitch.state = .off
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.app.error("SMAppService: \(error.localizedDescription, privacy: .public)")
            loginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
            // Молчаливый откат галочки — тупик «приложение сломано»:
            // показываем причину и подсказку (ревью публикации)
            let alert = NSAlert()
            alert.messageText = String(localized: "Launch at Login failed")
            alert.informativeText = error.localizedDescription
                + "\n\n" + String(localized: "login.failed.hint")
            alert.runModal()
        }
    }

    /// Ревью публикации: тоггл ремапа применяется сразу, а не после
    /// перезапуска. Колбэк подключает main (start/stop + статус в меню).
    var onMouseToggle: ((Bool) -> Void)?

    @objc private func toggleMouse() {
        let on = mouseSwitch.state == .on
        prefs.setMouseEnabled(on)
        onMouseToggle?(on)
    }

    @objc private func toggleAutoPaste() {
        prefs.setPasteAutoAfterSelect(autoPasteSwitch.state == .on)
    }

    /// Ревизия 15: тумблер временного хранения секретов; поле TTL
    /// дизейблится вместе с тумблером.
    @objc private func toggleSecrets() {
        let on = secretsSwitch.state == .on
        prefs.setTemporarySecretsEnabled(on)
        secretTTLField.isEnabled = on
    }

    @objc private func durationChanged() {
        let idx = durationPopup.indexOfSelectedItem
        guard idx >= 0, idx < Self.durations.count else { return }
        prefs.setAwakeDefaultDuration(Self.durations[idx].1)
    }

    static func clearAlert(count: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear History")
        alert.informativeText = String(format: String(localized: "clear.history.confirm"), count)
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        return alert
    }

    /// Очистка истории: алерт с числом записей, дамп в Backups (3 последних),
    /// физическое удаление (§9 Фаза 1 + ревизия 9: живёт в настройках).
    @objc private func clearHistory() {
        let store = store
        Task { @MainActor in
            do {
                let snapshot = try await store.clearSnapshot()
                guard !snapshot.isEmpty else { Toast.show(String(localized: "History is empty")); return }
                let alert = Self.clearAlert(count: snapshot.count)
                guard alert.runModal() == .alertSecondButtonReturn else { return }
                let directory = URL(fileURLWithPath: ClipStore.defaultDatabasePath())
                    .deletingLastPathComponent().appendingPathComponent("Backups")
                try await store.clearAll(confirming: snapshot, directory: directory)
                NotificationCenter.default.post(name: .clipsDidChange, object: nil)
            } catch {
                let alert = NSAlert()
                alert.messageText = String(localized: "clear.failed")
                alert.runModal()
            }
        }
    }

    @objc private func addBlockedApp() {
        let menu = NSMenu()
        let seen = NSMutableSet()
        let running = NSWorkspace.shared.runningApplications.filter { app in
            guard let bid = app.bundleIdentifier,
                  bid != "dev.zeklop.clipmouse",
                  app.activationPolicy == .regular,
                  !seen.contains(bid) else { return false }
            seen.add(bid)
            return true
        }
        for app in running.prefix(30) {
            let item = NSMenuItem(title: app.localizedName ?? app.bundleIdentifier ?? "?",
                                  action: #selector(blockPicked), keyEquivalent: "")
            item.target = self
            item.representedObject = app.bundleIdentifier
            item.state = prefs.blockedSources.contains(app.bundleIdentifier ?? "") ? .on : .off
            item.image = app.icon
            item.image?.size = NSSize(width: 16, height: 16)
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: .zero, in: addButton)
    }

    @objc private func blockPicked(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? String else { return }
        var list = prefs.blockedSources
        guard !list.contains(bundle) else { return }
        list.append(bundle)
        prefs.setBlockedSources(list)
        reloadBlocked()
    }

    /// Кнопка «−» в строке таблицы — убрать приложение из списка.
    @objc private func removeBlockedRow(_ sender: NSButton) {
        let row = blockedTable.row(for: sender)
        guard row >= 0, row < blockedData.count else { return }
        var list = prefs.blockedSources
        let bundle = blockedData[row].bundle
        list.removeAll { $0 == bundle }
        prefs.setBlockedSources(list)
        reloadBlocked()
    }
}

// MARK: - Делегат числовых полей: применение при уходе фокуса

extension SettingsWindowController: NSTextFieldDelegate {
    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let value = Int(field.stringValue.trimmingCharacters(in: .whitespaces))
        let limit = prefs.historyLimit, days = prefs.historyExpireDays
        if let value, (field === keepLastField && value < limit) || (field === expireDaysField && value < days) {
            let alert = NSAlert()
            alert.messageText = String(localized: "history.reduce")
            alert.informativeText = String(localized: "history.warning")
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.addButton(withTitle: String(localized: "history.apply")).hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else {
                field.stringValue = String(field === keepLastField ? limit : days)
                return
            }
        }
        switch field {
        case keepLastField:
            prefs.setHistoryLimit(value ?? limit)
            field.stringValue = String(prefs.historyLimit)
        case expireDaysField:
            prefs.setHistoryExpireDays(value ?? days)
            field.stringValue = String(prefs.historyExpireDays)
        case inlineCountField:
            prefs.setMenuInlineCount(value ?? prefs.menuInlineCount)
            field.stringValue = String(prefs.menuInlineCount)
            NotificationCenter.default.post(name: .clipsDidChange, object: nil)
        case batteryField:
            prefs.setAwakeBatteryThreshold(value ?? prefs.awakeBatteryThreshold)
            field.stringValue = String(prefs.awakeBatteryThreshold)
        case secretTTLField:
            prefs.setSecretTTLMinutes(value ?? prefs.secretTTLMinutes)
            field.stringValue = String(prefs.secretTTLMinutes)
        default: return
        }
        guard limit != prefs.historyLimit || days != prefs.historyExpireDays else { return }
        Task {
            do {
                try await store.applyHistorySettings()
                NotificationCenter.default.post(name: .clipsDidChange, object: nil)
            } catch { Toast.show(String(localized: "change.failed")) }
        }
    }
}

// MARK: - NSTableView (заблокированные источники)

extension SettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {

    public func numberOfRows(in tableView: NSTableView) -> Int {
        blockedData.count
    }

    public func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard row < blockedData.count else { return nil }
        let entry = blockedData[row]
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.image = entry.icon ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: entry.name)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.toolTip = entry.bundle
        label.translatesAutoresizingMaskIntoConstraints = false
        let remove = NSButton(title: "−", target: self, action: #selector(removeBlockedRow(_:)))
        remove.bezelStyle = .rounded
        remove.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: nil)
        remove.imagePosition = .imageOnly
        remove.isBordered = false
        remove.translatesAutoresizingMaskIntoConstraints = false
        remove.toolTip = String(localized: "Remove from the list")
        // VoiceOver читает смысл действия, а не «minus» (ревизия 19)
        remove.setAccessibilityLabel(String(localized: "Remove from the list") + " — " + entry.name)
        cell.addSubview(icon)
        cell.addSubview(label)
        cell.addSubview(remove)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 26),
            icon.heightAnchor.constraint(equalToConstant: 26),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: remove.leadingAnchor, constant: -8),
            remove.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            remove.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}
