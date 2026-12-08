import Foundation

enum Format {
    private static let formatterLock = NSLock()
    private static let fileByteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
    private static let memoryByteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .memory
        return f
    }()
    private static var timeHMFormatters: [String: DateFormatter] = [:]
    private static var dayTimeFormatters: [String: DateFormatter] = [:]

    static func percent(_ v: Double?) -> String {
        guard let v else { return "—" }
        return String(format: "%.0f%%", v * 100)
    }

    /// Decimal (1000-based `.file`) byte formatting — matches macOS Finder & `CleanupKit` item sizes.
    static func bytes(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        let clamped = Int64(min(Double(Int64.max), max(0, v)))
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return fileByteFormatter.string(fromByteCount: clamped)
    }

    /// Binary (1024-based `.memory`) byte formatting — exclusively for physical RAM / Swap metrics.
    static func memoryBytes(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        let clamped = Int64(min(Double(Int64.max), max(0, v)))
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return memoryByteFormatter.string(fromByteCount: clamped)
    }

    /// Throughput: B/s · KB/s · MB/s (wireframe style)
    static func rate(_ bytesPerSec: Double?) -> String {
        guard let b = bytesPerSec, b.isFinite, b >= 0 else { return "—" }
        if b < 1024 {
            return String(format: "%.0f B/s", b)
        }
        if b < 1024 * 1024 {
            return String(format: "%.1f KB/s", b / 1024)
        }
        return String(format: "%.1f MB/s", b / (1024 * 1024))
    }

    static func timeHM(_ date: Date) -> String {
        let loc = L10n.locale
        let key = loc.identifier
        formatterLock.lock()
        let f: DateFormatter
        if let cached = timeHMFormatters[key] {
            f = cached
        } else {
            let created = DateFormatter()
            created.locale = loc
            created.dateFormat = "HH:mm"
            timeHMFormatters[key] = created
            f = created
        }
        let result = f.string(from: date)
        formatterLock.unlock()
        return result
    }

    static func dayTime(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return L10n.t("format.today_time", timeHM(date))
        }
        let loc = L10n.locale
        let key = loc.identifier
        formatterLock.lock()
        let f: DateFormatter
        if let cached = dayTimeFormatters[key] {
            f = cached
        } else {
            let created = DateFormatter()
            created.locale = loc
            created.dateFormat = "MM-dd HH:mm"
            dayTimeFormatters[key] = created
            f = created
        }
        let result = f.string(from: date)
        formatterLock.unlock()
        return result
    }

    /// Stable duration since public IP confirmed
    static func stableDuration(since: Date?, now: Date = Date()) -> String {
        guard let since else { return "—" }
        let s = max(0, Int(now.timeIntervalSince(since)))
        if s < 60 { return L10n.t("format.under_1m") }
        if s < 3600 { return L10n.t("format.minutes", s / 60) }
        if s < 86400 {
            let h = s / 3600
            let m = (s % 3600) / 60
            return m == 0 ? L10n.t("format.hours", h) : L10n.t("format.hours_mins", h, m)
        }
        let d = s / 86400
        let h = (s % 86400) / 3600
        return h == 0 ? L10n.t("format.days", d) : L10n.t("format.days_hours", d, h)
    }

    /// Compact cumulative GPU execution duration (e.g. "<1s", "42s", "14m 20s", "1h 36m").
    static func gpuDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        if seconds < 1 { return "<1s" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        let m = total / 60
        let s = total % 60
        if m < 60 {
            return s == 0 ? "\(m)m" : "\(m)m \(s)s"
        }
        let h = m / 60
        let rm = m % 60
        return rm == 0 ? "\(h)h" : "\(h)h \(rm)m"
    }

    /// Compact cumulative CPU burn duration localized for runaway diagnostics.
    static func cpuBurnDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return L10n.t("format.under_1m") }
        if s < 3600 { return L10n.t("format.minutes", s / 60) }
        if s < 86400 {
            let h = s / 3600
            let m = (s % 3600) / 60
            return m == 0 ? L10n.t("format.hours", h) : L10n.t("format.hours_mins", h, m)
        }
        let d = s / 86400
        let h = (s % 86400) / 3600
        return h == 0 ? L10n.t("format.days", d) : L10n.t("format.days_hours", d, h)
    }

    /// Uptime from seconds
    static func uptime(seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 3600 {
            return L10n.t("format.minutes", max(1, s / 60))
        }
        if s < 86400 {
            let h = s / 3600
            let m = (s % 3600) / 60
            return m == 0 ? L10n.t("format.hours", h) : L10n.t("format.hours_mins", h, m)
        }
        let d = s / 86400
        let h = (s % 86400) / 3600
        return h == 0 ? L10n.t("format.days", d) : L10n.t("format.days_hours", d, h)
    }

    /// Process runtime threshold (24h) for highlighting long-running stale processes.
    static let longRunningProcessThresholdSeconds: TimeInterval = 86_400

    static func isLongRunningProcess(seconds: TimeInterval) -> Bool {
        seconds.isFinite && seconds >= longRunningProcessThresholdSeconds
    }

    /// Human-readable process age (e.g., "<1 分钟", "15 分钟", "3 小时 12 分", "3 天 4 小时").
    static func processAge(seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let s = max(0, Int(seconds))
        if s < 60 { return L10n.t("format.under_1m") }
        if s < 3600 { return L10n.t("format.minutes", s / 60) }
        if s < 86400 {
            let h = s / 3600
            let m = (s % 3600) / 60
            return m == 0 ? L10n.t("format.hours", h) : L10n.t("format.hours_mins", h, m)
        }
        let d = s / 86400
        let h = (s % 86400) / 3600
        return h == 0 ? L10n.t("format.days", d) : L10n.t("format.days_hours", d, h)
    }

    static func processAge(startSeconds: UInt64, now: Date = Date()) -> String? {
        guard startSeconds > 0 else { return nil }
        let elapsed = max(0, now.timeIntervalSince1970 - Double(startSeconds))
        return processAge(seconds: elapsed)
    }
}
