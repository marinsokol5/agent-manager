import Foundation

/// Triggers the real Claude CLI to refresh this account's OAuth token — a
/// delegated refresh we never perform ourselves. We drive the interactive TUI and
/// run the `/status` slash command, which performs an authenticated check (and
/// refreshes the access token as a side effect) WITHOUT sending a model turn, so
/// it costs no usage. We never write the Keychain ourselves; the CLI remains the
/// single source of truth for the credential.
///
/// Mirrors `ClaudePingRunner`'s PTY choreography (wait for the input prompt,
/// dismissing the trust dialog if it appears) but sends `/status` instead of a
/// prompt and never dispatches a turn.
public enum ClaudeTokenRefresher {
    public struct Result: Sendable, Equatable {
        public let ok: Bool
        public let detail: String
    }

    /// Whether a delegated `/status` refresh may run right now.
    ///
    /// Despite the "no usage turn" framing, `/status` makes an authenticated call
    /// that counts as *first use*: when no 5h window is live it silently anchors a
    /// brand-new one, desyncing the schedule the pings so carefully maintain (the
    /// 05:40 ms18 incident). So a background refresh is allowed only while a
    /// window is provably already live — then `/status` just rides it and can't
    /// start anything. A user-initiated refresh is explicit and always honored.
    ///
    /// `lastReading` is the account's last cached `UsageReading`; a missing
    /// reading or a missing/past `primaryResetsAt` reads as *not* live, so on any
    /// doubt we defer (never anchor) and let the next scheduled ping re-fresh the
    /// token instead.
    ///
    /// That deferral only makes sense while there *is* a next scheduled ping.
    /// The gate exists to protect a planned anchor; an account the scheduler
    /// plans nothing for has none, and nothing else will ever renew its token
    /// — so the gate deadlocks: the token is expired, the cached reading can't
    /// show a live window because reading usage needs the token, and usage
    /// stays frozen until someone clicks Refresh (17 times in a month on the
    /// owner's unscheduled default-login account, with a real window already
    /// open in 15 of them). `hasScheduledPings` is that distinction: pass
    /// whether the scheduler has any ping planned for this account
    /// (`Scheduler.hasScheduledPings(accountID:)`). `false` lets a background
    /// refresh through with no live window — the worst case is a window that
    /// starts when the user is at the machine instead of at their first prompt,
    /// with no planned anchor to desync. It defaults to `true` and is only
    /// evaluated when the window check alone would defer, so a caller that
    /// doesn't say still gets "never anchor".
    public static func mayRefresh(
        userInitiated: Bool,
        lastReading: UsageReading?,
        hasScheduledPings: @autoclosure () -> Bool = true,
        now: Date = Date()) -> Bool
    {
        if userInitiated { return true }
        if let resets = lastReading?.primaryResetsAt, resets > now { return true }
        return !hasScheduledPings()
    }

    /// How long a caller that polls should wait before asking for another
    /// *background* refresh of the same account, given how many refreshes in a
    /// row have left its token expired (`0` = the last one worked).
    ///
    /// After a success: 5 minutes — the token is good for hours, this only
    /// absorbs a credential that reads stale for a moment. After a failure:
    /// 30 s, doubling per consecutive failure up to an hour. The first retry
    /// stays quick because a single miss is usually the CLI being slow to
    /// start; the growth matters because every attempt launches the real CLI
    /// for up to its 30 s budget, and a login that can no longer be renewed
    /// (revoked refresh token, credential left in place) would otherwise keep
    /// one running back to back for as long as the user is at the machine —
    /// since `mayRefresh` lets an unscheduled account refresh without a live
    /// window, nothing else bounds that. A user-initiated refresh ignores the
    /// cooldown entirely.
    public static func cooldown(consecutiveFailures: Int) -> TimeInterval {
        guard consecutiveFailures > 0 else { return 300 }
        let doublings = min(consecutiveFailures - 1, 7) // 30 s · 2⁷ = 64 min, past the cap
        return min(30 * TimeInterval(1 << doublings), 3600)
    }

    /// Everything that decides *where* a refresh runs, for one account: the
    /// binary, the environment, and the working directory.
    ///
    /// The working directory is part of the contract, not a detail. A refresh
    /// drives the TUI and answers its trust dialog with Enter, and the CLI
    /// records that answer in the config it is running under. Left to inherit
    /// the caller's cwd, that is `/` for the app and for the scheduler's
    /// children — and a trusted parent folder suppresses the dialog for every
    /// folder beneath it. Inside a managed home that was merely sloppy; for a
    /// default-login account (`CLAUDE_CONFIG_DIR` unset) the same keystroke
    /// would trust `/` in the user's real `~/.claude.json` and switch off
    /// Claude Code's trust prompt everywhere, desktop app included. So the
    /// refresh runs where the account's pings run
    /// (`AccountPinger.workingDirectory`): the managed home, or the workspace
    /// root for a default-login account.
    public struct LaunchSpec: Sendable, Equatable {
        public let binary: String
        public let environment: [String: String]
        public let workingDirectory: URL
    }

    /// Pure: the launch spec for `account`. The environment comes from the
    /// account-aware builder, so a managed account gets its isolation variable
    /// and a default-login account has it removed.
    public static func launchSpec(
        for account: Account,
        workspace: Workspace,
        base: [String: String] = ProcessInfo.processInfo.environment) -> LaunchSpec
    {
        let environment = ChildEnvironment.make(for: account, base: base)
        return LaunchSpec(
            binary: ChildEnvironment.binary(for: account.provider, environment: environment),
            environment: environment,
            workingDirectory: AccountPinger.workingDirectory(for: account, workspace: workspace))
    }

    /// Run the delegated refresh for `account` — the only entry point callers
    /// should use, so none can launch it with a hand-built environment or
    /// without a working directory.
    public static func run(for account: Account, workspace: Workspace, timeout: TimeInterval = 30) -> Result {
        let spec = launchSpec(for: account, workspace: workspace)
        return run(
            binary: spec.binary, environment: spec.environment,
            workingDirectory: spec.workingDirectory, timeout: timeout)
    }

    static func run(
        binary: String,
        environment: [String: String],
        workingDirectory: URL,
        timeout: TimeInterval = 30)
        -> Result
    {
        let session: PTYSession
        do {
            // Sandbox opt-out: keeps Seatbelt init from sweeping TCC-protected
            // folders under our name — see `Provider.sandboxOptOutArguments`.
            session = try PTYSession(
                binary: binary, arguments: Provider.claude.sandboxOptOutArguments,
                environment: environment, workingDirectory: workingDirectory)
        } catch PTYSession.SpawnError.binaryNotFound {
            return Result(ok: false, detail: "claude binary not found on PATH")
        } catch let PTYSession.SpawnError.launchFailed(message) {
            return Result(ok: false, detail: "failed to launch claude: \(message)")
        } catch {
            return Result(ok: false, detail: "failed to launch claude: \(error.localizedDescription)")
        }

        var ready = false
        var trustDismissed = false
        var readySearchStart = 0
        var statusSent = false
        // Only trust a ready marker on a settled frame (no growth this long) —
        // a half-drawn trust dialog could otherwise expose its own ❯ caret
        // before the "confirm" bar that identifies it (see `ClaudeTUI`).
        let readyQuiet: TimeInterval = 0.5
        var lastLen = 0
        var lastGrowth = Date()
        let deadline = Date().addingTimeInterval(timeout)

        usleep(400_000)

        while Date() < deadline {
            session.drain()
            session.answerCursorQueryIfNeeded()
            let captured = session.text
            if captured.count != lastLen { lastLen = captured.count; lastGrowth = Date() }

            if !ready {
                // The trust-folder dialog's action bar is the only place `confirm`
                // appears (Enter to confirm); dismiss it once, and from then on
                // only search output that arrived after the dismissal — the
                // buffer is append-only, so the dialog's own ❯ caret stays in it.
                if !trustDismissed, captured.contains("confirm") {
                    session.send("\r")
                    trustDismissed = true
                    readySearchStart = captured.count
                } else if Date().timeIntervalSince(lastGrowth) >= readyQuiet,
                          ClaudeTUI.inputPromptVisible(in: captured, from: readySearchStart)
                {
                    ready = true
                    session.send("/status")
                    session.send("\r")
                    statusSent = true
                }
            } else {
                // `/status` is running; the CLI's auth check refreshes the token in
                // the background. We don't parse output — just let it settle.
                break
            }

            if !session.isRunning { break }
            usleep(60_000)
        }

        // Give the auth check time to complete and write the refreshed credential.
        if statusSent {
            let settleEnd = Date().addingTimeInterval(2.5)
            while Date() < settleEnd { session.drain(); usleep(60_000) }
        }
        session.terminate()

        if statusSent {
            return Result(ok: true, detail: "ran /status (delegated token refresh)")
        }
        return Result(ok: false, detail: ready ? "status never sent" : "prompt never became ready")
    }
}
