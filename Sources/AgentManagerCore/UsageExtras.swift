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
