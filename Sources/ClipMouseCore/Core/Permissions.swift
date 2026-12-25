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
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 28, bottom: 24, right: 28)
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true
        icon.setAccessibilityHidden(true)
        let intro = NSTextField(wrappingLabelWithString: String(localized: "onboarding.text"))
        intro.font = .preferredFont(forTextStyle: .headline)
        intro.widthAnchor.constraint(equalToConstant: 340).isActive = true
        let header = NSStackView(views: [icon, intro])
        header.spacing = 16
        stack.addArrangedSubview(header)
        func permission(_ title: String, _ detail: String, _ action: String, _ selector: Selector) {
            let rule = NSBox()
            rule.boxType = .separator
            stack.addArrangedSubview(rule)
            rule.widthAnchor.constraint(equalToConstant: 420).isActive = true
            let name = NSTextField(labelWithString: title)
            name.font = .preferredFont(forTextStyle: .headline)
            let button = NSButton(title: action, target: self, action: selector)
            let row = NSStackView(views: [name, NSView(), button])
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: 420).isActive = true
            stack.setCustomSpacing(6, after: row)
            let info = NSTextField(wrappingLabelWithString: detail)
            info.textColor = .secondaryLabelColor
            stack.addArrangedSubview(info)
            info.widthAnchor.constraint(equalToConstant: 420).isActive = true
        }
        permission(String(localized: "welcome.clipboard"), String(localized: "welcome.history"),
                   String(localized: "Open Privacy Settings…"), #selector(clipboardSettings))
        permission(String(localized: "welcome.ax"), String(localized: "welcome.optional"),
                   String(localized: "Open Settings"), #selector(accessSettings))
        let done = NSButton(title: String(localized: "OK"), target: self, action: #selector(performClose(_:)))
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [NSView(), done])
        stack.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalToConstant: 420).isActive = true
        contentView = stack
        setContentSize(stack.fittingSize)
    }

    @objc private func clipboardSettings() { Permissions.openClipboardPrivacySettings() }
    @objc private func accessSettings() { Permissions.openAccessibilitySettings() }
}
