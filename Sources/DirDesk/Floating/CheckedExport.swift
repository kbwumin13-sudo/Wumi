import AppKit
import DirDeskCore
import SwiftUI

struct ExportItem: Identifiable, Sendable {
  let id: UUID
  var source: URL
  var name: String
  var expected: String?
  var stamps: [String: FileStamp] = [:]
  var digest: String?
  var issue: String?
  var duplicate = false
  var bytes: Int64 { stamps.values.reduce(0) { $0 + ($1.folder ? 0 : $1.size) } }
  static func inventory(_ url: URL, hash: Bool, stop: @escaping @Sendable () -> Bool) throws -> (
    [String: FileStamp], [String: String]
  ) {
    let fm = FileManager.default
    var files = [String: FileStamp]()
    var contents = [String: String]()
    func read(_ u: URL, _ key: String) throws {
      if stop() { throw CancellationError() }
      let info = try FileStamp(u, requireLocal: true)
      files[key] = info
      if info.folder {
        contents[key] = "directory"
        for child in try fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)
        where child.lastPathComponent != ".DS_Store" {
          try read(child, key + "/" + child.lastPathComponent)
        }
      } else if hash {
        contents[key] = try ChecksumService().checksum(of: u, algorithm: .sha256, isCancelled: stop)
      }
    }
    try read(url, "")
    return (files, contents)
  }
  static func prepare(_ input: [Self], folder: URL?, zip: Bool) -> [Self] {
    var used = Set<String>()
    var hashes = [String: [Int]]()
    var rows = input
    for i in rows.indices {
      var row = rows[i]
      let u = row.source
      var n = 1
      while used.contains(row.name.lowercased())
        || (!zip
          && folder.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(row.name).path)
          } == true)
      {
        n += 1
        row.name =
          u.deletingPathExtension().lastPathComponent + " \(n)"
          + (u.pathExtension.isEmpty ? "" : "." + u.pathExtension)
      }
      used.insert(row.name.lowercased())
      do {
        let (meta, hash) = try inventory(u, hash: row.expected != nil, stop: { Task.isCancelled })
        row.stamps = meta
        if let expected = row.expected, hash[""] != expected {
          row.issue = "Changed after approval"
        }
      } catch { row.issue = "Missing, unreadable or not downloaded" }
      rows[i] = row
    }
    let sizes = Dictionary(
      grouping: rows.filter { $0.issue == nil && $0.stamps[""]?.folder == false }, by: { $0.bytes })
    for i in rows.indices
    where (sizes[rows[i].bytes]?.count ?? 0) > 1 && rows[i].issue == nil
      && rows[i].stamps[""]?.folder == false
    {
      do {
        let hash = try ChecksumService().checksum(
          of: rows[i].source, algorithm: .sha256, isCancelled: { Task.isCancelled })
        rows[i].digest = hash
        hashes[hash, default: []].append(i)
      } catch { rows[i].issue = "Could not verify contents" }
    }
    for group in hashes.values where group.count > 1 { for i in group { rows[i].duplicate = true } }
    return rows
  }

  struct Outcome {
    var outputs: [URL] = []
    var failed: [ExportItem] = []
    var errors: [String] = []
    var cancelled = false

  }
  static func run(
    _ rows: [Self], target: URL, zip: Bool, verify: Bool, stop: @escaping @Sendable () -> Bool,
    progress: (String) -> Void
  ) -> Outcome {
    let fm = FileManager.default
    var out = Outcome()
    let stage = target.appendingPathComponent(".wumi-" + UUID().uuidString, isDirectory: true)
    do {
      guard
        !rows.contains(where: {
          FileOperationCoordinator.isInside(
            target.resolvingSymlinksInPath(), $0.source.resolvingSymlinksInPath())
        })
      else { throw CocoaError(.fileWriteInvalidFileName) }
      try fm.createDirectory(at: stage, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: stage) }
      let payload = stage.appendingPathComponent("payload")
      try fm.createDirectory(at: payload, withIntermediateDirectories: false)
      var manifest = [String: [String: String]]()
      for row in rows {
        if stop() { throw CancellationError() }
        progress(row.name)
        do {
          let (stamps, hash) = try inventory(
            row.source, hash: verify || row.expected != nil || row.digest != nil, stop: stop)
          guard row.issue == nil, stamps == row.stamps,
            (row.expected ?? row.digest).map({ $0 == hash[""] }) ?? true
          else { throw Delivery.Issue.changed }
          let copy = payload.appendingPathComponent(row.name)
          _ = try FileOperationCoordinator().copyItem(from: row.source, to: copy, isCancelled: stop)
          { _ in }
          guard try inventory(row.source, hash: false, stop: stop).0 == stamps else {
            throw Delivery.Issue.changed
          }
          if verify || row.expected != nil {
            guard try inventory(copy, hash: true, stop: stop).1 == hash else {
              throw Delivery.Issue.changed
            }
          }
          if stop() { throw CancellationError() }
          if zip {
            manifest[row.name] = hash
          } else {
            let dest = target.appendingPathComponent(row.name)
            try fm.moveItem(at: copy, to: dest)
            out.outputs.append(dest)
          }
        } catch {
          if stop() { throw CancellationError() }
          if zip { throw error }
          out.failed.append(row)
          out.errors.append(row.name + " · " + describe(error))
        }
      }
      if zip {
        progress(L("Creating ZIP…"))
        let temp = stage.appendingPathComponent(L("Delivery Archive") + ".zip")
        try ArchiveService.create(
          from: rows.map { payload.appendingPathComponent($0.name) }, to: temp, options: .init(),
          isCancelled: stop)
        if verify {
          progress(L("Verifying ZIP…"))
          let test = stage.appendingPathComponent("check")
          try fm.createDirectory(at: test, withIntermediateDirectories: false)
          let files = try ArchiveService.extractMerging(temp, into: test, isCancelled: stop)
          guard files.count == manifest.count else { throw Delivery.Issue.changed }
          for file in files {
            guard try inventory(file, hash: true, stop: stop).1 == manifest[file.lastPathComponent]
            else { throw Delivery.Issue.changed }
          }
        }
        if stop() { throw CancellationError() }
        let dest = FileOperationCoordinator.keepBothURLIfNeeded(
          target.appendingPathComponent(L("Delivery Archive") + ".zip"))
        try fm.moveItem(at: temp, to: dest)
        out.outputs = [dest]
      }
    } catch {
      if stop() || error is CancellationError {
        out.cancelled = true
      } else {
        out.errors.append(describe(error))
        out.failed = rows
      }
    }
    return out
  }
  static func describe(_ error: Error) -> String {
    if error is Delivery.Issue { return L("File changed or verification failed. Check again.") }
    if let error = error as? CocoaError {
      switch error.code {
      case .fileWriteFileExists: return L("Destination already exists")
      case .fileReadNoSuchFile, .fileNoSuchFile: return L("Missing, unreadable or not downloaded")
      case .fileReadNoPermission, .fileWriteNoPermission: return L("No Access")
      case .fileWriteOutOfSpace: return L("Not enough space")
      default: break
      }
    }
    return error.localizedDescription
  }
}

struct CheckedExport: View {
  let windowID = NSUserInterfaceItemIdentifier(UUID().uuidString)
  var input: [ExportItem]
  @State private var folder: URL?
  @State private var zip = false
  @State private var verify = true
  @State private var rows = [ExportItem]()
  @State private var excluded = Set<UUID>()
  @State private var replacements: [UUID: URL] = [:]
  private func replace(_ row: ExportItem) {
    let p = NSOpenPanel()
    p.message =
      row.expected == nil
      ? L("Replace for this export only. Staged files stay unchanged.")
      : L("Choose the approved version. Contents must match.")
    p.canChooseDirectories = row.expected == nil
    p.canChooseFiles = true
    p.prompt = L("Use This File")
    guard p.runModal() == .OK, let url = p.url else { return }
    replacements[row.id] = url
    excluded.remove(row.id)
    revision = UUID()
  }
  @State private var busy = true
  @State private var available: Int64?
  @State private var revision = UUID()

  @MainActor static func show(_ ids: [UUID], project: UUID?) {
    let store = FileTransitStore.shared
    let ledger = ActivityCenter.shared.ledger
    let records = store.records(ids)
    let sources = records.compactMap { item -> ExportItem? in
      guard let url = store.fileURL(item) else { return nil }
      let d = ledger.history.reversed().first { delivery in
        guard ledger.reviews[delivery.id] == "已验收" else { return false }
        if item.isManaged { return ledger.archived?[delivery.id] == item.id }
        guard
          let b = (ledger.bindings + (ledger.automatic ?? [])).first(where: {
            $0.id == delivery.binding
          })
        else { return false }
        return (project == nil || b.project == project)
          && delivery.url(root: b.root).standardizedFileURL.path == url.standardizedFileURL.path
      }
      return ExportItem(id: item.id, source: url, name: url.lastPathComponent, expected: d?.digest)
    }
    guard !sources.isEmpty, sources.count == ids.count else {
      store.showError(L("Staged items changed. Select again."))
      return
    }
    let title = NamedWorkspaceLibrary.shared.workspaces.first { $0.id == project }?.name ?? L("All")
    let view = Self(input: sources)
    FilePanels.show(L("Check and Export") + " · " + title, view).identifier = view.windowID
  }
  var selected: [ExportItem] { rows.filter { !excluded.contains($0.id) } }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.locale) private var locale
  var body: some View {
    let chosen = selected
    let size = chosen.reduce(Int64(0)) { $0 + $1.bytes }
    let short = available.map { $0 < size } ?? false
    let blocked = chosen.filter { $0.issue != nil }.count
    return VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Picker(L("Export"), selection: $zip) {
            Text(L("Folder")).tag(false)
            Text("ZIP").tag(true)
          }.labelsHidden().pickerStyle(.segmented).fixedSize()
          Spacer(minLength: 4)
          if let here = FileTransitStore.shared.exportHereFolder {
            Button(L("Current Folder")) {
              folder = here
              revision = UUID()
            }.buttonStyle(WumiCapsuleChipStyle()).help(here.path)
          }
          Button(L("Choose…")) {
            if let url = FilePanels.folders(multiple: false).first {
              folder = url
              revision = UUID()
            }
          }
          .buttonStyle(WumiCapsuleChipStyle(selected: true)).help(L("Choose Export Destination"))
        }
        Label(folder?.path ?? L("Choose Export Destination"), systemImage: "folder").lineLimit(1)
          .truncationMode(.middle).font(.callout).foregroundStyle(.secondary).help(
            folder?.path ?? L("Choose Export Destination"))
      }.fileToolbar()
      HStack {
        Text("\(chosen.count) / \(input.count) · " + FolderSyncMessages.size(size))
          .monospacedDigit()
        if blocked > 0 {
          FileStatus(
            text: LF("Blocked: %lld", blocked), icon: "exclamationmark.triangle", color: .primary)
        }
        Spacer(minLength: 2)
        Text(
          short
            ? L("Not enough space")
            : available.map { LF("%@ available", FolderSyncMessages.size($0)) }
              ?? L("Free space unknown")
        )
        .foregroundStyle(short ? Color.red : Color.secondary)
      }.font(.callout).padding(.horizontal, 4)
      List(rows) { row in
        HStack(spacing: 8) {
          Toggle(
            "",
            isOn: Binding(
              get: { !excluded.contains(row.id) },
              set: { if $0 { excluded.remove(row.id) } else { excluded.insert(row.id) } })
          )
          .labelsHidden().accessibilityLabel(L("Include") + " " + row.name)
          VStack(alignment: .leading, spacing: 5) {
            ProjectFileLabel(
              name: row.name, path: row.source.path,
              symbol: row.stamps[""]?.folder == true ? "folder" : "doc")
            if let issue = row.issue {
              Label(L(issue), systemImage: "exclamationmark.triangle").font(.callout)
                .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            } else if row.duplicate || row.name != row.source.lastPathComponent {
              Text(
                [
                  row.duplicate ? L("Identical contents") : nil,
                  row.name != row.source.lastPathComponent ? L("Same name · Keep both") : nil,
                ].compactMap { $0 }.joined(separator: " · ")
              ).font(.callout).foregroundStyle(.secondary)
            }
          }.opacity(excluded.contains(row.id) ? 0.63 : 1)
          if row.issue != nil {
            Button(L("Choose Again…")) { replace(row) }.buttonStyle(
              WumiCapsuleChipStyle(selected: true)
            ).fixedSize()
          } else {
            FileActionIcon(L("Show in Wumi"), "folder") { FileOpenRouter.reveal(row.source) }
          }
          if replacements[row.id] != nil {
            FileActionIcon(L("Undo"), "arrow.uturn.backward") {
              replacements[row.id] = nil
              revision = UUID()
            }
          }
        }.projectFileRow()
      }.projectFileList().overlay { if busy { ProgressView() } }
      ViewThatFits(in: .horizontal) {
        HStack {
          checks
          Spacer()
          exportButton
        }
        VStack(alignment: .trailing, spacing: 8) {
          HStack {
            checks
            Spacer()
          }
          exportButton
        }
      }.disabled(busy).padding(.horizontal, 4)
    }.padding(12)
      .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: blocked)
      .onChange(of: zip) { revision = UUID() }.task(id: revision) {
        let input = input.map { original in
          guard let file = replacements[original.id] else { return original }
          return ExportItem(
            id: original.id, source: file, name: file.lastPathComponent, expected: original.expected
          )
        }
        let target = folder
        let archive = zip
        busy = true
        let work = Task.detached {
          (
            ExportItem.prepare(input, folder: target, zip: archive),
            try? target?.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
              .volumeAvailableCapacityForImportantUsage
          )
        }
        let result = await withTaskCancellationHandler(
          operation: { await work.value }, onCancel: { work.cancel() })
        if !Task.isCancelled {
          rows = result.0.filter { $0.issue != nil } + result.0.filter { $0.issue == nil }
          available = result.1
          busy = false
        }
      }
  }
  private var checks: some View {
    HStack {
      Toggle(L("Verify export"), isOn: $verify).fixedSize()
      FileActionIcon(L("Refresh"), "arrow.clockwise") { revision = UUID() }
    }
  }
  private var exportButton: some View {
    let chosen = selected
    let size = chosen.reduce(Int64(0)) { $0 + $1.bytes }
    return Button {
      guard let folder else { return }
      Self.start(chosen, folder, zip, verify)
      NSApp.windows.first { $0.identifier == windowID }?.close()
      OperationLog.shared.show()
    } label: {
      Label(L("Export and Keep Items"), systemImage: "square.and.arrow.up").padding(.horizontal, 14)
        .frame(height: 31)
    }.buttonStyle(WumiPillButtonStyle(emphasized: true)).fixedSize()
      .keyboardShortcut(.defaultAction).disabled(
        folder == nil || chosen.isEmpty || chosen.contains { $0.issue != nil }
          || available.map { $0 < size } == true)
  }
  @MainActor static func start(_ items: [ExportItem], _ dest: URL, _ zip: Bool, _ verify: Bool) {
    let log = OperationLog.shared
    let flag = OperationCenter.CancelFlag()
    let id = log.begin(zip ? "ZIP Export" : "File Export", items.map(\.source), dest) {
      flag.cancel()
    }
    Task.detached {
      let result = ExportItem.run(
        items, target: dest, zip: zip, verify: verify, stop: { flag.isCancelled }
      ) { name in
        Task { @MainActor in log.progress(id, name) }
      }
      await MainActor.run {
        log.finish(
          id, outputs: result.outputs, errors: result.errors, cancelled: result.cancelled,
          success: verify ? "Verified" : "Exported"
        ) {
          start(result.failed, dest, zip, verify)
        }
        NotificationCenter.default.post(name: .dirDeskFilesChanged, object: nil)
      }
    }
  }
}
