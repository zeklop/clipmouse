import AppKit

/// Кнопки рисует AppKit. Ввод остаётся у одной строки NSMenu, чтобы выбор
/// и перезапуск таймера не завершали отслеживание меню.
final class AwakeRowView: NSView {

    // MARK: - Колбэки и состояние

    /// Метка остатка «ЧЧ:мм»; перерисовка только при смене значения —
    /// метка меняется раз в минуту, тик приходит чаще.
    var remainingLabel: String? {
        didSet { if remainingLabel != oldValue { syncControls() } }
    }
    /// Повторный выбор того же интервала перезапускает таймер.
    var onPick: (@MainActor (Int) -> Void)?
    /// Остановка таймера.
    var onStop: (@MainActor () -> Void)?
    /// Клик по свободной части строки — дефолтная длительность
    var onLabel: (@MainActor () -> Void)?

    private let hourSteps: [Int]
    private var activeSeconds: Int?
    private var isActive: Bool

    init(hourSteps: [Int], activeSeconds: Int?, isActive: Bool) {
        self.hourSteps = hourSteps
        self.activeSeconds = activeSeconds
        self.isActive = isActive
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        countdown.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        stop.imagePosition = .imageOnly
        stop.toolTip = String(localized: "awake.ax.stop")
        countdown.textColor = .secondaryLabelColor
        cup.symbolConfiguration = .init(pointSize: 18, weight: .medium)
        stop.isBordered = false
        stop.contentTintColor = .labelColor
        stop.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: nil)
        stop.symbolConfiguration = .init(pointSize: 20, weight: .medium)
        timers.segmentCount = hourSteps.count
        timers.trackingMode = .selectOne
        timers.segmentDistribution = .fillEqually
        for (i, seconds) in hourSteps.enumerated() {
            timers.setLabel(pillTitle(seconds), forSegment: i)
        }
        for view in [cup, title, countdown, stop, timers] {
            view.setAccessibilityHidden(true)
            addSubview(view)
        }
        syncControls()
    }

    func updateState(isActive: Bool, activeSeconds: Int?, remainingLabel: String?) {
        self.isActive = isActive
        self.activeSeconds = activeSeconds
        self.remainingLabel = remainingLabel
        syncControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("не используется") }

    private let title = NSTextField(labelWithString: String(localized: "Awake"))
    private let countdown = NSTextField(labelWithString: "")
    private let cup = NSImageView()
    private let stop = NSButton()
    private let timers = NSSegmentedControl()

    private func syncControls() {
        cup.image = NSImage(systemSymbolName: isActive ? "cup.and.saucer.fill" : "cup.and.saucer",
                            accessibilityDescription: nil)
        cup.contentTintColor = isActive ? .systemOrange : .secondaryLabelColor
        countdown.stringValue = isActive ? (remainingLabel ?? "∞") : String(localized: "awake.off")
        stop.isHidden = !isActive
        timers.selectedSegment = isActive ? (activeSeconds.flatMap { hourSteps.firstIndex(of: $0) } ?? -1) : -1
        needsLayout = true
    }

    private func pillTitle(_ seconds: Int) -> String {
        String(format: String(localized: "awake.pill.hours"), seconds / 3600)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 146 + 44 * CGFloat(hourSteps.count), height: 56)
    }

    private var timerFrame: NSRect {
        NSRect(x: 132, y: 13, width: bounds.width - 146, height: 30)
    }

    private func pillRects() -> (hours: [(seconds: Int, rect: NSRect)], stop: NSRect?) {
        let bar = timerFrame
        let width = bar.width / CGFloat(hourSteps.count)
        let hours = hourSteps.enumerated().map { index, seconds in
            (seconds, NSRect(x: bar.minX + CGFloat(index) * width, y: bar.minY, width: width, height: bar.height))
        }
        return (hours, isActive ? NSRect(x: 96, y: 13, width: 30, height: 30) : nil)
    }

    override func layout() {
        super.layout()
        cup.frame = NSRect(x: 12, y: 14, width: 26, height: 28)
        title.frame = NSRect(x: 44, y: 28, width: 52, height: 18)
        countdown.frame = NSRect(x: 44, y: 10, width: 52, height: 18)
        stop.frame = pillRects().stop ?? .zero
        timers.frame = timerFrame
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    // MARK: - Ввод

    override func mouseUp(with event: NSEvent) {
        // кнопка 0 = левая; правая (1) уходит в rightMouseUp — как в ClipItemView
        guard event.buttonNumber != 1 else { return }
        let p = convert(event.locationInWindow, from: nil)
        let rects = pillRects()
        if let stop = rects.stop, stop.insetBy(dx: -2, dy: -4).contains(p) {
            fireStop()
            return
        }
        for (seconds, rect) in rects.hours where rect.insetBy(dx: 0, dy: -4).contains(p) {
            firePick(seconds)
            return
        }
        fireLabel()
    }

    override func rightMouseDown(with event: NSEvent) {
        // перехват: без обработчика меню закрыла бы пункт как обычный выбор
    }

    override func rightMouseUp(with event: NSEvent) {
        // правый клик по строке Awake ничего не делает (тумблер живёт на иконке)
    }

    // Колбэки не гасят tracking (ревизия 21): у пункта меню action = nil,
    // меню само ничего не выполняет — дублирования нет, строка обновляется
    // на месте через updateState. Меню закрывается кликом вне его.

    private func firePick(_ seconds: Int) {
        let cb = onPick
        Task { @MainActor in cb?(seconds) }
    }

    private func fireStop() {
        let cb = onStop
        Task { @MainActor in cb?() }
    }

    private func fireLabel() {
        let cb = onLabel
        Task { @MainActor in cb?() }
    }

    // MARK: - Доступность (специфика AppKit: методы и оверрайды, не свойства)

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityLabel() -> String? {
        if isActive {
            if let label = remainingLabel {
                return String(format: String(localized: "awake.remaining"), label)
            }
            return String(localized: "Awake: indefinite")
        }
        return String(localized: "awake.row.off")
    }

    override func accessibilityPerformPress() -> Bool {
        // при активном кофеине press ничего не делает (как onLabel)
        guard !isActive else { return true }
        fireLabel()
        return true
    }

    @MainActor
    private final class AXAction: NSObject {
        private let handler: () -> Bool
        init(_ handler: @escaping () -> Bool) { self.handler = handler }
        // AX-действия по строкам меню AppKit диспатчит на главном потоке —
        // граница unchecked, как у @objc-методов ClipItemView
        @objc func axPerform() -> Bool { handler() }
    }
    /// Таргеты кастомных действий держим живыми, пока view доступна
    private var axTargets: [AXAction] = []

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = []
        var targets: [AXAction] = []
        // порядок действий зеркалит визуальный: стоп (левее всех), затем часовые
        if isActive {
            let stopTarget = AXAction { [weak self] in self?.fireStop(); return true }
            targets.append(stopTarget)
            actions.append(NSAccessibilityCustomAction(
                name: String(localized: "awake.ax.stop"),
                target: stopTarget, selector: #selector(AXAction.axPerform)))
        }
        for (seconds, _) in pillRects().hours {
            let target = AXAction { [weak self] in self?.firePick(seconds); return true }
            targets.append(target)
            actions.append(NSAccessibilityCustomAction(
                name: pillTitle(seconds), target: target, selector: #selector(AXAction.axPerform)))
        }
        // «Другие интервалы» отдельным пунктом меню — доступно VoiceOver
        // нативно, кастомное действие не нужно
        axTargets = targets
        return actions
    }
}
