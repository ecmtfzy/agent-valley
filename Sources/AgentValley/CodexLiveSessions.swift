import Foundation

/// Disk discovery and rollout parsing never block the shared session store queue.
/// Only one refresh may run at a time; callers receive the last finished snapshot.
final class CodexLiveSessions {
    private let lock = NSLock()
    private var cached = CodexLiveRollouts.Snapshot(cards: [], children: [])
    private var refreshing = false
    private let read: (Date, TimeInterval, Set<String>) -> CodexLiveRollouts.Snapshot
    private let schedule: (@escaping () -> Void) -> Void

    convenience init(reader: CodexLiveRollouts) {
        let worker = DispatchQueue(label: "agent-valley.codex-live-rollouts", qos: .utility)
        self.init(readSnapshot: { reader.readSnapshot(now: $0, visibleFor: $1, excluding: $2) },
                  schedule: { worker.async(execute: $0) })
    }

    convenience init(read: @escaping (Date, TimeInterval, Set<String>) -> [SessionCard],
                     schedule: @escaping (@escaping () -> Void) -> Void) {
        self.init(readSnapshot: { .init(cards: read($0, $1, $2), children: []) }, schedule: schedule)
    }

    init(readSnapshot: @escaping (Date, TimeInterval, Set<String>) -> CodexLiveRollouts.Snapshot,
         schedule: @escaping (@escaping () -> Void) -> Void) {
        self.read = readSnapshot
        self.schedule = schedule
    }

    func cards(now: Date, visibleFor: TimeInterval, excluding: Set<String>) -> [SessionCard] {
        snapshot(now: now, visibleFor: visibleFor, excluding: excluding).cards
    }

    func snapshot(now: Date, visibleFor: TimeInterval, excluding: Set<String>) -> CodexLiveRollouts.Snapshot {
        lock.lock()
        let previous = cached
        let shouldRefresh = !refreshing
        if shouldRefresh { refreshing = true }
        lock.unlock()

        if shouldRefresh {
            schedule { [weak self] in
                guard let self else { return }
                let updated = self.read(now, visibleFor, excluding)
                self.lock.lock()
                self.cached = updated
                self.refreshing = false
                self.lock.unlock()
            }
        }

        // Hooks may arrive while a read is running. Apply current exclusions and age
        // the cached rows here, so a slow read cannot duplicate or keep a stale card alive.
        let cards = previous.cards.compactMap { original -> SessionCard? in
            guard !excluding.contains(original.id), let row = original.main,
                  let activity = row.info.lastActivity,
                  now.timeIntervalSince(activity) < AgentStore.forgetAfter,
                  row.status != .done || now.timeIntervalSince(activity) < max(0, visibleFor) else { return nil }
            var card = original
            card.main = AgentRow(id: row.id, info: row.info, status: row.status,
                                 elapsed: max(0, (row.status == .done ? activity : now)
                                    .timeIntervalSince(row.info.turnStartedAt ?? activity)),
                                 quietFor: row.status == .done ? 0 : max(0, now.timeIntervalSince(activity)),
                                 calledBusy: row.calledBusy)
            return card.asShown
        }
        // Keep lifecycle evidence for the same bounded lifetime as hook reconciliation,
        // independent of the shorter period for displaying finished rows.
        let children = previous.children.filter {
            !excluding.contains("codex-" + $0.parentID) && !excluding.contains("codex-" + $0.childID)
                && $0.activityAt <= now && now.timeIntervalSince($0.activityAt) < AgentStore.forgetAfter
        }
        return .init(cards: cards, children: children)
    }
}
