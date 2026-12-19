#if DEBUG || WUMI_ACCEPTANCE
  import AppKit
  import DirDeskCore
  import SQLite3
  import SwiftUI

  extension DebugProjectChecks {
    static func checkAgentStatus(_ root: URL, check: (String, Bool) -> Void) async throws {
      let fm = FileManager.default
      let home = root.appendingPathComponent("agents")
      let sources = AgentSources(home: home, codex: home.appendingPathComponent("codex"))
      let logs = sources.codex.appendingPathComponent("sessions")
      try fm.createDirectory(at: logs, withIntermediateDirectories: true)
      let now = Date()
      let iso = ISO8601DateFormatter()
      iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      func event(_ type: String, _ age: Double, _ fields: String = "") -> String {
        let time = iso.string(from: now.addingTimeInterval(-age))
        return
          "{\"timestamp\":\"\(time)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"\(type)\",\"turn_id\":\"turn\"\(fields)}}\n"
      }
      func sql(_ source: AgentBinding.Source, _ sql: String) throws {
        let file = sources.database(source)
        try fm.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK,
          sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
        else { throw Failure("agent fixture database") }
      }
      let start = event("task_started", 135)
      let rows = [
        ("编译检查", start), ("文档校对", start + event("exec_approval_request", 22, #","call_id":"a""#)),
        ("整理素材", start), ("打包测试", start + event("task_complete", 8)),
        ("旧版导出", event("task_started", 380)), ("图片转换", start + event("turn_aborted", 90)),
        ("单元测试", event("task_complete", 800)),
      ]
      try sql(
        .codex,
        """
        CREATE TABLE threads(id TEXT,updated_at INTEGER,rollout_path TEXT,cwd TEXT,originator TEXT,archived INTEGER,attached_thread_parent_id TEXT);
        """)
      let project = UUID()
      var bindings = [AgentBinding]()
      for (name, events) in rows {
        let id = UUID()
        let log = logs.appendingPathComponent(id.uuidString + ".jsonl")
        try events.write(to: log, atomically: true, encoding: .utf8)
        let dir = home.appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        bindings.append(
          .init(source: .codex, session: id, project: project, root: dir, metadata: log))
        try sql(
          .codex,
          """
          INSERT INTO threads VALUES ('\(id.uuidString)',strftime('%s','now'),'\(log.path.replacingOccurrences(of: "'", with: "''"))','\(dir.path.replacingOccurrences(of: "'", with: "''"))','Codex Desktop',0,NULL)
          """)
      }
      let gravityRoot = home.appendingPathComponent("外部/整理素材", isDirectory: true)
      try fm.createDirectory(at: gravityRoot, withIntermediateDirectories: true)
      let gravityID = UUID()
      try sql(
        .gravity,
        """
        CREATE TABLE conversation_summaries(conversation_id TEXT,source TEXT,status TEXT,last_modified_time TEXT,killed INTEGER,nesting_depth INTEGER,workspace_uris TEXT);
        INSERT INTO conversation_summaries VALUES ('\(gravityID.uuidString)','','CASCADE_RUN_STATUS_IDLE',datetime('now'),0,0,'["\(gravityRoot.absoluteString)"]');
        """)
      let file = bindings[3].root.appendingPathComponent("构建报告.txt")
      try Data("sample".utf8).write(to: file)
      let delivery = try Delivery.manual(bindings[3], path: file.lastPathComponent)
      let agent = ActivityCenter(
        file: home.appendingPathComponent("activity.json"), sources: sources)
      agent.persist {
        $0.bindings = [bindings[3]]
        $0.manual = [delivery]
      }
      let codexProject = UUID()
      let gravityProject = UUID()
      let duplicate = UUID()
      let task = bindings[2]
      let taskID = AgentSessionViewModel.ID(source: .codex, session: task.session)
      let otherID = AgentSessionViewModel.ID(source: .gravity, session: gravityID)
      let folders: AgentProjectIndex.Folders = [
        codexProject: [task.root, bindings[3].root],
        gravityProject: [gravityRoot.deletingLastPathComponent()],
      ]
      agent.updateProjects(folders)
      agent.enabled = true
      agent.restart()
      defer {
        agent.enabled = false
        agent.restart()
      }
      func wait(_ test: () -> Bool) async throws {
        for _ in 0..<150 {
          if test() { return }
          try await Task.sleep(for: .milliseconds(30))
        }
        throw Failure("agent transition timeout \(agent.work.presentation.sessions.map(\.state))")
      }
      try await wait { agent.work.presentation.sessions.count == 8 }
      check(
        "discovery deduplicates bound session without replaying startup alerts",
        agent.work.banner == nil && agent.work.presentation.summary.runningCount == 2)
      let initial = agent.work.presentation
      guard let automatic = initial.byID[taskID]?.binding else {
        throw Failure("no automatic task")
      }
      check(
        "both desktop providers match full paths and nearest unique project",
        automatic.root.path == task.root.path && automatic.project == codexProject
          && initial.byID[otherID]?.binding?.project == gravityProject
          && initial.byID[otherID]?.binding?.root.path == gravityRoot.resolvingSymlinksInPath().path
      )
      check(
        "legacy assignment wins and empty automatic sessions create no ledger entries",
        initial.projects[project]?.sessions.first?.binding?.id == bindings[3].id
          && agent.ledger.bindings.count == 1 && agent.ledger.automatic == nil)
      var ambiguous = folders
      ambiguous[duplicate] = [task.root]
      agent.updateProjects(ambiguous)
      try await wait { agent.work.presentation.byID[taskID]?.binding?.project == nil }
      check(
        "ambiguous project keeps directory and never guesses by name",
        agent.work.presentation.byID[taskID]?.binding?.id == automatic.id)
      agent.updateProjects(folders)
      try await wait { agent.work.projects[codexProject]?.sessions.first?.id == taskID }
      let log = try FileHandle(forWritingTo: bindings[0].metadata)
      try log.seekToEnd()
      let failure = event("task_failed", 1, #","error":{"message":"构建失败 · exit code 1"}"#)
      try log.write(contentsOf: Data(failure.utf8))
      try log.close()
      try await wait { agent.work.banner?.kind == .failed }
      let model = agent.work.presentation
      check(
        "all eight states, priority and folded history",
        model.sessions.map(\.state) == Array(AgentWorkState.allCases.dropLast())
          && model.providers[.codex]?.history.count == 2 && model.summary.attentionCount == 3)
      var summary = model.summary
      let failureBadge = summary.badge(burst: true, compact: false)
      summary.failedCount = 0
      let waitingBadge = summary.badge(burst: true, compact: false)
      summary.waitingCount = 0
      check(
        "menu prioritizes failures and requests, then falls back to pending review",
        failureBadge == .failed && waitingBadge == .waiting
          && summary.badge(burst: true, compact: false) == .justCompleted
          && summary.badge(burst: false, compact: false) == .pendingReview
          && summary.badge(burst: false, compact: true) == .none)
      check(
        "project, inspector and panel share the pending delivery",
        model.projects[project]?.pending == true
          && model.files[file.standardizedFileURL]?.first?.0.state == .completed)
      let visuals: [MenuBarActivityVisual.BadgeKind] = [
        .failed, .waiting, .none, .justCompleted, .pendingReview,
      ]
      let icons = visuals.map { badge in
        AgentBarRenderer.unifiedMenuIcon(
          visual: .init(
            tightestRemaining: 65, working: badge == .none, badge: badge, phase: 9,
            completionBurstProgress: badge == .justCompleted ? 0.5 : nil))
      }
      let frames = Set(icons.compactMap { $0.tiffRepresentation })
      check(
        "five distinct 21pt menu states",
        frames.count == 5 && icons.allSatisfy { $0.size == NSSize(width: 21, height: 21) })
      let orbitFits = (0..<24).allSatisfy { phase in
        let icon = AgentBarRenderer.unifiedMenuIcon(visual: .init(
          tightestRemaining: 100, working: true, badge: .none, phase: phase,
          completionBurstProgress: nil))
        guard let data = icon.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) else { return false }
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
        var greenPixels = 0
        for y in 0..<height {
          for x in 0..<width {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
              color.alphaComponent > 0.5, color.greenComponent > color.redComponent + 0.25 else { continue }
            if x == 0 || x == width - 1 || y == 0 || y == height - 1 { return false }
            greenPixels += 1
          }
        }
        return greenPixels > 0
      }
      check("all 24 orbit positions retain a visible unclipped green bead", orbitFits)
      let strip = NSImage(size: NSSize(width: 120, height: 24), flipped: false) { rect in
        NSColor.windowBackgroundColor.setFill()
        rect.fill()
        for (index, icon) in icons.enumerated() {
          icon.draw(
            at: NSPoint(x: CGFloat(index * 24) + (24 - icon.size.width) / 2,
                        y: (24 - icon.size.height) / 2),
            from: .zero, operation: .sourceOver, fraction: 1)
        }
        return true
      }
      if let data = strip.tiffRepresentation, let image = NSBitmapImageRep(data: data) {
        try image.representation(using: .png, properties: [:])?.write(
          to: root.appendingPathComponent("menu-states.png"))
      }
      let usage = UsageDashboard()
      usage.reports = [
        UsageReport(.codex, scope: "fixture"), UsageReport(.gravity, scope: "fixture"),
      ]
      func render(_ dark: Bool) async throws {
        let view = NSHostingView(
          rootView: ActivityView(center: agent, usage: usage)
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color(white: 0.13) : Color(white: 0.94)))
        let panel = NSPanel(
          contentRect: NSRect(x: 0, y: 0, width: 396, height: 596),
          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let rect = view.bounds
        guard let bmp = view.bitmapImageRepForCachingDisplay(in: rect) else {
          throw Failure("no bitmap")
        }
        view.cacheDisplay(in: rect, to: bmp)
        let png = bmp.representation(using: .png, properties: [:])
        try png?.write(
          to: root.appendingPathComponent(dark ? "activity-dark.png" : "activity-light.png"))
        check(
          "native activity panel 396x596 \(dark ? "dark" : "light")",
          png != nil && rect.size == NSSize(width: 396, height: 596))
      }
      try await render(false)
      guard let failed = model.sessions.first,
        let done = model.sessions.first(where: { $0.state == .completed })
      else { throw Failure("missing agent card") }
      agent.acknowledge(failed)
      agent.acknowledge(done)
      check(
        "ignore and read do not accept files",
        agent.work.presentation.summary.attentionCount == 2
          && agent.work.presentation.summary.justCompletedCount == 0 && agent.work.banner == nil
          && agent.review(delivery) == "待验收"
          && agent.work.presentation.byID[done.id]?.staysExpanded == true)
      try await render(true)
      try sql(
        .gravity,
        "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING', last_modified_time=datetime('now')"
      )
      try await wait { agent.work.presentation.providers[.gravity]?.dominant == .running }
      try sql(
        .gravity,
        "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE', last_modified_time=datetime('now')"
      )
      try await wait { agent.work.banner?.kind == .completed }
      check(
        "inferred completion from live database transition",
        agent.work.presentation.providers[.gravity]?.active.first?.confidence == .inferred)
      let toast = agent.work.banner?.id
      agent.refresh(verifyDeliveries: false)
      try await Task.sleep(for: .milliseconds(250))
      check(
        "refresh does not replay or undo acknowledgements",
        agent.work.banner?.id == toast && agent.work.presentation.summary.failedCount == 0
          && agent.work.presentation.summary.justCompletedCount == 1)
      var reader = AgentActivityReader()
      reader.refresh(
        sources: sources, bindings: [bindings[3]], manual: [delivery],
        changes: [.catalog(.codex), .catalog(.gravity)])
      let first = reader.bytesRead
      let ongoing = bindings[2]
      let key = ActivityWatch.Change.session(.init(source: .codex, session: ongoing.session))
      let handle = try FileHandle(forWritingTo: ongoing.metadata)
      try handle.seekToEnd()
      let progress = Data(event("item_completed", 1).utf8)
      try handle.write(contentsOf: progress)
      try handle.close()
      reader.refresh(sources: sources, bindings: [bindings[3]], manual: [delivery], changes: [key])
      check(
        "append reads \(reader.bytesRead) bytes only, cold \(first), no delivery rehash",
        reader.bytesRead == progress.count && reader.deliveryReads == 0)
      reader.refresh(
        sources: sources, bindings: [bindings[3]], manual: [delivery], changes: [.catalog(.codex)])
      check(
        "unchanged catalog reads zero log bytes and verifies zero files",
        reader.bytesRead == 0 && reader.deliveryReads == 0)
      var timeline = AgentWorkTimeline()
      _ = timeline.project(reader.readings, reviews: [:], lastConfirmed: [:], now: now)
      let expired = timeline.project(
        reader.readings, reviews: [:], lastConfirmed: [:], now: now.addingTimeInterval(310))
      check(
        "deadline demotes completed and running without a new file event",
        !expired.contains { $0.state == .running || $0.state == .completed }
          && timeline.arrivals.isEmpty)
      let outputs = task.root.appendingPathComponent("outputs")
      try fm.createDirectory(at: outputs, withIntermediateDirectories: true)
      let report = outputs.appendingPathComponent("report.txt")
      try Data("new".utf8).write(to: report)
      func publish(_ id: UUID) throws {
        let manifest = """
          {"schema":1,"sessionID":"\(id.uuidString)","turnID":"turn","artifacts":[{"path":"outputs/report.txt","revision":"1"}]}
          """
        try manifest.write(
          to: outputs.appendingPathComponent("delivery.json"), atomically: true, encoding: .utf8)
      }
      try publish(UUID())
      try await Task.sleep(for: .milliseconds(1100))
      check(
        "mismatched session cannot claim automatic delivery",
        agent.work.presentation.byID[taskID]?.deliveries.isEmpty == true)
      try publish(task.session)
      try await wait { agent.work.presentation.byID[taskID]?.deliveries.count == 1 }
      guard let newFile = agent.work.presentation.byID[taskID]?.deliveries.first else {
        throw Failure("no new delivery")
      }
      check(
        "delayed manifest links without a picker or refresh",
        newFile.binding == automatic.id
          && agent.ledger.automatic?.count == 1
          && agent.work.projects[codexProject]?.pending == true)
      agent.perform("已验收", newFile, automatic)
      try await wait { agent.review(newFile) == "已验收" }
      agent.setAssociation(taskID, enabled: false)
      try await wait { agent.work.presentation.byID[taskID]?.binding == nil }
      check(
        "opting out preserves status and review",
        agent.work.presentation.byID[taskID]?.state == .running && agent.review(newFile) == "已验收")
      agent.setAssociation(taskID, enabled: true)
      try await wait { agent.work.presentation.byID[taskID]?.deliveries.first == newFile }
      agent.enabled = false
      agent.restart()
      let restored = ActivityCenter(
        file: home.appendingPathComponent("activity.json"), sources: sources)
      restored.updateProjects(folders)
      restored.enabled = true
      restored.restart()
      try await wait { restored.work.presentation.byID[taskID]?.deliveries.first == newFile }
      check(
        "restart preserves automatic delivery identity and prior acceptance",
        restored.review(newFile) == "已验收"
          && restored.work.presentation.byID[taskID]?.pendingReviewCount == 0)
      let legacyID = AgentSessionViewModel.ID(source: .codex, session: bindings[3].session)
      restored.setAssociation(legacyID, enabled: false)
      try await wait { restored.work.presentation.byID[legacyID]?.binding == nil }
      restored.setAssociation(legacyID, enabled: true)
      try await wait { restored.work.presentation.byID[legacyID]?.binding?.id == bindings[3].id }
      check(
        "resume preserves legacy project and file identity",
        restored.work.presentation.byID[legacyID]?.binding?.project == project
          && restored.work.presentation.byID[legacyID]?.deliveries.first == delivery)
      restored.enabled = false
      restored.restart()
      check(
        "disable clears live and project surfaces",
        agent.work.presentation.sessions.isEmpty
          && agent.work.projects.isEmpty && agent.work.banner == nil)
    }
  }
#endif
