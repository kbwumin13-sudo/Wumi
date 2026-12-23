import AppKit
import DirDeskCore
import SwiftUI

struct FileStamp: Codable, Equatable, Sendable {
  let device: Int32, inode: UInt64, size: Int64, seconds: Int, nanos: Int
  let folder: Bool
  var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9) }
  init(_ url: URL, requireLocal: Bool = false) throws {
    var s = stat()
    guard url.isFileURL, lstat(url.path, &s) == 0, [S_IFREG, S_IFDIR].contains(s.st_mode & S_IFMT)
    else { throw CocoaError(.fileReadNoSuchFile) }
    if requireLocal && (s.st_flags & UInt32(SF_DATALESS) != 0 || access(url.path, R_OK) != 0) {
      throw CocoaError(.fileReadNoPermission)
    }
    self.init(s)
  }
  init(_ s: stat) {
    device = s.st_dev
    inode = s.st_ino
    size = s.st_size
    seconds = s.st_mtimespec.tv_sec
    nanos = s.st_mtimespec.tv_nsec
    folder = s.st_mode & S_IFMT == S_IFDIR
  }
}

struct ProjectSnapshot: Codable, Sendable {
  var time = Date()
  var roots: [String] = []
  var files: [String: FileStamp] = [:]
  struct Row: Identifiable {
    var url: URL
    var label: String
    var date: Date
    var sourceID: UUID? = nil
    var id: String { (sourceID?.uuidString ?? label) + "|" + url.path }
  }
  static func resolved(_ url: URL) -> URL {
    guard let buffer = realpath(url.path, nil) else { return url.standardizedFileURL }
    defer { free(buffer) }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: url.hasDirectoryPath)
  }
  static func scan(_ roots: [URL], file: URL) throws -> (ProjectSnapshot, [Row], String, Bool) {
    let fm = FileManager.default
    let old =
      fm.fileExists(atPath: file.path)
      ? try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) : nil
    let unique = Set(roots.map(resolved))
    let roots = unique.filter { dir in
      !unique.contains {
        $0.path != dir.path && $0.path != "/" && $0.path != NSHomeDirectory()
          && FileOperationCoordinator.isInside(dir, $0)
      }
    }
    var now = Self(roots: roots.map(\.path).sorted())
    var incomplete = false
    for root in roots {
      try Task.checkCancellation()
      guard root.path != "/", root.path != NSHomeDirectory(), (try? FileStamp(root).folder) == true,
        let e = fm.enumerator(
          at: root, includingPropertiesForKeys: nil,
          options: [.skipsHiddenFiles, .skipsPackageDescendants],
          errorHandler: { _, _ in
            incomplete = true
            return true
          })
      else {
        incomplete = true
        continue
      }
      for case let u as URL in e {
        try Task.checkCancellation()
        if now.files.count >= 100000 {
          incomplete = true
          break
        }
        var status = stat()
        guard lstat(u.path, &status) == 0 else {
          incomplete = true
          continue
        }
        guard status.st_mode & S_IFMT == S_IFREG else { continue }
        now.files[u.path] = FileStamp(status)
      }
    }
    var rows = [Row]()
    for (path, stamp) in now.files {
      let known = old?.roots.contains(where: { path.hasPrefix($0 + "/") }) == true
      let previous = old?.files[path]
      if previous == stamp { continue }
      rows.append(
        Row(
          url: URL(fileURLWithPath: path),
          label: known
            ? (previous == nil ? L("Newly Added") : L("Changed")) : L("Recently Modified"),
          date: stamp.date))
    }
    let origin =
      old.map {
        LF(
          "Since %@",
          $0.time.formatted(.dateTime.month().day().hour().minute().locale(Localizer.shared.locale))
        )
      } ?? L("First review")
    return (
      now, rows.sorted { $0.date > $1.date },
      origin + (incomplete ? " · " + L("Partial results. Previous snapshot kept.") : ""),
      !incomplete
    )
  }
}

struct ProjectChanges: View {
  let project: UUID
  @State var roots: [URL]
  @State private var rows: [ProjectSnapshot.Row] = []
  @State private var status = L("Checking…")
  @State private var refresh = UUID()
  @State private var baseline: ProjectSnapshot?
  @State private var suggestions: [URL]
  @State private var busy = false
  @ObservedObject private var store = FileTransitStore.shared
  private var file: URL {
    ApplicationSupport.directory.appendingPathComponent("DirDesk/Changes-v1/\(project).json")
  }

  private static func window(_ id: UUID) -> NSWindow? {
    FilePanels.open.values.first { $0.identifier?.rawValue == "ProjectChanges." + id.uuidString }
  }
  static func close(_ id: UUID) { window(id)?.close() }
  static func show(_ id: UUID) {
    if let open = window(id) {
      open.makeKeyAndOrderFront(nil)
      return
    }
    guard let w = NamedWorkspaceLibrary.shared.workspaces.first(where: { $0.id == id }) else {
      return
    }
    let p = ProjectLibrary.shared.storage.projects[id]
    let dirs = (p?.resources ?? []).compactMap { r -> URL? in
      if case .folder(let u) = r, p?.disabled?.contains(r) != true { return u }
      return nil
    }
    let panes = (p?.template?.tabs ?? [w.tab]).flatMap {
      $0.panes.compactMap { $0.history.current?.directoryURL }
    }
    FilePanels.show(
      L("Recent Changes") + " · " + w.name,
      Self(
        project: id, roots: ProjectFileSettings.shared.value.roots[id] ?? dirs, suggestions: panes)
    ).identifier = NSUserInterfaceItemIdentifier("ProjectChanges." + id.uuidString)
  }
  private func set(_ next: [URL]) {
    let dirs = next.reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
    if ProjectFileSettings.shared.change({ $0.roots[project] = dirs }) {
      roots = dirs
      baseline = nil
      refresh = UUID()
    }
  }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.locale) private var locale
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Menu(LF("Folders: %lld", roots.count)) {
          Button(L("Add Folder…")) { set(roots + FilePanels.folders()) }
          ForEach(Array(Set(suggestions).subtracting(roots)), id: \.self) { u in
            Button(L("Add") + " · " + u.path) { set(roots + [u]) }
          }
          Divider()
          ForEach(roots, id: \.self) { u in
            Button(L("Remove") + " · " + u.path) { set(roots.filter { $0 != u }) }
          }
        }.fixedSize()
        Text(status).font(.callout).foregroundStyle(.secondary).lineLimit(3).help(status)
        Spacer(minLength: 0)
        if busy { ProgressView().controlSize(.small) }
        FileActionIcon(L("Refresh"), "arrow.clockwise") { refresh = UUID() }
      }.fileToolbar()
      List {
        let ids = ProjectLibrary.shared.storage.projects[project]?.transit ?? []
        let staged = store.items.filter { ids.contains($0.id) }
        ForEach(rows) { r in line(r.url, r.label, r.date, staged: false) }
        if !staged.isEmpty {
          Section(L("Staged")) {
            ForEach(staged) { item in
              if let u = store.fileURL(item) { line(u, L("Staged"), item.addedAt, staged: true) }
            }
          }
        }
      }.projectFileList().overlay {
        if !busy && rows.isEmpty
          && (ProjectLibrary.shared.storage.projects[project]?.transit ?? []).isEmpty
        {
          ContentUnavailableView(
            roots.isEmpty ? L("Choose a project folder") : L("No changes"),
            systemImage: "clock.arrow.circlepath")
        }
      }.animation(
        WumiMotion.resolve(.easeOut(duration: 0.15), reduceMotion: reduceMotion), value: busy)
    }.padding(12).task(id: refresh) { await load() }
      .onChange(of: locale) { refresh = UUID() }
      .onDisappear {
        guard let snapshot = baseline else { return }
        let target = file
        Task.detached {
          do {
            try FileManager.default.createDirectory(
              at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: target, options: .atomic)
          } catch { _ = await MainActor.run { NSAlert(error: error).runModal() } }
        }
      }
  }
  func line(_ url: URL, _ label: String, _ date: Date, staged: Bool) -> some View {
    let delivery = label.contains(" · ")
    return HStack(spacing: 6) {
      ProjectFileLabel(
        name: url.lastPathComponent, path: url.deletingLastPathComponent().path,
        symbol: staged ? "tray" : "doc")
      VStack(alignment: .trailing, spacing: 3) {
        if !staged {
          FileStatus(
            text: label, icon: delivery ? "exclamationmark.circle" : "clock",
            color: delivery ? Color(nsColor: .systemOrange) : .accentColor)
        }
        Text(date, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(
          .secondary)
      }.frame(maxWidth: 165, alignment: .trailing)
      HStack(spacing: 0) {
        FileActionIcon(L("Preview"), "eye") {
          NotificationCenter.default.post(name: .dirDeskShowSuperPreview, object: url)
        }
        FileActionIcon(L("Show in Wumi"), "folder") { FileOpenRouter.reveal(url) }
        if !staged {
          FileActionIcon(L("Add to File Transit"), "tray.and.arrow.down") {
            store.add([url], project: project)
          }
        }
      }
    }.projectFileRow()
  }
  private func load() async {
    busy = true
    rows = []
    baseline = nil
    let list = roots
    let target = file
    let center = ActivityCenter.shared
    let ledger = center.ledger
    let bindings =
      (center.enabled || ProjectTrial.phaseOne)
      ? (ledger.bindings + (ledger.automatic ?? [])).filter { $0.project == project } : []
    let worker = Task.detached {
      var (snap, items, message, ok) = try ProjectSnapshot.scan(list, file: target)
      var seen = Set<String>()
      var reviewedPaths = Set<String>()
      var reviews = [ProjectSnapshot.Row]()
      for d in ledger.history.reversed() {
        try Task.checkCancellation()
        guard let b = bindings.first(where: { $0.id == d.binding }) else { continue }
        let u = ProjectSnapshot.resolved(d.url(root: b.root))
        guard seen.insert(b.id.uuidString + u.path).inserted else { continue }
        var state = ledger.reviews[d.id] == "需修改" ? L("Needs revision") : L("Awaiting review")
        if ledger.reviews[d.id] == "已验收" {
          do {
            try d.verify(root: b.root)
            continue
          } catch Delivery.Issue.changed { state = L("Changed after approval") } catch {
            state = L("Needs checking")
          }
        }
        reviewedPaths.insert(u.path)
        reviews.append(
          .init(
            url: u, label: b.source.rawValue + " · " + state,
            date: snap.files[u.path]?.date ?? snap.time, sourceID: b.id))
      }
      if !reviews.isEmpty {
        items =
          reviews.sorted { $0.date > $1.date }
          + items.filter { !reviewedPaths.contains($0.url.path) }
      }
      return (snap, items, message, ok)
    }
    do {
      let (snap, items, message, ok) = try await withTaskCancellationHandler(
        operation: { try await worker.value }, onCancel: { worker.cancel() })
      guard !Task.isCancelled else { return }
      rows = items
      status = message
      baseline = ok && !list.isEmpty ? snap : nil
    } catch { if !Task.isCancelled { status = error.localizedDescription } }
    busy = false
  }
}
