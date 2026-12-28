import Foundation
import XCTest
@testable import KeylineCore

final class MacUpdateScheduleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testExistingBackdatedRetryIsHonoredAndReplaced() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(now.addingTimeInterval(300 - 86_400), forKey: "macLastCheck")
        var schedule = MacUpdateSchedule(defaults)
        XCTAssertEqual(schedule.upcoming(at: now), now.addingTimeInterval(300))
        schedule.schedule(after: MacUpdateSchedule.interrupted, now: now, in: defaults)
        XCTAssertNil(defaults.object(forKey: "macLastCheck"))
        let restarted = MacUpdateSchedule(defaults)
        XCTAssertEqual(restarted.upcoming(at: now), now.addingTimeInterval(900))
        XCTAssertNil(restarted.upcoming(at: now.addingTimeInterval(900)))
    }

    func testDailyAndFailedChecksClockRollbackAndReactivation() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var schedule = MacUpdateSchedule(defaults)
        XCTAssertNil(schedule.upcoming(at: now))
        for interval in [MacUpdateSchedule.daily, MacUpdateSchedule.failed, MacUpdateSchedule.publishing] {
            schedule.schedule(after: interval, now: now, in: defaults)
            let restored = MacUpdateSchedule(defaults)
            XCTAssertEqual(restored.upcoming(at: now), now.addingTimeInterval(interval))
            XCTAssertNil(restored.upcoming(at: now.addingTimeInterval(-90_000)))
            XCTAssertNil(restored.upcoming(at: now.addingTimeInterval(interval + 1)))
        }
        schedule.schedule(after: 0, now: now, in: defaults)
        XCTAssertNil(MacUpdateSchedule(defaults).upcoming(at: now))
    }
}
