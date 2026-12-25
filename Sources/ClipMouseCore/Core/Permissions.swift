import AppKit
import ApplicationServices

public enum Permissions {

    /// System Settings → Privacy & Security → Clipboard (macOS 15.4+).
    public static func openClipboardPrivacySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Clipboard")!
        NSWorkspace.shared.open(url)
    }

    /// System Settings → Privacy & Security → Accessibility.
    public static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    /// System Settings → Privacy & Security → Input Monitoring (не нужен,
    /// гейт снимается Accessibility — оставлено для диагностики, §2).
    public static func openInputMonitoringSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        NSWorkspace.shared.open(url)
    }
}

/// Наблюдатель прав (§9 Фаза 3): опрос раз в 2 с и на didBecomeActive;
/// переход false→true пересоздаёт тап и хоткеи без перезапуска.
/// axWasGrantedOnce — файл-маркер в Application Support/ClipMouse:
/// ключей Defaults сверх §7 не заводим.
@MainActor
public final class PermissionsWatcher {

    private var timer: DispatchSourceTimer?
    private var becameActiveObserver: NSObjectProtocol?
    private var stickyAlertShown = false

    public private(set) var axGranted = AXIsProcessTrusted()
    public private(set) var postEventGranted = CGPreflightPostEventAccess()

    /// false → true по Accessibility: пересоздать тап и хоткеи.
    public var onAXRevoked: (() -> Void)?
    public var onAXGranted: (() -> Void)?

    public init() {
        becameActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    deinit {
        // Наблюдатель и таймер живут дольше процесса; таймер cancel безопасен?
        // deinit не может трогать не-Sendable — cleanup не делаем (объект один на процесс)
    }

    public func start() {
        if axGranted && !grantedOnceMarkerExists() { markGrantedOnce() }
        Log.app.info("AX при старте: \(self.axGranted ? "выдан" : "нет", privacy: .public)")
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.resume()
        timer = t
    }

    public func poll() {
        let ax = AXIsProcessTrusted()
        postEventGranted = CGPreflightPostEventAccess()

        if !ax && axGranted {
            axGranted = false
            onAXRevoked?()
        }
        if ax && !axGranted {
            markGrantedOnce()
            axGranted = true
            Log.app.info("Accessibility выдан — пересоздаём тап и хоткеи")
            onAXGranted?()
        } else if ax {
            axGranted = true
        }

        // Залипшая TCC-запись при смене подписи (§9 Фаза 3):
        // раньше было право, теперь его нет — лечится пересозданием строки
        if !ax && grantedOnceMarkerExists() && !stickyAlertShown {
            stickyAlertShown = true
            let alert = Self.accessAlert()
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                // системный запрос: TCC-запись создаётся по csreq приложения
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            case .alertSecondButtonReturn:
                Permissions.openAccessibilitySettings()
            default:
                break
            }
        }
        axGranted = ax
    }

    static func accessAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Accessibility permission is stale")
        alert.informativeText = String(localized: "permissions.stale.info")
        alert.addButton(withTitle: String(localized: "Request"))
        alert.addButton(withTitle: String(localized: "Open Settings"))
        alert.addButton(withTitle: String(localized: "Later")).keyEquivalent = "\u{1b}"
        return alert
    }

    // MARK: - Маркер «право когда-то было»

    private static var markerURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("ClipMouse/.ax-granted")
    }

    private func markGrantedOnce() {
        FileManager.default.createFile(atPath: Self.markerURL.path, contents: nil)
    }

    private func grantedOnceMarkerExists() -> Bool {
        FileManager.default.fileExists(atPath: Self.markerURL.path)
    }
}

/// Оба разрешения можно настроить независимо, без модального запроса при запуске.
@MainActor
public final class WelcomeWindow: NSWindow {
    public init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 476, height: 440),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = String(localized: "Welcome to ClipMouse")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        let stack = NSStackView()
        let width: CGFloat = 446
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 32, bottom: 26, right: 32)
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 80).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 80).isActive = true
        icon.setAccessibilityHidden(true)
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(Interface.heading(title, size: 23))
        let intro = NSTextField(wrappingLabelWithString: String(localized: "onboarding.text"))
        intro.alignment = .center
        intro.widthAnchor.constraint(equalToConstant: 376).isActive = true
        stack.addArrangedSubview(intro)
        stack.setCustomSpacing(22, after: intro)

        func permission(_ title: String, _ detail: String, symbol: String, color: NSColor,
                        help: String, selector: Selector) {
            let rule = Interface.separator()
            stack.addArrangedSubview(rule)
            rule.widthAnchor.constraint(equalToConstant: width).isActive = true
            let glyph = Interface.symbol(symbol, color: color, size: 22)
            glyph.widthAnchor.constraint(equalToConstant: 32).isActive = true
            let info = NSTextField(wrappingLabelWithString: detail)
            info.font = .preferredFont(forTextStyle: .callout)
            info.textColor = .secondaryLabelColor
            info.widthAnchor.constraint(equalToConstant: 272).isActive = true
            let labels = NSStackView(views: [Interface.heading(title, size: 14), info])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 4
            let button = NSButton(title: String(localized: "welcome.open"), target: self, action: selector)
            button.setAccessibilityLabel(help)
            button.toolTip = help
            let row = NSStackView(views: [glyph, labels, NSView(), button])
            row.spacing = 10
            row.alignment = .centerY
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        permission(String(localized: "welcome.clipboard"), String(localized: "welcome.history"),
                   symbol: "clipboard", color: .systemBlue, help: String(localized: "Open Privacy Settings…"),
                   selector: #selector(clipboardSettings))
        permission(String(localized: "welcome.ax"), String(localized: "welcome.optional"),
                   symbol: "accessibility", color: .systemIndigo, help: String(localized: "Open Settings"),
                   selector: #selector(accessSettings))
        let done = NSButton(title: String(localized: "welcome.done"), target: self, action: #selector(performClose(_:)))
        done.controlSize = .large
        done.keyEquivalent = "\r"
        done.widthAnchor.constraint(equalToConstant: 142).isActive = true
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(24, after: last) }
        stack.addArrangedSubview(done)
        contentView = stack
        let margins = stack.edgeInsets
        setContentSize(NSSize(width: width + margins.left + margins.right, height: stack.fittingSize.height))
    }

    @objc private func clipboardSettings() { Permissions.openClipboardPrivacySettings() }
    @objc private func accessSettings() { Permissions.openAccessibilitySettings() }
}
