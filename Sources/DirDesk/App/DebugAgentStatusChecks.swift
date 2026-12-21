#if DEBUG || WUMI_ACCEPTANCE
  import AppKit
  import DirDeskCore
  import SQLite3
  import SwiftUI

  extension DebugProjectChecks {
    static func checkAgentStatus(_ root: URL, check: (String, Bool) -> Void) async throws {
      let fm = FileManager.default
      let home = root.appendingPathComponent("agents")
      let projects = home.appendingPathComponent("projects", isDirectory: true)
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
        CREATE TABLE threads(id TEXT,updated_at INTEGER,rollout_path TEXT,cwd TEXT,originator TEXT,archived INTEGER,attached_thread_parent_id TEXT,name TEXT);
        """)
      let project = UUID()
      var bindings = [AgentBinding]()
      let names = ["编译与打包", "校对文档", "核对文件清单", "准备交付包", "归档旧版本", "归档旧版本", "  "]
      for (index, (name, events)) in rows.enumerated() {
        let id = UUID()
        let log = logs.appendingPathComponent(id.uuidString + ".jsonl")
        try events.write(to: log, atomically: true, encoding: .utf8)
        let dir = projects.appendingPathComponent(index == 0 ? "整理素材/build" : name + "/src", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        bindings.append(
          .init(source: .codex, session: id, project: project, root: dir, metadata: log))
        try sql(
          .codex,
          """
          INSERT INTO threads VALUES ('\(id.uuidString)',strftime('%s','now'),'\(log.path.replacingOccurrences(of: "'", with: "''"))','\(dir.path.replacingOccurrences(of: "'", with: "''"))','Codex Desktop',0,NULL,'\(names[index])')
          """)
      }
      let gravityRoot = projects.appendingPathComponent("外部/整理素材", isDirectory: true)
      try fm.createDirectory(at: gravityRoot, withIntermediateDirectories: true)
      let gravityID = UUID()
      try sql(
        .gravity,
        """
        CREATE TABLE conversation_summaries(conversation_id TEXT,source TEXT,status TEXT,last_modified_time TEXT,killed INTEGER,nesting_depth INTEGER,workspace_uris TEXT,title TEXT);
        INSERT INTO conversation_summaries VALUES ('\(gravityID.uuidString)','','CASCADE_RUN_STATUS_IDLE',datetime('now'),0,0,'["\(gravityRoot.absoluteString)"]','渲染封面');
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
      check("add automatic parent from project controls",
        agent.projectLinks.set(.parent, directory: projects))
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
      check("project cards distinguish nested directories independently of workspace names",
        initial.byID[taskID]?.title == "整理素材" && initial.byID[otherID]?.title == "外部"
          && initial.byID[taskID]?.projectDirectory?.path == task.root.deletingLastPathComponent().path
          && initial.byID[taskID]?.binding?.root == task.root)
      check(
        "legacy assignment wins and empty automatic sessions create no ledger entries",
        initial.projects[project]?.sessions.first?.binding?.id == bindings[3].id
          && agent.ledger.bindings.count == 1 && agent.ledger.automatic == nil)
      let child = projects.appendingPathComponent("整理素材/src")
      let links = agent.projectLinks
      check("single project can override a parent inside a project",
        links.set(.folder, directory: child) && links.set(.folder, directory: child)
          && links.rules.folders.count == 1)
      try await wait { agent.work.presentation.byID[taskID]?.title == "src" }
      let override = projects.appendingPathComponent("文档校对")
      check("manual pin accepted", links.set(.session(taskID), directory: override))
      try await wait { agent.work.presentation.byID[taskID]?.title == "文档校对" }
      let reopened = ActivityCenter(file: home.appendingPathComponent("activity.json"), sources: sources)
      check("session pin persists without moving workspace, changing task root or affecting another provider",
        reopened.projectLinks.rules == links.rules
          && agent.work.presentation.byID[taskID]?.binding == automatic
          && agent.work.presentation.byID[otherID]?.title == "外部")
      links.set(.session(taskID), directory: nil)
      try await wait { agent.work.presentation.byID[taskID]?.title == "src" }
      links.set(.folder, directory: nil, replacing: links.rules.folders.first)
      try await wait { agent.work.presentation.byID[taskID]?.title == "整理素材" }
      check("automatic fallback restores without repeating activity", agent.work.banner == nil)
      var ambiguous = folders
      ambiguous[duplicate] = [task.root]
      agent.updateProjects(ambiguous)
      try await wait { agent.work.presentation.byID[taskID]?.binding?.project == nil }
      check(
        "ambiguous project keeps directory and never guesses by name",
        agent.work.presentation.byID[taskID]?.binding?.id == automatic.id)
      agent.updateProjects(folders)
      try await wait { agent.work.projects[codexProject]?.sessions.first?.id == taskID }
      let firstID = AgentSessionViewModel.ID(source: .codex, session: bindings[0].session)
      let parallel = initial.sessions.filter { $0.title == "整理素材" && $0.state == .running }
      check("parallel Codex names stay distinct inside one project",
        Set(parallel.map(\.sessionLabel)) == ["编译与打包", "核对文件清单"]
          && initial.byID[otherID]?.sessionName == "渲染封面")
      let same = initial.sessions.filter { $0.sessionName == "归档旧版本" }
      check("duplicate names and missing titles use stable identifiers",
        same.count == 2 && Set(same.map(\.sessionLabel)).count == 2
          && initial.sessions.contains { $0.sessionName == nil && $0.discriminator != nil })
      try sql(.codex, "UPDATE threads SET name='检查编译日志' WHERE id='\(bindings[0].session.uuidString)'")
      try sql(.gravity, "UPDATE conversation_summaries SET title='绘制封面'")
      try await wait { agent.work.presentation.byID[firstID]?.sessionName == "检查编译日志"
        && agent.work.presentation.byID[otherID]?.sessionName == "绘制封面" }
      check("desktop renames update only the intended titles without alerts",
        agent.work.presentation.byID[taskID]?.sessionName == "核对文件清单" && agent.work.banner == nil)
      let log = try FileHandle(forWritingTo: bindings[0].metadata)
      try log.seekToEnd()
      let failure = event("task_failed", 1, #","error":{"message":"构建失败 · exit code 1"}"#)
      try log.write(contentsOf: Data(failure.utf8))
      try log.close()
      try await wait { agent.work.banner?.kind == .failed }
      check("transition names the project and exact session", agent.work.banner?.title == "整理素材 · 检查编译日志")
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
      let single = ActivityPanelLayout.plan(heights: [96, 241, 264], limit: CGSize(width: 1400, height: 800))
      let wide = ActivityPanelLayout.plan(heights: [96, 450, 362], limit: CGSize(width: 1400, height: 800))
      check("status panel grows vertically beyond the former cutoff",
        single.size == CGSize(width: 396, height: 673))
      check("overflow puts whole providers side by side, without a page or scroll view",
        wide.size.width == 779 && wide.size.height <= 800 && wide.positions[2].x > 0)
      let short = CGSize(width: 760, height: 488)
      let huge = ActivityPanelLayout.plan(heights: [293, 832, 230], limit: short)
      check("extreme display fits all blocks", huge.size.height * huge.scale(in: short) <= short.height + 0.01
        && huge.size.width * huge.scale(in: short) <= short.width + 0.01)
      func render(_ dark: Bool, limit: CGSize = CGSize(width: 1400, height: 1050), name: String = "activity") async throws {
        let (view, fitted) = ActivityPanelLayout.host(
          ActivityView(maximumSize: limit, center: agent, usage: usage)
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color(white: 0.13) : Color(white: 0.94)))
        let panel = NSPanel(
          contentRect: NSRect(x: 0, y: 0, width: 396, height: 1),
          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        guard fitted.width > 0, fitted.height > 0 else { throw Failure("empty fitted size \(fitted)") }
        panel.contentView = view
        panel.setContentSize(fitted)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let rect = view.bounds
        guard let bmp = view.bitmapImageRepForCachingDisplay(in: rect) else {
          throw Failure("no bitmap at \(rect), fitted \(fitted)")
        }
        view.cacheDisplay(in: rect, to: bmp)
        let png = bmp.representation(using: .png, properties: [:])
        try png?.write(
          to: root.appendingPathComponent(name + (dark ? "-dark.png" : "-light.png")))
        check("native \(name) panel \(Int(rect.width)) x \(Int(rect.height))",
          png != nil && rect.width >= 396 && rect.height > 250 && rect.height <= limit.height
            && (name == "wide" ? rect.width == 779 : rect.width == 396))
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
      let secondGravity = UUID()
      try sql(.gravity, """
        UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING',title='配色调整';
        INSERT INTO conversation_summaries VALUES ('\(secondGravity.uuidString)','','CASCADE_RUN_STATUS_RUNNING',datetime('now'),0,0,'["\(gravityRoot.absoluteString)"]','封面校对');
        """)
      try await wait { agent.work.presentation.providers[.gravity]?.active.count == 2 }
      let parallelGravity = agent.work.presentation.providers[.gravity]?.active ?? []
      check("two Antigravity tasks under one project show their own names",
        Set(parallelGravity.map(\.title)) == ["外部"]
          && Set(parallelGravity.map(\.sessionLabel)) == ["配色调整", "封面校对"])
      try await render(true, limit: CGSize(width: 1300, height: 545), name: "wide")
      try sql(.gravity, "UPDATE conversation_summaries SET title='封面校对'")
      try await wait { agent.work.presentation.providers[.gravity]?.active.allSatisfy { $0.discriminator != nil } == true }
      check("same-name Antigravity cards remain distinguishable",
        Set((agent.work.presentation.providers[.gravity]?.active ?? []).map(\.sessionLabel)).count == 2)
      try sql(.gravity, "UPDATE conversation_summaries SET title=NULL WHERE conversation_id='\(secondGravity.uuidString)'")
      let noName = AgentSessionViewModel.ID(source: .gravity, session: secondGravity)
      try await wait { agent.work.presentation.byID[noName]?.sessionName == nil && agent.work.presentation.byID[noName]?.discriminator != nil }
      check("unnamed Antigravity fallback only applies to the unnamed thread",
        agent.work.presentation.byID[otherID]?.sessionLabel == "封面校对")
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
      check("opt-out does not reattach project directory", agent.work.presentation.byID[taskID]?.projectDirectory == nil)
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
