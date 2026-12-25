import Foundation

/// Плейсхолдеры сниппетов (§9 Фаза 2): `{date:формат}`, `{clipboard}`, `{uuid}`.
/// `{cursor}` — в бэклоге (§13).
enum Placeholders {

    /// Разворачивает шаблон. clipboardText — текущее текстовое содержимое
    /// буфера для {clipboard}.
    static func expand(_ template: String, clipboardText: String?, now: Date = Date()) -> String {
        var out = ""
        var rest = template[...]
        let uuid = UUID().uuidString
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            rest = rest[open...]
            if rest.hasPrefix("{clipboard}") {
                out += clipboardText ?? ""
                rest = rest.dropFirst("{clipboard}".count)
            } else if rest.hasPrefix("{uuid}") {
                out += uuid
                rest = rest.dropFirst("{uuid}".count)
            } else if rest.hasPrefix("{date:"), let close = rest.firstIndex(of: "}") {
                out += formatDate(format: String(rest[..<close].dropFirst(6)), date: now)
                rest = rest[rest.index(after: close)...]
            } else {
                out.append("{")
                rest = rest.dropFirst()
            }
        }
        out += rest
        return out
    }

    private static func formatDate(format: String, date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale.current
        f.dateFormat = format
        return f.string(from: date)
    }
}
