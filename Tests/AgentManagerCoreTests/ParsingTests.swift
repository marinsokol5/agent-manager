import XCTest
@testable import AgentManagerCore

final class ParsingTests: XCTestCase {
    let fm = FileManager.default

    // MARK: LoginOutputParser

    func testFirstURLStripsTrailingPunctuation() {
        let text = "Visit (https://claude.ai/oauth/authorize?code=abc123). to continue"
        XCTAssertEqual(
            LoginOutputParser.firstURL(in: text),
            "https://claude.ai/oauth/authorize?code=abc123")
    }

    func testFirstURLNilWhenAbsent() {
        XCTAssertNil(LoginOutputParser.firstURL(in: "no link here"))
    }

    func testIndicatesSuccessMatchesKnownMarkers() {
        XCTAssertTrue(LoginOutputParser.indicatesSuccess("…\nSuccessfully logged in as you@x.com"))
        XCTAssertTrue(LoginOutputParser.indicatesSuccess("Login successful"))
        XCTAssertFalse(LoginOutputParser.indicatesSuccess("Please run /login"))
    }

    // MARK: IdentityVerifier.readOAuthAccount

    func testReadsOAuthAccountEmail() throws {
        let url = tempFile(contents: #"{"oauthAccount":{"emailAddress":"me@example.com","accountUuid":"x"}}"#)
        let result = IdentityVerifier.readOAuthAccount(at: url)
        XCTAssertTrue(result.present)
        XCTAssertEqual(result.email, "me@example.com")
    }

    func testOAuthAccountAbsentWhenMissing() throws {
        let url = tempFile(contents: #"{"someOtherKey":1}"#)
        let result = IdentityVerifier.readOAuthAccount(at: url)
        XCTAssertFalse(result.present)
        XCTAssertNil(result.email)
    }

    func testOAuthAccountAbsentWhenFileMissing() {
        let missing = fm.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).json")
        XCTAssertFalse(IdentityVerifier.readOAuthAccount(at: missing).present)
    }

    // MARK: AccountID

    func testAccountIDValidation() {
        XCTAssertNoThrow(try AccountID.validate("claude-work_2"))
        XCTAssertThrowsError(try AccountID.validate(""))
        XCTAssertThrowsError(try AccountID.validate("has space"))
        XCTAssertThrowsError(try AccountID.validate("../escape"))
    }

    // MARK: Provider facts

    func testProviderIsolationEnvAndIdentityFile() {
        XCTAssertEqual(Provider.claude.configHomeEnvKey, "CLAUDE_CONFIG_DIR")
        XCTAssertEqual(Provider.claude.identityFileName, ".claude.json")
        XCTAssertEqual(Provider.claude.keychainServicePrefix, "Claude Code-credentials")
    }

    // MARK: ClaudeUsageFetcher decode (real captured payload)

    func testClaudeUsageDecodeUsesPercentNotScaledUtilization() throws {
        // Real api.anthropic.com/api/oauth/usage body: utilization is already a
        // 0–100 percent (3.0 == 3%), matching limits[].percent. Guards against the
        // old `* 100` bug that rendered 300% / 1300%.
        let json = """
        {"five_hour":{"utilization":3.0,"resets_at":"2026-06-25T12:00:00.945558+00:00"},
         "seven_day":{"utilization":13.0,"resets_at":"2026-06-30T05:00:00.945584+00:00"},
         "limits":[
           {"kind":"session","group":"session","percent":3,"resets_at":"2026-06-25T12:00:00.945558+00:00","is_active":false},
           {"kind":"weekly_all","group":"weekly","percent":13,"resets_at":"2026-06-30T05:00:00.945584+00:00","is_active":true}]}
        """
        let reading = try ClaudeUsageFetcher.decodeForTesting(Data(json.utf8))
        XCTAssertEqual(reading.primaryUsedPercent, 3)
        XCTAssertEqual(reading.secondaryUsedPercent, 13)
        XCTAssertEqual(reading.primaryRemainingPercent, 97)
        XCTAssertEqual(reading.secondaryRemainingPercent, 87)
        XCTAssertNotNil(reading.primaryResetsAt)
        XCTAssertNotNil(reading.secondaryResetsAt)
    }

    func testClaudeUsageDecodeFallsBackToWindowUtilization() throws {
        // No `limits` array → fall back to the five_hour/seven_day windows, still
        // treating utilization as an already-0–100 percent.
        let json = """
        {"five_hour":{"utilization":42.0,"resets_at":"2026-06-25T12:00:00Z"},
         "seven_day":{"utilization":7.0,"resets_at":"2026-06-30T05:00:00Z"}}
        """
        let reading = try ClaudeUsageFetcher.decodeForTesting(Data(json.utf8))
        XCTAssertEqual(reading.primaryUsedPercent, 42)
        XCTAssertEqual(reading.secondaryUsedPercent, 7)
    }

    // MARK: CodexUsageFetcher decode + account-id (real captured payload)

    func testCodexUsageDecodeReadsRateLimitWindows() throws {
        // Real chatgpt.com/backend-api/wham/usage body: used_percent are integers
        // (0–100), reset_at is epoch seconds. A fresh window reports 1% used,
        // which we floor to 0 (see usedPercent heuristic) → 100% left.
        let json = """
        {"rate_limit":{"allowed":true,
          "primary_window":{"used_percent":1,"reset_at":1782392410},
          "secondary_window":{"used_percent":34,"reset_at":1782979210}}}
        """
        let reading = try CodexUsageFetcher.decodeForTesting(Data(json.utf8))
        XCTAssertEqual(reading.primaryUsedPercent, 0)        // 1 floored to 0
        XCTAssertEqual(reading.primaryRemainingPercent, 100)
        XCTAssertEqual(reading.secondaryUsedPercent, 34)     // real usage passes through
        XCTAssertEqual(reading.primaryResetsAt, Date(timeIntervalSince1970: 1782392410))
        XCTAssertEqual(reading.secondaryResetsAt, Date(timeIntervalSince1970: 1782979210))
    }

    func testCodexUsageDecodeToleratesFractionalUsedPercent() throws {
        // If the backend ever returns used_percent as a float, round it rather
        // than dropping the window (which would otherwise show "no data").
        let json = """
        {"rate_limit":{
          "primary_window":{"used_percent":0.7,"reset_at":1782392410},
          "secondary_window":{"used_percent":"12","reset_at":1782392410.0}}}
        """
        let reading = try CodexUsageFetcher.decodeForTesting(Data(json.utf8))
        XCTAssertEqual(reading.primaryUsedPercent, 0)        // 0.7 → rounds to 1 → floored to 0
        XCTAssertEqual(reading.primaryRemainingPercent, 100)
        XCTAssertEqual(reading.secondaryUsedPercent, 12)     // numeric string, above the floor
        XCTAssertEqual(reading.secondaryResetsAt, Date(timeIntervalSince1970: 1782392410)) // float epoch
    }

    func testCodexUsageDecodeReadsCreditsAndBankedResets() throws {
        // Real wham/usage fields: the balance is a decimal string.
        let json = """
        {"rate_limit":{"primary_window":{"used_percent":100,"reset_at":1797496498}},
         "credits":{"has_credits":true,"unlimited":false,"balance":"62810.2828930000"},
         "rate_limit_reset_credits":{"available_count":1,"applicable_available_count":1}}
        """
        let reading = try CodexUsageFetcher.decodeForTesting(Data(json.utf8))
        XCTAssertEqual(reading.credits?.amountText, "62,810")
        XCTAssertEqual(reading.bankedResets, BankedResets(availableCount: 1))
    }

    func testCodexUsageDecodeOmitsAbsentCreditsAndResets() throws {
        for extras in [
            "",
            #","credits":null,"rate_limit_reset_credits":null"#,
            #","credits":{"has_credits":false,"unlimited":false,"balance":"0"},"rate_limit_reset_credits":{"available_count":0}"#,
        ] {
            let reading = try CodexUsageFetcher.decodeForTesting(Data("{\"rate_limit\":{}\(extras)}".utf8))
            XCTAssertNil(reading.credits)
            XCTAssertNil(reading.bankedResets)
        }
        let unlimited = try CodexUsageFetcher.decodeForTesting(
            Data(#"{"credits":{"has_credits":true,"unlimited":true,"balance":null}}"#.utf8))
        XCTAssertEqual(unlimited.credits?.amountText, "Unlimited")
    }

    func testCodexResetExpiriesKeepOnlyAvailableOnes() throws {
        // Real rate-limit-reset-credits shape (microsecond timestamps).
        let json = """
        {"credits":[
          {"status":"available","expires_at":"2026-12-26T05:22:15.295545Z"},
          {"status":"redeemed","expires_at":"2026-12-20T05:22:15.295545Z"},
          {"status":"available","expires_at":null}],
         "available_count":2}
        """
        let expiries = try XCTUnwrap(CodexUsageFetcher.decodeResetExpiries(Data(json.utf8)))
        XCTAssertEqual(expiries.count, 1)
        XCTAssertEqual(expiries[0].timeIntervalSince1970, 1_798_262_535, accuracy: 1)
        XCTAssertNil(CodexUsageFetcher.decodeResetExpiries(Data("{}".utf8)))
    }

    func testBankedResetExpiryCacheRefetchesOnCountChangeAndAge() async {
        let cache = BankedResetExpiryCache()
        let now = Date(timeIntervalSince1970: 1_797_487_000)
        let expiry = now.addingTimeInterval(86_400)
        await cache.store([expiry], accountID: "a", count: 1, now: now)
        let fresh = await cache.expiries(accountID: "a", count: 1, now: now.addingTimeInterval(300))
        XCTAssertEqual(fresh, [expiry])
        let granted = await cache.expiries(accountID: "a", count: 2, now: now)
        XCTAssertNil(granted)
        let aged = await cache.expiries(
            accountID: "a", count: 1, now: now.addingTimeInterval(BankedResetExpiryCache.maxAge))
        XCTAssertNil(aged)
        // A failure is remembered too, but for less long.
        await cache.store(nil, accountID: "a", count: 1, now: now)
        let failed = await cache.expiries(accountID: "a", count: 1, now: now.addingTimeInterval(300))
        XCTAssertEqual(failed, [])
        let retry = await cache.expiries(
            accountID: "a", count: 1, now: now.addingTimeInterval(BankedResetExpiryCache.failureMaxAge))
        XCTAssertNil(retry)
    }

    func testCachedReadingWithoutCreditsStillDecodes() throws {
        // usage.json written by a version that predates credits.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = #"{"fetchedAt":"2026-12-17T05:58:52Z","primaryUsedPercent":100,"secondaryUsedPercent":93}"#
        let reading = try decoder.decode(UsageReading.self, from: Data(old.utf8))
        XCTAssertEqual(reading.primaryUsedPercent, 100)
        XCTAssertNil(reading.credits)
        XCTAssertNil(reading.bankedResets)
    }

    func testCodexAccountIdComesFromJWTClaimNotUserId() {
        // ChatGPT-Account-Id must be the JWT's chatgpt_account_id claim. Build a
        // synthetic unsigned JWT carrying it (no real token in tests).
        func b64url(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(#"{"alg":"none"}"#)
        let payload = b64url(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"2e1d5a02-acct"}}"#)
        let token = "\(header).\(payload)."
        XCTAssertEqual(CodexAuth.chatgptAccountId(accessToken: token), "2e1d5a02-acct")
        XCTAssertNil(CodexAuth.chatgptAccountId(accessToken: "not-a-jwt"))
    }

    // MARK: CodexUsageFetcher 401/403 classification (real captured rejection)

    /// The real `wham/usage` 401 body from the revoked-token incident (served as
    /// `text/plain`, alongside header `x-openai-ide-error-code: token_expired`).
    private let codexTokenExpiredBody = """
    {"error":{"message":"Your authentication token has expired. Please try refreshing it.",
      "type":"invalid_request_error","code":"token_expired","param":null},
     "status":401,
     "detail":{"code":"token_expired","message":"Your authentication token has expired. Please try refreshing it."}}
    """

    private func codexRejection(
        _ status: Int, header: String? = nil, body: String = "", lastRefresh: Date? = nil) -> UsageFetchError
    {
        CodexUsageFetcher.classifyRejectionForTesting(
            statusCode: status, errorCodeHeader: header, body: Data(body.utf8),
            accountID: "codex-ms55", lastRefresh: lastRefresh)
    }

    private func assertTokenRevoked(
        _ error: UsageFetchError, lastRefresh expected: Date? = nil,
        file: StaticString = #filePath, line: UInt = #line)
    {
        guard case let .tokenRevoked(accountID, lastRefresh) = error else {
            return XCTFail("expected .tokenRevoked, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(accountID, "codex-ms55", file: file, line: line)
        XCTAssertEqual(lastRefresh, expected, file: file, line: line)
    }

    private func assertUnauthorized(_ error: UsageFetchError, file: StaticString = #filePath, line: UInt = #line) {
        guard case .unauthorized = error else {
            return XCTFail("expected .unauthorized, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(error.errorDescription,
                       "Usage API rejected the token (401/403) — re-login this account.",
                       file: file, line: line)
    }

    func testCodexRejectionTokenExpiredHeaderOnly() {
        // A non-JSON body (say a proxy rewrote it) still classifies off the header,
        // whatever its case/whitespace.
        assertTokenRevoked(codexRejection(401, header: "token_expired", body: "Unauthorized"))
        assertTokenRevoked(codexRejection(401, header: " Token_Expired "))
    }

    func testCodexRejectionTokenExpiredBodyOnly() {
        // Header stripped → the body's error.code / detail.code carry it, each alone.
        assertTokenRevoked(codexRejection(401, body: codexTokenExpiredBody))
        assertTokenRevoked(codexRejection(401, body: #"{"error":{"code":"token_expired"}}"#))
        assertTokenRevoked(codexRejection(401, body: #"{"detail":{"code":"token_expired"}}"#))
    }

    func testCodexRejectionPlain401KeepsGenericMessage() {
        assertUnauthorized(codexRejection(401))
        assertUnauthorized(codexRejection(401, body: "<html>Unauthorized</html>"))
        // A different reason code is not a revocation.
        assertUnauthorized(codexRejection(
            401, header: "invalid_token", body: #"{"error":{"code":"invalid_api_key"}}"#))
    }

    func testCodexRejection403StaysUnauthorizedEvenWithCode() {
        // 403 is an authorization refusal a fresh login isn't known to fix.
        assertUnauthorized(codexRejection(403, body: "<html>Just a moment...</html>"))
        assertUnauthorized(codexRejection(403, header: "token_expired", body: codexTokenExpiredBody))
    }

    func testCodexTokenRevokedMessageNamesManagedLoginAndAge() throws {
        let lastRefresh = try XCTUnwrap(CodexUsageFetcher.parseLastRefreshForTesting("2026-09-28T08:49:28.060093Z"))
        let error = codexRejection(401, header: "token_expired", lastRefresh: lastRefresh)
        assertTokenRevoked(error, lastRefresh: lastRefresh)

        let now = lastRefresh.addingTimeInterval(9 * 86400 + 3600)
        guard case let .tokenRevoked(accountID, stamp) = error else { return XCTFail() }
        let message = UsageFetchError.tokenRevokedMessage(accountID: accountID, lastRefresh: stamp, now: now)
        XCTAssertTrue(message.contains("revoked"), message)
        XCTAssertTrue(message.contains("“am run codex-ms55 login”"), message)
        XCTAssertTrue(message.contains("~/.codex"), message)
        XCTAssertTrue(message.hasSuffix("Its auth.json was last refreshed 9d ago."), message)

        // No stamp → no age clause; a future stamp (clock skew) never reads negative.
        XCTAssertFalse(UsageFetchError.tokenRevokedMessage(accountID: "codex-ms55", lastRefresh: nil)
            .contains("last refreshed"))
        XCTAssertTrue(UsageFetchError.tokenRevokedMessage(
            accountID: "codex-ms55", lastRefresh: now.addingTimeInterval(120), now: now)
            .hasSuffix("last refreshed 0s ago."))
    }

    func testCodexLastRefreshParsesMicrosecondsAndPlainSeconds() {
        // Codex writes microseconds; the age only needs whole seconds.
        XCTAssertEqual(CodexUsageFetcher.parseLastRefreshForTesting("2026-10-07T08:49:28.060093Z")?
            .timeIntervalSince1970.rounded(.down), 1_791_362_968)
        XCTAssertEqual(CodexUsageFetcher.parseLastRefreshForTesting("2026-10-07T08:49:28Z")?
            .timeIntervalSince1970, 1_791_362_968)
        XCTAssertEqual(CodexUsageFetcher.parseLastRefreshForTesting("2026-10-07T10:49:28.5+02:00")?
            .timeIntervalSince1970.rounded(.down), 1_791_362_968)
        XCTAssertNil(CodexUsageFetcher.parseLastRefreshForTesting("not a date"))
    }

    // MARK: ClaudeCredentials expiry / needsRefresh

    func testClaudeCredentialsParsesMillisExpiryAndToken() throws {
        // Claude stores expiresAt as epoch *milliseconds*.
        let expMillis = 1_782_392_410_000.0
        let json = #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x","expiresAt":\#(Int(expMillis))}}"#
        let blob = try XCTUnwrap(ClaudeCredentials.parse(Data(json.utf8)))
        XCTAssertEqual(blob.accessToken, "sk-ant-oat01-x")
        XCTAssertEqual(blob.expiresAt, Date(timeIntervalSince1970: expMillis / 1000))
    }

    /// The blob Claude Code leaves when a login reaches its time limit: the item
    /// still reads, but the tokens are blanked. That is "signed out", not
    /// "undecodable" — the distinction is what lets a background poll report it.
    func testClaudeCredentialsClassifiesEndedLoginAsSignedOut() {
        let ended = #"""
        {"mcpOAuth":{"x|1":{"accessToken":"mcp-token"}},
         "claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,
                          "refreshTokenExpiresAt":1794332372000,"loginEnded":"time_limit",
                          "subscriptionType":"max"}}
        """#
        XCTAssertEqual(ClaudeCredentials.classify(Data(ended.utf8)), .signedOut(reason: "time_limit"))
        XCTAssertNil(ClaudeCredentials.parse(Data(ended.utf8)))

        // A logout that leaves only MCP entries (or no reason) is signed out too.
        let mcpOnly = #"{"mcpOAuth":{"x|1":{"accessToken":"mcp-token"}}}"#
        XCTAssertEqual(ClaudeCredentials.classify(Data(mcpOnly.utf8)), .signedOut(reason: nil))

        // Only non-JSON is "couldn't read"; a live token is valid.
        XCTAssertNil(ClaudeCredentials.classify(Data("not json".utf8)))
        let live = #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x","expiresAt":1782392410000}}"#
        guard case .valid = ClaudeCredentials.classify(Data(live.utf8)) else {
            return XCTFail("a blob with an access token must classify as valid")
        }
    }

    func testLoginEndedErrorNamesTheManagedLoginAndRequiresLogin() {
        let timeLimit = UsageFetchError.loginEnded(accountID: "claude-ms55", reason: "time_limit")
        let message = timeLimit.errorDescription ?? ""
        XCTAssertTrue(message.contains("time limit"))
        XCTAssertTrue(message.contains("am run claude-ms55"))
        XCTAssertTrue(UsageFetchError.loginEnded(accountID: "a", reason: nil)
            .errorDescription?.contains("signed out") ?? false)

        XCTAssertTrue(timeLimit.requiresLogin)
        XCTAssertTrue(UsageFetchError.unauthorized.requiresLogin)
        XCTAssertFalse(UsageFetchError.rateLimited(retryAfter: nil).requiresLogin)
        XCTAssertFalse(UsageFetchError.refreshDeferred.requiresLogin)
    }

    func testUsageReadingStalenessAndDayFreshnessLabel() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        func reading(age: TimeInterval) -> UsageReading {
            UsageReading(primaryUsedPercent: 0, primaryResetsAt: nil, secondaryUsedPercent: 0,
                         secondaryResetsAt: nil, fetchedAt: now.addingTimeInterval(-age))
        }
        XCTAssertFalse(reading(age: 600).isStale(now: now))
        XCTAssertTrue(reading(age: 3601).isStale(now: now))
        XCTAssertEqual(reading(age: 27 * 3600).freshnessLabel(now: now), "27h ago")
        XCTAssertEqual(reading(age: 3 * 86400 + 5).freshnessLabel(now: now), "3d ago")
    }

    func testClaudeCredentialsNeedsRefreshHonorsMarginAndUnknowns() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func blob(_ exp: Date?) -> ClaudeCredentials.Blob { .init(accessToken: "t", expiresAt: exp) }

        // Expired and within-margin → refresh; comfortably valid → don't.
        XCTAssertTrue(ClaudeCredentials.needsRefresh(blob(now.addingTimeInterval(-10)), now: now))
        XCTAssertTrue(ClaudeCredentials.needsRefresh(blob(now.addingTimeInterval(30)), now: now, margin: 60))
        XCTAssertFalse(ClaudeCredentials.needsRefresh(blob(now.addingTimeInterval(600)), now: now, margin: 60))
        // No token at all → refresh; unknown expiry → let the request try.
        XCTAssertTrue(ClaudeCredentials.needsRefresh(nil, now: now))
        XCTAssertFalse(ClaudeCredentials.needsRefresh(blob(nil), now: now))
    }

    // MARK: KeychainGrantStore (security-CLI grant memory)

    private func makeGrantStoreFixture() throws -> (store: KeychainGrantStore, fileURL: URL, defaults: UserDefaults) {
        let dir = fm.temporaryDirectory.appendingPathComponent("am-grants-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let suite = "am-grant-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let fileURL = dir.appendingPathComponent("keychain-grants.json")
        return (KeychainGrantStore(fileURL: fileURL, legacyDefaults: defaults), fileURL, defaults)
    }

    func testKeychainGrantStoreRoundTrip() throws {
        let (store, _, _) = try makeGrantStoreFixture()
        let svc = "Claude Code-credentials-abc123"
        XCTAssertFalse(store.isGranted(svc))
        store.markGranted(svc)
        XCTAssertTrue(store.isGranted(svc))
        // Idempotent + isolated per service.
        store.markGranted(svc)
        XCTAssertFalse(store.isGranted("other-svc"))
        store.clearGranted(svc)
        XCTAssertFalse(store.isGranted(svc))
    }

    func testKeychainGrantStoreMigratesLegacyDefaultsAndSharesViaFile() throws {
        let (store, fileURL, defaults) = try makeGrantStoreFixture()
        // Older builds kept the flags in (per-process) UserDefaults; the first
        // load seeds the shared file from them and clears the legacy key.
        defaults.set(["svc-a", "svc-b"], forKey: "keychainSecurityCLIGrantedServices")
        XCTAssertTrue(store.isGranted("svc-a"))
        XCTAssertTrue(fm.fileExists(atPath: fileURL.path))
        XCTAssertNil(defaults.stringArray(forKey: "keychainSecurityCLIGrantedServices"))
        // A second store on the same file (≈ another process: app vs am vs
        // daemon) sees the same grants without any defaults of its own —
        // the cross-process gap the file replaces UserDefaults to close.
        let otherDefaults = try XCTUnwrap(UserDefaults(suiteName: "am-grant-\(UUID().uuidString)"))
        let other = KeychainGrantStore(fileURL: fileURL, legacyDefaults: otherDefaults)
        XCTAssertTrue(other.isGranted("svc-b"))
        other.clearGranted("svc-b") // self-heal propagates back the same way
        XCTAssertFalse(store.isGranted("svc-b"))
        XCTAssertTrue(store.isGranted("svc-a"))
    }

    // MARK: UsageReportRenderer (am usage)

    func testUsageRendererBarAndReset() {
        // Bar fill = the given (remaining) percent.
        XCTAssertEqual(UsageReportRenderer.barString(filledPercent: 50, width: 10, color: false), "[█████░░░░░]")
        XCTAssertEqual(UsageReportRenderer.barString(filledPercent: 0, width: 4, color: false), "[░░░░]")
        XCTAssertEqual(UsageReportRenderer.barString(filledPercent: 100, width: 4, color: false), "[████]")
        XCTAssertEqual(UsageReportRenderer.barString(filledPercent: 150, width: 4, color: false), "[████]") // clamps

        let tz = TimeZone(identifier: "Europe/Amsterdam")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 25, hour: 10))!
        let sameDay = cal.date(from: DateComponents(year: 2026, month: 6, day: 25, hour: 18, minute: 20))!
        let otherDay = cal.date(from: DateComponents(year: 2026, month: 6, day: 26, hour: 4))!
        XCTAssertEqual(
            UsageReportRenderer.formatReset(sameDay, now: now, timeZone: tz),
            "Resets 6:20pm (in 8h 20m) · Europe/Amsterdam")
        XCTAssertEqual(
            UsageReportRenderer.formatReset(otherDay, now: now, timeZone: tz),
            "Resets Jun 26 at 4am (in 18h 0m) · Europe/Amsterdam")
        // Compact view drops the zone but keeps the relative countdown.
        XCTAssertEqual(
            UsageReportRenderer.formatReset(sameDay, now: now, timeZone: tz, includeZone: false),
            "Resets 6:20pm (in 8h 20m)")
        XCTAssertNil(UsageReportRenderer.formatReset(nil, now: now, timeZone: tz))
    }

    func testUsageRendererPlainOutput() {
        let account = Account(
            id: "claude-ms18", label: "Claude MS18", provider: .claude, home: "/tmp/x",
            status: .connected, keychainService: "svc")
        let reading = UsageReading(
            primaryUsedPercent: 24, primaryResetsAt: nil,
            secondaryUsedPercent: 50, secondaryResetsAt: nil)
        let out = UsageReportRenderer.render(account: account, reading: reading, color: false)
        XCTAssertTrue(out.contains("Current session"))
        XCTAssertTrue(out.contains("76% left")) // remaining, not used
        XCTAssertTrue(out.contains("Current week (all models)"))
        XCTAssertTrue(out.contains("50% left"))
        XCTAssertFalse(out.contains("used"))
        XCTAssertFalse(out.contains("\u{1B}[")) // no ANSI when color is off
    }

    func testUsageRendererShowsCreditsAndBankedResets() {
        let now = Date(timeIntervalSince1970: 1_797_487_000)
        let account = Account(
            id: "codex-ms55", label: "Codex", provider: .codex, home: "/tmp/x",
            status: .connected, keychainService: nil)
        let reading = UsageReading(
            primaryUsedPercent: 100, primaryResetsAt: nil, secondaryUsedPercent: 93, secondaryResetsAt: nil,
            credits: UsageCredits(balance: 62810.28),
            bankedResets: BankedResets(availableCount: 1, expiries: [now.addingTimeInterval(9 * 86_400)]),
            fetchedAt: now)
        let detail = UsageReportRenderer.render(account: account, reading: reading, now: now, color: false)
        XCTAssertTrue(detail.contains("Credits\n62,810 left"))
        XCTAssertTrue(detail.contains("Banked resets\n1 available\nExpires "))
        XCTAssertTrue(detail.contains("(in 9d 0h)"))
        let table = UsageReportRenderer.renderCompact(
            [.init(account: account, reading: reading)], window: .session, now: now, color: false)
        XCTAssertTrue(table.hasSuffix(" · 62,810 credits · 1 banked reset"))
    }

    func testCalendarDayExpiryCountsDownToTheStartOfTheDay() throws {
        let day = try XCTUnwrap(CalendarDay(rawValue: "2026-12-31"))
        let taipei = TimeZone(identifier: "Asia/Taipei")!
        let honolulu = TimeZone(identifier: "Pacific/Honolulu")!
        let now = Date(timeIntervalSince1970: 1_797_487_000) // Dec 17 13:56 Taipei, Dec 16 in Honolulu
        XCTAssertEqual(day.expiryText(now: now, timeZone: taipei), "expires Dec 31 (in 13d 10h)")
        XCTAssertEqual(day.expiryText(now: now, timeZone: honolulu), "expires Dec 31 (in 14d 4h)")
        XCTAssertEqual(day.expiryText(now: now, timeZone: taipei, countdown: false), "expires Dec 31")
        XCTAssertEqual(day.expiryCountdown(now: now, timeZone: taipei), "expires in 13d 10h")
        // Exclusive: still running in the last minute of Dec 30, gone at midnight.
        let midnight = try XCTUnwrap(day.date(timeZone: taipei))
        XCTAssertEqual(day.expiryCountdown(now: midnight.addingTimeInterval(-60), timeZone: taipei), "expires in 1m")
        XCTAssertEqual(day.expiryCountdown(now: midnight, timeZone: taipei), "expired Dec 31")
        XCTAssertEqual(day.expiryText(now: midnight, timeZone: taipei), "expired Dec 31")
        for bad in ["", "2026-13-01", "2026-02-30", "2026-2-3", "soon"] {
            XCTAssertNil(CalendarDay(rawValue: bad), bad)
        }
    }

    func testCreditsExpiryRoundTripsAndABadOneIsDropped() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var account = Account(id: "codex-ms55", label: "Codex", provider: .codex, home: "/tmp/x")
        XCTAssertFalse(String(decoding: try encoder.encode(account), as: UTF8.self).contains("creditsExpireOn"))
        account.creditsExpireOn = CalendarDay(rawValue: "2026-12-31")
        let json = String(decoding: try encoder.encode(account), as: UTF8.self)
        XCTAssertTrue(json.contains(#""creditsExpireOn":"2026-12-31""#))
        XCTAssertEqual(try decoder.decode(Account.self, from: Data(json.utf8)).creditsExpireOn, account.creditsExpireOn)
        let bad = json.replacingOccurrences(of: "2026-12-31", with: "someday")
        XCTAssertNil(try decoder.decode(Account.self, from: Data(bad.utf8)).creditsExpireOn)
    }

    func testUsageRendererShowsEnteredCreditsExpiry() {
        let now = Date(timeIntervalSince1970: 1_797_487_000)
        let tz = TimeZone(identifier: "Asia/Taipei")!
        let account = Account(
            id: "codex-ms55", label: "Codex", provider: .codex, home: "/tmp/x", status: .connected,
            creditsExpireOn: CalendarDay(rawValue: "2026-12-31"))
        let reading = UsageReading(
            primaryUsedPercent: 100, primaryResetsAt: nil, secondaryUsedPercent: 93, secondaryResetsAt: nil,
            credits: UsageCredits(balance: 62810.28), fetchedAt: now)
        let detail = UsageReportRenderer.render(account: account, reading: reading, now: now, timeZone: tz, color: false)
        XCTAssertTrue(detail.contains("62,810 left\nExpires Dec 31 (in 13d 10h)"))
        let table = UsageReportRenderer.renderCompact(
            [.init(account: account, reading: reading)], window: .session, now: now, timeZone: tz, color: false)
        XCTAssertTrue(table.hasSuffix(" · 62,810 credits (expires Dec 31)"))
    }

    func testUsageRendererCompactPreservesCallerOrderAndHandlesGaps() {
        func acct(_ id: String) -> Account {
            Account(id: id, label: id, provider: .claude, home: "/tmp/\(id)", status: .connected, keychainService: "s")
        }
        func reading(_ used: Int?) -> UsageReading {
            UsageReading(primaryUsedPercent: used, primaryResetsAt: nil, secondaryUsedPercent: 0, secondaryResetsAt: nil)
        }
        // Rows arrive in canonical priority order; the table must keep exactly that
        // order — including unknown/errored agents in place (no urgency re-sort).
        let rows: [UsageReportRenderer.Row] = [
            .init(account: acct("plenty"), reading: reading(10)),  // 90% left
            .init(account: acct("low"), reading: reading(80)),     // 20% left
            .init(account: acct("nodata"), reading: reading(nil)),
            .init(account: acct("errd"), reading: nil, error: "rate limited"),
        ]
        let out = UsageReportRenderer.renderCompact(rows, window: .session, color: false)
        let lines = out.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "Current session")
        // Body rows appear in caller order: plenty, low, nodata, errd.
        let body = lines.dropFirst().joined(separator: "\n")
        let iPlenty = try! XCTUnwrap(body.range(of: "plenty"))
        let iLow = try! XCTUnwrap(body.range(of: "low"))
        let iNodata = try! XCTUnwrap(body.range(of: "nodata"))
        let iErrd = try! XCTUnwrap(body.range(of: "errd"))
        XCTAssertLessThan(iPlenty.lowerBound, iLow.lowerBound)
        XCTAssertLessThan(iLow.lowerBound, iNodata.lowerBound)
        XCTAssertLessThan(iNodata.lowerBound, iErrd.lowerBound)
        XCTAssertTrue(out.contains("20% left"))
        XCTAssertTrue(out.contains("90% left"))
        XCTAssertTrue(out.contains("no data"))
        XCTAssertTrue(out.contains("! rate limited"))
    }

    // MARK: ClockStyle / Preferences

    func testClockStyleTimeString() {
        let tz = TimeZone(identifier: "Europe/Amsterdam")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let roundHour = cal.date(from: DateComponents(year: 2026, month: 6, day: 25, hour: 16))!
        let withMinutes = cal.date(from: DateComponents(year: 2026, month: 6, day: 25, hour: 16, minute: 20))!

        // 12-hour drops the minutes on round hours; 24-hour always shows "HH:mm".
        XCTAssertEqual(ClockStyle.twelveHour.timeString(roundHour, timeZone: tz), "4pm")
        XCTAssertEqual(ClockStyle.twelveHour.timeString(withMinutes, timeZone: tz), "4:20pm")
        XCTAssertEqual(ClockStyle.twentyFourHour.timeString(roundHour, timeZone: tz), "16:00")
        XCTAssertEqual(ClockStyle.twentyFourHour.timeString(withMinutes, timeZone: tz), "16:20")
    }

    func testClockStyleDateBearingFormats() {
        let tz = TimeZone(identifier: "Europe/Amsterdam")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        // A Wednesday, with seconds, so every field of every format is exercised.
        let date = cal.date(from: DateComponents(year: 2026, month: 7, day: 1, hour: 16, minute: 4, second: 15))!

        XCTAssertEqual(ClockStyle.twelveHour.preciseTimeString(date, timeZone: tz), "4:04:15pm")
        XCTAssertEqual(ClockStyle.twentyFourHour.preciseTimeString(date, timeZone: tz), "16:04:15")

        XCTAssertEqual(ClockStyle.twelveHour.dayTimeString(date, timeZone: tz), "Wed 4:04pm")
        XCTAssertEqual(ClockStyle.twentyFourHour.dayTimeString(date, timeZone: tz), "Wed 16:04")

        XCTAssertEqual(ClockStyle.twelveHour.dateTimeString(date, timeZone: tz), "Wed 01 Jul 4:04pm")
        XCTAssertEqual(ClockStyle.twentyFourHour.dateTimeString(date, timeZone: tz), "Wed 01 Jul 16:04")
        XCTAssertEqual(
            ClockStyle.twelveHour.dateTimeString(date, timeZone: tz, seconds: true), "Wed 01 Jul 4:04:15pm")
        XCTAssertEqual(
            ClockStyle.twentyFourHour.dateTimeString(date, timeZone: tz, seconds: true), "Wed 01 Jul 16:04:15")

        XCTAssertEqual(ClockStyle.twelveHour.stampString(date, timeZone: tz), "07-01 4:04:15pm")
        XCTAssertEqual(ClockStyle.twentyFourHour.stampString(date, timeZone: tz), "07-01 16:04:15")
    }

    func testClockStyleMinuteAndHourLabels() {
        // Midnight, noon, and hour 24 are where 12-hour conversion goes wrong.
        XCTAssertEqual(ClockStyle.twelveHour.minuteString(0), "12am")
        XCTAssertEqual(ClockStyle.twelveHour.minuteString(300), "5am")
        XCTAssertEqual(ClockStyle.twelveHour.minuteString(750), "12:30pm")
        XCTAssertEqual(ClockStyle.twelveHour.minuteString(1410), "11:30pm")
        XCTAssertEqual(ClockStyle.twelveHour.minuteString(1440), "12am")
        XCTAssertEqual(ClockStyle.twentyFourHour.minuteString(300), "05:00")
        XCTAssertEqual(ClockStyle.twentyFourHour.minuteString(1410), "23:30")
        XCTAssertEqual(ClockStyle.twentyFourHour.minuteString(1440), "24:00")

        XCTAssertEqual(ClockStyle.twelveHour.hourTick(0), "12a")
        XCTAssertEqual(ClockStyle.twelveHour.hourTick(5), "5a")
        XCTAssertEqual(ClockStyle.twelveHour.hourTick(12), "12p")
        XCTAssertEqual(ClockStyle.twelveHour.hourTick(14), "2p")
        XCTAssertEqual(ClockStyle.twelveHour.hourTick(24), "12a")
        XCTAssertEqual(ClockStyle.twentyFourHour.hourTick(9), "09")
        XCTAssertEqual(ClockStyle.twentyFourHour.hourTick(14), "14")
    }

    func testFormatResetHonorsClockStyle() {
        let tz = TimeZone(identifier: "Europe/Amsterdam")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 25, hour: 10))!
        let sameDay = cal.date(from: DateComponents(year: 2026, month: 6, day: 25, hour: 18, minute: 20))!
        let otherDay = cal.date(from: DateComponents(year: 2026, month: 6, day: 26, hour: 4))!

        XCTAssertEqual(
            UsageReportRenderer.formatReset(sameDay, now: now, timeZone: tz, clockStyle: .twentyFourHour),
            "Resets 18:20 (in 8h 20m) · Europe/Amsterdam")
        XCTAssertEqual(
            UsageReportRenderer.formatReset(otherDay, now: now, timeZone: tz, clockStyle: .twentyFourHour),
            "Resets Jun 26 at 04:00 (in 18h 0m) · Europe/Amsterdam")
    }

    func testPreferencesStoreRoundTripAndDefault() {
        let url = fm.temporaryDirectory.appendingPathComponent("am-prefs-\(UUID().uuidString).json")
        let store = PreferencesStore(fileURL: url)
        defer { try? fm.removeItem(at: url) }

        // Missing file, nothing saying otherwise → fresh-install defaults
        // (12-hour, system theme, programmatic pings).
        XCTAssertEqual(store.load().clockStyle, .twelveHour)
        XCTAssertEqual(store.load().theme, .system)
        XCTAssertEqual(store.load().claudePingMethod, .headless)
        XCTAssertEqual(store.load().codexPingMethod, .headless)

        let changed = Preferences(
            clockStyle: .twentyFourHour,
            theme: .dark,
            claudePingMethod: .terminal,
            codexPingMethod: .sdk)
        store.save(changed)
        XCTAssertEqual(store.load(), changed)
        XCTAssertEqual(changed.pingMethod(for: .claude), .terminal)
        XCTAssertEqual(changed.pingMethod(for: .codex), .sdk)

        // A file predating theme/ping methods → every missing field gets its
        // own default, and the methods get the *legacy* one: the file proves an
        // install that was already anchoring over the terminal.
        try? #"{"clockStyle":"twentyFourHour"}"#.data(using: .utf8)!.write(to: url)
        XCTAssertEqual(
            store.load(),
            Preferences(
                clockStyle: .twentyFourHour, theme: .system,
                claudePingMethod: .terminal, codexPingMethod: .terminal))

        // Unknown method values also fall back independently, preserving a valid sibling.
        try? #"{"claudePingMethod":"future","codexPingMethod":"sdk"}"#
            .data(using: .utf8)!.write(to: url)
        XCTAssertEqual(store.load().claudePingMethod, .terminal)
        XCTAssertEqual(store.load().codexPingMethod, .sdk)

        // Corrupt file → conservative defaults, never throws, never clobbered.
        try? "{ not json".data(using: .utf8)!.write(to: url)
        XCTAssertEqual(store.load(), .legacyDefault)
        XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "{ not json")
    }

    /// The programmatic default is for *new* installs only: a workspace that
    /// already holds accounts keeps the terminal driver its pings were set up
    /// on. Both answers are seeded to disk on the first read, so adding the
    /// first account can never flip a fresh install onto the legacy default.
    func testPreferencesDefaultsSplitFreshInstallFromExistingWorkspace() throws {
        func workspace() throws -> Workspace {
            let root = fm.temporaryDirectory.appendingPathComponent("am-prefs-ws-\(UUID().uuidString)")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            return Workspace(root: root)
        }

        // Never held an account → the fresh-install default.
        let fresh = try workspace()
        XCTAssertEqual(PreferencesStore(workspace: fresh).load(), .default)
        XCTAssertTrue(fm.fileExists(atPath: fresh.preferencesFile.path), "first read seeds the answer")

        // …and it stays put once the user adds one.
        try Data("[]".utf8).write(to: fresh.accountsFile)
        XCTAssertEqual(PreferencesStore(workspace: fresh).load(), .default)

        // An inventory with no preferences file → an install that predates the
        // programmatic default, so nothing about its anchoring changes.
        let existing = try workspace()
        try Data("[]".utf8).write(to: existing.accountsFile)
        XCTAssertEqual(PreferencesStore(workspace: existing).load(), .legacyDefault)
        XCTAssertEqual(PreferencesStore(workspace: existing).load().claudePingMethod, .terminal)
        XCTAssertEqual(PreferencesStore(workspace: existing).load().codexPingMethod, .terminal)
    }

    // MARK: helpers

    func tempFile(contents: String) -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("am-parse-\(UUID().uuidString).json")
        try? contents.data(using: .utf8)!.write(to: url)
        return url
    }
}
