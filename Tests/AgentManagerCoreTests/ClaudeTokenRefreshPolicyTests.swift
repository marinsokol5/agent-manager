import XCTest
@testable import AgentManagerCore

/// The window-gate for the delegated `/status` refresh: `/status` anchors a
/// brand-new 5h window when none is live, so a *background* refresh may only run
/// while the last cached reading proves a window is already live — unless the
/// scheduler plans no ping for the account, in which case there is no anchor to
/// protect and nothing else to renew the token. Anything user-initiated is
/// explicit and always allowed.
final class ClaudeTokenRefreshPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func reading(primaryResetsIn: TimeInterval?) -> UsageReading {
        UsageReading(
            primaryUsedPercent: 50,
            primaryResetsAt: primaryResetsIn.map { now.addingTimeInterval($0) },
            secondaryUsedPercent: nil,
            secondaryResetsAt: nil,
            fetchedAt: now)
    }

    func testUserInitiatedAlwaysAllowed() {
        // Explicit action wins regardless of what (if anything) we know.
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(userInitiated: true, lastReading: nil, now: now))
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: true, lastReading: reading(primaryResetsIn: -3600), now: now))
    }

    func testBackgroundAllowedWhileWindowLive() {
        // Window resets in 1h → live; `/status` just rides it.
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: 3600), now: now))
    }

    func testBackgroundDeferredAfterWindowReset() {
        // Window ended an hour ago — a refresh now would anchor a fresh one.
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: -3600), now: now))
    }

    func testBackgroundDeferredAtExactReset() {
        // Boundary: a reset at `now` means the window is over, not live.
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: 0), now: now))
    }

    func testBackgroundDeferredWithoutResetDate() {
        // A reading that never reported a reset can't prove a live window —
        // on doubt we defer (never anchor).
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: nil), now: now))
    }

    func testBackgroundDeferredWithoutAnyReading() {
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(userInitiated: false, lastReading: nil, now: now))
    }

    // MARK: - accounts with no scheduled pings

    func testBackgroundAllowedWithoutLiveWindowWhenNothingIsScheduled() {
        // No planned anchor to desync, and no scheduled ping to renew the
        // token: deferring here would freeze usage until a manual Refresh.
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: nil, hasScheduledPings: false, now: now))
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: nil),
            hasScheduledPings: false, now: now))
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: -3600),
            hasScheduledPings: false, now: now))
    }

    func testBackgroundStillDeferredWhenPingsAreScheduled() {
        // Saying so explicitly is the same as the default: never anchor.
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: nil, hasScheduledPings: true, now: now))
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: -3600),
            hasScheduledPings: true, now: now))
    }

    func testScheduleIsOnlyConsultedWhenTheWindowCheckWouldDefer() {
        // The question costs three file reads and a compiled week in the app,
        // so it must not be asked when the answer can't matter.
        var asked = 0
        func scheduled() -> Bool { asked += 1; return true }
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: true, lastReading: nil, hasScheduledPings: scheduled(), now: now))
        XCTAssertTrue(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: reading(primaryResetsIn: 3600),
            hasScheduledPings: scheduled(), now: now))
        XCTAssertEqual(asked, 0)
        XCTAssertFalse(ClaudeTokenRefresher.mayRefresh(
            userInitiated: false, lastReading: nil, hasScheduledPings: scheduled(), now: now))
        XCTAssertEqual(asked, 1)
    }

    // MARK: - cooldown between background refreshes

    func testCooldownAfterSuccessIsFiveMinutes() {
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 0), 300)
    }

    func testCooldownDoublesPerConsecutiveFailureUpToAnHour() {
        // One miss retries as fast as it always has; a login that can't be
        // renewed must not keep the CLI running back to back.
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 1), 30)
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 2), 60)
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 3), 120)
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 7), 1920)
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 8), 3600)
        XCTAssertEqual(ClaudeTokenRefresher.cooldown(consecutiveFailures: 500), 3600)
    }
}
