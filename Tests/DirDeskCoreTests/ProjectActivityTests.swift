import PDFKit
import SQLite3
import XCTest

@testable import DirDeskCore

final class ProjectActivityTests: XCTestCase {
  func testRightPane() {
    var tab = WorkspaceTab(pane: .init(destination: .directory(URL(fileURLWithPath: "/tmp"))))
    tab.panes.append(.init(destination: .directory(URL(fileURLWithPath: "/Users"))))
    tab.activePaneID = tab.panes[1].id
    tab.panes[1].scrollAnchor = "right"
    for _ in 0..<20 {
      let copy = tab.reopened(in: UUID())
      XCTAssertEqual(copy.activePaneID, copy.panes[1].id)
      XCTAssertNotEqual(copy.id, tab.id)
      XCTAssertEqual(copy.panes[1].scrollAnchor, "right")
      tab = copy
    }
  }

  func testLifecycle() {
    func line(_ event: String, _ turn: String, _ second: Int) -> String {
      "{\"timestamp\":\"2026-12-18T14:49:1\(second).641Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"\(event)\",\"turn_id\":\"\(turn)\"}}\n"
    }
    let events =
      line("task_started", "b", 2) + line("task_complete", "a", 3) + line("task_started", "a", 1)
    XCTAssertEqual(AgentSnapshot.codex(Data(events.utf8)).turn, "b")
    let end = line("task_complete", "b", 4)
    XCTAssertEqual(AgentSnapshot.codex(Data((events + end + end).utf8)).phase, .ended)
    XCTAssertEqual(
      AgentSnapshot.codex(Data((events + String(end.dropLast())).utf8)).phase, .running)
  }

  func testManifest() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let b = AgentBinding(
      source: .codex, session: UUID(), project: nil, root: root, metadata: root, manifest: "list",
      alias: "A")
    func write(_ path: String, _ id: String = "A") throws {
      try Data(
        "{\"schema\":1,\"sessionID\":\"\(id)\",\"turnID\":\"a\",\"artifacts\":[{\"path\":\"\(path)\",\"revision\":\"1\"}]}"
          .utf8
      ).write(to: root.appendingPathComponent("list"))
    }
    let file = root.appendingPathComponent("report")
    try Data([1]).write(to: file)
    try write("report")
    let v1 = try XCTUnwrap(Delivery.discover(b).first)
    try Data([2]).write(to: file)
    XCTAssertThrowsError(try v1.verifiedData(root: root))
    XCTAssertNotEqual(try Delivery.discover(b).first?.id, v1.id)
    try write("report", "B")
    XCTAssertThrowsError(try Delivery.discover(b))
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("sym"), withDestinationURL: file)
    for path in ["../report", "/tmp/report", "https://test", "sym"] {
      try write(path)
      XCTAssertThrowsError(try Delivery.discover(b))
    }
  }

  func testDesktopPair() throws {
    guard let path = ProcessInfo.processInfo.environment["WUMI_PAIR"] else {
      throw XCTSkip("Requires isolated desktop pair")
    }
    let bindings = try JSONDecoder().decode(
      [AgentBinding].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    XCTAssertEqual(bindings.count, 2)
    for b in bindings {
      let status = AgentSnapshot.read(b)
      XCTAssertEqual(status.phase, b.source == .codex ? .ended : .idle)
      let d = try XCTUnwrap(Delivery.discover(b).first)
      let data = try d.verifiedData(root: b.root)
      XCTAssertEqual(PDFDocument(data: data)?.pageCount, 1)
      XCTAssertTrue(PDFDocument(data: data)?.string?.contains(b.alias!) == true)
      print("PAIR", b.source, status.phase, d.digest)
    }
  }
}

extension ProjectActivityTests {
  func testTransitOnlyOpensTopCentered() {
    for screen in [
      CGRect(x: 0, y: 30, width: 1470, height: 893),
      CGRect(x: -1920, y: 0, width: 1920, height: 1080),
      CGRect(x: 240, y: 960, width: 1280, height: 800),
    ] {
      for size in [
        TransitPlacement.standard, TransitPlacement.large, CGSize(width: 624, height: 366),
      ] {
        let rect = CGRect(origin: TransitPlacement.top(in: screen, size: size), size: size)
        XCTAssertEqual(rect.maxY, screen.maxY)
        XCTAssertEqual(rect.midX, screen.midX)
      }
    }
  }
}

extension ProjectActivityTests {
  func testReadCheckpointedAndLiveWAL() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let dbURL = root.appendingPathComponent("activity.sqlite")
    let binding = AgentBinding(
      source: .gravity, session: UUID(), project: nil, root: root, metadata: dbURL)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
    let sql = """
      PRAGMA journal_mode=WAL;
      CREATE TABLE conversation_summaries(conversation_id TEXT,source TEXT,status TEXT,last_modified_time TEXT,killed INTEGER);
      INSERT INTO conversation_summaries VALUES ('\(binding.session.uuidString.lowercased())','','CASCADE_RUN_STATUS_RUNNING',datetime('now'),0);
      """
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(AgentSnapshot.read(binding).phase, .running)
    XCTAssertEqual(
      sqlite3_exec(
        db, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'", nil, nil, nil),
      SQLITE_OK)
    XCTAssertEqual(
      sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
    XCTAssertEqual(AgentSnapshot.read(binding).phase, .idle)
    // macOS may retain empty sidecars. Check the no-WAL case on a checkpointed copy.
    let copy = root.appendingPathComponent("checkpoint.db")
    try FileManager.default.copyItem(at: dbURL, to: copy)
    let checkpoint = AgentBinding(
      source: .gravity, session: binding.session, project: nil, root: root, metadata: copy)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path + "-wal"))
    XCTAssertEqual(AgentSnapshot.read(checkpoint).phase, .idle)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path + "-wal"))
  }
}

extension ProjectActivityTests {
  func testExplicitRequestsOnly() {
    func line(_ event: String, _ time: Int, _ key: String = "a", _ turn: String = "1") -> String {
      let type = event == "function_call_output" ? "response_item" : "event_msg"
      return
        "{\"type\":\"\(type)\",\"timestamp\":\"2026-12-18T15:05:0\(time).000Z\",\"payload\":{\"type\":\"\(event)\",\"turn_id\":\"\(turn)\",\"call_id\":\"\(key)\"}}\n"
    }
    var text =
      line("task_started", 0) + line("request_user_input", 1) + line("request_user_input", 1)
      + line("exec_approval_request", 2, "b")
    XCTAssertEqual(AgentSnapshot.codex(Data(text.utf8)).phase, .waiting)
    text += line("function_call_output", 3)
    XCTAssertEqual(AgentSnapshot.codex(Data(text.utf8)).phase, .waiting)
    text += line("function_call_output", 4, "b") + line("request_user_input", 5)
    XCTAssertEqual(AgentSnapshot.codex(Data(text.utf8)).phase, .running)
    text += line("task_failed", 6) + line("task_started", 7)
    XCTAssertEqual(AgentSnapshot.codex(Data(text.utf8)).phase, .failed)
    text += line("task_started", 8, "c", "2") + line("task_complete", 9)
    XCTAssertEqual(AgentSnapshot.codex(Data(text.utf8)).phase, .running)
  }
}
extension ProjectActivityTests {
  func testExplicitExternalBindingDoesNotAuthorizeManifestEscape() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("test.pdf")
    try Data([1, 2, 3]).write(to: url)
    let b = AgentBinding(
      source: .codex, session: UUID(), project: nil, root: dir.appendingPathComponent("project"),
      metadata: url)
    let item = try Delivery.external(b, url: url)
    XCTAssertEqual(try item.verifiedData(root: b.root), Data([1, 2, 3]))
    try Data([4]).write(to: url)
    XCTAssertThrowsError(try item.verifiedData(root: b.root))
    XCTAssertThrowsError(try Delivery.manual(b, path: url.path))
  }
}

extension ProjectActivityTests {
  func testSeparateDeliveryIdentityAndOfflineRecovery() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let session = UUID()
    let log = root.appendingPathComponent("rollout-" + session.uuidString + ".jsonl")
    let a = AgentBinding(
      source: .codex, session: session, project: UUID(), root: root, metadata: log)
    let b = AgentBinding(
      source: .gravity, session: session, project: UUID(), root: root, metadata: log)
    let unbound = AgentBinding(
      source: .codex, session: session, project: nil, root: root, metadata: log)
    let path = "同名.pdf"
    let file = root.appendingPathComponent(path)
    try Data([1]).write(to: file)
    let first = try [a, b, unbound].map { try Delivery.manual($0, path: path) }
    XCTAssertEqual(Set(first.map(\.id)).count, 3)
    XCTAssertEqual(Set(first.map(\.digest)).count, 1)
    try Data([2]).write(to: file, options: .atomic)
    for item in first { XCTAssertThrowsError(try item.verifiedData(root: root)) }
    let current = try Delivery.manual(a, path: path)
    XCTAssertFalse(first.map(\.id).contains(current.id))
    XCTAssertEqual(try current.verifiedData(root: root), Data([2]))
    let started =
      #"{"timestamp":"2026-12-18T15:05:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}"#
    let aborted =
      #"{"timestamp":"2026-12-18T15:05:01.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"a"}}"#
    try Data((started + "\n").utf8).write(to: log)
    XCTAssertEqual(AgentSnapshot.read(a).phase, .running)
    try fm.removeItem(at: log)
    XCTAssertEqual(AgentSnapshot.read(a).phase, .unknown)
    try Data(([started, aborted, aborted, started, ""].joined(separator: "\n")).utf8).write(to: log)
    XCTAssertEqual(AgentSnapshot.read(a).phase, .cancelled)
    XCTAssertThrowsError(try Delivery.discover(a))
  }
}

extension ProjectActivityTests {
  func testDelayedInputRequestCannotResurrectAfterResolution() {
    func event(_ time: Int, _ kind: String, _ id: String) -> String {
      let type = kind == "function_call_output" ? "response_item" : "event_msg"
      return
        "{\"timestamp\":\"2026-12-18T15:05:0\(time).000Z\",\"type\":\"\(type)\",\"payload\":{\"type\":\"\(kind)\",\"turn_id\":\"main\",\"call_id\":\"\(id)\"}}\n"
    }
    let start = event(0, "task_started", "start")
    let request = event(1, "request_user_input", "a")
    let answer = event(2, "function_call_output", "a")
    let later = event(3, "exec_approval_request", "b")
    let resolved = event(4, "server_request_resolved", "b")
    for replay in [
      start + answer + request, answer + request + start,
      start + later + request + resolved + answer,
      start + request + later + answer + resolved + request,
    ] {
      XCTAssertEqual(AgentSnapshot.codex(Data(replay.utf8)).phase, .running)
    }
    XCTAssertEqual(
      AgentSnapshot.codex(Data((later + answer + request + start).utf8)).phase, .waiting)
  }
}
