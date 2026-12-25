import AppKit
import ApplicationServices
import Carbon.HIToolbox  // IsSecureEventInputEnabled

/// Вставка (§9 Фаза 3). Оба пути — и «только в буфер», и авто-⌘V —
/// через один Paster (§8.4).
@MainActor
enum Paster {

    enum PasteMode {
        case rich       // как есть
        case plain      // только текст
        case posixPath  // текст как путь
    }

    static func select(_ id: Int64, mode: PasteMode, into target: NSRunningApplication?,
                       store: ClipStore, monitor: ClipboardMonitor, auto: Bool) {
        let original = NSPasteboard.general.changeCount
        Task {
            guard let clip = try? await store.clip(id: id) else {
                Toast.show(String(localized: "paste.missing"))
                return
            }
            if await paste(clip, mode: mode, into: target, monitor: monitor,
                           autoAfterSelect: auto, replacing: original) {
                try? await store.markUsed(id: id)
                NotificationCenter.default.post(name: .clipsDidChange, object: nil)
            }
        }
    }

    private static var busy = false

    @discardableResult
    static func paste(_ clip: Clip, mode: PasteMode,
                      into target: NSRunningApplication?,
                      monitor: ClipboardMonitor,
                      autoAfterSelect: Bool, replacing original: Int) async -> Bool {
        guard !busy else { Toast.show(String(localized: "paste.busy")); return false }
        guard let value = content(clip, mode: mode) else {
            Toast.show(String(localized: "paste.unavailable"))
            return false
        }
        busy = true
        defer { busy = false }
        guard NSPasteboard.general.changeCount == original else {
            Toast.show(String(localized: "paste.failed"))
            return false
        }
        var send = false
        if autoAfterSelect, let target, permitted, await activate(target) {
            send = await waitModifiersReleased()
        }
        guard !Task.isCancelled, clip.expiresAt.map({ $0 > Date() }) ?? true,
              let version = await monitor.write(value, replacing: original) else {
            Toast.show(String(localized: "paste.failed"))
            return false
        }
        guard autoAfterSelect else { return true }
        try? await Task.sleep(for: .milliseconds(40))
        guard NSPasteboard.general.changeCount == version else {
            Toast.show(String(localized: "paste.changed"))
            return false
        }
        guard send, let target, !target.isTerminated, !Task.isCancelled, permitted, modifiersReleased,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 0x09, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0x09, keyDown: false) else {
            Toast.show(String(localized: "Press ⌘V manually"))
            return true
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(60))
        up.post(tap: .cghidEventTap)
        return true
    }

    nonisolated static func content(_ clip: Clip, mode: PasteMode) -> Clip? {
        let text: String
        switch mode {
        case .rich: return clip
        case .plain:
            guard clip.canSaveSnippet, let plain = clip.text else { return nil }
            text = plain
        case .posixPath:
            guard let paths = clip.filePaths, !paths.isEmpty else { return nil }
            text = paths.joined(separator: "\n")
        }
        return Clip(kind: .string, hash: ClipboardIO.sha256Hex(Data(text.utf8)),
                    preview: ClipboardIO.normalizedPreview(text), text: text, blob: nil,
                    sourceBundle: nil, createdAt: Date(), lastUsedAt: Date(), expiresAt: clip.expiresAt)
    }

    private static var permitted: Bool {
        !IsSecureEventInputEnabled() && AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }

    private static var modifiersReleased: Bool {
        CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty
    }

    private static func waitModifiersReleased() async -> Bool {
        for _ in 0..<50 {
            if modifiersReleased { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private static func activate(_ target: NSRunningApplication) async -> Bool {
        let workspace = NSWorkspace.shared
        let pid = target.processIdentifier
        if target.isTerminated { return false }
        if workspace.frontmostApplication?.processIdentifier == pid { return true }
        let signal = ActivationSignal()
        let center = workspace.notificationCenter
        let observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                          object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == pid else { return }
            MainActor.assumeIsolated { signal.finish(true) }
        }
        defer { center.removeObserver(observer) }
        return await withCheckedContinuation { continuation in
            signal.waiter = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { signal.finish(false) }
            target.activate()
            if workspace.frontmostApplication?.processIdentifier == pid { signal.finish(true) }
        }
    }
}

@MainActor
private final class ActivationSignal {
    var waiter: CheckedContinuation<Bool, Never>?

    func finish(_ ok: Bool) {
        waiter?.resume(returning: ok)
        waiter = nil
    }
}

/// Уведомление без активации и перехвата кликов.
@MainActor
enum Toast {
    private static var panel: NSPanel?

    static func makePanel(_ text: String) -> NSPanel {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .preferredFont(forTextStyle: .headline)
        let icon = NSImageView(image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)!)
        let body = NSStackView(views: [icon, label])
        body.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18)
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        label.preferredMaxLayoutWidth = 380
        let fitted = body.fittingSize
        let size = NSSize(width: fitted.width, height: max(fitted.height, label.fittingSize.height + 28))
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .floating
        p.hasShadow = true
        p.ignoresMouseEvents = true
        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        body.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(body)
        body.centerXAnchor.constraint(equalTo: background.centerXAnchor).isActive = true
        body.centerYAnchor.constraint(equalTo: background.centerYAnchor).isActive = true
        p.contentView = background
        return p
    }

    static func show(_ text: String) {
        panel?.orderOut(nil)
        let p = makePanel(text)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: visible.midX - p.frame.width / 2, y: visible.maxY - p.frame.height - 16))
        }
        p.orderFrontRegardless()
        NSAccessibility.post(element: p, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        panel = p
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            p.orderOut(nil)
        }
    }
}
