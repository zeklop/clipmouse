import AppKit
import Foundation

/// Монитор буфера обмена (§9 Фаза 1).
/// DispatchSourceTimer, не Timer: Timer в .default замирает при открытом
/// NSMenu, в .common — перевыстреливает (замерено, §2).
/// Фильтры живут здесь с Фазы 1, не в поздней фазе.
public actor ClipboardMonitor {

    private let store: ClipStore
    private let tracker: SourceTracker
    private let prefs: Prefs
    private var timer: DispatchSourceTimer?
    private var lastChangeCount: Int
    private var lastPoll = Date()
    private var dictating = false
    /// Окно подавления диктовок (§9 Фаза 4): Spokenly вставляет через буфер,
    /// frontmost в этот момент — целевое приложение, чёрный список не поможет.
    private var suppressUntil: Date?

    /// Последняя чистка истёкших временных клипов (TTL секретов).
    /// nil — ещё не было: первый tick чистит сразу (истёкшие за время,
    /// пока приложение не работало, не должны показываться).
    private var lastPurge: Date?

    public init(store: ClipStore, tracker: SourceTracker, prefs: Prefs) {
        self.store = store
        self.tracker = tracker
        self.prefs = prefs
        self.lastChangeCount = NSPasteboard.general.changeCount
    }

    public func start() {
        let t = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "dev.zeklop.clipmouse.monitor", qos: .utility))
        t.schedule(deadline: .now(), repeating: max(prefs.historyPollInterval, 0.1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.tick() }
        }
        t.resume()
        timer = t
        Log.monitor.info("монитор запущен, интервал \(self.prefs.historyPollInterval)")
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func write(_ clip: Clip, replacing version: Int) -> Int? {
        let pb = NSPasteboard.general
        guard pb.changeCount == version, ClipboardIO.write(clip, to: pb) else { return nil }
        lastChangeCount = pb.changeCount
        return lastChangeCount
    }

    func setDictating(_ flag: Bool) {
        dictating = flag
        if !flag { suppressDictation(seconds: prefs.dictationSuppressSeconds) }
    }

    /// Не сохранять новые клипы до указанного момента (dictationSuppressSeconds).
    func suppressDictation(seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        if let current = suppressUntil, current > until { return }
        suppressUntil = until
    }

    private func tick() async {
        // Периодическая чистка истёкших временных клипов (раз в 60 с)
        if lastPurge.map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
            lastPurge = Date()
            if let purged = try? await store.purgeExpired(), purged > 0 {
                Log.monitor.info("удалено истёкших временных клипов: \(purged)")
                NotificationCenter.default.post(name: .clipsDidChange, object: nil)
            }
        }

        let pb = NSPasteboard.general
        let window = max(prefs.historyPollInterval, Date().timeIntervalSince(lastPoll)) + 0.1
        lastPoll = Date()
        let cc = pb.changeCount
        guard cc != lastChangeCount else { return }
        lastChangeCount = cc

        guard !dictating else { return }
        if let suppressUntil, Date() < suppressUntil {
            return
        }

        guard let value = ClipboardIO.read(from: pb, prefs: prefs) else { return }
        guard pb.changeCount == cc else { return }

        // Источники: кто был фронтом на now - pollInterval и позже (§9 Фаза 1)
        let sources = await tracker.activeSources(window: window)

        guard let clip = Self.filtered(value, sources: sources, prefs: prefs) else { return }

        do {
            try await store.upsert(clip, limit: prefs.historyLimit,
                                   expireDays: prefs.historyExpireDays)
            NotificationCenter.default.post(name: .clipsDidChange, object: nil)
        } catch {
            Log.store.error("upsert: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func filtered(_ value: Clip, sources: [String], prefs: Prefs) -> Clip? {
        guard sources.allSatisfy({ !prefs.blockedSources.contains($0) }) else { return nil }
        var clip = value
        clip.sourceBundle = sources.count == 1 ? sources.first : nil
        if prefs.temporarySecretsEnabled, clip.kind != .filenames, let text = clip.text,
           SecretHeuristics.check(text) != nil {
            clip.expiresAt = Date().addingTimeInterval(TimeInterval(prefs.secretTTLMinutes * 60))
        }
        return clip
    }
}
