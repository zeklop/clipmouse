import AppKit

/// Общая типографика, пиктограммы и подписи клавиш для окон ClipMouse.
@MainActor
enum Interface {
    private static let appIcons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    static func sourceIcon(_ clip: Clip) -> NSImage? {
        guard clip.expiresAt == nil, let bundle = clip.sourceBundle else { return nil }
        if let image = appIcons.object(forKey: bundle as NSString) { return image }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        appIcons.setObject(image, forKey: bundle as NSString)
        return image
    }

    static func heading(_ text: String, size: CGFloat = 17) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }

    static func symbol(_ name: String, color: NSColor, size: CGFloat = 18) -> NSImageView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: size, weight: .medium)
        icon.contentTintColor = color
        icon.setAccessibilityHidden(true)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        return icon
    }

    static func key(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        let box = NSBox()
        box.titlePosition = .noTitle
        box.boxType = .custom
        box.cornerRadius = 5
        box.borderWidth = 0
        box.fillColor = .quaternaryLabelColor
        box.contentViewMargins = NSSize(width: 6, height: 2)
        box.widthAnchor.constraint(equalToConstant: ceil(label.intrinsicContentSize.width) + 18).isActive = true
        box.heightAnchor.constraint(equalToConstant: 24).isActive = true
        if let content = box.contentView {
            label.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(label)
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor).isActive = true
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor).isActive = true
        }
        return box
    }

    static func separator() -> NSBox {
        let rule = NSBox()
        rule.boxType = .separator
        return rule
    }
}
