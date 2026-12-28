#if os(macOS) || SWIFT_PACKAGE
import Foundation

/// A due time is the earliest a hidden launcher can check again. Older
/// releases encoded shorter retries by backdating the last successful check.
struct MacUpdateSchedule: Sendable {
    static let daily: TimeInterval = 24 * 60 * 60
    static let publishing: TimeInterval = 5 * 60
    static let interrupted: TimeInterval = 15 * 60
    static let failed: TimeInterval = 60 * 60
    private static let key = "macNextCheck"
    private static let legacyKey = "macLastCheck"
    private var next: Date?

    init(_ defaults: UserDefaults = .standard) {
        next = defaults.object(forKey: Self.key) as? Date
        if next == nil, let previous = defaults.object(forKey: Self.legacyKey) as? Date {
            next = previous.addingTimeInterval(Self.daily)
        }
    }

    func upcoming(at now: Date = .now) -> Date? {
        // A clock change should never suppress updates for more than a day.
        guard let next, next > now, next.timeIntervalSince(now) <= Self.daily else { return nil }
        return next
    }

    mutating func schedule(after seconds: TimeInterval, now: Date = .now, in defaults: UserDefaults = .standard) {
        next = seconds > 0 ? now.addingTimeInterval(seconds) : nil
        defaults.set(next, forKey: Self.key)
        defaults.removeObject(forKey: Self.legacyKey)
    }
}
#endif
