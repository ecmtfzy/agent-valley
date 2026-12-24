import AppKit
import Combine
import SwiftUI

// Claude Code runs `AgentValley crew status` every few seconds: a command answers and exits
// before any of the app is touched, so it stays quick and never puts a second notch on screen.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "crew" {
    exit(CrewCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}

// A read-only diagnostic, before any AppDelegate, settings, socket, or other-copy handling.
// This proves the event-to-card path without disturbing the installed AgentValley app.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "codex-status" {
    guard CommandLine.arguments.count == 3, CommandLine.arguments[2].hasPrefix("/") else {
        fputs("Usage: AgentValley codex-status /absolute/path/events.jsonl\n", stderr)
        exit(2)
    }
    let cards = CodexEventStore(path: CommandLine.arguments[2]).readAllCards()
    if let data = try? JSONSerialization.data(withJSONObject: CodexEventStore.diagnostic(cards), options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) { print(text) }
    exit(0)
}

// Inspect local rollout discovery without opening a second UI or writing any hook events.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "codex-live-status" {
    guard CommandLine.arguments.count == 3, CommandLine.arguments[2].hasPrefix("/") else {
        fputs("Usage: AgentValley codex-live-status /absolute/path/codex-home\n", stderr)
        exit(2)
    }
    let reader = CodexLiveRollouts(home: URL(fileURLWithPath: CommandLine.arguments[2]))
    let now = Date()
    var cards: [SessionCard] = []
    for _ in 0..<8 { cards = reader.readCards(now: now) }
    if let data = try? JSONSerialization.data(withJSONObject: CodexEventStore.diagnostic(cards), options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) { print(text) }
    exit(0)
}

// Exercise both read-only sources with the same lifecycle reconciliation used by the store.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "codex-session-status" {
    guard CommandLine.arguments.count == 4, CommandLine.arguments[2].hasPrefix("/"),
          CommandLine.arguments[3].hasPrefix("/") else {
        fputs("Usage: AgentValley codex-session-status /absolute/path/codex-home /absolute/path/events.jsonl\n", stderr)
        exit(2)
    }
    let journal = URL(fileURLWithPath: CommandLine.arguments[3])
    let reader = CodexLiveRollouts(home: URL(fileURLWithPath: CommandLine.arguments[2]), journal: journal)
    let hooks = CodexEventStore(path: journal.path)
    let now = Date()
    var cards: [SessionCard] = []
    for _ in 0..<8 {
        let snapshot = reader.readSnapshot(now: now, visibleFor: AgentStore.forgetAfter)
        let local = snapshot.cards
        let observed = hooks.readCards(now: now, reconciling: local, reconcilingChildren: snapshot.children)
        let fallback = local.filter { card in
            guard !hooks.observedSessionIDs.contains(card.id), let row = card.main else { return false }
            return row.status != .done || now.timeIntervalSince(row.info.lastActivity ?? .distantPast) < AgentStore.defaultVisibleFor
        }
        cards = observed + fallback
    }
    if let data = try? JSONSerialization.data(withJSONObject: CodexEventStore.diagnostic(cards), options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) { print(text) }
    exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = Settings()
    private lazy var store: AgentStore = {
        let rollouts = CodexLiveRollouts.configured()
        rollouts?.onRateLimits = { [codexLimits] at, rates in
            guard Date().timeIntervalSince(at) <= PlanLimitsClient.keepLastFor,
                  let value = CodexPlanLimitsReader.sessionMeasurement(rates, at: at) else { return }
            DispatchQueue.main.async { codexLimits.recordSessionLimits(value, at: at) }
        }
        return AgentStore(roster: CrewSetup.folder(FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent(CrewSetup.rosterName),
        codexEvents: CodexEventStore.configuredJournal(),
        codexRollouts: rollouts,
        library: {
            do { return try LibraryStore() } catch {
                NSLog("AgentValley: the library would not open: \(error)")
                return nil
            }
        }())
    }()
    private let limits = PlanLimitsClient()
    private let codexLimits = PlanLimitsClient(source: CodexLimitsSource())
    private let answers = AnswerStore()
    private let desk = StopDesk()
    private let usage = UsageLedger(codexUsage: CodexUsageReader.configured())
    private var updates: Updates!
    private lazy var dailyCount = DailyCount(settings: settings)
    private var notch: NotchWindowController?
    private var watches = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First, before the answers socket or anything else of this copy is set up.
        AppPlace.quitOtherCopies()
        AppPlace.quitOlderCopiesThatOpen()
        let misplaced = AppPlace.needsMove()
        if misplaced, AppPlace.offerMove() { return }
        // Both fire once now with the stored value, then again on every change.
        settings.$keepFinishedMinutes
            .sink { [store] minutes in store.setVisibleFor(TimeInterval(minutes * 60)) }
            .store(in: &watches)
        settings.$planLimits
            .sink { [limits] on in limits.setEnabled(on) }
            .store(in: &watches)
        settings.$codexPlanLimits
            .sink { [codexLimits] on in codexLimits.setEnabled(on) }
            .store(in: &watches)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .merge(with: DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsUnlocked")))
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [limits, codexLimits] _ in
                limits.refreshAfterResume()
                codexLimits.refreshAfterResume()
            }
            .store(in: &watches)
        desk.holds = { [store] in store.codexMessageSessions.contains($0) }
        answers.onStop = { [desk] stop, connection in
            let hook = desk.arrived(stop) { connection.reply($0) }
            connection.onClose = { [weak desk] in desk?.hookGone(hook) }
        }
        settings.$answers.filter { !$0 }.sink { [desk] _ in
            desk.awayOn = false
            desk.release()
        }.store(in: &watches)
        watches.formUnion(answers.follow(settings))
        settings.$goToTab
            .sink { [store] on in store.setTabs(on) }
            .store(in: &watches)
        settings.$tokenUse
            .sink { [usage] on in usage.setEnabled(on) }
            .store(in: &watches)
        // Each time the transcripts move, requests find their rows and answered ones are withdrawn.
        store.$sessions
            .sink { [answers] sessions in answers.reconcile(with: sessions) }
            .store(in: &watches)
        // After an update the font the person installed is replaced with the one in this app,
        // and Ghostty's font line, where install put one, covers all of its faces. Not from a
        // copy that goes with the dmg: it may be older than the one in Applications.
        if !misplaced, let bundled = Bundle.main.resourceURL?.appendingPathComponent(CrewFont.fileName) {
            let home = FileManager.default.homeDirectoryForCurrentUser
            CrewSetup.refreshGhosttyLine(home: home, environment: ProcessInfo.processInfo.environment)
            CrewSetup.refreshFont(home: home, bundled: bundled)
        }
        // Open at login follows the app to a new folder, never to one that goes with the dmg.
        if !misplaced { LoginItem.follow(settings) }
        updates = Updates()
        // Only a release counts: a build to work on the app has no update feed and sends nothing.
        if updates.isAvailable {
            settings.$dailyCount
                .sink { [dailyCount] on in dailyCount.setEnabled(on) }
                .store(in: &watches)
            // The panel's answer to where the person heard about us goes as soon as it is picked.
            // On the next turn: the published value is set only after the sink is told.
            settings.$heardFrom
                .receive(on: RunLoop.main)
                .sink { [dailyCount] _ in dailyCount.sendHeard(); dailyCount.sendRating() }
                .store(in: &watches)
            // The same for the stars, or a final skip of the rating.
            settings.$rating
                .receive(on: RunLoop.main)
                .sink { [dailyCount] _ in dailyCount.sendRating() }
                .store(in: &watches)
        }
        answers.onIntro = { [store, settings, limits] request, connection in
            // Each session's hook says how it pays, whether or not the crew's names are on.
            if request.event == "SessionStart" { limits.record(session: request.session, login: request.login) }
            guard CrewIntro.reachesStore(event: request.event, names: settings.crewNames) else { connection.reply(nil); return }
            store.introduce(request, names: settings.crewNames, tags: settings.nameTags) { connection.reply($0) }
        }
        // Which sessions are open and what today cost, for how the open sessions pay.
        store.$sessions
            .sink { [limits] in limits.setLive(Set($0.filter { !$0.closed && !$0.id.hasPrefix("codex-") }.map(\.id))) }
            .store(in: &watches)
        usage.$summary
            .sink { [limits] in limits.setSpend($0?.spentToday, unpriced: $0?.unpricedToday ?? []) }
            .store(in: &watches)
        store.start()
        if let library = store.library {
            // What was handed back while the app was closed shows as new once the catch-up has it.
            LibraryBackfill.run(root: URL(fileURLWithPath: store.root), into: library) { [store] in store.readUnread() }
        }
        notch = NotchWindowController(store: store, settings: settings, limits: limits, codexLimits: codexLimits, answers: answers, sound: SoundPlayer(settings: settings), usage: usage, updates: updates)
    }
}

extension AppDelegate {
    /// Quitting ends every request without a decision and takes the socket file away.
    func applicationWillTerminate(_ notification: Notification) {
        desk.release()
        answers.setEnabled(false)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
