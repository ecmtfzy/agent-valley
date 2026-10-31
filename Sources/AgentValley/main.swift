import AppKit
import Combine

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
    private let store = AgentStore(roster: CrewSetup.folder(FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent(CrewSetup.rosterName),
        codexEvents: CodexEventStore.configuredJournal(),
        codexRollouts: CodexLiveRollouts.configured())
    private let limits = PlanLimitsClient()
    private let codexLimits = PlanLimitsClient(source: CodexLimitsSource())
    private let answers = AnswerStore()
    private let usage = UsageLedger(codexUsage: CodexUsageReader.configured())
    private var updates: Updates!
    // Held for the life of the app: the desk's callbacks and the timers reach them weakly.
    private let desk = StopDesk()
    private var awayWatch: AwayWatch!
    private var sender: SessionSender!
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
        settings.$answers
            .sink { [answers] on in answers.setEnabled(on); answers.checkPlugin() }
            .store(in: &watches)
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
        wireSending()
        store.start()
        notch = NotchWindowController(store: store, settings: settings, limits: limits, codexLimits: codexLimits, answers: answers, sound: SoundPlayer(settings: settings), usage: usage, updates: updates,
                                      away: awayWatch, desk: desk)
    }
}

extension AppDelegate {
    /// Phone messages to sessions, Away mode and the button that shows it. Nothing sends yet:
    /// a later change links the phone, and until then the button stays hidden.
    private func wireSending() {
        awayWatch = AwayWatch(desk: desk, lastInput: {
            Date().addingTimeInterval(-CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!))
        })
        awayWatch.start()
        let logFile = AnswerServer.defaultDirectory.appendingPathComponent("send.log")
        desk.holds = { [store] in store.reach[$0]?.route == .stopHook }
        sender = SessionSender(
            reach: { [store] in store.reach[$0] },
            // A hidden request still counts: the terminal asks all the same. The record is read
            // fresh too: with the answers switch off, a prompt that opened this second shows only there.
            asking: { [store, answers] session in
                if answers.pending.contains(where: { $0.ask.session == session }) { return true }
                guard let reach = store.reach[session] else { return false }
                return reach.waitingOnPerson || (reach.process.map { AgentStore.recordWaitsOnPerson(pid: $0.pid, sessions: store.sessionsFolder) } ?? false)
            },
            holdsTab: { process, place in
                let facts = AgentStore.facts(ofProcess: process.pid)
                return place.map { TabGuard.claudeHoldsTab(facts, process: process, place: $0) } ?? TabGuard.claudeInFront(facts, process: process)
            },
            type: { text, place, check in
                TabTyping.send(text, to: place, check: check, run: TabTyping.osascript, wait: Thread.sleep(forTimeInterval:))
            },
            superset: { workspace, terminal, text, check in
                SupersetSend.send(workspace: workspace, terminal: terminal, text: text, check: check,
                                  run: SupersetSend.run(SupersetSend.binary(home: FileManager.default.homeDirectoryForCurrentUser)),
                                  wait: Thread.sleep(forTimeInterval:))
            },
            desk: desk,
            away: { [awayWatch] in awayWatch?.turnOn($0) },
            worker: DispatchQueue(label: "agent-valley.send"),
            onStatus: { [store] id, session, status in
                SendLog.write(id: id, route: store.reach[session]?.route.kind ?? "none", status: status, to: logFile)
            })
        answers.onStop = { [desk] stop, connection in
            let hook = desk.arrived(stop) { connection.reply($0) }
            connection.onClose = { [weak desk] in desk?.hookGone(hook) }
        }
        // Published values arrive before they are stored: look again once they have landed.
        answers.$pending
            .receive(on: DispatchQueue.main)
            .sink { [sender] _ in sender?.askingChanged() }
            .store(in: &watches)
        store.$reach
            .receive(on: DispatchQueue.main)
            .sink { [sender] _ in sender?.askingChanged() }
            .store(in: &watches)
        store.$reach.combineLatest(awayWatch.$phoneLinked)
            .sink { [awayWatch] reach, linked in
                awayWatch?.buttonShown = linked && reach.values.contains { $0.route == .stopHook }
            }
            .store(in: &watches)
    }

    /// Quitting ends every request without a decision and takes the socket file away.
    func applicationWillTerminate(_ notification: Notification) {
        answers.setEnabled(false)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
