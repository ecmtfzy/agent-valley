import Foundation

/// Lifecycle evidence for a verified child rollout, carried separately from UI cards.
/// It can update only an existing hook child with this exact parent and child identity.
struct CodexChildState: Equatable {
    let parentID: String
    let childID: String
    let turnID: String
    let createdAt: Date
    /// Only an explicit task_started supplies this; tail activity cannot invent a new turn.
    let startedAt: Date?
    let activityAt: Date
    let finished: Bool
}
