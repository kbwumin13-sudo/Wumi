#if DEBUG || WUMI_ACCEPTANCE
  import AppKit
  import Combine
  import DirDeskCore

  /// Opt-in native-window regression, isolated from the user's workspace library.
  @MainActor
  enum DebugProjectChecks {
    static func run(_ output: URL) async {
      let fm = FileManager.default
      let scope = ApplicationSupport.directory.resolvingSymlinksInPath()
      guard ProjectTrial.enabled, UserDefaults.standard.bool(forKey: "DirDeskSnapshotHidden"),
        !ActivityCenter.shared.enabled,
        scope.path == output.resolvingSymlinksInPath().appendingPathComponent("scratch").path,
        let controller = appDelegate.activeController
      else { return }
      var lines = [String]()
      func check(_ label: String, _ pass: Bool) { lines.append((pass ? "PASS " : "FAIL ") + label) }
      func wait(_ test: () -> Bool) async -> Bool {
        for _ in 0..<200 {
          if test() { return true }
          try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
      }
      let library = ProjectLibrary.shared
      let workspaces = NamedWorkspaceLibrary.shared
      let model = controller.model
      do {
        let root = output.appendingPathComponent("fixture", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func checkPaneDerivation() async throws {
          let dir = root.appendingPathComponent("pane-check", isDirectory: true)
          try fm.createDirectory(at: dir, withIntermediateDirectories: true)
          let file = dir.appendingPathComponent("A.txt")
          let other = dir.appendingPathComponent("B.md")
          try Data([1]).write(to: file)
          try Data([2, 3]).write(to: other)
          let pane = PaneRuntime(directory: dir, configuration: ViewConfiguration())
          pane.load()
          await pane.waitForRows()
          pane.select(urls: [file])
          await pane.waitForRows()
          check("first selection and repeat read agree",
                pane.selectedItems.first?.url.path == file.path && pane.selectedItems.first?.size == 1)
          var publications = 0
          let token = pane.$rows.dropFirst().sink { _ in publications += 1 }
          defer { token.cancel() }
          for width in 200..<300 { pane.viewConfiguration.listColumnWidths["name"] = Double(width) }
          check("100 column resizes preserve selection without republishing rows",
                publications == 0 && pane.selectedItems.first?.url.path == file.path)
          pane.setSort(.size)
          await pane.waitForRows()
          check("sort key and direction publish together",
                publications == 1 && pane.displayItems.first?.url.path == other.path)
          pane.viewConfiguration.groupingMode = .fileExtension
          await pane.waitForRows()
          check("group headers excluded from visible count",
                pane.visibleItemCount == 2 && pane.rows.count == 4)
          try Data([1, 2, 3]).write(to: file)
          pane.reload()
          await pane.waitForRows()
          check("reload invalidates cached selection metadata", pane.selectedItems.first?.size == 3)
          pane.select(urls: [other])
          await pane.waitForRows()
          check("new selection replaces previous metadata", pane.selectedItems.first?.url.path == other.path)
          pane.selectedIDs = []
          check("clearing selection clears inspector input", pane.selectedItems.isEmpty)
        }
        try await checkPaneDerivation()
        func checkRowStorage() async throws {
          let dir = root.appendingPathComponent("row-storage", isDirectory: true)
          let sub = dir.appendingPathComponent("folder", isDirectory: true)
          try fm.createDirectory(at: sub, withIntermediateDirectories: true)
          let child = sub.appendingPathComponent("one.txt")
          try Data([1]).write(to: child)
          let pane = PaneRuntime(directory: dir, configuration: ViewConfiguration())
          pane.load()
          await pane.waitForRows()
          guard let folder = pane.displayItems.first, case .flat = pane.rows else {
            throw Failure("plain list does not share sorted items")
          }
          let prior = pane.rows
          pane.toggleExpansion(folder)
          await pane.waitForRows()
          guard case .outline = pane.rows, pane.rows.count == 2,
            case let .item(leaf, depth) = pane.rows[1] else { throw Failure("missing expanded row") }
          check("expansion preserves prior row snapshot and depth",
                prior.count == 1 && prior[0].item?.id == folder.id && depth == 1 && leaf.name == "one.txt")
          pane.select(urls: [child])
          await pane.waitForRows()
          check("expanded child selectable", pane.selectedItems.first?.id == leaf.id)
          pane.collapseAll()
          await pane.waitForRows()
          check("collapsed subtree drops cached items and hidden selection",
                pane.cachedChildCount == 0 && pane.rows.count == 1 && pane.selectedItems.isEmpty)
          try fm.moveItem(at: child, to: sub.appendingPathComponent("two.txt"))
          pane.toggleExpansion(folder)
          await pane.waitForRows()
          check("reopening collapsed directory reads current contents",
                pane.cachedChildCount == 1 && pane.rows.last?.item?.name == "two.txt")
          pane.toggleExpansion(folder)
          await pane.waitForRows()
          check("single collapse also releases child snapshot", pane.cachedChildCount == 0)
          let cell = FileNameCellView(frame: NSRect(x: 0, y: 0, width: 280, height: 30))
          let icon = NSImage(size: NSSize(width: 16, height: 16))
          func show(_ item: FileItem, _ expanded: Bool, _ color: [NSColor]) {
            cell.configure(item: item, depth: 0, expanded: expanded, iconSize: 16, image: icon,
                           isGitRepository: false, tagColors: color, truncation: .byTruncatingMiddle)
            cell.layoutSubtreeIfNeeded()
          }
          show(leaf, false, [])
          let iconFrame = cell.iconView.frame
          let labelFrame = cell.nameField.frame
          check("plain cell omits inactive views", !cell.subviews.contains { $0 is NSButton || $0 is CloudStatusBadgeView })
          cell.updateCloudStatus(.downloading, name: leaf.name)
          cell.layoutSubtreeIfNeeded()
          let cloud = cell.subviews.compactMap { $0 as? CloudStatusBadgeView }.first
          check("late cloud indicator preserves name position",
                cloud?.isHidden == false && cell.iconView.frame == iconFrame && cell.nameField.frame.minX == labelFrame.minX)
          show(folder, true, [.systemBlue])
          let button = cell.subviews.compactMap { $0 as? NSButton }.first
          check("reused folder cell has disclosure and tag",
                button?.isHidden == false && cell.isDisclosureExpanded && cloud?.isHidden == true
                && cell.subviews.compactMap { $0 as? TagDotsView }.first?.colors.count == 1)
          show(leaf, false, [])
          check("reused plain cell restores original geometry and clears badges",
                cell.iconView.frame == iconFrame && cell.nameField.frame == labelFrame &&
                button?.isHidden == true && cloud?.isHidden == true && !cell.isDisclosureExpanded)
        }
        try await checkRowStorage()
        func checkPersistence() throws {
          let record = root.appendingPathComponent("isolated.json")
          for (kind, bytes) in [
            ("truncated", Data("{".utf8)),
            (
              "future",
              Data(#"{"schema":9,"projects":[],"bindings":[],"history":[],"reviews":{}}"#.utf8)
            ),
          ] {
            try bytes.write(to: record)
            let store = ProjectLibrary(file: record)
            let changed = store.change(UUID()) { $0.transit = [] }
            let history = ActivityCenter(file: record)
            history.persist { $0.reviews["test"] = "test" }
            let intact = try Data(contentsOf: record) == bytes
            check(
              kind + " metadata is read only and preserved",
              store.readOnly && !changed && !store.warning.isEmpty && !history.message.isEmpty
                && intact
            )
          }
          let invalid = record.appendingPathComponent("metadata.json")
          let blocked = ProjectLibrary(file: invalid)
          let after = ActivityCenter(file: invalid)
          let wrote = blocked.change(UUID()) { $0.transit = [] }
          after.persist { $0.reviews["test"] = "test" }
          check(
            "failed writes do not publish unsaved edits",
            !wrote && blocked.storage.projects.isEmpty && after.ledger.reviews.isEmpty
              && !after.message.isEmpty)
        }
        try checkPersistence()
        func checkWatches() async throws {
          let logs = root.appendingPathComponent("events")
          try fm.createDirectory(at: logs, withIntermediateDirectories: true)
          let group = try (0..<8).map { i -> AgentBinding in
            let dir = root.appendingPathComponent("session-\(i)")
            try fm.createDirectory(
              at: dir.appendingPathComponent("outputs"), withIntermediateDirectories: true)
            let session = UUID()
            let file = logs.appendingPathComponent(session.uuidString + ".jsonl")
            try Data().write(to: file)
            return AgentBinding(
              source: .codex, session: session, project: nil, root: dir, metadata: file)
          }
          var batches = [Set<UUID>]()
          let monitor = ActivityWatch { updates in
            batches.append(Set(group.compactMap { b in
              updates.contains(.session(.init(source: b.source, session: b.session))) ? b.id : nil
            }))
          }
          for i in 0..<20 {
            monitor.replace(group)
            if i == 0 || i == 19 { lines.append("watch pass=\(i+1) descriptors=\(monitor.count)") }
          }
          check(
            "eight bindings share one log directory without observer growth", monitor.count == 25)
          let stream = try FileHandle(forWritingTo: group[2].metadata)
          for _ in 0..<50 { try stream.write(contentsOf: Data([10])) }
          try stream.close()
          guard await wait({ !batches.isEmpty }) else { throw Failure("no file event") }
          check("50 writes refresh one of eight bindings once", batches == [[group[2].id]])
          batches.removeAll()
          try fm.removeItem(at: group[2].metadata)
          guard await wait({ !batches.isEmpty }) else { throw Failure("no disconnect event") }
          monitor.attachMissing()
          check("disconnect drops descriptor", monitor.count == 24)
          batches.removeAll()
          try Data().write(to: group[2].metadata)
          guard await wait({ !batches.isEmpty }) else { throw Failure("no reattach event") }
          monitor.attachMissing()
          check(
            "metadata recreated after disconnect",
            monitor.count == 25 && batches.last?.contains(group[2].id) == true)
          batches.removeAll()
          try Data([3]).write(to: group[3].metadata)
          monitor.replace([])
          try await Task.sleep(nanoseconds: 850_000_000)
          check(
            "disabled watcher releases sources and cancels pending work",
            monitor.count == 0 && batches.isEmpty)
        }
        try await checkWatches()
        try await checkAgentStatus(root, check: check)
        let left = root.appendingPathComponent("左侧 素材", isDirectory: true)
        let right = root.appendingPathComponent("右侧 定稿", isDirectory: true)
        try fm.createDirectory(at: left, withIntermediateDirectories: true)
        try fm.createDirectory(at: right, withIntermediateDirectories: true)
        let doc = left.appendingPathComponent("讲义.txt")
        let lost = left.appendingPathComponent("暂缺.txt")
        try Data("test".utf8).write(to: doc)
        for i in 0..<160 {
          try Data([UInt8(i)]).write(
            to: right.appendingPathComponent(String(format: "%03d.txt", i)))
        }
        let unrelated = model.activeTabID
        let first = BrowserPaneState(destination: .directory(left))
        let second = BrowserPaneState(destination: .directory(right))
        var template = WorkspaceTab(pane: first)
        template.panes.append(second)
        template.layout = .twoColumns
        template.activePaneID = second.id
        template.customTitle = "双栏"
        let name = "现场-" + UUID().uuidString.prefix(8)
        let a = try workspaces.create(name: String(name), mode: .dynamic, tab: template)
        let b = try workspaces.create(name: "静态-" + name, mode: .static, tab: template)
        controller.openNamedWorkspace(a.id)
        let selected = right.appendingPathComponent("085.txt")
        guard
          await wait({
            model.activePane.rows.count == 160
              && controller.listController(for: model.activePane)?.tableView.numberOfRows == 160
          }),
          let list = controller.listController(for: model.activePane)
        else { throw Failure("real list not ready") }
        model.activePane.select(urls: [selected])
        _ = await wait({ model.activePane.selectedItems.first?.url.lastPathComponent == "085.txt" })
        list.tableView.scrollRowToVisible(159)
        list.tableView.scrollRowToVisible(80)
        try await Task.sleep(nanoseconds: 200_000_000)
        let anchor = model.activePane.state.scrollAnchor
        check("original visible anchor", anchor != nil)
        let dualID = model.activeTabID
        if let extra = model.newTab(directory: left) {
          extra.namedWorkspaceID = a.id
          extra.customTitle = "素材"
        }
        model.selectTab(dualID)
        controller.saveBoundWorkspace()
        let before = model.activePane.state
        controller.openNamedWorkspace(b.id)
        model.activePane.open(left)
        model.saveNow()
        check("static untouched", library.storage.projects[b.id] == nil)
        let watched = model.allPanes.count
        for round in 0..<20 {
          let start = ProcessInfo.processInfo.systemUptime
          controller.openNamedWorkspace(a.id)
          // Sample only after AppKit has attached and populated the table.
          // Readiness never depends on the expected row.
          repeat {
            try await Task.sleep(nanoseconds: 10_000_000)
            if let table = controller.listController(for: model.activePane)?.tableView,
              table.window != nil, table.numberOfRows == 160, table.visibleRect.height > 1,
              model.activePane.pendingScrollAnchor == nil
            {
              break
            }
          } while ProcessInfo.processInfo.systemUptime - start < 0.5
          let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
          if ms >= 500 || model.activePane.pendingScrollAnchor != nil {
            check("layout timeout at switch " + String(round + 1), false)
          }
          if let view = controller.listController(for: model.activePane)?.tableView {
            let row = view.rows(in: view.visibleRect).location
            let path =
              row < model.activePane.rows.count ? model.activePane.rows[row].item?.url.path : nil
            lines.append(
              "switch " + String(round + 1) + " top=" + String(row) + " pending="
                + String(model.activePane.pendingScrollAnchor != nil) + " ms=" + String(ms))
            if path != anchor { check("visible row at switch " + String(round + 1), false) }
          } else {
            check("mounted list at switch " + String(round + 1), false)
          }
          guard model.activeTabID == dualID, model.activePane.currentDirectory?.path == right.path,
            model.allPanes.count == watched
          else { throw Failure("switch drift") }
          controller.openNamedWorkspace(b.id)
          try await Task.sleep(nanoseconds: 45_000_000)
        }
        check("20 round trips, fixed pane count and right focus", true)
        check("close project", model.closeProject(a.id))
        check(
          "unrelated tabs retained",
          model.tabs.count == 2 && model.tabs.contains { $0.id == unrelated }
            && model.activeTab.namedWorkspaceID == b.id)
        controller.openNamedWorkspace(a.id)
        let restored = await wait({
          model.activePane.rows.count == 160
            && model.activePane.selectedItems.first?.url.lastPathComponent == "085.txt"
            && controller.listController(for: model.activePane)?.tableView.numberOfRows == 160
        })
        try await Task.sleep(nanoseconds: 240_000_000)
        check("selection after project close and reopen", restored)
        check(
          "order and layout",
          model.tabs.filter { $0.namedWorkspaceID == a.id }.map(\.customTitle) == ["双栏", "素材"]
            && model.activeTab.layout == .twoColumns
            && model.activePane.id == model.activeTab.panes.last?.id)
        let restoredAnchor = model.activePane.scrollAnchorPath
        check(
          "scroll anchor \(anchor?.components(separatedBy:"/").last ?? "-") → \(restoredAnchor?.components(separatedBy:"/").last ?? "-")",
          anchor != nil && anchor == restoredAnchor)
        if let view = controller.listController(for: model.activePane)?.tableView {
          let top = view.rows(in: view.visibleRect).location
          let visible =
            top < model.activePane.rows.count ? model.activePane.rows[top].item?.url.path : nil
          check("real top row \(top)", visible == anchor)
        }
        check("old pane identity remapped", model.activePane.id != before.id)
        model.saveNow()
        let disk = ProjectLibrary()
        let restoredStates = disk.states(a, window: UUID()).0
        check(
          "fresh store, two tabs and saved anchor",
          restoredStates.count == 2 && restoredStates.first?.panes.last?.scrollAnchor == anchor)
        let other = WorkspaceModel(
          session: WindowSession(tabs: restoredStates, activeTabID: restoredStates[0].id),
          store: WorkspaceSessionStore.shared)
        library.claim(a.id, window: model.windowID)
        other.activeTab.customTitle = "late"
        library.save(other)
        check(
          "late window does not replace active scene",
          library.states(a, window: UUID()).0.first?.customTitle == "双栏"
            && library.states(a, window: other.windowID).0.first?.customTitle == "late")
        check("static close", model.closeProject(b.id))
        controller.openNamedWorkspace(b.id)
        check(
          "static restores original directory",
          model.activePane.currentDirectory?.path == right.path)
        controller.openNamedWorkspace(a.id)
        let previousTab = model.activeTab
        let priorPaths = previousTab.panes.map { $0.currentDirectory }
        let countBeforeReveal = model.tabs.count
        guard ActivityCenter.openProjectDirectory(right, in: controller) else {
          throw Failure("could not open status project")
        }
        let revealed = model.activeTab
        check("project shortcut uses a separate ungrouped tab even for a saved workspace path",
          revealed.namedWorkspaceID == nil && revealed.activePane.currentDirectory?.path == right.path
            && previousTab.panes.map { $0.currentDirectory } == priorPaths
            && model.tabs.count == countBeforeReveal + 1)
        model.selectTab(previousTab.id)
        check("reopening the same project reuses only its independent tab",
          ActivityCenter.openProjectDirectory(right, in: controller)
            && model.activeTabID == revealed.id && model.tabs.count == countBeforeReveal + 1)
        model.selectTab(previousTab.id)
        _ = model.closeTab(revealed.id)
        func checkResources() async throws {
          let initial = model.activeTabID
          let items: [ProjectLibrary.Resource] = [
            .folder(left), .folder(right), .document(doc), .document(lost),
            .application("com.apple.Preview"), .page(URL(string: "https://example.invalid/")!),
          ]
          var calls = [URL]()
          library.openForValidation = {
            calls.append($0)
            return true
          }
          library.add(items, to: a.id)
          library.start(a.id, controller: controller)
          check(
            "six resources with one missing",
            items.filter { library.results[$0] == "失败" } == [.document(lost)] && calls.count == 3
              && library.results[.folder(right)] == "已定位")
          library.start(a.id, controller: controller)
          check(
            "no repeated dispatch or active tab change",
            calls.count == 3 && model.activeTabID == initial)
          try Data([1]).write(to: lost)
          library.start(a.id, controller: controller, failedOnly: true)
          check("only retry missing", calls.count == 4 && calls.last == lost)
          let different = left.appendingPathComponent("替换.txt")
          try Data([9]).write(to: different)
          try fm.removeItem(at: doc)
          try fm.moveItem(at: different, to: doc)
          library.start(a.id, controller: controller)
          check(
            "replaced file at same path is dispatched once", calls.count == 5 && calls.last == doc)
          let alias = left.appendingPathComponent("别名.txt")
          try fm.linkItem(at: doc, to: alias)
          library.add([.document(alias)], to: a.id)
          library.start(a.id, controller: controller)
          check(
            "hard links share a dispatch",
            calls.count == 5 && library.results[.document(alias)] == "同一文件")
          library.remove(.document(alias), from: a.id)
          let link = left.appendingPathComponent("symlink.txt")
          try fm.createSymbolicLink(at: link, withDestinationURL: doc)
          library.launch(.document(link), controller: controller)
          check(
            "symlink is not opened as a document",
            library.results[.document(link)] == "失败" && calls.count == 5)
          library.openForValidation = nil
          let fresh = ProjectLibrary()
          check(
            "restart does not reopen resources",
            fresh.results.isEmpty && fresh.storage.projects[a.id]?.resources == items)
          workspaces.duplicate(a.id)
          if let clone = workspaces.workspaces.last {
            check(
              "independent copy",
              clone.id != a.id && library.storage.projects[clone.id]?.resources == items
                && library.storage.projects[clone.id]?.transit == nil)
          }
          let extra = root.appendingPathComponent("后台目录", isDirectory: true)
          try fm.createDirectory(at: extra, withIntermediateDirectories: true)
          let beforeLaunch = model.tabs.count
          library.launch(.folder(extra), controller: controller, project: a.id)
          library.launch(.folder(extra), controller: controller, project: a.id)
          let settled = await wait { library.results[.folder(extra)] == "已定位" }
          check(
            "one background tab, actual load completion and unchanged focus",
            settled && model.tabs.count == beforeLaunch + 1 && model.activeTabID == initial)
        }
        try await checkResources()
        let shelf = FileTransitStore.shared
        let third = root.appendingPathComponent("第三目录")
        try fm.createDirectory(at: third, withIntermediateDirectories: true)
        for (i, dir) in [left, right, third].enumerated() {
          var urls = [URL]()
          for j in 0..<4 {
            let file = dir.appendingPathComponent("source-\(i)-\(j).txt")
            try Data([UInt8(i), UInt8(j)]).write(to: file)
            urls.append(file)
          }
          shelf.add(urls, project: a.id)
        }
        guard
          await wait({
            shelf.items.count == 12 && library.storage.projects[a.id]?.transit?.count == 12
          })
        else { throw Failure("multisource import") }
        shelf.collection = a.id
        let reference = shelf.visibleItems[0].id
        library.change(b.id) { $0.transit = [reference] }
        shelf.remove([reference])
        check("project A retained eleven", shelf.visibleItems.count == 11)
        shelf.collection = b.id
        check("project B retained shared record", shelf.visibleItems.map(\.id) == [reference])
        shelf.collection = nil
        shelf.clearUnlocked()
        shelf.flush()
        check("global clear protects projects", shelf.items.count == 12)
        // Keep the originating project stable even if the user switches mid-drag.
        guard let shared = shelf.items.first(where: { $0.id == reference }) else {
          throw Failure("missing shared record")
        }
        library.change(a.id) { $0.transit?.insert(reference) }
        shelf.collection = b.id
        shelf.selection = [reference]
        let drag = FileTransitDragPreparer.prepare([shared], managedRoot: shelf.managedRoot)
        guard drag.allowsMove else { throw Failure("fixture needs clone support") }
        shelf.finishDrag(drag, operation: .move, sourceProject: a.id)
        FileTransitDragPreparer.discard(drag)
        check(
          "move clears only source project and preserves destination selection",
          library.storage.projects[a.id]?.transit?.contains(reference) == false
            && shelf.visibleItems.map(\.id) == [reference] && shelf.selection == [reference])
        shelf.collection = nil
        func checkVersions() async throws {
          let fixture = root.appendingPathComponent("历史版.txt")
          try Data([1, 2, 3]).write(to: fixture)
          let binding = AgentBinding(
            source: .codex, session: UUID(), project: a.id, root: root, metadata: fixture)
          let v1 = try Delivery.manual(binding, path: fixture.lastPathComponent)
          let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          try fm.createDirectory(at: temp, withIntermediateDirectories: false)
          let copy = temp.appendingPathComponent(fixture.lastPathComponent)
          try fm.copyItem(at: fixture, to: copy)
          let ledgerFile = root.appendingPathComponent("history.json")
          let agent = ActivityCenter(file: ledgerFile)
          agent.persist {
            $0.bindings = [binding]
            $0.history = [v1]
            $0.reviews[v1.id] = "已验收"
          }
          shelf.importVerifiedCopy(copy, project: a.id) { id in
            agent.persist { $0.archived = [v1.id: id] }
          }
          guard await wait({ agent.archiveRecord(v1) != nil }),
            let archived = agent.archiveRecord(v1)
          else { throw Failure("archive import") }
          try Data([4]).write(to: fixture, options: .atomic)
          let v2 = try Delivery.manual(binding, path: fixture.lastPathComponent)
          agent.persist { $0.history.append(v2) }
          agent.assign(binding, project: b.id)
          let saved = ActivityCenter(file: ledgerFile)
          check(
            "reassignment preserves binding, old verdict and pending replacement",
            saved.ledger.bindings.first?.id == binding.id
              && saved.ledger.bindings.first?.project == b.id && saved.review(v2) == "待验收"
              && saved.review(v1) == "已验收")
          let oldBytes = try v1.verifiedArchive(archived, managedRoot: shelf.managedRoot)
          check(
            "restart restores verified previous version",
            saved.previous(v2) == v1 && saved.archiveRecord(v1)?.id == archived.id
              && oldBytes == Data([1, 2, 3]) && (try? v1.verifiedData(root: root)) == nil)
          if let url = shelf.fileURL(archived) {
            try Data([4]).write(to: url, options: .atomic)
            check(
              "modified archive refused",
              (try? v1.verifiedArchive(archived, managedRoot: shelf.managedRoot)) == nil)
            try oldBytes.write(to: url, options: .atomic)
          } else {
            throw Failure("managed URL unavailable")
          }
        }
        try await checkVersions()
        let originalIDs = shelf.items.map(\.id)
        let oldSelection = shelf.selection
        let beforeCancel = library.storage.projects[a.id]?.transit
        for _ in 0..<100 {
          let p = await withCheckedContinuation { resume in
            shelf.prepareDrag(originalIDs) { resume.resume(returning: $0) }
          }
          guard p.files.count == originalIDs.count else {
            throw Failure("incomplete drag preparation")
          }
          shelf.finishDrag(p, operation: [], sourceProject: a.id)
          guard await wait({ p.temporaryFolders.allSatisfy { !fm.fileExists(atPath: $0.path) } })
          else { throw Failure("drag cleanup") }
        }
        check(
          "100 cancelled clone batches preserve shelf, selection and project",
          shelf.items.map(\.id) == originalIDs && shelf.selection == oldSelection
            && beforeCancel == library.storage.projects[a.id]?.transit)
        let focus = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let floating = FloatingFilesController.shared
        floating.showCollection(dragging: true)
        try await Task.sleep(nanoseconds: 650_000_000)
        check(
          "cancel dismisses quick panel without mutations",
          !floating.isVisible && shelf.items.map(\.id) == originalIDs)
        check(
          "passive drag did not activate",
          NSWorkspace.shared.frontmostApplication?.processIdentifier == focus)
        lines.append("AX trusted=" + String(AXIsProcessTrusted()))
      } catch { lines.append("FAIL " + String(describing: error)) }
      try? (lines.joined(separator: "\n") + "\n").write(
        to: output.appendingPathComponent("checks.txt"), atomically: true, encoding: .utf8)
      NSApp.terminate(nil)
    }
    struct Failure: Error {
      let message: String
      init(_ message: String) { self.message = message }
    }
  }
#endif
