import XCTest
@testable import AgentValley

/// Stands in for the Keychain and the network: counts what the client asks for and answers on demand.
private final class FakeSource: PlanLimitsSource {
    var provider: PlanLimitsProvider = .claude
    var fetchTimeout: TimeInterval = 60
    private(set) var fetches = 0
    private(set) var cancels = 0
    private var waiting: [(Result<PlanLimits, LimitsFailure>) -> Void] = []

    func fetch(_ done: @escaping (Result<PlanLimits, LimitsFailure>) -> Void) -> () -> Void {
        fetches += 1
        waiting.append(done)
        return { [weak self] in self?.cancels += 1 }
    }

    /// Answers the fetch at `index`, or the latest one.
    /// A nil answer is a failed fetch, for `reason`.
    func answer(_ limits: PlanLimits?, because reason: LimitsFailure = .offline, fetch index: Int? = nil) {
        let index = index ?? waiting.count - 1
        guard waiting.indices.contains(index) else { return XCTFail("fetch \(index) was never started") }
        waiting[index](limits.map(Result.success) ?? .failure(reason))
    }
}

private final class RetryScheduler {
    final class Job {
        let delay: TimeInterval
        let action: () -> Void
        var cancelled = false
        init(delay: TimeInterval, action: @escaping () -> Void) { self.delay = delay; self.action = action }
    }
    private(set) var jobs: [Job] = []
    func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) -> () -> Void {
        let job = Job(delay: delay, action: action)
        jobs.append(job)
        return { job.cancelled = true }
    }
    // Even a cancelled action may already be queued; the client's generation must reject it.
    func fire(_ index: Int) { jobs[index].action() }
}

final class PlanLimitsClientTests: XCTestCase {
    private var source: FakeSource!
    private var client: PlanLimitsClient!
    private var scheduler: RetryScheduler!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let some = PlanLimits(fiveHour: PlanLimit(usedPercent: 40, resetsAt: nil), week: nil)

    private let suite = "PlanLimitsClientTests." + UUID().uuidString
    private var defaults: UserDefaults!

    override func setUp() {
        source = FakeSource()
        scheduler = RetryScheduler()
        defaults = UserDefaults(suiteName: suite)
        client = PlanLimitsClient(source: source, now: { [unowned self] in self.clock },
                                  defaults: defaults, schedule: scheduler.schedule)
    }

    override func tearDown() {
        client.setEnabled(false)
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: - How the sessions pay

    // One session on a plan is enough: its limits are what to watch.
    func testAPlanAmongPayPerUseSessionsShowsTheLimits() {
        client.record(session: "a", login: .api)
        client.record(session: "b", login: .plan)
        client.setLive(["a", "b"])
        client.setEnabled(true)
        source.answer(some)
        XCTAssertEqual(client.login, .plan)
        XCTAssertEqual(client.display, .limits(some, asOf: nil))
        // The plan session closes: what is left pays per use.
        client.setLive(["a"])
        XCTAssertEqual(client.login, .api)
        XCTAssertEqual(client.display, .payPerUse(PayPerUse(via: "API", spentToday: nil)))
    }

    // Nothing open is on a plan: the Keychain and the network are left alone.
    func testPayPerUseAloneNeverAsksTheKeychain() {
        client.record(session: "a", login: .api)
        client.setLive(["a"])
        client.setSpend(["a": 4.27], unpriced: [])
        client.setEnabled(true)
        XCTAssertEqual(source.fetches, 0)
        XCTAssertEqual(client.display, .payPerUse(PayPerUse(via: "API", spentToday: 4.27)))
        clock += 3600
        client.refreshIfStale()
        client.tick()
        XCTAssertEqual(source.fetches, 0)
        // A plan session opens: now the limits are wanted.
        client.record(session: "b", login: .plan)
        client.setLive(["a", "b"])
        XCTAssertEqual(source.fetches, 1)
        // A session that cannot tell leaves it to the Keychain, so that asks too.
        source.answer(some)
        client.setLive(["a"])
        clock += 3600
        client.record(session: "c", login: nil)
        client.setLive(["a", "c"])
        XCTAssertEqual(source.fetches, 2)
    }

    // Sessions from before the app opened pay as the latest hook said, even after a restart.
    func testTheLatestLoginOutlivesARestart() {
        client.record(session: "a", login: .bedrock)
        client.setEnabled(false)
        let later = PlanLimitsClient(source: source, now: { [unowned self] in self.clock }, defaults: defaults)
        later.setEnabled(true)
        XCTAssertEqual(source.fetches, 0)
        XCTAssertEqual(later.login, .bedrock)
        XCTAssertEqual(later.display, .payPerUse(PayPerUse(via: "Bedrock", spentToday: nil)))
        later.setEnabled(false)
    }

    // A Console login in the Keychain has no plan: shown as paid by API, not as trouble.
    func testAKeychainLoginWithNoPlanPaysPerUse() {
        client.setEnabled(true)
        source.answer(nil, because: .notSubscribed)
        XCTAssertEqual(client.login, .api)
        XCTAssertEqual(client.display, .payPerUse(PayPerUse(via: "API", spentToday: nil)))
    }

    func testNoLoginAtAllSaysSo() {
        client.setEnabled(true)
        source.answer(nil, because: .noLogin)
        XCTAssertNil(client.login)
        XCTAssertEqual(client.display, .unavailable(.noLogin))
    }

    func testCodexDoesNotInheritOrOverwriteClaudePayPerUseLogin() {
        client.record(session: "claude-session", login: .api)
        client.setLive(["claude-session"])
        client.setEnabled(true)
        XCTAssertEqual(source.fetches, 0)

        let codexSource = FakeSource()
        codexSource.provider = .codex
        let codex = PlanLimitsClient(source: codexSource, now: { [unowned self] in self.clock },
                                     defaults: defaults, schedule: scheduler.schedule)
        defer { codex.setEnabled(false) }
        codex.record(session: "codex-session", login: .bedrock)
        codex.setLive(["codex-session"])
        codex.setEnabled(true)
        XCTAssertEqual(codexSource.fetches, 1)
        XCTAssertNil(codex.login)
        let limits = PlanLimits(fiveHour: PlanLimit(usedPercent: 5, resetsAt: nil), provider: .codex)
        codexSource.answer(limits)
        XCTAssertEqual(codex.display, .limits(limits, asOf: nil))
        XCTAssertEqual(defaults.string(forKey: "lastLoginKind"), "api")
        XCTAssertEqual(client.login, .api)
    }

    func testCodexTimeoutUsesOnlyRecentNewerMeasurementsUntilAnAccountReply() {
        source.provider = .codex
        let usage = PlanLimits(week: PlanLimit(usedPercent: 44, resetsAt: clock.addingTimeInterval(1000)),
                               provider: .codex)
        let observed = clock.addingTimeInterval(-10)
        client.recordSessionLimits(usage, at: observed)
        client.setEnabled(true)
        source.answer(nil, because: .noAnswer)
        XCTAssertEqual(client.display, .unavailable(.noAnswer))
        client.recordSessionLimits(usage, at: observed)
        client.recordSessionLimits(usage, at: observed.addingTimeInterval(-1))
        client.recordSessionLimits(usage, at: clock.addingTimeInterval(1))
        XCTAssertEqual(client.display, .limits(usage, asOf: observed))
        XCTAssertFalse(client.display.knowsAvailability(now: clock))
        clock.addTimeInterval(891)
        XCTAssertEqual(client.display, .unavailable(.noAnswer))
        client.recordSessionLimits(usage, at: clock)
        XCTAssertEqual(client.display, .limits(usage, asOf: clock))
        clock.addTimeInterval(110)
        XCTAssertEqual(client.display, .unavailable(.noAnswer))
        let live = PlanLimits(week: PlanLimit(usedPercent: 50, resetsAt: nil), provider: .codex)
        client.tick()
        source.answer(live)
        let fetched = clock
        clock.addTimeInterval(5)
        client.recordSessionLimits(usage, at: observed)
        XCTAssertEqual(client.display, .limits(live, asOf: nil))
        client.tick()
        source.answer(nil, because: .noAnswer)
        XCTAssertEqual(client.display, .limits(live, asOf: fetched))
        client.setEnabled(false)
        XCTAssertEqual(client.display, .off)
    }

    func testCodexSessionLimitsNeverReplaceAnAccountRejectionOrClaudeData() {
        let usage = PlanLimits(week: PlanLimit(usedPercent: 44, resetsAt: clock.addingTimeInterval(500)),
                               provider: .codex)
        client.setEnabled(true)
        source.answer(nil, because: .noAnswer)
        client.recordSessionLimits(usage, at: clock)
        XCTAssertEqual(client.display, .unavailable(.noAnswer))
        source.provider = .codex
        client.tick()
        client.recordSessionLimits(usage, at: clock)
        source.answer(nil, because: .noLogin)
        XCTAssertEqual(client.display, .unavailable(.noLogin))
        client.tick()
        source.answer(nil, because: .noAnswer)
        XCTAssertEqual(client.display, .unavailable(.noAnswer))
    }

    func testCodexSessionsCannotChangeClaudeBillingOrTodaysSpend() {
        client.record(session: "claude-session", login: .api)
        client.record(session: "codex-session", login: .plan)
        client.setLive(["claude-session", "codex-session"])
        client.setSpend(["claude-session": 2, "codex-session": 50], unpriced: ["codex-session"])
        client.setEnabled(true)
        XCTAssertEqual(source.fetches, 0)
        XCTAssertEqual(client.login, .api)
        XCTAssertEqual(client.display, .payPerUse(PayPerUse(via: "API", spentToday: 2)))
        XCTAssertNil(client.kind(of: "codex-session"))
        XCTAssertEqual(client.payPerUse(of: ["claude-session", "codex-session"]),
                       ["claude-session": PayPerUse(via: "API", spentToday: 2)])
    }

    // Each way of paying adds up its own sessions; plan sessions cost nothing extra.
    func testTodaysSpendAddsUpBySessionKind() {
        client.record(session: "a", login: .api)
        client.record(session: "b", login: .api)
        client.record(session: "c", login: .bedrock)
        client.record(session: "d", login: .plan)
        client.setSpend(["a": 1, "b": 2.5, "c": 4, "d": 8], unpriced: ["c"])
        XCTAssertEqual(client.spend(.api)?.dollars, 3.5)
        XCTAssertEqual(client.spend(.api)?.unpriced, false)
        XCTAssertEqual(client.spend(.bedrock)?.dollars, 4)
        XCTAssertEqual(client.spend(.bedrock)?.unpriced, true)
        // "e" never seen start pays as the latest hook said: the plan, so it is left out with "d".
        XCTAssertEqual(client.payPerUse(of: ["a", "c", "d", "e"]), [
            "a": PayPerUse(via: "API", spentToday: 3.5),
            "c": PayPerUse(via: "Bedrock", spentToday: 4, unpriced: true),
        ])
        client.setSpend(nil, unpriced: [])
        XCTAssertNil(client.spend(.api))
        XCTAssertEqual(client.payPerUse(of: ["a"]), ["a": PayPerUse(via: "API", spentToday: nil)])
    }

    // "Plan limits" off: the Keychain and the network are never asked.
    func testWhileOffTheSourceIsNeverAsked() {
        client.refreshIfStale()
        client.tick()
        XCTAssertEqual(source.fetches, 0)

        client.setEnabled(true)
        XCTAssertEqual(source.fetches, 1)
        source.answer(some)

        client.setEnabled(false)
        clock += 3600
        client.refreshIfStale()
        client.tick()
        XCTAssertEqual(source.fetches, 1)
        XCTAssertNil(client.limits)
    }

    func testTurningOffCancelsTheFetchInFlightAndIgnoresItsAnswer() {
        client.setEnabled(true)
        client.setEnabled(false)
        XCTAssertEqual(source.cancels, 1)

        source.answer(some)
        XCTAssertNil(client.limits)

        // Back on: a fresh fetch starts, and the old answer arriving late still changes nothing.
        client.setEnabled(true)
        XCTAssertEqual(source.fetches, 2)
        source.answer(some, fetch: 0)
        XCTAssertNil(client.limits)
        source.answer(some, fetch: 1)
        XCTAssertEqual(client.limits, some)
    }

    func testOpeningThePanelRefetchesOnlyAfterAMinute() {
        client.setEnabled(true)
        source.answer(some)
        client.refreshIfStale()
        clock += 59
        client.refreshIfStale()
        XCTAssertEqual(source.fetches, 1)
        clock += 2
        client.refreshIfStale()
        XCTAssertEqual(source.fetches, 2)
    }

    // Numbers must not stay up indefinitely just because nothing ever answers again.
    func testNumbersExpireAfterFifteenMinutesEvenIfNoFetchEverFinishes() {
        client.setEnabled(true)
        source.answer(some)
        clock += 300
        client.tick()
        XCTAssertEqual(client.limits, some)
        clock += 300
        client.tick()
        XCTAssertEqual(client.limits, some)
        clock += 301
        client.tick()
        XCTAssertNil(client.limits)
    }

    // The status row must say why there are no numbers, not just leave a gap.
    func testDisplayFollowsTheFetch() {
        XCTAssertEqual(client.display, .off)
        client.setEnabled(true)
        XCTAssertEqual(client.display, .loading)
        source.answer(some)
        XCTAssertEqual(client.display, .limits(some, asOf: nil))

        // A refresh fails: the last numbers stay, with the time they are from.
        let fetched = clock
        clock += 300
        client.tick()
        source.answer(nil)
        XCTAssertEqual(client.display, .limits(some, asOf: fetched))

        // The next one works again.
        clock += 300
        client.tick()
        source.answer(some)
        XCTAssertEqual(client.display, .limits(some, asOf: nil))

        client.setEnabled(false)
        XCTAssertEqual(client.display, .off)
    }

    func testDisplayIsUnavailableWhenNoFetchHasWorked() {
        client.setEnabled(true)
        source.answer(nil, because: .loginExpired)
        // The reason is kept: "unavailable" alone leaves the person with nothing to do about it.
        XCTAssertEqual(client.display, .unavailable(.loginExpired))

        // Turning it off and on starts clean: loading, not the old failure.
        client.setEnabled(false)
        client.setEnabled(true)
        XCTAssertEqual(client.display, .loading)
    }

    func testDisplayIsUnavailableOnceAFetchIsGivenUpOn() {
        client.setEnabled(true)
        clock += 61
        client.tick()
        XCTAssertEqual(client.display, .unavailable(.noAnswer))
    }

    func testAFetchThatNeverAnswersIsAbandonedSoTheNextCanStart() {
        client.setEnabled(true)
        clock += 59
        client.tick()
        XCTAssertEqual(source.fetches, 1)
        clock += 2
        client.tick()
        XCTAssertEqual(source.cancels, 1)
        XCTAssertEqual(source.fetches, 2)

        source.answer(some, fetch: 0)
        XCTAssertNil(client.limits)
        source.answer(some, fetch: 1)
        XCTAssertEqual(client.limits, some)
    }

    func testResumeRefreshesOnceAndDropsExpiredNumbersWithoutInventingZero() {
        client.refreshAfterResume()
        XCTAssertEqual(source.fetches, 0)
        client.setEnabled(true)
        source.answer(some)
        clock += 3600
        client.refreshAfterResume()
        XCTAssertEqual(source.fetches, 2)
        XCTAssertNil(client.limits)
        XCTAssertEqual(client.display.ringState, .loading)
        XCTAssertNil(client.display.runOut(now: clock))
        XCTAssertFalse(client.display.knowsAvailability(now: clock))
        source.answer(some)
        clock += 9
        client.refreshAfterResume()
        XCTAssertEqual(source.fetches, 2)
        clock += 2
        client.refreshAfterResume()
        XCTAssertEqual(source.fetches, 3)
    }

    func testResumeAbandonsAFetchFromBeforeSleepAndIgnoresItsLateAnswer() {
        client.setEnabled(true)
        clock += 3600
        client.refreshAfterResume()
        XCTAssertEqual(source.cancels, 1)
        XCTAssertEqual(source.fetches, 2)
        source.answer(some, fetch: 0)
        XCTAssertNil(client.limits)
        source.answer(some, fetch: 1)
        XCTAssertEqual(client.limits, some)
    }

    func testTransientFailuresHaveOnlyThreeShortRetries() {
        client.setEnabled(true)
        source.answer(nil)
        XCTAssertEqual(scheduler.jobs.map(\.delay), [10])
        scheduler.fire(0)
        source.answer(nil, because: .noAnswer)
        XCTAssertEqual(scheduler.jobs.map(\.delay), [10, 30])
        scheduler.fire(1)
        source.answer(nil, because: .refused(529))
        XCTAssertEqual(scheduler.jobs.map(\.delay), [10, 30, 60])
        scheduler.fire(2)
        source.answer(nil)
        XCTAssertEqual(source.fetches, 4)
        XCTAssertEqual(scheduler.jobs.count, 3)
        clock += 300
        client.tick()
        source.answer(nil)
        XCTAssertEqual(scheduler.jobs.map(\.delay), [10, 30, 60, 10])
    }

    func testLoginAndPermanentFailuresDoNotScheduleShortRetries() {
        client.setEnabled(true)
        for reason: LimitsFailure in [.noLogin, .loginExpired, .refused(401), .refused(429), .unreadable] {
            source.answer(nil, because: reason)
            XCTAssertTrue(scheduler.jobs.isEmpty)
            clock += 300
            client.tick()
        }
    }

    func testDisablingCancelsRetriesAndRejectsAlreadyQueuedCallbacks() {
        client.setEnabled(true)
        source.answer(nil)
        client.setEnabled(false)
        XCTAssertTrue(scheduler.jobs[0].cancelled)
        scheduler.fire(0)
        XCTAssertEqual(source.fetches, 1)
        client.setEnabled(true)
        scheduler.fire(0)
        XCTAssertEqual(source.fetches, 2)
    }

    func testResumeSupersedesPendingRetryAndSuccessResetsTheSequence() {
        client.setEnabled(true)
        source.answer(nil)
        client.refreshAfterResume()
        XCTAssertTrue(scheduler.jobs[0].cancelled)
        XCTAssertEqual(source.fetches, 2)
        source.answer(some)
        scheduler.fire(0)
        XCTAssertEqual(source.fetches, 2)
        clock += 300
        client.tick()
        source.answer(nil)
        XCTAssertEqual(scheduler.jobs.map(\.delay), [10, 10])
    }

    func testUnlockAfterAFailedWakeGetsOneDeferredCheck() {
        client.setEnabled(true)
        source.answer(some)
        clock += 3600
        client.refreshAfterResume()
        source.answer(nil, because: .noLogin)
        clock += 1
        client.refreshAfterResume()
        client.refreshAfterResume()
        XCTAssertEqual(source.fetches, 2)
        XCTAssertEqual(scheduler.jobs.map(\.delay), [9])
        clock += 9
        scheduler.fire(0)
        XCTAssertEqual(source.fetches, 3)
        source.answer(some)
        XCTAssertEqual(client.limits, some)
    }

    func testASuccessfulLongWakeNeedsNoFurtherUnlockRead() {
        client.setEnabled(true)
        source.answer(some)
        clock += 3600
        client.refreshAfterResume()
        clock += 1
        client.refreshAfterResume()
        client.refreshAfterResume()
        XCTAssertTrue(scheduler.jobs.isEmpty)
        clock += 49
        source.answer(some)
        XCTAssertEqual(source.fetches, 2)
        XCTAssertTrue(scheduler.jobs.isEmpty)
    }

    func testAnUnlockDuringALongWakeReadSurvivesUntilItsFailure() {
        client.setEnabled(true)
        source.answer(some)
        clock += 3600
        client.refreshAfterResume()
        clock += 1
        client.refreshAfterResume()
        clock += 10
        client.refreshAfterResume()
        XCTAssertEqual(source.fetches, 2)
        XCTAssertTrue(scheduler.jobs.isEmpty)
        clock += 39
        source.answer(nil, because: .loginExpired)
        XCTAssertEqual(source.fetches, 3)
        // The repeated unlocks leave one check, not another burst after this failure.
        source.answer(nil, because: .loginExpired)
        XCTAssertEqual(source.fetches, 3)
        XCTAssertTrue(scheduler.jobs.isEmpty)
    }

    func testAFailedWakeStillHonorsTheResumeRateLimitAfterUnlock() {
        client.setEnabled(true)
        source.answer(some)
        clock += 3600
        client.refreshAfterResume()
        clock += 1
        client.refreshAfterResume()
        clock += 1
        source.answer(nil, because: .noLogin)
        XCTAssertEqual(source.fetches, 2)
        XCTAssertEqual(scheduler.jobs.map(\.delay), [8])
        clock += 8
        scheduler.fire(0)
        XCTAssertEqual(source.fetches, 3)
    }

    func testADeferredUnlockCheckWaitsForAReadThatStartedBeforeItFired() {
        client.setEnabled(true)
        source.answer(some)
        clock += 3600
        client.refreshAfterResume()
        source.answer(nil, because: .noLogin)
        clock += 1
        client.refreshAfterResume()
        clock += 1
        client.tick()
        XCTAssertEqual(source.fetches, 3)
        clock += 8
        scheduler.fire(0)
        XCTAssertEqual(source.fetches, 3)
        clock += 42
        source.answer(nil, because: .loginExpired)
        XCTAssertEqual(source.fetches, 4)
        source.answer(some)
        XCTAssertEqual(source.fetches, 4)
    }

    func testDisablingDropsAnUnlockWaitingForALongRead() {
        client.setEnabled(true)
        clock += 1
        client.refreshAfterResume()
        client.setEnabled(false)
        clock += 49
        source.answer(nil, because: .loginExpired)
        XCTAssertEqual(source.fetches, 1)
        XCTAssertTrue(scheduler.jobs.isEmpty)
        client.setEnabled(true)
        source.answer(nil, because: .loginExpired)
        XCTAssertEqual(source.fetches, 2)
    }

    func testASlowSourcesBudgetPreservesTheUnlockCheckPastOneMinute() {
        source.fetchTimeout = 110
        client.setEnabled(true)
        clock += 61
        client.refreshAfterResume()
        client.refreshIfStale()
        client.tick()
        XCTAssertEqual(source.fetches, 1)
        XCTAssertEqual(source.cancels, 0)
        clock += 40
        source.answer(nil, because: .loginExpired)
        XCTAssertEqual(source.fetches, 2)
        XCTAssertEqual(source.cancels, 0)
        source.answer(some)
        XCTAssertEqual(client.limits, some)
    }

    func testASlowSourceIsAbandonedOnlyWhenItsOwnBudgetExpires() {
        source.fetchTimeout = 110
        client.setEnabled(true)
        clock += 109
        client.tick()
        XCTAssertEqual(source.fetches, 1)
        XCTAssertEqual(source.cancels, 0)
        clock += 1
        client.tick()
        XCTAssertEqual(source.fetches, 2)
        XCTAssertEqual(source.cancels, 1)
        source.answer(some, fetch: 0)
        XCTAssertNil(client.limits)
        source.answer(some, fetch: 1)
        XCTAssertEqual(client.limits, some)
    }
}
