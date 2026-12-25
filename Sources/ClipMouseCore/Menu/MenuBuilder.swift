import AppKit
import ImageIO

/// Сборка NSMenu (§8.2). Строки локализованы через String(localized:) / Localizable.strings.
/// Меню строится заново на каждый показ из кеша, который обновляет
/// StatusItemController по .clipsDidChange.
@MainActor
public final class MenuBuilder: NSObject {

    private let store: ClipStore
    private let monitor: ClipboardMonitor
    private let snippetsStore: SnippetStore
    private let prefs: Prefs
    /// Тоггл ремапа из настроек — проброс наверх, в main (ревью публикации)
    var onMouseToggle: ((Bool) -> Void)?
    private lazy var settings = {
        let s = SettingsWindowController(store: store, snippetsStore: snippetsStore, prefs: prefs)
        s.onMouseToggle = { [weak self] on in self?.onMouseToggle?(on) }
        return s
    }()

    public var recentClips: [Clip] = []
    public var snippetsByFolder: [(folder: SnippetStore.Folder, items: [SnippetStore.Snippet])] = []
    public var hotkeyError = false
    public weak var awake: AwakeController?
    /// Куда вставлять из меню — фронтом до клика по иконке (§8.4)
    public var pasteTarget: NSRunningApplication?
    /// Статус ремапа: nil — работает, иначе строка в меню (§9 Фаза 4)
    public var mouseStatus: MouseStatus?

    public enum MouseStatus {
        case karabiner   // "Karabiner is running"
        case noAccess    // "Remap off: no accessibility access" + deep-link
    }

    init(store: ClipStore, monitor: ClipboardMonitor, snippetsStore: SnippetStore, prefs: Prefs) {
        self.store = store
        self.monitor = monitor
        self.snippetsStore = snippetsStore
        self.prefs = prefs
        super.init()
        SnippetSaver.onEditRequest = { [weak self] clip in
            self?.settings.beginSnippetAdd(title: clip.expiresAt == nil ? clip.preview : "", content: clip.text ?? "")
        }
    }

    public func build() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 280
        fillHistory(in: menu)
        menu.addItem(.separator())
        addAwakeSection(to: menu)
        addSnippetsSection(to: menu)
        menu.addItem(.separator())
        addFixedBottom(to: menu)
        return menu
    }

    /// Меню только со сниппетами — для хоткея ⌘⇧B.
    public func buildSnippetsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 240
        addSnippetsSection(to: menu)
        return menu
    }

    // MARK: - Секции

    private func fillHistory(in menu: NSMenu) {
        let inline = recentClips.filter { ($0.expiresAt ?? .distantFuture) > Date() }.prefix(max(prefs.menuInlineCount, 0))
        if inline.isEmpty {
            let empty = NSMenuItem(title: String(localized: "History is empty"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for clip in inline {
                menu.addItem(historyItem(for: clip))
            }
            menu.addItem(.separator())
            let hint = NSMenuItem(title: String(localized: "Right-click a clip to save it as a snippet"),
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
    }

    // MARK: - Awake (§9 Фаза 5, §8.2, ревизия 20)

    /// Строка Awake с кнопками 1–5 ч и обратным отсчётом. Остальные интервалы в подменю.
    private weak var awakeRow: AwakeRowView?
    private weak var offItem: NSMenuItem?

    func refreshAwakeRow() {
        offItem?.isEnabled = awake?.isActive ?? false
        if let awakeRow { refreshAwakeRow(awakeRow) }
    }

    private func addAwakeSection(to menu: NSMenu) {
        guard let awake else { return } // Фаза 5 срезана — секции нет

        let row = AwakeRowView(hourSteps: [3600, 7200, 10_800, 14_400, 18_000],
                               activeSeconds: awake.activeDuration,
                               isActive: awake.isActive)
        // начальное значение метки — при создании, не ждать первого тика
        if awake.isActive, let rem = awake.remaining() {
            row.remainingLabel = AwakeController.hmLabel(rem.seconds)
        }
        awakeRow = row
        row.onPick = { [weak self] seconds in
            guard let self, let awake = self.awake else { return }
            awake.enable(seconds: seconds)
        }
        row.onStop = { [weak self] in
            guard let self, let awake = self.awake else { return }
            awake.disable()
        }
        row.onLabel = { [weak self] in
            // промах мимо пилюль при включённом кофеине ничего не делает
            guard let self, let awake = self.awake, !awake.isActive else { return }
            awake.enable(seconds: self.prefs.awakeDefaultDuration)
        }

        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        // NSMenu не автосайзит кастомные view — без явного фрейма пункт
        // схлопывается в ноль; ширина растягивается маской.
        row.frame = NSRect(origin: .zero, size: row.intrinsicContentSize)
        row.autoresizingMask = .width
        item.view = row
        menu.addItem(item)
        // Дополнительные длительности — соседний пункт с подменю (фолбэк §6:
        // popUp из активного tracking по клику из кастомного view не рисуется,
        // подтверждено живьём 13.09.2026). Такое подменю AppKit открывает сам,
        // в том числе по задержке курсора — без клика.
        menu.addItem(otherDurationsItem())

        // Живой отсчёт, пока меню открыто (бессрочный режим — только подсветка)
        if awake.isActive, awake.remaining() != nil {
            startAwakeTick(row: row, menu: menu)
        }

        // два ассерта: выключение в ClipMouse не снимет чужой (§9 Фаза 5)
        if !NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.marci-mh.KeepingYouAwake").isEmpty {
            let kyw = NSMenuItem(title: String(localized: "KeepingYouAwake is running"),
                                 action: nil, keyEquivalent: "")
            kyw.isEnabled = false
            menu.addItem(kyw)
        }
    }

    /// Обновить строку Awake на месте после клика (ревизия 21: меню остаётся
    /// открытым): заливка/стоп/метка по текущему состоянию, тик — под новое
    /// состояние (запустить при активном с остатком, остановить иначе).
    private func refreshAwakeRow(_ row: AwakeRowView) {
        guard let awake else { return }
        let rem = awake.remaining()
        row.updateState(isActive: awake.isActive,
                        activeSeconds: awake.activeDuration,
                        remainingLabel: rem.map { AwakeController.hmLabel($0.seconds) })
        if awake.isActive, rem != nil, let menu = row.enclosingMenuItem?.menu {
            startAwakeTick(row: row, menu: menu)
        } else {
            stopAwakeTick()
        }
    }

    /// Подменю дополнительных длительностей «Другие интервалы ▸» (фолбэк §6):
    /// старое подменю минус часовые — те теперь пилюли в строке Awake.
    /// Отдельный пункт с подменю нативно раскрывается и кликом, и задержкой
    /// курсора; время жизни не управляем.
    private func otherDurationsItem() -> NSMenuItem {
        let more = NSMenuItem(title: String(localized: "awake.otherDurations"),
                              action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        let minutes: [(String, Int)] = [
            (String(localized: "5 min"), 300), (String(localized: "10 min"), 600),
            (String(localized: "15 min"), 900), (String(localized: "30 min"), 1800),
        ]
        for (title, seconds) in minutes {
            let item = NSMenuItem(title: title, action: #selector(awakeDuration(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.tag = seconds
            sub.addItem(item)
        }
        sub.addItem(.separator())
        let indef = NSMenuItem(title: String(localized: "Indefinitely"),
                               action: #selector(awakeDuration(_:)), keyEquivalent: "")
        indef.target = self
        indef.tag = -1
        sub.addItem(indef)
        sub.addItem(.separator())
        let off = NSMenuItem(title: String(localized: "Turn Off"),
                             action: #selector(awakeOff), keyEquivalent: "")
        offItem = off
        off.target = self
        off.isEnabled = awake?.isActive ?? false
        sub.addItem(off)
        more.submenu = sub
        return more
    }

    @objc private func awakeDuration(_ sender: NSMenuItem) {
        let seconds = sender.tag == -1 ? nil : sender.tag
        awake?.enable(seconds: seconds)
    }

    @objc private func awakeOff() {
        awake?.disable()
    }

    // MARK: Живой отсчёт Awake в открытом меню

    private var awakeTickTimer: DispatchSourceTimer?
    private var awakeTickObserver: NSObjectProtocol?

    /// DispatchSourceTimer на main queue: обычный Timer замирает в tracking-режиме
    /// run loop (AGENTS.md), этот — нет. Паттерн как в AwakeController.startPolling.
    /// Период 20 с: метка минутная, отставание до 20 с незаметно, перерисовок в
    /// 20 раз меньше, чем при тике в 1 с.
    private func startAwakeTick(row: AwakeRowView, menu: NSMenu) {
        stopAwakeTick()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 20, repeating: 20)
        t.setEventHandler { [weak self, weak row] in
            MainActor.assumeIsolated { self?.awakeTick(row: row) }
        }
        t.resume()
        awakeTickTimer = t
        awakeTickObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAwakeTick() }
        }
    }

    private func stopAwakeTick() {
        awakeTickTimer?.cancel()
        awakeTickTimer = nil
        if let awakeTickObserver {
            NotificationCenter.default.removeObserver(awakeTickObserver)
            self.awakeTickObserver = nil
        }
    }

    private func awakeTick(row: AwakeRowView?) {
        // Выключили извне (батарея/таймаут PM) — тик больше не нужен
        guard let awake, awake.isActive else {
            stopAwakeTick()
            return
        }
        guard let rem = awake.remaining() else { return } // бессрочный — тик не должен работать
        if rem.seconds <= 0 {
            // Состояние синхронизирует AwakeController.periodicCheck
            stopAwakeTick()
            return
        }
        row?.remainingLabel = AwakeController.hmLabel(rem.seconds)
    }

    /// Секция сниппетов (ревизия 16): управление переехало в настройки
    /// («Manage Snippets…» → вкладка Snippets), в меню осталась только
    /// вставка — категории пунктами основного уровня.
    private func addSnippetsSection(to menu: NSMenu) {
        let manage = NSMenuItem(title: String(localized: "Manage Snippets…"),
                                action: #selector(openSnippetsSettings), keyEquivalent: "")
        manage.target = self
        menu.addItem(manage)

        for group in snippetsByFolder {
            let cat = NSMenuItem(title: group.folder.title, action: nil, keyEquivalent: "")
            let catMenu = NSMenu()
            for snippet in group.items {
                catMenu.addItem(snippetItem(snippet))
            }
            menu.setSubmenu(catMenu, for: cat)
            menu.addItem(cat)
        }
    }

    @objc private func openSnippetsSettings() {
        showSettings(tab: .snippets)
    }

    private func snippetItem(_ snippet: SnippetStore.Snippet) -> NSMenuItem {
        let item = NSMenuItem(title: snippet.title,
                              action: #selector(selectSnippet), keyEquivalent: "")
        item.target = self
        item.tag = Int(snippet.id)
        return item
    }

    /// Фиксированный низ меню (§8.2). Search — без шортката.
    private func addFixedBottom(to menu: NSMenu) {
        let search = NSMenuItem(title: String(localized: "Search…"), action: #selector(openSearch), keyEquivalent: "")
        search.target = self
        menu.addItem(search)

        let settingsItem = NSMenuItem(title: String(localized: "Settings…"),
                                      action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.keyEquivalentModifierMask = .command
        menu.addItem(settingsItem)

        let quit = NSMenuItem(title: String(localized: "Quit"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        quit.keyEquivalentModifierMask = .command
        menu.addItem(quit)

        // Видимая строка при ошибке регистрации хоткея (§9 Фаза 1)
        if hotkeyError {
            let item = NSMenuItem(title: String(localized: "Hotkey is taken by another application"),
                                  action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // Статус ремапа средней кнопки (§9 Фаза 4)
        switch mouseStatus {
        case .karabiner?:
            let item = NSMenuItem(title: String(localized: "Karabiner is running"),
                                  action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        case .noAccess?:
            let item = NSMenuItem(title: String(localized: "Remap off: no accessibility access"),
                                  action: #selector(openAccessibility), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        case nil:
            break
        }
    }

    @objc private func openAccessibility() {
        Permissions.openAccessibilitySettings()
    }

    /// По левому клику копируем или вставляем. Правый клик доступен для текста.
    private func historyItem(for clip: Clip) -> NSMenuItem {
        var title = clip.displayTitle
        let cap = prefs.menuTitleLength
        if title.count > cap { title = String(title.prefix(cap)) + "…" }
        let item = NSMenuItem(title: title, action: #selector(selectClip), keyEquivalent: "")
        item.target = self
        item.representedObject = clip.id

        var image: NSImage?
        if clip.expiresAt != nil {
            image = Self.tintedSymbol("clock", color: .systemOrange)
            item.toolTip = String(localized: "Temporary — looks like a secret, will be deleted automatically")
        } else {
            item.toolTip = clip.sourceBundle
        }

        let view = ClipItemView(title: title, image: image)
        let action = prefs.pasteAutoAfterSelect ? String(localized: "clip.paste") : String(localized: "clip.copy")
        view.setAccessibilityHelp(action)
        view.toolTip = [action, item.toolTip].compactMap { $0 }.joined(separator: " · ")
        // NSMenu не автосайзит кастомные view — без явного фрейма пункт
        // схлопывается в ноль и не рисуется; ширина растягивается маской.
        view.frame = NSRect(origin: .zero, size: view.intrinsicContentSize)
        view.autoresizingMask = .width
        view.onLeftClick = { [weak item] in
            guard let item, let action = item.action else { return }
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
        if clip.canSaveSnippet {
            view.onRightClick = { [store] in SnippetSaver.save(clip.id, store: store) }
        }
        if clip.kind == .tiff, clip.expiresAt == nil {
            Task { [weak view, store] in
                guard view != nil, let blob = try? await store.clip(id: clip.id)?.blob else { return }
                view?.image = Self.menuThumbnail(from: blob)
            }
        }
        item.view = view
        return item
    }

    /// Ревизия 19: даунсэмплинг превью через ImageIO. NSImage(data:)
    /// декодирует blob целиком (скриншоты бывают мегабайтными), а картинка
    /// в меню — 16 pt; декодируем сразу в целевой размер (32 px под Retina).
    private static func menuThumbnail(from data: Data, maxPixel: CGFloat = 32) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 16, height: 16))
    }

    /// SF-символ, покрашенный в цвет: template-картинка + маска destinationIn
    /// (contentTintColor и paletteColors при ручном draw не применяются).
    /// internal — пользуется и AwakeRowView (строка Awake, ревизия 20).
    static func tintedSymbol(_ name: String, color: NSColor) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return nil
        }
        symbol.isTemplate = true
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let sized = symbol.withSymbolConfiguration(cfg) ?? symbol
        return NSImage(size: sized.size, flipped: false) { rect in
            color.setFill()
            rect.fill()
            sized.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)
            return true
        }
    }

    // MARK: - Действия

    /// Оба пути — из меню и из панели — через один Paster (§8.4).
    /// Удаление клипа — правым кликом в панели поиска (⌘⌫ из меню убрано
    /// по решению пользователя, ревизия 9).
    @objc private func selectClip(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int64 else { return }
        Paster.select(id, mode: .rich, into: pasteTarget, store: store, monitor: monitor,
                      auto: prefs.pasteAutoAfterSelect)
    }

    /// Выбор сниппета: плейсхолдеры разворачиваются, эвристики секретов
    /// к сниппетам не применяются никогда (§9 Фаза 2). Через Paster (§8.4).
    @objc private func selectSnippet(_ sender: NSMenuItem) {
        let snippet = snippetsByFolder.flatMap(\.items).first { $0.id == Int64(sender.tag) }
        guard let snippet else { return }
        let original = NSPasteboard.general.changeCount
        var clipboard: String?
        if snippet.content.contains("{clipboard}") {
            let pb = NSPasteboard.general
            guard let types = pb.types, !types.contains(where: ClipboardIO.concealedMarkers.contains),
                  let value = pb.string(forType: .string) else {
                Toast.show(String(localized: "paste.unavailable"))
                return
            }
            clipboard = value
        }
        let text = Placeholders.expand(snippet.content, clipboardText: clipboard)
        let clip = Clip(kind: .string, hash: ClipboardIO.sha256Hex(Data(text.utf8)),
                        preview: ClipboardIO.normalizedPreview(text), text: text, blob: nil,
                        sourceBundle: nil, createdAt: Date(), lastUsedAt: Date())
        let monitor = monitor, prefs = prefs
        let target = pasteTarget
        Task { @MainActor in
            await Paster.paste(clip, mode: .rich, into: target,
                               monitor: monitor, autoAfterSelect: prefs.pasteAutoAfterSelect,
                               replacing: original)
        }
    }

    func showSettings(tab: SettingsWindowController.Tab) {
        settings.show(tab: tab)
    }

    @objc private func openSettings() {
        showSettings(tab: .general)
    }

    @objc private func openSearch() {
        onSearch?()
    }

    /// Открывает панель поиска (проксируется через StatusItemController).
    public var onSearch: (() -> Void)?

    @objc private func quit() {
        NSApp.terminate(nil)
    }

}

/// Пункт истории в меню на кастомном view. NSMenu не даёт контекстных
/// действий на пунктах, поэтому view сама ловит клики: левый вызывает
/// action пункта (вставка), правый — колбэк (сохранить в сниппеты).
/// Оба клика сначала гасят tracking, иначе модальный диалог внутри
/// menu tracking не работает, а действие дублируется после возврата.
private final class ClipItemView: NSView {

    var onLeftClick: (@MainActor () -> Void)?
    var onRightClick: (@MainActor () -> Void)?
    private let title: String
    var image: NSImage? { didSet { needsDisplay = true } }
    private static let inset: CGFloat = 10
    private static let imageSize: CGFloat = 16

    init(title: String, image: NSImage?) {
        self.title = title
        self.image = image
        super.init(frame: .zero)
    }

    // MARK: Доступность (ревизия 19): view сама по себе элемент — VoiceOver
    // читает заголовок клипа, press (primary action) вставляет, кастомное
    // действие сохраняет в сниппеты (аналог правого клика).
    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityLabel() -> String? { title }

    override func accessibilityPerformPress() -> Bool {
        fire(right: false)
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard onRightClick != nil else { return nil }
        return [NSAccessibilityCustomAction(name: String(localized: "Save as Snippet…"),
                                     target: self,
                                     selector: #selector(accessibilitySaveAsSnippet))]
    }

    @objc private func accessibilitySaveAsSnippet() -> Bool {
        fire(right: true)
        return true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("не используется") }

    private var highlighted: Bool { enclosingMenuItem?.isHighlighted ?? false }

    private func titleAttributes() -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: highlighted ? NSColor.selectedMenuItemTextColor : NSColor.labelColor,
        ]
    }

    override var intrinsicContentSize: NSSize {
        let titleWidth = (title as NSString).size(withAttributes: titleAttributes()).width
        let width = Self.inset * 2 + Self.imageSize + 6 + ceil(titleWidth)
        return NSSize(width: min(width, 480), height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            bounds.fill()
        }
        let x = Self.inset
        if let image {
            image.draw(at: NSPoint(x: x, y: bounds.midY - Self.imageSize / 2), from: .zero,
                       operation: .sourceOver, fraction: 1)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        var attrs = titleAttributes()
        attrs[.paragraphStyle] = paragraph
        let start = x + Self.imageSize + 6
        let height = (title as NSString).size(withAttributes: attrs).height
        (title as NSString).draw(in: NSRect(x: start, y: bounds.midY - height / 2,
                                          width: max(0, bounds.width - start - x), height: height),
                                withAttributes: attrs)
    }

    override func mouseUp(with event: NSEvent) {
        guard event.buttonNumber != 1 else { return } // правый — в rightMouseUp
        fire(right: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        // перехват: без обработчика меню закрыла бы пункт как обычный выбор
    }

    override func rightMouseUp(with event: NSEvent) {
        fire(right: true)
    }

    private func fire(right: Bool) {
        guard let item = enclosingMenuItem else { return }
        item.menu?.cancelTracking()
        if right {
            let cb = onRightClick
            Task { @MainActor in cb?() }
        } else {
            let cb = onLeftClick
            cb?()
        }
    }
}
