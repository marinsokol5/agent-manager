import Foundation

/// Prepaid credits a provider spends once the plan's own windows are used up
/// (Codex: `credits` in the `wham/usage` body, "Credits:" in the CLI's
/// `/status`). Absent on a reading when the account has none to show.
public struct UsageCredits: Codable, Sendable, Equatable {
    /// Credits left. The wire value is fractional ("62810.2828930000"); it is
    /// kept exact here and rounded only for display. `nil` when `unlimited`.
    public let balance: Double?
    public let unlimited: Bool

    public init(balance: Double?, unlimited: Bool = false) {
        self.balance = balance
        self.unlimited = unlimited
    }

    /// "62,810", rounded to a whole credit like the Codex CLI does, or
    /// "Unlimited". The locale is pinned so the app and the CLI agree.
    public var amountText: String {
        guard !unlimited, let balance else { return "Unlimited" }
        // Not en_US_POSIX: that locale has no thousands separator.
        return balance.rounded().formatted(
            .number.precision(.fractionLength(0)).locale(Locale(identifier: "en_US")))
    }
}

/// Usage-limit resets the user has banked and can spend by hand in the Codex
/// CLI (`/usage` → "Redeem reset"). We only ever *show* them: redeeming one is
/// a write that can't be undone, so nothing here calls the consume endpoint.
public struct BankedResets: Codable, Sendable, Equatable {
    public let availableCount: Int
    /// When each reset lapses, soonest first. Can hold fewer entries than
    /// `availableCount`: a reset may never expire, and the details request is
    /// best-effort (the count arrives without it).
    public let expiries: [Date]

    public init(availableCount: Int, expiries: [Date] = []) {
        self.availableCount = availableCount
        self.expiries = expiries.sorted()
    }

    /// The next reset to lapse, ignoring any already gone by `now`.
    public func nextExpiry(now: Date = Date()) -> Date? {
        expiries.first { $0 > now }
    }
}

/// Remembers the banked resets' expiry dates between usage polls. They change
/// only when a reset is granted, spent, or lapses, so asking on every
/// five-minute poll would double the request count to learn nothing.
actor BankedResetExpiryCache {
    static let shared = BankedResetExpiryCache()

    /// How long an answer (or a failure, so a broken endpoint isn't hammered)
    /// is reused while the count stays the same.
    static let maxAge: TimeInterval = 6 * 3600
    static let failureMaxAge: TimeInterval = 3600

    private struct Entry {
        let count: Int
        let expiries: [Date]?
        let storedAt: Date
    }

    private var entries: [String: Entry] = [:]

    /// The remembered expiries (empty after a recent failure), or `nil` when
    /// they need fetching.
    func expiries(accountID: String, count: Int, now: Date = Date()) -> [Date]? {
        guard let entry = entries[accountID], entry.count == count else { return nil }
        let limit = entry.expiries == nil ? Self.failureMaxAge : Self.maxAge
        guard now.timeIntervalSince(entry.storedAt) < limit else { return nil }
        return entry.expiries ?? []
    }

    /// Record an answer; `nil` expiries record a failed request.
    func store(_ expiries: [Date]?, accountID: String, count: Int, now: Date = Date()) {
        entries[accountID] = Entry(count: count, expiries: expiries, storedAt: now)
    }
}

/// A calendar day with no time or zone, stored as "2026-12-31". Used for the
/// credits expiry the user types in (`Account.creditsExpireOn`): a stored
/// instant would slide to the day before when the Mac changes time zone.
public struct CalendarDay: RawRepresentable, Codable, Sendable, Equatable {
    public let rawValue: String

    /// `nil` unless `rawValue` is a real "yyyy-MM-dd" day.
    public init?(rawValue: String) {
        self.rawValue = rawValue
        guard date() != nil else { return nil }
    }

    /// The day `date` falls on in `timeZone`.
    public init(_ date: Date, timeZone: TimeZone = .current) {
        rawValue = Self.formatter("yyyy-MM-dd", timeZone).string(from: date)
    }

    /// Midnight at the start of this day in `timeZone`.
    public func date(timeZone: TimeZone = .current) -> Date? {
        let f = Self.formatter("yyyy-MM-dd", timeZone)
        // Round-trip so "2026-2-3" or trailing text isn't quietly accepted.
        return f.date(from: rawValue).flatMap { f.string(from: $0) == rawValue ? $0 : nil }
    }

    /// "expires Dec 31 (in 13d 9h)" / "expired Dec 31". The day is *exclusive*:
    /// credits that expire on Dec 31 are gone from its first minute, so this
    /// counts down to midnight at the end of Dec 30.
    /// `countdown: false` drops the "(in …)" for the compact table.
    public func expiryText(now: Date = Date(), timeZone: TimeZone = .current, countdown: Bool = true) -> String {
        let day = shortText(timeZone: timeZone)
        guard let left = UsageReading.resetCountdown(to: date(timeZone: timeZone), now: now) else {
            return "expired \(day)"
        }
        return "expires \(day)" + (countdown ? " (\(left.replacingOccurrences(of: "resets ", with: "")))" : "")
    }

    /// "expires in 13d 9h", worded like the windows' "resets in …" so the
    /// popover's rows read alike; "expired Dec 31" once the day has started.
    public func expiryCountdown(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        UsageReading.resetCountdown(to: date(timeZone: timeZone), now: now)?
            .replacingOccurrences(of: "resets ", with: "expires ")
            ?? expiryText(now: now, timeZone: timeZone)
    }

    /// "Dec 31".
    func shortText(timeZone: TimeZone = .current) -> String {
        date(timeZone: timeZone).map { Self.formatter("MMM d", timeZone).string(from: $0) } ?? rawValue
    }

    private static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = format
        f.isLenient = false
        return f
    }
}
