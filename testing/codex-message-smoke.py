#!/usr/bin/env python3
"""Exercise the optional Codex Stop queue and real local socket without live agents.

Uses production protocol/server/desk code, original XCTest methods, and small
assertion/model stubs. Only temporary fixtures are used; no user settings change.
"""
import hashlib
import importlib.util
import json
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

from codex_test_toolchain import swift_toolchain

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/codex-prototype/message-smoke"
SOURCES = [ROOT / "Sources/AgentValley" / name for name in (
    "StopDesk.swift", "AnswerProtocol.swift", "AnswerServer.swift", "SafeJSON.swift")]
TESTS = [ROOT / "Tests/AgentValleyTests" / name for name in ("StopDeskTests.swift", "CodexMessagePathTests.swift")]


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


MODELS = r'''
import Foundation
enum LoginKind: String { case subscription, api }
enum KeyCommand: Equatable { case allow, deny, option(Int) }
enum TranscriptReader { static let planReady = "Plan ready" }
'''


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    snapshots = {path: path.read_bytes() for path in SOURCES + TESTS}
    support = module("runtime_smoke_support", ROOT / "testing/codex-runtime-smoke.py")
    assertions = support.ASSERTIONS.replace("class XCTestCase {}", "class XCTestCase { func setUp() {} }")
    assertions += r'''
func XCTAssertLessThan<T: Comparable>(_ actual: @autoclosure () -> T,
                                     _ expected: @autoclosure () -> T,
                                     _ message: @autoclosure () -> String = "",
                                     file: StaticString = #filePath, line: UInt = #line) {
    if !(actual() < expected()) { fail("Expected less. \(message())", file: file, line: line) }
}
'''
    (OUT / "Models.swift").write_text(MODELS)
    (OUT / "Assertions.swift").write_text(assertions)
    generated_tests = []
    entries = []
    for source, contents in [(p, snapshots[p].decode()) for p in TESTS]:
        clean = "import Foundation\n" + contents.replace("import XCTest\n", "").replace("@testable import AgentValley\n", "")
        destination = OUT / source.name
        destination.write_text(clean)
        generated_tests.append(destination)
        name = source.stem
        methods = re.findall(r"\bfunc (test\w+)\(\)(\s+throws)?\s*\{", contents)
        for method, throws in methods:
            entries.append(f'    ("{name}.{method}", {{ let suite = {name}(); suite.setUp(); {"try " if throws else ""}suite.{method}() }})')
    driver = '''import Foundation
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--serve" {
    let folder = URL(fileURLWithPath: CommandLine.arguments[2])
    let enabled = CommandLine.arguments[3] == "enabled"
    let desk = StopDesk()
    desk.awayOn = enabled
    desk.holds = { $0 == "codex-thread-1" }
    if enabled { _ = desk.deliver(id: UUID(), session: "codex-thread-1", text: "Fixture follow-up") }
    let server = AnswerServer(directory: folder, onAsk: { _, connection in connection.reply(nil) },
        onIntro: { _, connection in connection.reply(Data("{}".utf8)) }, onStop: { stop, connection in
            let id = desk.arrived(stop) { connection.reply($0) }
            connection.onClose = { desk.hookGone(id) }
        })
    try server.start()
    print("READY")
    fflush(stdout)
    RunLoop.main.run(until: Date().addingTimeInterval(15))
    server.stop()
    exit(0)
}
let tests: [(String, () throws -> Void)] = [
''' + ",\n".join(entries) + r'''
]
var failedTests = 0
for (name, run) in tests {
    let before = assertionFailures.count
    do { try run() } catch { fail("Thrown error: \(error)", file: #filePath, line: #line) }
    if assertionFailures.count == before { print("PASS \(name)") }
    else { failedTests += 1 }
}
print("Message path: \(tests.count - failedTests)/\(tests.count) tests passed")
exit(failedTests == 0 ? 0 : 1)
'''
    (OUT / "main.swift").write_text(driver)
    compiler, sdk, env = swift_toolchain()
    binary = OUT / "message-smoke"
    command = [str(compiler), "-sdk", str(sdk), "-target", f"{platform.machine()}-apple-macosx15.0",
               "-module-cache-path", str(OUT / "module-cache")]
    command += [str(path) for path in SOURCES + [OUT / "Models.swift", OUT / "Assertions.swift"] + generated_tests + [OUT / "main.swift"]]
    command += ["-o", str(binary)]
    subprocess.run(command, cwd=ROOT, env=env, check=True)
    if any(path.read_bytes() != body for path, body in snapshots.items()):
        raise RuntimeError("Source changed during compilation; rerun when stable")
    subprocess.run([str(binary)], cwd=ROOT, env=env, check=True)

    # Exercise both ends of the real transport, entirely in a private temporary folder.
    fixtures = module("answer_test_fixtures", ROOT / "integrations/codex/test_answers.py")
    for enabled in (False, True):
        with tempfile.TemporaryDirectory(prefix="av-msg-", dir="/tmp") as folder:
            process = subprocess.Popen([str(binary), "--serve", folder, "enabled" if enabled else "disabled"],
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
            try:
                import selectors
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    if not selector.select(10) or process.stdout.readline().strip() != "READY":
                        raise RuntimeError("Fixture server did not become ready")
                socket_path = Path(folder) / "answers.sock"
                (Path(folder) / "away").touch(mode=0o600)  # Includes a stale legacy flag.
                relayed = fixtures.bridge.stop_reply({"hook_event_name": "Stop", "session_id": "thread-1"}, socket_path, 2)
                expected = {"decision": "block", "reason": "Fixture follow-up"} if enabled else None
                if relayed != expected:
                    raise RuntimeError("Codex Stop relay did not preserve the explicit delivery gate")
                legacy = {"hook_event_name": "Stop", "transcript_path": "/fixture/claude.jsonl"}
                if fixtures.bridge.local_reply(legacy, socket_path, "/stop-wait", 2) is not None:
                    raise RuntimeError("Legacy Claude Stop unexpectedly received a reply")
            finally:
                process.terminate()
                try:
                    process.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate(timeout=3)
                if (Path(folder) / "answers.sock").exists():
                    (Path(folder) / "answers.sock").unlink()
    print("PASS Real AnswerServer/StopDesk ↔ Codex bridge; default disabled; legacy Claude Stop rejected")
    result = {"swift_tests_passed": len(entries), "actual_reply_bridge_passed": True, "disabled_and_legacy_stop_passed": True,
              "production_sources": {str(path.relative_to(ROOT)): hashlib.sha256(body).hexdigest()
                                     for path, body in snapshots.items() if path in SOURCES},
              "limits": ["No real phone pairing or live Codex conversation", "No GUI or terminal typing",
                         "LoginKind, unrelated UI labels and XCTest assertion surface are test stubs"]}
    (OUT / "results.json").write_text(json.dumps(result, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
