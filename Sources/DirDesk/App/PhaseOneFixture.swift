#if DEBUG || WUMI_ACCEPTANCE
  import AppKit
  import DirDeskCore
  import MijiCore

  @MainActor enum PhaseOneFixture {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "Wumi-Stage1-" + UUID().uuidString)
    static let db = root.appendingPathComponent("fixture.sqlite")
    static func prepare() {
      UserDefaults.standard.set(root.path, forKey: "DirDeskApplicationSupport")
      UserDefaults.standard.set(db.path, forKey: "WumiSearchDatabase")
      UserDefaults.standard.set(true, forKey: "WumiSearchReadOnly")
      UserDefaults.standard.set(false, forKey: "WumiActivityEnabled")
      UserDefaults.standard.set(true, forKey: "DirDeskSnapshotHidden")
    }
    static func start(_ c: WorkspaceController) async {
      do {
        let fm = FileManager.default
        func folder(_ n: String) throws -> URL {
          let dir = root.appendingPathComponent(n, isDirectory: true)
          try fm.createDirectory(at: dir, withIntermediateDirectories: true)
          return dir
        }
        let a = try folder("Left")
        let b = try folder("Right")
        let dest = try folder("Export")
        for n in ["Left/Common/OnlyHere", "Right/Common"] { _ = try folder(n) }
        for (n, t) in [
          ("Left/Common/alpha.txt", "new content"), ("Left/Common/beta.txt", "second"),
          ("Right/Common/alpha.txt", "old"),
        ] {
          let u = root.appendingPathComponent(n)
          try Data(t.utf8).write(to: u)
          if n.hasPrefix("Right/") {
            try fm.setAttributes(
              [.modificationDate: Date(timeIntervalSince1970: 1_200_000_000)], ofItemAtPath: u.path)
          }
        }
        let pdf = a.appendingPathComponent("Final.pdf")
        let other = b.appendingPathComponent("Final.pdf")
        let more = b.appendingPathComponent("Extra.pdf")
        func render(_ url: URL, _ shade: CGFloat) throws {
          var rect = CGRect(x: 0, y: 0, width: 100, height: 100)
          guard let ctx = CGContext(url as CFURL, mediaBox: &rect, nil) else {
            throw CocoaError(.fileWriteUnknown)
          }
          ctx.beginPDFPage(nil)
          ctx.setFillColor(gray: shade, alpha: 1)
          ctx.fill(rect)
          ctx.endPDFPage()
          ctx.closePDF()
        }
        try render(pdf, 0.2)
        try render(other, 0.3)
        var tab = WorkspaceTab(pane: BrowserPaneState(destination: .directory(a)))
        tab.panes.append(BrowserPaneState(destination: .directory(b)))
        tab.layout = .twoColumns
        let w = try NamedWorkspaceLibrary.shared.create(name: "Stage One", mode: .dynamic, tab: tab)
        ProjectLibrary.shared.change(w.id) { $0.resources = [.folder(a), .folder(b)] }
        let binding = AgentBinding(
          source: .codex, session: UUID(), project: w.id, root: a, metadata: root)
        let delivery = try Delivery.manual(binding, path: "Final.pdf")
        ActivityCenter.shared.persist {
          $0.bindings = [binding]
          $0.history = [delivery]
          $0.reviews[delivery.id] = "已验收"
        }
        let file = try folder("DirDesk/Changes-v1").appendingPathComponent("\(w.id).json")
        let snapshot = try ProjectSnapshot.scan([a, b], file: file).0
        try JSONEncoder().encode(snapshot).write(to: file)
        try render(pdf, 0.5)
        try render(more, 0.7)
        try render(root.appendingPathComponent("Outside.pdf"), 0.9)
        try fm.setAttributes(
          [.modificationDate: Date(timeIntervalSince1970: 1_200_000_000)], ofItemAtPath: more.path)
        do {
          let database = try SearchDatabase(url: db)
          try database.saveRoot(IndexedRoot(id: "test", path: root.path, name: "Test"))
          for u in [pdf, other, more, root.appendingPathComponent("Outside.pdf")] {
            let sig = try FileSignature.read(u)
            try database.upsertFiles(
              [
                FileRecord(
                  rootID: "test", relativePath: String(u.path.dropFirst(root.path.count + 1)),
                  name: u.lastPathComponent, fileExtension: "pdf", kind: .document, size: sig.size,
                  modified: sig.modified, inode: sig.inode)
              ], generation: 1)
          }
        }
        let rule = SmartRule(
          id: UUID(), name: "PDF · Stage One", project: nil, roots: [a, b], visual: nil,
          expression: "ext:pdf", sensitive: false, sort: "modified", descending: true, widths: [])
        ProjectFileSettings.shared.change { $0.rules = [rule] }
        let restored = ProjectFileSettings()
        let model = LightningSearchModel(currentFolder: nil, workspace: []) { _, _ in }
        guard let saved = restored.value.rules.first else { throw CocoaError(.fileReadCorruptFile) }
        c.openNamedWorkspace(w.id)
        model.restore(saved)
        for _ in 0..<150 where model.rows.count != 3 {
          try await Task.sleep(for: .milliseconds(40))
        }
        let found = Set(model.rows.map(\.path)) == Set([pdf.path, other.path, more.path])
        let changes = try ProjectSnapshot.scan([a, b], file: file).1
        let changed =
          changes.filter {
            $0.url.path == ProjectSnapshot.resolved(pdf).path && $0.label == L("Changed")
          }
          .count == 1
          && changes.filter {
            $0.url.path == ProjectSnapshot.resolved(more).path && $0.label == L("Newly Added")
          }.count == 1
        var stale = false
        do { try delivery.verify(root: a) } catch Delivery.Issue.changed {
          stale = ActivityCenter.shared.review(delivery) == "已验收"
        }
        let x = try folder("CollectA").appendingPathComponent("note.txt")
        let y = try folder("CollectB").appendingPathComponent("note.txt")
        let missing = root.appendingPathComponent("missing.txt")
        try Data("first".utf8).write(to: x)
        try Data("other".utf8).write(to: y)
        try Data([1]).write(to: missing)
        let store = FileTransitStore.shared
        store.collection = w.id
        store.add([x, y, missing], project: w.id)
        for _ in 0..<150 where store.visibleItems.count != 3 {
          try await Task.sleep(for: .milliseconds(30))
        }
        try fm.removeItem(at: missing)
        let items = store.visibleItems.compactMap { item in
          store.fileURL(item).map { ExportItem(id: item.id, source: $0, name: item.name) }
        }
        let planned = ExportItem.prepare(items, folder: dest, zip: false)
        let valid = planned.filter { $0.issue == nil }
        guard valid.count == 2, planned.count == 3 else { throw CocoaError(.fileReadUnknown) }
        let conflict = dest.appendingPathComponent(valid[1].name)
        try Data("blocked".utf8).write(to: conflict)
        CheckedExport.start(valid, dest, false, true)
        for _ in 0..<100 where OperationLog.shared.entries.first?.stop != nil {
          try await Task.sleep(for: .milliseconds(40))
        }
        let partial = OperationLog.shared.entries.first?.status == "Partially Failed"
        if try Data(contentsOf: conflict) == Data("blocked".utf8) {
          try fm.removeItem(at: conflict)
        }
        let report =
          "smart \(found) rows \(model.rows.count) changes \(changed) version \(stale) transit \(store.visibleItems.count) partial \(partial)\n"
        try report.write(
          to: root.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        c.window?.title = "Stage One · " + root.lastPathComponent
        let settings = UserDefaults.standard
        if settings.bool(forKey: "WumiStageUI") {
          let narrow = settings.bool(forKey: "WumiStageNarrow")
          NSApp.appearance = NSAppearance(
            named: settings.bool(forKey: "WumiStageLight") ? .aqua : .darkAqua)
          if narrow { c.window?.setContentSize(NSSize(width: 800, height: 595)) }
          saved.open()
          ProjectChanges.show(w.id)
          OperationLog.shared.show()
          CheckedExport.show(store.visibleItems.map(\.id), project: w.id)
          c.model.activeTab.compare()
          try await Task.sleep(for: .milliseconds(650))
          if narrow {
            for window in FilePanels.open.values {
              window.setContentSize(NSSize(width: 490, height: 398))
            }
            NSApp.windows.first { $0.identifier?.rawValue == "DirDesk.LightningSearchWindow" }?
              .setContentSize(NSSize(width: 760, height: 510))
          }
          CommandPanel.show(c)
          if narrow { c.window?.attachedSheet?.setContentSize(NSSize(width: 396, height: 320)) }
        } else {
          saved.open()
        }
      } catch {
        try? String(describing: error).write(
          to: root.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
      }
    }
  }
#endif
