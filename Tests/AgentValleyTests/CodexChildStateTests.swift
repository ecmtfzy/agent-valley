import Foundation
import XCTest
@testable import AgentValley

final class CodexChildStateTests: XCTestCase {
    private let parent = "01a1705b-6400-7000-8000-000000000001"
    private let child = "01a1705b-6400-7000-8000-000000000002"
    private let other = "01a1705b-6400-7000-8000-000000000003"
    private let epoch = Date(timeIntervalSince1970: 1_792_972_800)
    private func at(_ seconds: Double) -> Date { epoch.addingTimeInterval(seconds) }
    private func stamp(_ seconds: Double) -> String { at(seconds).ISO8601Format(.init(includingFractionalSeconds: true)) }
    private func line(_ type: String, _ payload: [String: Any], at seconds: Double) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": stamp(seconds), "payload": payload]) + Data([10])
    }
    private func meta(topParent: String? = nil) throws -> Data {
        try line("session_meta", ["id": child, "timestamp": stamp(0), "parent_thread_id": topParent ?? parent,
            "source": ["subagent": ["thread_spawn": ["parent_thread_id": parent, "depth": 1]]]], at: 0)
    }
    private func event(_ type: String, turn: String = "child-turn", at seconds: Double) throws -> Data {
        try line("event_msg", ["type": type, "turn_id": turn, "root_turn_id": "parent-turn",
            "started_at": at(type == "task_started" ? seconds : 2).timeIntervalSince1970], at: seconds)
    }
    private func hook(_ kind: String, at seconds: Double, turn: String = "parent-turn", agent: Bool = false) throws -> Data {
        var value: [String: Any] = ["version": 1, "event": kind, "session_id": parent,
            "timestamp": stamp(seconds), "turn_id": turn, "cwd": "/tmp/fixture"]
        if agent { value["agent_id"] = child }
        if kind == "PermissionRequest" || kind == "PreToolUse" { value["tool_name"] = "exec_command"; value["tool_use_id"] = "tool-one" }
        return try JSONSerialization.data(withJSONObject: value) + Data([10])
    }
    private func fixture(_ body: Data, hooks: Data = Data()) throws -> (URL, URL, CodexLiveRollouts, CodexEventStore) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-child-" + UUID().uuidString)
        let file = home.appendingPathComponent("sessions/2026/10/26/rollout-2026-10-26T00-00-00-" + child + ".jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        try JSONSerialization.data(withJSONObject: ["id": child]).write(to: home.appendingPathComponent("session_index.jsonl"))
        try body.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: epoch], ofItemAtPath: file.path)
        let journal = home.appendingPathComponent("hooks.jsonl")
        try hooks.write(to: journal)
        return (file, journal, CodexLiveRollouts(home: home), CodexEventStore(path: journal.path))
    }
    private func append(_ body: Data, to file: URL, at seconds: Double) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: body)
        try FileManager.default.setAttributes([.modificationDate: at(seconds)], ofItemAtPath: file.path)
    }
    private func state(turn: String = "child-turn", start: Double? = 2, activity: Double = 20,
                       finished: Bool = true, parentID: String? = nil, childID: String? = nil) -> CodexChildState {
        CodexChildState(parentID: parentID ?? parent, childID: childID ?? child, turnID: turn,
                        createdAt: at(0), startedAt: start.map(at), activityAt: at(activity), finished: finished)
    }

    func testInheritedParentPrefixCannotFinishChildButOwnCompletionReleasesExistingHookRow() throws {
        let inherited = try line("session_meta", ["id": parent, "source": "vscode", "timestamp": stamp(-100)], at: 0)
            + line("event_msg", ["type": "task_started", "turn_id": "parent-turn", "root_turn_id": "parent-turn",
                                  "started_at": at(-90).timeIntervalSince1970], at: 0)
            + event("turn_aborted", turn: "parent-turn", at: 0.1)
        let hooks = try hook("UserPromptSubmit", at: -10) + hook("SubagentStart", at: 3.264, turn: "child-turn", agent: true)
            + hook("Stop", at: 30)
        let (file, _, reader, store) = try fixture(meta() + inherited, hooks: hooks)
        XCTAssertTrue(reader.readSnapshot(now: at(30)).children.isEmpty)
        XCTAssertEqual(store.readCards(now: at(30)).first?.agents.first?.status, .working)
        try append(event("task_started", at: 2) + event("task_complete", at: 20), to: file, at: 30)
        let snapshot = reader.readSnapshot(now: at(30))
        XCTAssertTrue(snapshot.cards.isEmpty)
        XCTAssertEqual(snapshot.children.count, 1)
        XCTAssertEqual(snapshot.children.first?.startedAt, at(2))
        XCTAssertEqual(snapshot.children.first?.turnID, "child-turn")
        let card = try XCTUnwrap(store.readCards(now: at(30), reconcilingChildren: snapshot.children).first)
        XCTAssertTrue(card.isIdle)
        XCTAssertEqual(card.agents.count, 1)
        XCTAssertEqual(card.agents.first?.info.lastActivity, at(20))
        XCTAssertEqual(card.main?.info.codexCompletedTurns.count, 1)
        XCTAssertTrue(card.agents.first?.info.codexCompletedTurns.isEmpty ?? false)
    }

    func testConflictingHeaderParentAndUnknownEmbeddedIdentityAreRejected() throws {
        let (_, _, conflict, _) = try fixture(meta(topParent: other) + event("task_started", at: 2) + event("task_complete", at: 20))
        XCTAssertTrue(conflict.readSnapshot(now: at(30)).children.isEmpty)
        let unknown = try line("session_meta", ["id": other, "source": "vscode"], at: 1)
        let (_, _, embedded, _) = try fixture(meta() + unknown + event("task_started", at: 2) + event("task_complete", at: 20))
        XCTAssertTrue(embedded.readSnapshot(now: at(30)).children.isEmpty)
    }

    func testInheritedPrefixWithoutOwnStartCannotUseAnUnidentifiedFinal() throws {
        let inherited = try line("session_meta", ["id": parent, "source": "vscode"], at: 0)
        let final = try line("response_item", ["type": "message", "role": "assistant", "phase": "final_answer"], at: 20)
        let (_, _, reader, _) = try fixture(meta() + inherited + final)
        XCTAssertTrue(reader.readSnapshot(now: at(30)).children.isEmpty)
    }

    func testPartialAndOversizedTrailingLinesCannotPublishOldTerminal() throws {
        let (file, _, reader, _) = try fixture(meta() + event("task_started", at: 2) + event("task_complete", at: 20))
        XCTAssertEqual(reader.readSnapshot(now: at(30)).children.first?.finished, true)
        let next = try event("task_started", turn: "new-turn", at: 40)
        try append(Data(next.dropLast()), to: file, at: 40)
        XCTAssertTrue(reader.readSnapshot(now: at(40)).children.isEmpty)
        try append(Data([10]), to: file, at: 41)
        XCTAssertEqual(reader.readSnapshot(now: at(41)).children.first?.turnID, "new-turn")
        try append(event("task_complete", turn: "new-turn", at: 42), to: file, at: 42)
        XCTAssertEqual(reader.readSnapshot(now: at(42)).children.first?.finished, true)
        try append(Data(repeating: 65, count: CodexLiveRollouts.maxLineBytes + 10), to: file, at: 43)
        for _ in 0..<3 { XCTAssertTrue(reader.readSnapshot(now: at(43)).children.isEmpty) }
        try append(Data([10]) + event("task_started", turn: "last-turn", at: 44), to: file, at: 44)
        XCTAssertEqual(reader.readSnapshot(now: at(44)).children.first?.finished, false)
    }

    func testMidstreamTerminalWaitsUntilEOFAndCannotMaskLaterStart() throws {
        let (file, _, reader, _) = try fixture(meta() + event("task_started", at: 2))
        XCTAssertEqual(reader.readSnapshot(now: at(10)).children.first?.finished, false)
        let padding = Data(repeating: 65, count: 3 * CodexLiveRollouts.maxLineBytes) + Data([10])
        try append(event("task_complete", at: 20) + padding + event("task_started", turn: "new-turn", at: 30), to: file, at: 30)
        XCTAssertTrue(reader.readSnapshot(now: at(30)).children.isEmpty)
        XCTAssertTrue(reader.readSnapshot(now: at(30)).children.isEmpty)
        var result = reader.readSnapshot(now: at(30))
        for _ in 0..<3 where result.children.isEmpty { result = reader.readSnapshot(now: at(30)) }
        XCTAssertEqual(result.children.first?.turnID, "new-turn")
        XCTAssertEqual(result.children.first?.finished, false)
        XCTAssertTrue(reader.lastReadBytes <= CodexLiveRollouts.maxReadBytes)
    }

    func testUnknownChildNeverCreatesCardOrRowAndParentApprovalIsUnchanged() throws {
        let hooks = try hook("UserPromptSubmit", at: 0) + hook("PreToolUse", at: 1) + hook("PermissionRequest", at: 4)
        let (_, journal, _, store) = try fixture(meta(), hooks: hooks)
        _ = store.readCards(now: at(5))
        let tokens = store.pendingApprovalTokens
        XCTAssertFalse(tokens.isEmpty)
        XCTAssertTrue(store.readCards(now: at(20), reconcilingChildren: [state()]).first?.agents.isEmpty ?? false)
        try append(hook("SubagentStart", at: 3, turn: "child-turn", agent: true), to: journal, at: 20)
        let card = try XCTUnwrap(store.readCards(now: at(20), reconcilingChildren: [state(), state(childID: other)]).first)
        XCTAssertEqual(card.agents.count, 1)
        XCTAssertEqual(card.agents.first?.status, .done)
        XCTAssertEqual(card.main?.status, .needsYou)
        XCTAssertEqual(store.pendingApprovalTokens, tokens)
        XCTAssertTrue(card.main?.info.codexCompletedTurns.isEmpty ?? false)
    }

    func testNewChildTurnReopensAndOldTerminalOrCallbackCannotStopIt() throws {
        let hooks = try hook("UserPromptSubmit", at: 0) + hook("SubagentStart", at: 3, turn: "child-turn", agent: true)
        let (_, journal, _, store) = try fixture(meta(), hooks: hooks)
        XCTAssertEqual(store.readCards(now: at(20), reconcilingChildren: [state()]).first?.agents.first?.status, .done)
        let active = state(turn: "next", start: 30, activity: 31, finished: false)
        XCTAssertEqual(store.readCards(now: at(31), reconcilingChildren: [active]).first?.agents.first?.status, .working)
        let old = state(activity: 40)
        try append(hook("SubagentStop", at: 40, turn: "child-turn", agent: true), to: journal, at: 40)
        var card = store.readCards(now: at(40), reconcilingChildren: [old]).first
        XCTAssertEqual(card?.agents.first?.status, .working)
        XCTAssertEqual(card?.agents.first?.info.codexTurnID, "next")
        XCTAssertEqual(store.readCards(now: at(50), reconcilingChildren: [state(turn: "next", start: 30, activity: 50)]).first?.agents.first?.status, .done)
        try append(hook("SubagentStart", at: 60, turn: "last", agent: true), to: journal, at: 60)
        card = store.readCards(now: at(60), reconcilingChildren: [state(turn: "next", start: 30, activity: 70)]).first
        XCTAssertEqual(card?.agents.first?.status, .working)
        XCTAssertEqual(card?.agents.first?.info.codexTurnID, "last")
    }

    func testChildAbortEndsItsRowWithoutProducingSuccessfulParentReceipt() throws {
        let hooks = try hook("UserPromptSubmit", at: 0) + hook("SubagentStart", at: 3, turn: "child-turn", agent: true)
        let (_, _, reader, store) = try fixture(meta() + event("task_started", at: 2) + event("turn_aborted", at: 20), hooks: hooks)
        let snapshot = reader.readSnapshot(now: at(30))
        let card = try XCTUnwrap(store.readCards(now: at(30), reconcilingChildren: snapshot.children).first)
        XCTAssertEqual(card.agents.first?.status, .done)
        XCTAssertEqual(card.main?.status, .working)
        XCTAssertTrue(card.main?.info.codexCompletedTurns.isEmpty ?? false)
        XCTAssertTrue(card.agents.first?.info.codexCompletedTurns.isEmpty ?? false)
    }

    func testLateOldStopDeliveryCannotBlockANewerConfirmedChildTurn() throws {
        let hooks = try hook("UserPromptSubmit", at: 0) + hook("SubagentStart", at: 3, turn: "child-turn", agent: true)
            + hook("SubagentStop", at: 20, turn: "child-turn", agent: true)
        let (_, _, _, store) = try fixture(meta(), hooks: hooks)
        XCTAssertEqual(store.readCards(now: at(20)).first?.agents.first?.status, .done)
        let next = state(turn: "next", start: 11, activity: 30, finished: false)
        let card = store.readCards(now: at(30), reconcilingChildren: [next]).first
        XCTAssertEqual(card?.agents.first?.status, .working)
        XCTAssertEqual(card?.agents.first?.info.turnStartedAt, at(11))
        XCTAssertEqual(store.readCards(now: at(40), reconcilingChildren: [state(turn: "next", start: 11, activity: 40)]).first?.agents.first?.status, .done)
    }
}
