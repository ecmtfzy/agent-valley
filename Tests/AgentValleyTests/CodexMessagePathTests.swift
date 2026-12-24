import Foundation
import XCTest
@testable import AgentValley

final class CodexMessagePathTests: XCTestCase {
    private func body(_ overrides: [String: Any] = [:]) throws -> Data {
        var input: [String: Any] = ["hook_event_name": "Stop", "session_id": "codex-thread-1",
                                    "transcript_path": "codex-thread-1.jsonl"]
        input.merge(overrides) { _, new in new }
        return try JSONSerialization.data(withJSONObject: input)
    }
    private func request(_ body: Data, route: String = "stop-wait") -> Data {
        Data("POST /\(route) HTTP/1.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
    }

    func testExistingCodexBridgeContractStillParses() throws {
        let input = try body()
        XCTAssertEqual(AnswerProtocol.parse(request(input)), .complete(path: .codexStopWait, body: input))
        XCTAssertEqual(StopWait(hookInput: input), StopWait(session: "codex-thread-1"))
        XCTAssertEqual(AnswerProtocol.parse(Data(request(input).dropLast())), .needMore)
    }

    func testClaudeLegacyStopAndMismatchedCodexIdentityAreRejected() throws {
        for override: [String: Any] in [
            ["session_id": "claude-thread", "transcript_path": "/tmp/claude-thread.jsonl"],
            ["session_id": "codex-thread-2"], ["hook_event_name": "PermissionRequest"],
            ["transcript_path": "/tmp/codex-thread-1.jsonl"], ["session_id": "codex-"],
            ["session_id": "codex-../thread", "transcript_path": "codex-../thread.jsonl"],
            ["session_id": NSNull()]
        ] {
            let input = try body(override)
            XCTAssertNil(StopWait(hookInput: input))
            XCTAssertEqual(AnswerProtocol.parse(request(input)), .invalid)
        }
    }

    func testCrewIntroStillUsesItsOwnHeadersAndHandlerRoute() throws {
        let input = Data("{}".utf8)
        let wire = Data("POST /crew-intro HTTP/1.1\r\nContent-Length: 2\r\nX-Claude-Pid: 42\r\nX-Term-Program: iTerm.app\r\n\r\n".utf8) + input
        XCTAssertEqual(AnswerProtocol.parse(wire), .complete(path: .crewIntro(pid: 42, terminal: "iTerm.app"), body: input))
    }

    func testDefaultDeskAndNonCodexRequestsNeverWait() {
        let desk = StopDesk()
        desk.holds = { _ in true }
        var replies: [Data?] = []
        desk.arrived(StopWait(session: "codex-thread-1")) { replies.append($0); return true }
        XCTAssertEqual(replies, [nil])
        desk.awayOn = true
        desk.arrived(StopWait(session: "claude-thread")) { replies.append($0); return true }
        XCTAssertEqual(replies, [nil, nil])
        _ = desk.deliver(id: UUID(), session: "claude-thread", text: "must not queue")
        desk.release()
        XCTAssertTrue(desk.leftOver.isEmpty)
    }

    func testTurningDeliveryOffReleasesHeldHooksAndRetainsUnsentWords() {
        let desk = StopDesk()
        desk.awayOn = true
        desk.holds = { _ in true }
        var replies: [Data?] = []
        desk.arrived(StopWait(session: "codex-thread-1")) { replies.append($0); return true }
        _ = desk.deliver(id: UUID(), session: "codex-thread-2", text: "Unsent fixture")
        desk.awayOn = false
        XCTAssertEqual(replies, [nil])
        XCTAssertEqual(desk.leftOver.map(\.text), ["Unsent fixture"])
        _ = desk.deliver(id: UUID(), session: "codex-thread-1", text: "No held hook")
        XCTAssertEqual(replies, [nil])
    }

    func testUpstreamInvisibleTextSafeguardAlsoAppliesToCodexPermissions() throws {
        let input = try JSONSerialization.data(withJSONObject: ["tool_name": "Bash", "transcript_path": "codex-thread-1.jsonl",
            "tool_input": ["command": "echo ok\u{3164}; hidden"]])
        let ask = try XCTUnwrap(Ask(hookInput: input))
        XCTAssertNil(ask.reply(.allow))
        XCTAssertTrue(ask.reply(.deny) != nil)
    }
}
