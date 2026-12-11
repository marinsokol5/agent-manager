import XCTest
@testable import AgentManagerCore

/// Exercises the activate/deactivate/uninstall/status orchestration with a fake
/// `launchctl` runner and temp directories — no real launchd touched.
final class SchedulerTests: XCTestCase {
    var tmp: URL!
    var launchAgents: URL!
    let fm = FileManager.default

    /// Records every launchctl invocation and reports a configurable loaded set.
    final class FakeLaunchctl: @unchecked Sendable {
        var calls: [[String]] = []
        var loaded: Set<String> = []
        func runner() -> LaunchdController.Runner {
            { [self] args in
                calls.append(args)
                if args.first == "list" {
                    let lines = loaded.map { "-\t0\t\($0)" }.joined(separator: "\n")
                    return .init(ok: true, output: lines)
                }
                return .init(ok: true, output: "")
            }
        }
    }

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("am-scheduler-\(UUID().uuidString)", isDirectory: true)
        launchAgents = tmp.appendingPathComponent("LaunchAgents", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: tmp) }

    func workspace() -> Workspace { Workspace(root: tmp.appendingPathComponent("ws", isDirectory: true)) }

    var agentPlist: URL { launchAgents.appendingPathComponent(LaunchAgentPlanner.schedulerFilename) }

    func seed(connected ids: [String], schedule: WorkSchedule) throws -> Workspace {
        let ws = workspace()
        let store = AccountStore(workspace: ws)
        for (i, id) in ids.enumerated() {
            try store.insert(Account(id: id, label: id, provider: .claude, home: ws.managedHome(forAccountID: id).path, rank: i, status: .connected))
        }
        // A disconnected account that must be excluded from scheduling.
        try store.insert(Account(id: "ghost", label: "ghost", provider: .claude, home: ws.managedHome(forAccountID: "ghost").path, status: .disconnected))
        // A connected account the user opted out of scheduling — equally
        // invisible to the planner (and to activate's no-accounts check).
        try store.insert(Account(id: "opt-out", label: "opt-out", provider: .claude, home: ws.managedHome(forAccountID: "opt-out").path, status: .connected, excludedFromScheduling: true))
        try ScheduleStore(workspace: ws).save(schedule)
        return ws
    }

    func makeScheduler(_ ws: Workspace, _ fake: FakeLaunchctl, program: String = "/usr/local/bin/am") -> Scheduler {
        Scheduler(
            workspace: ws,
            launchAgentsDir: launchAgents,
            launchd: LaunchdController(uid: 501, runner: fake.runner()),
            program: program,
            baseEnvironment: ["PATH": "/usr/bin:/bin", "HOME": tmp.path, "SHELL": "/bin/zsh"])
    }

    /// An installed agent plus a real on-disk "binary" the plist points at —
    /// the setup every stale-daemon-restart scenario starts from.
    func installedScheduler(_ ws: Workspace, _ fake: FakeLaunchctl) throws -> (scheduler: Scheduler, program: URL) {
        let program = tmp.appendingPathComponent("am")
        fm.createFile(atPath: program.path, contents: Data("v1".utf8))
        let scheduler = makeScheduler(ws, fake, program: program.path)
        _ = try scheduler.activate()
        fake.loaded = [LaunchAgentPlanner.schedulerLabel]
        fake.calls = []
        return (scheduler, program)
    }

    /// Upgrading from the classic bootstrap to the SMAppService scheduler: any
    /// stale `~/Library/LaunchAgents` plist (same launchd label) is booted out
    /// and deleted, so the two same-label agents never fight after the switch.
    func testMigrateAwayFromClassicAgentRemovesStalePlist() throws {
        let ws = workspace()
        let fake = FakeLaunchctl()
        let scheduler = makeScheduler(ws, fake)
        try fm.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try "stale-classic-plist".write(to: agentPlist, atomically: true, encoding: .utf8)

        scheduler.migrateAwayFromClassicAgent()

        XCTAssertTrue(
            fake.calls.contains { $0 == ["bootout", "gui/501/\(LaunchAgentPlanner.schedulerLabel)"] },
            "the stale classic agent must be booted out")
        XCTAssertFalse(fm.fileExists(atPath: agentPlist.path), "the stale classic plist must be deleted")
    }

    /// No classic plist on disk (fresh SMAppService install) → migration is a
    /// cheap no-op that never touches launchd.
    func testMigrateAwayFromClassicAgentIsNoOpWithoutClassicPlist() throws {
        let ws = workspace()
        let fake = FakeLaunchctl()
        let scheduler = makeScheduler(ws, fake)

        scheduler.migrateAwayFromClassicAgent()

        XCTAssertTrue(fake.calls.isEmpty, "no classic plist → no launchd calls")
    }

    func daemonStatus(startedAt: Date, updatedAt: Date, pinging: String? = nil) -> SchedulerDaemonStatus {
        SchedulerDaemonStatus(
            pid: 42, startedAt: startedAt, updatedAt: updatedAt, active: true,
            upcoming: [], lastHandled: [:], horizonFloor: startedAt, currentAccountID: pinging)
    }

    func monSchedule() -> WorkSchedule {
        var sched = WorkSchedule()
        sched.set(weekday: 0, hours: [8, 9, 10, 11]) // Mon 08:00-12:00
        return sched
    }

    func testActivateInstallsSingleAgent() throws {
        let ws = try seed(connected: ["a1", "a2"], schedule: monSchedule())
        let fake = FakeLaunchctl()

        let report = try makeScheduler(ws, fake).activate()
        XCTAssertEqual(report.accountIDs, ["a1", "a2"]) // ghost + opt-out excluded
        XCTAssertTrue(report.agentUpdated)  // first install writes the plist
        XCTAssertTrue(report.agentLoaded)
        XCTAssertTrue(report.accounts.allSatisfy { $0.pingsPerWeek == 2 }) // 2 pings Mon each
        XCTAssertEqual(report.totalPingsPerWeek, 4)

        // The active flag is on and exactly one plist exists: the scheduler's,
        // with the daemon args, KeepAlive, and the baked PATH.
        XCTAssertTrue(SchedulerConfigStore(workspace: ws).load().active)
        let present = try fm.contentsOfDirectory(atPath: launchAgents.path)
        XCTAssertEqual(present, [LaunchAgentPlanner.schedulerFilename])
        let contents = try String(contentsOf: agentPlist, encoding: .utf8)
        XCTAssertTrue(contents.contains("<string>scheduler</string>"))
        XCTAssertTrue(contents.contains("<string>run</string>"))
        XCTAssertFalse(contents.contains("--root")) // root travels as env, never a flag
        XCTAssertTrue(contents.contains("<key>AGENT_MANAGER_ROOT</key><string>\(ws.root.path)</string>"))
        XCTAssertTrue(contents.contains("<key>KeepAlive</key>"))
        XCTAssertTrue(contents.contains("<key>PATH</key>"))

        // bootstrap ran for the scheduler agent.
        XCTAssertTrue(fake.calls.contains { $0.first == "bootstrap" && $0.last == agentPlist.path })
    }

    /// The notification-killer invariant: re-activating with nothing changed
    /// makes **zero** launchd mutations (no bootout/bootstrap), so flipping the
    /// Scheduler toggle can never re-trigger macOS's "background items added"
    /// notification.
    func testRepeatActivationMakesNoLaunchdMutations() throws {
        let ws = try seed(connected: ["a1", "a2"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        _ = try makeScheduler(ws, fake).activate()
        fake.loaded = [LaunchAgentPlanner.schedulerLabel]
        fake.calls = []

        // Repaint the schedule (a different week) — plan inputs change, the
        // agent plist must not.
        var repainted = monSchedule()
        repainted.set(weekday: 1, hours: [9, 10, 11, 12])
        try ScheduleStore(workspace: ws).save(repainted)

        let report = try makeScheduler(ws, fake).activate()
        XCTAssertFalse(report.agentUpdated)
        XCTAssertTrue(report.agentLoaded)
        XCTAssertTrue(fake.calls.allSatisfy { $0.first == "list" },
                      "unexpected launchctl mutations: \(fake.calls)")
    }

    /// If the user booted the agent out by hand (unchanged plist, not loaded),
    /// activation loads it again.
    func testActivateReloadsAgentWhenNotLoaded() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        _ = try makeScheduler(ws, fake).activate()
        fake.calls = [] // agent not in fake.loaded → activate should bootstrap

        let report = try makeScheduler(ws, fake).activate()
        XCTAssertFalse(report.agentUpdated) // plist bytes unchanged
        XCTAssertTrue(fake.calls.contains { $0.first == "bootstrap" && $0.last == agentPlist.path })
    }

    func testDeactivateSwitchesOffButKeepsAgent() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        _ = try makeScheduler(ws, fake).activate()
        fake.calls = []

        let report = try makeScheduler(ws, fake).deactivate()
        XCTAssertTrue(report.wasActive)
        XCTAssertFalse(SchedulerConfigStore(workspace: ws).load().active)
        // The agent stays installed and untouched — deactivating only empties
        // the daemon's queue.
        XCTAssertTrue(fm.fileExists(atPath: agentPlist.path))
        XCTAssertFalse(fake.calls.contains { $0.first == "bootout" && ($0.last ?? "").contains(LaunchAgentPlanner.schedulerLabel) })

        // Deactivating again reports it was already off.
        XCTAssertFalse(try makeScheduler(ws, fake).deactivate().wasActive)
    }

    /// An account on the provider's default login is an ordinary account to
    /// the scheduler: connected → planned with its own lane; the user's own
    /// `excludedFromScheduling` → left out, exactly as for a managed one.
    func testDefaultLoginAccountIsScheduledLikeAnyOther() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let store = AccountStore(workspace: ws)
        try store.insert(Account(id: "desk", label: "desk", provider: .claude, home: ws.managedHome(forAccountID: "desk").path, rank: 1, status: .connected, loginSource: .providerDefault))
        try store.insert(Account(id: "cx-desk", label: "cx-desk", provider: .codex, home: ws.managedHome(forAccountID: "cx-desk").path, rank: 2, status: .connected, excludedFromScheduling: true, loginSource: .providerDefault))
        let fake = FakeLaunchctl()

        let scheduler = makeScheduler(ws, fake)
        XCTAssertEqual(try scheduler.schedulableAccounts().map(\.id), ["a1", "desk"])
        let report = try scheduler.activate()
        XCTAssertEqual(report.accountIDs, ["a1", "desk"])
        XCTAssertTrue(report.accounts.allSatisfy { $0.pingsPerWeek == 2 })
    }

    /// Neither the disconnected ghost nor the connected-but-excluded opt-out
    /// counts as schedulable — with no other accounts, activation is a no-op.
    func testActivateWithNoSchedulableAccountsStaysInactiveWithoutInstalling() throws {
        let ws = try seed(connected: [], schedule: monSchedule())
        let fake = FakeLaunchctl()

        let report = try makeScheduler(ws, fake).activate()
        XCTAssertTrue(report.noAccounts)
        XCTAssertFalse(SchedulerConfigStore(workspace: ws).load().active)
        XCTAssertFalse(fm.fileExists(atPath: agentPlist.path)) // nothing to run → no agent
    }

    func testUninstallRemovesAgentAndDeactivates() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        _ = try makeScheduler(ws, fake).activate()

        let report = try makeScheduler(ws, fake).uninstall()
        XCTAssertEqual(report.removed, [LaunchAgentPlanner.schedulerLabel])
        XCTAssertFalse(fm.fileExists(atPath: agentPlist.path))
        XCTAssertFalse(SchedulerConfigStore(workspace: ws).load().active)
        XCTAssertTrue(fake.calls.contains { $0 == ["bootout", "gui/501/\(LaunchAgentPlanner.schedulerLabel)"] })
    }

    func testStatusReflectsConfigLoadedSetAndPlan() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        _ = try makeScheduler(ws, fake).activate()

        fake.loaded = [LaunchAgentPlanner.schedulerLabel]
        let status = makeScheduler(ws, fake).status()
        XCTAssertTrue(status.active)
        XCTAssertTrue(status.agentInstalled)
        XCTAssertTrue(status.agentLoaded)
        XCTAssertEqual(status.accounts.count, 1)
        XCTAssertEqual(status.accounts[0].accountID, "a1")
        XCTAssertTrue(status.accounts[0].scheduled)
        XCTAssertFalse(status.accounts[0].entries.isEmpty)
        // No daemon has heartbeated in this test → not running.
        XCTAssertNil(status.daemon)
        XCTAssertFalse(status.isRunning())

        _ = try makeScheduler(ws, fake).deactivate()
        let deactivated = makeScheduler(ws, fake).status()
        XCTAssertFalse(deactivated.active)
        XCTAssertFalse(deactivated.accounts[0].scheduled)
    }

    // MARK: - heartbeat freshness

    /// An idle daemon keeps the 180 s rule: it ticks every poll interval, so
    /// anything older is a dead or unloaded daemon.
    func testIdleHeartbeatKeepsShortTolerance() {
        let now = Date()
        XCTAssertTrue(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-170))
            .isFresh(asOf: now))
        XCTAssertFalse(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-190))
            .isFresh(asOf: now))
    }

    /// While a child is in flight the daemon is awaiting it, not ticking: the
    /// heartbeat stays fresh for the child's whole budget (a five-minute
    /// custom eval must not read as a dead daemon), then goes stale.
    func testInFlightHeartbeatStaysFreshForTheChildBudget() {
        let now = Date()
        func inFlight(startedAgo: TimeInterval) -> SchedulerDaemonStatus {
            let started = now.addingTimeInterval(-startedAgo)
            return SchedulerDaemonStatus(
                pid: 42, startedAt: now.addingTimeInterval(-3600), updatedAt: started, active: true,
                upcoming: [], lastHandled: [:], horizonFloor: started, currentAccountID: "a1",
                inFlight: SchedulerInFlight(
                    accountID: "a1", nominalFireAt: started, effectiveFireAt: started,
                    startedAt: started, windowSeconds: 5 * 3600))
        }
        let budget = SchedulerDaemon.pingChildTimeout + 180
        XCTAssertTrue(inFlight(startedAgo: 300).isFresh(asOf: now))
        XCTAssertTrue(inFlight(startedAgo: budget - 5).isFresh(asOf: now))
        XCTAssertFalse(inFlight(startedAgo: budget + 5).isFresh(asOf: now))

        // A status with only `currentAccountID` (no `inFlight` checkpoint)
        // measures the budget from `updatedAt`.
        XCTAssertTrue(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-300), pinging: "a1")
            .isFresh(asOf: now))
        XCTAssertFalse(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-(budget + 5)), pinging: "a1")
            .isFresh(asOf: now))
    }

    // MARK: - stale daemon restart

    func testRestartDaemonIfOutdatedKicksStaleDaemon() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        let (scheduler, program) = try installedScheduler(ws, fake)

        // Live, idle daemon started an hour ago; binary rebuilt (and settled)
        // 60s ago → the daemon is provably running stale code.
        let now = Date()
        SchedulerStatusStore(workspace: ws).save(
            daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-10)))
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: program.path)

        XCTAssertTrue(scheduler.restartDaemonIfOutdated(now: now))
        // Exactly one launchctl call, and it's the in-place kickstart — never
        // a bootout/bootstrap (those would re-register and re-notify).
        XCTAssertEqual(fake.calls, [["kickstart", "-k", "gui/501/\(LaunchAgentPlanner.schedulerLabel)"]])
    }

    func testRestartDaemonIfOutdatedHoldsWithoutProofOfStaleness() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        let (scheduler, program) = try installedScheduler(ws, fake)
        let now = Date()
        let store = SchedulerStatusStore(workspace: ws)

        // No heartbeat at all → nothing to restart.
        XCTAssertFalse(scheduler.restartDaemonIfOutdated(now: now))

        // Daemon newer than the binary (the normal case) → no kick.
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: program.path)
        store.save(daemonStatus(startedAt: now.addingTimeInterval(-60), updatedAt: now.addingTimeInterval(-10)))
        XCTAssertFalse(scheduler.restartDaemonIfOutdated(now: now))

        // Stale heartbeat (daemon dead or unloaded) → launchd owns that case.
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: program.path)
        store.save(daemonStatus(startedAt: now.addingTimeInterval(-7200), updatedAt: now.addingTimeInterval(-3600)))
        XCTAssertFalse(scheduler.restartDaemonIfOutdated(now: now))

        // Ping child in flight → never kill a daemon mid-turn.
        store.save(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-10), pinging: "a1"))
        XCTAssertFalse(scheduler.restartDaemonIfOutdated(now: now))
        // …including a long (custom) child whose heartbeat is only fresh
        // because it is in flight: widened liveness must not license a kick.
        store.save(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-300), pinging: "a1"))
        XCTAssertTrue(store.load()?.isFresh(asOf: now) ?? false)
        XCTAssertFalse(scheduler.restartDaemonIfOutdated(now: now))

        // Binary too fresh — a build may still be writing it.
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: program.path)
        store.save(daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-10)))
        XCTAssertFalse(scheduler.restartDaemonIfOutdated(now: now))

        XCTAssertTrue(fake.calls.isEmpty, "unexpected launchctl calls: \(fake.calls)")
    }

    /// Repeat activation stays registration-silent even when it heals a stale
    /// daemon: the plist is untouched and the only launchd mutation is the
    /// in-place kickstart.
    func testRepeatActivationKicksStaleDaemonWithoutReregistering() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let fake = FakeLaunchctl()
        let (_, program) = try installedScheduler(ws, fake)

        let now = Date()
        SchedulerStatusStore(workspace: ws).save(
            daemonStatus(startedAt: now.addingTimeInterval(-3600), updatedAt: now.addingTimeInterval(-10)))
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: program.path)

        let report = try makeScheduler(ws, fake, program: program.path).activate()
        XCTAssertFalse(report.agentUpdated)
        XCTAssertFalse(fake.calls.contains { $0.first == "bootstrap" || $0.first == "bootout" },
                       "stale-daemon healing must not re-register: \(fake.calls)")
        XCTAssertTrue(fake.calls.contains(["kickstart", "-k", "gui/501/\(LaunchAgentPlanner.schedulerLabel)"]))
    }

    // MARK: - hasScheduledPings (the token-refresh gate's question)

    /// Active scheduler + painted hours: the scheduled accounts have a planned
    /// anchor; the excluded, disconnected and unknown ones don't.
    func testHasScheduledPingsFollowsThePlan() throws {
        let ws = try seed(connected: ["a1", "a2"], schedule: monSchedule())
        let scheduler = makeScheduler(ws, FakeLaunchctl())
        try SchedulerConfigStore(workspace: ws).save(SchedulerConfig(active: true))

        XCTAssertTrue(scheduler.hasScheduledPings(accountID: "a1"))
        XCTAssertTrue(scheduler.hasScheduledPings(accountID: "a2"))
        XCTAssertFalse(scheduler.hasScheduledPings(accountID: "opt-out"))
        XCTAssertFalse(scheduler.hasScheduledPings(accountID: "ghost"))
        XCTAssertFalse(scheduler.hasScheduledPings(accountID: "nobody"))
    }

    /// The owner's case: scheduler switched on, but no hours painted — nothing
    /// will ever fire, so there is no anchor to protect.
    func testHasScheduledPingsIsFalseForAnEmptySchedule() throws {
        let ws = try seed(connected: ["a1"], schedule: WorkSchedule())
        try SchedulerConfigStore(workspace: ws).save(SchedulerConfig(active: true))
        XCTAssertFalse(makeScheduler(ws, FakeLaunchctl()).hasScheduledPings(accountID: "a1"))
    }

    /// Painted hours mean nothing while the scheduler is off (or was never
    /// switched on: a missing `scheduler.json` reads as inactive).
    func testHasScheduledPingsIsFalseWhileInactive() throws {
        let ws = try seed(connected: ["a1"], schedule: monSchedule())
        let scheduler = makeScheduler(ws, FakeLaunchctl())
        XCTAssertFalse(scheduler.hasScheduledPings(accountID: "a1"))
        try SchedulerConfigStore(workspace: ws).save(SchedulerConfig(active: false))
        XCTAssertFalse(scheduler.hasScheduledPings(accountID: "a1"))
    }
}
