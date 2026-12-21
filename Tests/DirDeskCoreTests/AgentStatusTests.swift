import SQLite3
import XCTest

@testable import DirDeskCore

final class AgentStatusTests: XCTestCase {
  private func event(_ type: String, _ seconds: Int, turn: String = "first", fields: String = "")
    -> Data
  {
    Data(
      ("{\"timestamp\":\"2026-12-18T14:49:1\(seconds).641Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"\(type)\",\"turn_id\":\"\(turn)\"\(fields)}}\n")
        .utf8)
  }

  func testIncrementalLifecycleAndPartialWrites() throws {
    let id = UUID()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      id.uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: file) }
    var reader = CodexActivityReader()
    let start = event("task_started", 0)
    try start.write(to: file)
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    func read() -> AgentSnapshot { reader.read(file, session: id) }
    let began = read()
    XCTAssertEqual(began.phase, .running)
    XCTAssertEqual(read(), began)
    XCTAssertEqual(reader.bytesRead, 0)
    let next = event("item_completed", 1)
    try handle.write(contentsOf: next)
    let beat = read()
    XCTAssertEqual(reader.bytesRead, next.count)
    XCTAssertEqual(beat.startedAt, began.timestamp)
    XCTAssertNotEqual(beat.heartbeat, began.timestamp)
    try handle.write(contentsOf: event("item_completed", 2, turn: "different"))
    XCTAssertEqual(read(), beat)
    let waiting = event("exec_approval_request", 3, fields: #","call_id":"a""#)
    try handle.write(contentsOf: waiting.dropLast())
    XCTAssertEqual(read().phase, .running)
    try handle.write(contentsOf: Data([10]))
    XCTAssertEqual(read().detail, "等待命令执行审批")
    try handle.write(contentsOf: event("server_request_resolved", 4, fields: #","call_id":"a""#))
    XCTAssertEqual(read().startedAt, began.timestamp)
    try handle.write(
      contentsOf: event(
        "task_failed", 5, fields: #","error":{"message":"build failed"},"input":"ignored""#))
    XCTAssertEqual(read().detail, "build failed")
    XCTAssertEqual(read().phase, .failed)
    try event("task_complete", 6, fields: #","duration_ms":3500"#).write(to: file, options: .atomic)
    let done = read()
    XCTAssertEqual(done.phase, .ended)
    XCTAssertEqual(
      try XCTUnwrap(done.timestamp).timeIntervalSince(try XCTUnwrap(done.startedAt)), 3.5)
    try FileManager.default.removeItem(at: file)
    XCTAssertEqual(read(), .unknown)
  }

  func testLongTurnTailIsBoundedAndInferred() throws {
    let id = UUID()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      id.uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: file) }
    var reader = CodexActivityReader()
    let bytes =
      event("task_started", 0) + Data(repeating: 32, count: 3 << 20) + Data([10])
      + event("item_completed", 2)
    try bytes.write(to: file)
    let status = reader.read(file, session: id)
    XCTAssertEqual(reader.bytesRead, 2 << 20)
    XCTAssertEqual(status.phase, .running)
    XCTAssertTrue(status.inferred)
    XCTAssertNil(status.startedAt)
  }

  func testReadOnlyDiscoveryAndKilled() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let workspace = home.appendingPathComponent("sample", isDirectory: true)
    try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
    let file = DesktopSessionCatalog.database(.gravity, home: home, codexHome: home)
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
    let id = UUID()
    let sql = """
      PRAGMA journal_mode=WAL;
      CREATE TABLE conversation_summaries(conversation_id TEXT,source TEXT,status TEXT,last_modified_time TEXT,killed INTEGER,nesting_depth INTEGER,workspace_uris TEXT);
      INSERT INTO conversation_summaries VALUES ('\(id.uuidString.lowercased())','','CASCADE_RUN_STATUS_RUNNING',datetime('now'),1,0,'["\(workspace.absoluteString)"]');
      INSERT INTO conversation_summaries VALUES ('\(UUID().uuidString)','','CASCADE_RUN_STATUS_IDLE',datetime('now'),0,1,NULL);
      """
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    let multiple =
      "UPDATE conversation_summaries SET workspace_uris='[\"\(workspace.absoluteString)\",\"file:///tmp/other\"]'"
    XCTAssertEqual(sqlite3_exec(db, multiple, nil, nil, nil), SQLITE_OK)
    let ambiguous = DesktopSessionCatalog.read(.gravity, home: home, codexHome: home, recent: true)
    XCTAssertEqual(ambiguous.count, 1)
    XCTAssertNil(ambiguous.first?.workspace)
    let restore =
      "UPDATE conversation_summaries SET workspace_uris='[\"\(workspace.absoluteString)\"]'"
    XCTAssertEqual(sqlite3_exec(db, restore, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
    let sidecars = try fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
      .sorted()
    let list = DesktopSessionCatalog.read(.gravity, home: home, codexHome: home, recent: true)
    XCTAssertEqual(list.map(\.session), [id])
    XCTAssertEqual(list.first?.location, "sample")
    XCTAssertEqual(list.first?.workspace?.path, workspace.resolvingSymlinksInPath().path)
    XCTAssertEqual(list.first?.status?.phase, .cancelled)
    XCTAssertEqual(
      AgentSnapshot.read(
        .init(source: .gravity, session: id, project: nil, root: home, metadata: file)
      ).phase, .cancelled)
    XCTAssertEqual(
      try fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted(), sidecars)
  }
}

extension AgentStatusTests {
  func testBufferedRequestsAcrossReads() throws {
    let id = UUID()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      id.uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: file) }
    var reader = CodexActivityReader()
    let call = #","call_id":"a""#
    try (event("task_started", 0) + event("server_request_resolved", 3, fields: call)).write(
      to: file)
    XCTAssertEqual(reader.read(file, session: id).phase, .running)
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: event("exec_approval_request", 2, fields: call))
    XCTAssertEqual(reader.read(file, session: id).phase, .running)
  }
}

extension AgentStatusTests {
  func testOnlyLocalSpecificDirectoriesAreEligible() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let local = home.appendingPathComponent("项目 甲", isDirectory: true)
    try fm.createDirectory(at: local, withIntermediateDirectories: true)
    let alias = home.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: local)
    let file = home.appendingPathComponent("example")
    try Data([1]).write(to: file)
    XCTAssertEqual(
      DesktopSessionCatalog.localDirectory(alias, home: home)?.path,
      local.resolvingSymlinksInPath().path)
    for url in [
      URL(fileURLWithPath: "/"), home, file, home.appendingPathComponent("missing"),
      URL(string: "file://elsewhere/tmp/test")!, URL(string: "https://example.com/project")!,
    ] {
      XCTAssertNil(DesktopSessionCatalog.localDirectory(url, home: home))
    }
  }
}

extension AgentStatusTests {
  func testStatusProjectsUseOnlyTheFirstDirectoryInsideTheConfiguredParent() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let parent = base.appendingPathComponent("projects", isDirectory: true)
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let index = try XCTUnwrap(DesktopSessionCatalog.ProjectsRoot(parent))
    for name in ["dirdesk", "mac 搜索", "下载器", "dirdesk 外观发布", "新建 + 100%"] {
      let project = parent.appendingPathComponent(name, isDirectory: true)
      let nested = project.appendingPathComponent("src/projects/client", isDirectory: true)
      try fm.createDirectory(at: nested, withIntermediateDirectories: true)
      for url in [project, nested] {
        let local = try XCTUnwrap(DesktopSessionCatalog.localDirectory(url, home: base))
        XCTAssertEqual(index.projectDirectory(for: local)?.path, project.resolvingSymlinksInPath().path)
      }
    }
    let sibling = base.appendingPathComponent("projects-old/dirdesk", isDirectory: true)
    try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
    let link = parent.appendingPathComponent("shortcut")
    try fm.createSymbolicLink(at: link, withDestinationURL: sibling)
    for url in [parent, sibling, link, parent.appendingPathComponent(".hidden/tools", isDirectory: true)] {
      XCTAssertNil(index.projectDirectory(for: url.resolvingSymlinksInPath()))
    }
    XCTAssertNil(DesktopSessionCatalog.ProjectsRoot(URL(fileURLWithPath: "/")))
  }
}

extension AgentStatusTests {
  func testCodexTitleNeverSubstitutesTheInitialPromptForAName() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let logs = home.appendingPathComponent("sessions")
    try fm.createDirectory(at: logs, withIntermediateDirectories: true)
    let url = DesktopSessionCatalog.database(.codex, home: home, codexHome: home)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let id = UUID()
    let log = logs.appendingPathComponent(id.uuidString + ".jsonl")
    try Data().write(to: log)
    func execute(_ body: String) {
      XCTAssertEqual(sqlite3_exec(db, body, nil, nil, nil), SQLITE_OK)
    }
    func read() throws -> DesktopSessionCatalog.Entry {
      try XCTUnwrap(DesktopSessionCatalog.read(.codex, home: home, codexHome: home, recent: true).first)
    }
    execute("""
      CREATE TABLE threads(id TEXT PRIMARY KEY,updated_at INTEGER,rollout_path TEXT,cwd TEXT,
      originator TEXT,archived INTEGER,attached_thread_parent_id TEXT,title TEXT);
      INSERT INTO threads VALUES ('\(id.uuidString.lowercased())',strftime('%s','now'),
      '\(log.path.replacingOccurrences(of: "'", with: "''"))',NULL,'Codex Desktop',0,NULL,'private first message');
      """)
    XCTAssertNil(try read().sessionName)
    execute("ALTER TABLE threads ADD COLUMN name TEXT")
    execute("UPDATE threads SET name='   '")
    XCTAssertNil(try read().sessionName)
    execute("UPDATE threads SET name='  整理' || char(10) || ' 资料  '")
    XCTAssertEqual(try read().sessionName, "整理 资料")
    execute("UPDATE threads SET updated_at=1, name='已改名'")
    XCTAssertTrue(DesktopSessionCatalog.read(.codex, home: home, codexHome: home, recent: true).isEmpty)
    XCTAssertEqual(DesktopSessionCatalog.names(for: [id], source: .codex, database: url)[id], "已改名")
  }
}
