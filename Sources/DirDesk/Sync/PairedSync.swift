import AppKit
import DirDeskCore
import SwiftUI

@MainActor final class PaneLink {
  var roots: [UUID: URL]
  var mirroring = false
  var pending: Task<Void, Never>?
  init(_ a: PaneRuntime, _ b: PaneRuntime, _ left: URL, _ right: URL) {
    roots = [a.id: left, b.id: right]
  }
  deinit { pending?.cancel() }
}
extension TabRuntime {
  var directoryPair: (URL, URL)? {
    guard panes.count == 2, case .directory(let a) = panes[0].destination,
      case .directory(let b) = panes[1].destination
    else { return nil }
    return (a, b)
  }
  func togglePair() {
    if pair != nil {
      pair = nil
      activePane.operationMessage = nil
      return
    }
    guard let (l, r) = directoryPair else {
      NSSound.beep()
      return
    }
    pair = PaneLink(panes[0], panes[1], l, r)
    activePane.operationMessage =
      L("Linked Panes") + " · " + l.lastPathComponent + " ↔ " + r.lastPathComponent
  }
  func follow(_ source: PaneRuntime) {
    guard let link = pair, !link.mirroring else { return }
    link.pending?.cancel()
    guard directoryPair != nil, let dir = source.currentDirectory, let a = link.roots[source.id],
      let other = panes.first(where: { $0.id != source.id }), let b = link.roots[other.id],
      FileOperationCoordinator.isInside(dir, a)
    else {
      pair = nil
      source.operationMessage = L("Link paused outside the paired folders.")
      return
    }
    let dest = dir.pathComponents.dropFirst(a.pathComponents.count).reduce(b) {
      $0.appendingPathComponent($1, isDirectory: true)
    }
    let previous = other.currentDirectory
    link.pending = Task { [weak self, weak link] in
      let exists = await Task.detached {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dest.path, isDirectory: &isDir)
          && isDir.boolValue
          && FileOperationCoordinator.isInside(
            dest.resolvingSymlinksInPath(), b.resolvingSymlinksInPath())
          && FileOperationCoordinator.isInside(
            dir.resolvingSymlinksInPath(), a.resolvingSymlinksInPath())
      }.value
      guard !Task.isCancelled, let self, let link, self.pair === link,
        source.currentDirectory == dir, other.currentDirectory == previous
      else { return }
      guard exists else {
        self.pair = nil
        source.operationMessage = L("No matching folder. Link paused.")
        return
      }
      link.mirroring = true
      defer { link.mirroring = false }
      if previous?.path != dest.path { other.open(dest) }
    }
  }
  func compare() {
    guard let (l, r) = directoryPair else {
      NSSound.beep()
      return
    }
    PairedSync.show(.init(name: L("Quick Comparison"), leftURL: l, rightURL: r), quick: true)
  }
}
extension AppDelegate {
  @objc func togglePair(_ sender: Any?) { activeController?.model.activeTab.togglePair() }
  @objc func comparePair(_ sender: Any?) { activeController?.model.activeTab.compare() }
}

struct PairedSync: View {
  @State var preset: FolderSyncPreset
  @State private var analysis: FolderSyncAnalysis?
  @State private var displayed = [FolderSyncAnalysisItem]()
  @State private var selected = Set<String>()
  @State private var decisions = [String: FolderSyncConflictDecision]()
  @State private var diffOnly = true
  @State private var status = L("Comparing…")
  @State private var revision = UUID()
  @State private var running = false
  static func show(_ preset: FolderSyncPreset, quick: Bool = false) {
    FilePanels.show(
      L("Compare Folders") + " · " + (quick ? L("Quick Comparison") : preset.name),
      Self(preset: preset), width: 770, height: 530)
  }
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  @Environment(\.locale) var locale
  var body: some View {
    GeometryReader { geo in
      let narrow = geo.size.width < 650
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 6) {
          folder(preset.leftURL)
          Picker(L("Folder Sync"), selection: $preset.direction) {
            ForEach(FolderSyncDirection.allCases, id: \.self) { d in
              Text(FolderSyncMessages.directionArrow(d)).tag(d).accessibilityLabel(
                FolderSyncMessages.directionHelp(d))
            }
          }.labelsHidden().pickerStyle(.segmented).frame(width: 126).disabled(running)
          folder(preset.rightURL)
        }.fileToolbar()
        HStack {
          Toggle(L("Differences only"), isOn: $diffOnly).fixedSize()
          Spacer()
          if !narrow {
            Text(L("Size and modification date")).foregroundStyle(.secondary).font(.callout)
          }
          FileActionIcon(L("Compare Again"), "arrow.clockwise") { revision = UUID() }.disabled(
            running)
        }.padding(.horizontal, 4)
        List(displayed) { item in
          let path = item.relativePath
          let blocked =
            item.action == .skip || item.conflictReason == .typeMismatch
            || item.conflictReason == .caseCollision
          HStack(spacing: 8) {
            Toggle(
              "",
              isOn: Binding(
                get: { selected.contains(path) },
                set: { if $0 { selected.insert(path) } else { selected.remove(path) } })
            )
            .labelsHidden().accessibilityLabel(L("Sync") + " " + path).disabled(blocked)
            if narrow {
              VStack(alignment: .leading, spacing: 4) {
                Text(path).lineLimit(2).truncationMode(.middle).help(path).fontWeight(.medium)
                HStack {
                  stamp(item.left)
                  Divider().frame(height: 12)
                  stamp(item.right)
                }
                action(item, blocked)
              }
            } else {
              side(item.left, highlight: item.left != nil && item.action != .skip)
              action(item, blocked).frame(width: 164)
              side(item.right, highlight: item.right != nil && item.action != .skip)
            }
          }.projectFileRow()
        }.projectFileList().disabled(running)
          .overlay {
            if displayed.isEmpty && analysis != nil {
              Text(L("No differences")).foregroundStyle(.secondary)
            }
          }
        HStack {
          if running || (analysis == nil && status == L("Comparing…")) {
            ProgressView().controlSize(.small)
          }
          Text(status).foregroundStyle(.secondary).font(.callout).lineLimit(3).help(status)
          Spacer()
          Button {
            confirm()
          } label: {
            Text(LF("Sync (%lld)…", selected.count)).monospacedDigit().padding(.horizontal, 14)
              .frame(height: 31)
          }
          .buttonStyle(WumiPillButtonStyle(emphasized: true)).fixedSize().disabled(
            running || selected.isEmpty || analysis == nil)
        }
      }.padding(12).animation(
        WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: selected.count)
    }.onChange(of: preset.direction) { revision = UUID() }.onChange(of: diffOnly) { filter() }
      .onChange(of: locale) {
        if !running, let analysis {
          status =
            analysis.unreadableFolders.isEmpty
            ? LF("Compared: %lld", analysis.items.count) : L("Some folders could not be read.")
        }
      }
      .task(id: revision) { await analyze() }
  }
  func folder(_ url: URL) -> some View {
    ProjectFileLabel(
      name: url.lastPathComponent, path: url.deletingLastPathComponent().path, symbol: "folder")
  }
  @ViewBuilder func stamp(_ item: FolderSyncEntry?) -> some View {
    if let f = item?.fingerprint {
      Text(
        FolderSyncMessages.size(f.size) + " · "
          + f.modificationDate.formatted(.dateTime.month().day().hour().minute().locale(locale))
      ).font(.caption).foregroundStyle(.secondary)
    } else {
      Text("—").foregroundStyle(.secondary)
    }
  }
  @ViewBuilder func action(_ item: FolderSyncAnalysisItem, _ blocked: Bool) -> some View {
    let path = item.relativePath
    if blocked && item.conflictReason != nil {
      FileStatus(
        text: L("Conflict") + " · " + L("Skip"), icon: "exclamationmark.triangle", color: .primary)
    } else if item.action == .conflict {
      Picker(
        L("Conflict"),
        selection: Binding(get: { decisions[path] ?? .skip }, set: { decisions[path] = $0 })
      ) {
        Text(L("Skip")).tag(FolderSyncConflictDecision.skip)
        Text(L("Keep Left")).tag(FolderSyncConflictDecision.keepLeft)
        Text(L("Keep Right")).tag(FolderSyncConflictDecision.keepRight)
        Text(L("Keep Both")).tag(FolderSyncConflictDecision.keepBoth)
      }.labelsHidden().frame(maxWidth: 158)
    } else {
      let left = item.action == .copyToLeft || item.action == .updateLeft
      FileStatus(
        text: symbol(item), icon: blocked ? "minus" : left ? "arrow.left" : "arrow.right",
        color: blocked ? .secondary : .accentColor)
    }
  }
  func side(_ item: FolderSyncEntry?, highlight: Bool) -> some View {
    VStack(alignment: .leading) {
      Text(item?.relativePath ?? "—").fontWeight(highlight ? .medium : .regular).lineLimit(2)
        .truncationMode(.middle)
      stamp(item)
    }.frame(maxWidth: .infinity, alignment: .leading).padding(5).help(item?.relativePath ?? "—")
  }
  func symbol(_ i: FolderSyncAnalysisItem) -> String {
    switch i.action {
    case .copyToRight, .copyToLeft: return L("Copy")
    case .updateRight, .updateLeft: return L("Update File")
    case .conflict: return L("Conflict")
    case .skip:
      return FolderSyncPresentation.isIdentical(i, tolerance: preset.modificationTimeTolerance)
        ? L("Matching metadata") : L("Skip")
    }
  }
  func filter() {
    let all = analysis?.items ?? []
    displayed =
      diffOnly
      ? all.filter {
        !FolderSyncPresentation.isIdentical($0, tolerance: preset.modificationTimeTolerance)
      } : all
  }
  func analyze() async {
    analysis = nil
    displayed = []
    selected = []
    decisions = [:]
    status = L("Comparing…")
    let p = preset
    let worker = Task.detached {
      try FolderSyncService.analyze(preset: p, isCancelled: { Task.isCancelled })
    }
    do {
      let value = try await withTaskCancellationHandler(
        operation: { try await worker.value }, onCancel: { worker.cancel() })
      guard !Task.isCancelled else { return }
      analysis = value
      filter()
      status =
        value.unreadableFolders.isEmpty
        ? LF("Compared: %lld", value.items.count) : L("Some folders could not be read.")
    } catch { if !Task.isCancelled { status = FolderSyncMessages.message(error) } }
  }
  func confirm() {
    guard var plan = analysis, plan.preset.direction == preset.direction else { return }
    let choices = decisions
    plan.items = plan.items.filter { selected.contains($0.relativePath) }
    guard
      !plan.items.contains(where: {
        $0.action == .conflict && (choices[$0.relativePath] ?? .skip) == .skip
      })
    else {
      status = L("Resolve or deselect conflicts.")
      return
    }
    let alert = NSAlert()
    alert.messageText = LF("Sync selected items (%lld)?", plan.items.count)
    let arrow =
      preset.direction == .updateRight ? " → " : preset.direction == .updateLeft ? " ← " : " ⇄ "
    let updates = plan.items.filter { $0.left != nil && $0.right != nil }
    alert.informativeText =
      preset.leftURL.path + arrow + preset.rightURL.path + "\n"
      + LF("Updates or conflicts: %lld", updates.count) + "\n"
      + updates.prefix(8).map(\.relativePath).joined(separator: "\n")
    alert.addButton(withTitle: L("Sync"))
    alert.addButton(withTitle: L("Cancel"))
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    running = true
    status = L("Syncing…")
    let p = plan.preset
    let flag = FolderSyncCancelFlag()
    let log = OperationLog.shared
    let target = p.direction == .updateLeft ? p.leftURL : p.rightURL
    let job = log.begin(
      "Selective Sync", [p.direction == .updateLeft ? p.rightURL : p.leftURL], target
    ) {
      flag.cancel()
    }
    let confirmed = plan
    Task {
      let result = await Task.detached {
        Result {
          try FolderSyncService.apply(
            confirmed, decisions: choices,
            progress: { progress in
              Task { @MainActor in log.progress(job, progress.currentRelativePath ?? "") }
            }, isCancelled: { flag.isCancelled })
        }
      }.value
      log.sync(job, result, target: target) { Self.show(p) }
      running = false
      NotificationCenter.default.post(name: .dirDeskFilesChanged, object: nil)
      await analyze()
      switch result {
      case .success(let s):
        status =
          s.outcome == .completed ? L("Sync completed") : L("Sync incomplete. See File Operations.")
      case .failure(let e): status = FolderSyncMessages.message(e)
      }
    }
  }
}
