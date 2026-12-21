import AppKit
import Combine
import DirDeskCore
import SwiftUI

@MainActor
final class ActivityCenter: ObservableObject {
  static let shared = ActivityCenter()
  struct Ledger: Codable {
    var schema = 1
    var bindings: [AgentBinding] = []
    // Optional v1 additions. Older, explicitly selected bindings always take precedence.
    var automatic: [AgentBinding]?
    var excluded: Set<AgentSessionViewModel.ID>?
    var activeBindings: [AgentBinding] {
      guard let excluded, !excluded.isEmpty else { return bindings }
      return bindings.filter { !excluded.contains(.init(source: $0.source, session: $0.session)) }
    }
    mutating func retainDelivery(_ binding: AgentBinding) {
      guard !bindings.contains(where: { $0.id == binding.id }),
        automatic?.contains(where: { $0.id == binding.id }) != true
      else { return }
      var saved = automatic ?? []
      saved.removeAll { $0.source == binding.source && $0.session == binding.session }
      saved.append(binding)
      automatic = saved
    }
    var history: [Delivery] = []
    var reviews: [String: String] = [:]
    var manual: [Delivery]?
    var archived: [String: UUID]?
    var lastConfirmed: [UUID: Date]?
  }
  @Observable final class Work {
    var presentation = AgentWorkPresentation()
    var projects = [UUID: AgentWorkPresentation.Project]()
    var banner: AgentTransitionBanner?
  }
  let work = Work()
  let projectLinks: AgentProjectLinkStore
  private var timeline = AgentWorkTimeline()
  private var reader = AgentActivityReader()
  private var lastSessions = [AgentSessionViewModel]()
  private var expiry: Task<Void, Never>?
  private var toastExpiry: Task<Void, Never>?
  private let sources: AgentSources
  private var projectChanges: AnyCancellable?
  private var folders = AgentProjectIndex.Folders()
  private let file: URL
  @Published private(set) var ledger = Ledger()
  @Published var message = ""
  @Published var enabled = UserDefaults.standard.bool(forKey: "WumiActivityEnabled")
  @Published var compact = UserDefaults.standard.bool(forKey: "WumiActivityCompact")
  private var previews = Set<URL>()
  func clearPreviews() {
    for dir in previews { try? FileManager.default.removeItem(at: dir) }
    previews.removeAll()
  }
  private var loading = false
  private var queued = Set<ActivityWatch.Change>()
  private var failed = false
  private var recorded = Set<Delivery>()
  private lazy var watch = ActivityWatch { [weak self] ids in self?.enqueue(ids) }
  private var generation = 0
  var delegate: AppDelegate? { NSApp.delegate as? AppDelegate }

  init(
    file: URL = ApplicationSupport.directory.appendingPathComponent("DirDesk/Activity-v1.json"),
    sources: AgentSources = .local
  ) {
    self.file = file
    self.sources = sources
    projectLinks = AgentProjectLinkStore(
      file: file.deletingLastPathComponent().appendingPathComponent("AgentProjects-v1.json"),
      home: sources.home)
    projectLinks.changed = { [weak self] in self?.enqueue([.projects]) }
    if FileManager.default.fileExists(atPath: file.path) {
      do {
        let value = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: file))
        guard value.schema == 1 else { throw Delivery.Issue.invalid }
        ledger = value
        recorded = Set(value.history)
      } catch {
        failed = true
        message = "活动记录不可读，已暂停写入"
      }
    }
  }
  func persist(_ edit: (inout Ledger) -> Void) {
    guard !failed else { return }
    var next = ledger
    edit(&next)
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      if next.history.count != ledger.history.count { recorded = Set(next.history) }
      ledger = next
    } catch { message = "活动记录保存失败" }
  }
  func toggle() {
    enabled.toggle()
    if !enabled { UsageDashboard.shared.stop() }
    UserDefaults.standard.set(enabled, forKey: "WumiActivityEnabled")
    StatusItemController.shared.install(delegate: delegate)
    restart()
  }
  func restart() {
    generation += 1
    queued.removeAll()
    watch.replace(enabled ? ledger.activeBindings : [], discovery: enabled ? sources : nil)
    guard enabled else {
      projectChanges = nil
      folders = [:]
      expiry?.cancel()
      toastExpiry?.cancel()
      work.banner = nil
      timeline = .init()
      lastSessions = []
      reader = .init()
      work.presentation = .init()
      work.projects = [:]
      return
    }
    if self === ActivityCenter.shared {
      if projectChanges == nil {
        let library = NamedWorkspaceLibrary.shared
        let projects = ProjectLibrary.shared
        folders = AgentProjectIndex.folders(library.workspaces, projects.storage)
        projectChanges = library.$workspaces.combineLatest(projects.$storage)
          .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
          .sink { [weak self] workspaces, storage in
            self?.updateProjects(AgentProjectIndex.folders(workspaces, storage))
          }
      }
      UsageDashboard.shared.startQuota()
      UsageDashboard.shared.refresh()
    }
    refresh()
  }

  func updateProjects(_ next: AgentProjectIndex.Folders) {
    guard next != folders else { return }
    folders = next
    enqueue([.projects])
  }

  func refresh(verifyDeliveries: Bool = true) {
    var changes = Set(AgentBinding.Source.allCases.map(ActivityWatch.Change.catalog))
    if verifyDeliveries {
      changes.formUnion(reader.readings.compactMap { $0.binding.map { .delivery($0.id) } })
    }
    enqueue(changes)
  }

  private func enqueue(_ changes: Set<ActivityWatch.Change>) {
    guard enabled else { return }
    queued.formUnion(changes)
    guard !loading, !queued.isEmpty else { return }
    watch.attachMissing()
    let batch = queued
    let token = generation
    let prior = reader
    let bindings = ledger.activeBindings
    let retained = ledger.automatic ?? []
    let excluded = ledger.excluded ?? []
    let folders = folders
    let links = projectLinks.rules
    let manual = ledger.manual ?? []
    let sources = sources
    queued.removeAll()
    loading = true
    Task {
      let result = await Task.detached(priority: .utility) {
        var next = prior
        next.refresh(
          sources: sources, bindings: bindings, manual: manual, changes: batch, folders: folders,
          retained: retained, excluded: excluded, links: links)
        return next
      }.value
      loading = false
      defer { if !queued.isEmpty { enqueue([]) } }
      guard enabled, token == generation else { return }
      reader = result
      watch.updateDiscovered(result.readings, sources: sources)
      guard prior.readings != result.readings else { return }
      var stamps = ledger.lastConfirmed ?? [:]
      var fresh = [Delivery]()
      var newLinks = [AgentBinding]()
      let stored = Set(bindings.map(\.id) + retained.map(\.id))
      for row in result.readings {
        guard let binding = row.binding else { continue }
        if !stored.contains(binding.id) {
          guard !row.deliveries.isEmpty else { continue }
          newLinks.append(binding)
        }
        if row.status.phase != .unknown, let stamp = row.status.timestamp {
          stamps[binding.id] = stamp
        }
        fresh += row.deliveries.filter { !recorded.contains($0) }
      }
      if !newLinks.isEmpty || !fresh.isEmpty || stamps != (ledger.lastConfirmed ?? [:]) {
        persist {
          for link in newLinks { $0.retainDelivery(link) }
          $0.history += fresh
          $0.lastConfirmed = stamps
        }
      }
      present()
    }
  }

  private func present() {
    expiry?.cancel()
    let sessions = timeline.project(
      reader.readings, reviews: ledger.reviews, lastConfirmed: ledger.lastConfirmed ?? [:])
    if let deadline = timeline.deadline {
      expiry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
        guard !Task.isCancelled else { return }
        self?.present()
      }
    }
    guard sessions != lastSessions || !timeline.arrivals.isEmpty else { return }
    lastSessions = sessions
    let model = AgentWorkPresentation(sessions)
    guard model.sessions != work.presentation.sessions || !timeline.arrivals.isEmpty else { return }
    work.presentation = model
    if work.projects != model.projects { work.projects = model.projects }
    let arrivals = model.sessions.filter { timeline.arrivals.contains($0.id) }
    if let first = arrivals.first {
      let kind: AgentTransitionBanner.Kind =
        first.state == .failed ? .failed : first.state == .waiting ? .waiting : .completed
      work.banner = AgentTransitionBanner(
        sessionID: first.id, kind: kind, title: first.fullTitle, detail: first.detailText)
      toastExpiry?.cancel()
      toastExpiry = Task { [weak self] in
        try? await Task.sleep(for: .seconds(8))
        if !Task.isCancelled { self?.work.banner = nil }
      }
    } else if let banner = work.banner {
      let state = model.byID[banner.sessionID]?.state
      if state
        != (banner.kind == .failed ? .failed : banner.kind == .waiting ? .waiting : .completed)
      {
        work.banner = nil
      } else if let updated = model.byID[banner.sessionID], updated.fullTitle != banner.title {
        work.banner?.title = updated.fullTitle
      }
    }
    if self === ActivityCenter.shared {
      StatusItemController.shared.updateIcon(
        completion: arrivals.contains { $0.state == .completed })
    }
  }

  func acknowledge(_ session: AgentSessionViewModel) {
    guard work.presentation.byID[session.id] == session else { return }
    timeline.acknowledge(session)
    present()
  }

  func openSession(_ id: AgentSessionViewModel.ID) {
    guard work.presentation.byID[id] != nil else { return }
    if id.source == .codex { returnToCodex(id.session) } else { open(id.source) }
  }

  func setAssociation(_ id: AgentSessionViewModel.ID, enabled: Bool) {
    persist {
      var excluded = $0.excluded ?? []
      if enabled {
        excluded.remove(id)
      } else {
        excluded.insert(id)
      }
      $0.excluded = excluded
    }
    restart()
  }

  private func current(_ binding: AgentBinding) -> Bool {
    let id = AgentSessionViewModel.ID(source: binding.source, session: binding.session)
    return enabled && ledger.excluded?.contains(id) != true
      && work.presentation.byID[id]?.binding == binding
  }

  func attach(_ url: URL, to b: AgentBinding) {
    let path = url.standardizedFileURL.path
    let prefix = b.root.path + "/"
    guard url.isFileURL else { return }
    if !path.hasPrefix(prefix) {
      let alert = NSAlert()
      alert.messageText = "关联项目外的单个文件？"
      alert.informativeText = "仅核对 " + url.lastPathComponent + " 的当前版本，不监听它所在的目录。"
      alert.addButton(withTitle: "关联此文件")
      alert.addButton(withTitle: "取消")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    Task {
      do {
        let item = try await Task.detached {
          try path.hasPrefix(prefix)
            ? Delivery.manual(b, path: String(path.dropFirst(prefix.count)))
            : Delivery.external(b, url: url)
        }.value
        guard current(b) else { return }
        persist {
          $0.retainDelivery(b)
          var items = $0.manual ?? []
          items.removeAll { $0.binding == b.id && $0.path == item.path }
          items.append(item)
          $0.manual = items
        }
        enqueue([.delivery(b.id)])
      } catch { message = "文件不可用或超出大小限制" }
    }
  }
  func assign(_ binding: AgentBinding, project: UUID?) {
    guard let index = ledger.bindings.firstIndex(where: { $0.id == binding.id }) else { return }
    persist { $0.bindings[index].project = project }
    restart()
  }
  func archiveRecord(_ item: Delivery) -> FileTransitItem? {
    guard let id = ledger.archived?[item.id] else { return nil }
    return FileTransitStore.shared.items.first { $0.id == id && $0.isManaged }
  }
  func previous(_ item: Delivery) -> Delivery? {
    ledger.history.last { $0.binding == item.binding && $0.path == item.path && $0.id != item.id }
  }
  func review(_ d: Delivery) -> String { ledger.reviews[d.id] ?? "待验收" }
  func perform(_ action: String, _ d: Delivery, _ b: AgentBinding) {
    Task { [self] in
      do {
        guard d.binding == b.id else { return }
        let archived = action == "历史预览" ? archiveRecord(d) : nil
        let managedRoot = FileTransitStore.shared.managedRoot
        let data = try await Task.detached {
          if let archived { return try d.verifiedArchive(archived, managedRoot: managedRoot) }
          return try d.verifiedData(root: b.root)
        }.value
        guard current(b)
        else { return }
        let url = d.url(root: b.root)
        switch action {
        case "已验收", "需修改":
          persist { $0.reviews[d.id] = action }
          present()
        case "中转":
          let store = FileTransitStore.shared
          guard !store.isReadOnly else { throw Delivery.Issue.unavailable }
          let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
          let copy = dir.appendingPathComponent(url.lastPathComponent)
          try data.write(to: copy, options: .atomic)
          store.collection = b.project
          store.importVerifiedCopy(copy, project: b.project) { [weak self] id in
            self?.persist {
              if $0.archived == nil { $0.archived = [:] }
              $0.archived?[d.id] = id
            }
          }
          FloatingFilesController.shared.showStaging()
        case "定位":
          let folder = url.deletingLastPathComponent()
          guard let c = delegate?.activeController ?? delegate?.newWindow(directory: folder) else {
            return
          }
          c.navigateActivePane(to: folder)
          c.activePane.select(urls: [url])
          activateApp()
          c.window?.makeKeyAndOrderFront(nil)
        default:
          let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wumi-preview-" + UUID().uuidString)
          try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
          let copy = dir.appendingPathComponent(url.lastPathComponent)
          try data.write(to: copy, options: .atomic)
          previews.insert(dir)
          NotificationCenter.default.post(name: .dirDeskShowSuperPreview, object: copy)
        }
      } catch {
        message = action == "历史预览" ? "旧版原件不可用，仅保留版本和验收记录" : "该版本已变化或无法读取，请重新核对"
        refresh()
      }
    }
  }
  /// Project navigation must not replace a pane in a saved dynamic workspace.
  func revealProject(_ session: AgentSessionViewModel) {
    guard enabled, let folder = session.projectDirectory, let delegate,
      work.presentation.byID[session.id]?.projectDirectory == folder else { return }
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory),
      directory.boolValue, FileManager.default.isReadableFile(atPath: folder.path),
      folder.resolvingSymlinksInPath().path == folder.path
    else {
      message = "项目目录当前不可用"
      return
    }
    let controller: WorkspaceController
    if let active = delegate.activeController, Self.openProjectDirectory(folder, in: active) {
      controller = active
    } else {
      controller = delegate.newWindow(directory: folder)
    }
    StatusItemController.shared.hide()
    activateApp()
    controller.window?.makeKeyAndOrderFront(nil)
  }

  static func openProjectDirectory(_ folder: URL, in controller: WorkspaceController) -> Bool {
    let model = controller.model
    for tab in model.tabs where tab.namedWorkspaceID == nil {
      if let pane = tab.panes.first(where: { $0.currentDirectory?.standardizedFileURL.path == folder.path }) {
        model.selectTab(tab.id)
        controller.activate(pane: pane)
        return true
      }
    }
    return model.newTab(directory: folder) != nil
  }

  func revealTask(_ binding: AgentBinding) {
    guard binding.root.isFileURL, FileManager.default.isReadableFile(atPath: binding.root.path)
    else {
      message = "项目目录当前不可用"
      return
    }
    if let controller = delegate?.activeController ?? delegate?.newWindow(directory: binding.root) {
      if let id = binding.project,
        NamedWorkspaceLibrary.shared.workspaces.contains(where: { $0.id == id })
      {
        controller.openNamedWorkspace(id)
      } else {
        controller.navigateActivePane(to: binding.root)
      }
      StatusItemController.shared.hide()
      activateApp()
      controller.window?.makeKeyAndOrderFront(nil)
    }
  }

  private func returnToCodex(_ session: UUID) {
    guard
      let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex"),
      let link = URL(string: "codex://threads/" + session.uuidString.lowercased())
    else {
      message = "未找到 Codex Desktop"
      return
    }
    StatusItemController.shared.hide()
    NSWorkspace.shared.open([link], withApplicationAt: app, configuration: .init()) {
      [weak self] _, error in
      if error != nil { Task { @MainActor in self?.message = "会话跳转失败，请打开应用" } }
    }
  }
  func open(_ source: AgentBinding.Source) {
    let identifier = source == .codex ? "com.openai.codex" : "com.google.antigravity"
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
      StatusItemController.shared.hide()
      NSWorkspace.shared.openApplication(at: url, configuration: .init())
    } else {
      message = "未找到 " + source.rawValue
    }
  }
}

struct DeliveryActions: View {
  @ObservedObject var center: ActivityCenter
  let item: Delivery
  let binding: AgentBinding
  @State private var hoveringMenu = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var statusColor: Color {
    switch center.review(item) {
    case "已验收": return Color(nsColor: .systemGreen)
    case "需修改": return Color(nsColor: .systemRed)
    default: return Color(nsColor: .systemOrange)
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    let state = center.review(item)
    HStack(spacing: 6) {
      Button {
        center.perform("预览", item, binding)
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "doc")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          Text((item.path as NSString).lastPathComponent)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .buttonStyle(
        WumiInteractiveButtonStyle(cornerRadius: 6, horizontalPadding: 4, verticalPadding: 2))

      if item.turn == "manual" {
        Text("手动")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1.5)
          .background(Capsule().fill(Color.primary.opacity(dark ? 0.08 : 0.055)))
      }

      Spacer(minLength: 4)

      Text(state)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(statusColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(statusColor.opacity(dark ? 0.16 : 0.12)))
        .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: state)

      Menu {
        ForEach(["预览", "定位", "中转", "已验收", "需修改"], id: \.self) { action in
          Button(action) { center.perform(action, item, binding) }
        }
        Divider()
        Text("SHA256 " + String(item.digest.prefix(12)))
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(hoveringMenu ? .primary : .secondary)
          .frame(width: 22, height: 22)
          .background(Circle().fill(Color.primary.opacity(hoveringMenu ? 0.09 : 0)))
          .contentShape(Circle())
          .animation(WumiMotion.micro, value: hoveringMenu)
          .onHover { hoveringMenu = $0 }
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
    }
  }
}

struct FileActivitySection: View {
  let url: URL
  @ObservedObject var center = ActivityCenter.shared
  @State private var hoveringLink = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    if center.enabled {
      let dark = colorScheme == .dark
      let linked = center.work.presentation.files[url.standardizedFileURL] ?? []
      let disabled = center.work.presentation.bindings.isEmpty
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Agent 交付")
            .font(.system(size: 13, weight: .bold))
          Spacer()
          Menu {
            ForEach(center.work.presentation.bindings, id: \.id) { b in
              let id = AgentSessionViewModel.ID(source: b.source, session: b.session)
              let name = center.work.presentation.byID[id]?.fullTitle ?? String(b.session.uuidString.suffix(8))
              Button(b.source.rawValue + " · " + name) {
                center.attach(url, to: b)
              }
            }
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "link.badge.plus")
                .font(.system(size: 10.5))
              Text("关联任务")
                .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(disabled ? Color.secondary : Color.accentColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
              Capsule()
                .fill(
                  (disabled ? Color.primary : Color.accentColor)
                    .opacity(
                      hoveringLink && !disabled ? (dark ? 0.22 : 0.16) : (dark ? 0.14 : 0.10))
                )
            )
            .animation(WumiMotion.micro, value: hoveringLink)
            .onHover { hoveringLink = $0 }
          }
          .menuStyle(.button)
          .buttonStyle(.plain)
          .menuIndicator(.hidden)
          .fixedSize()
          .disabled(disabled)
        }

        ForEach(linked, id: \.1.id) { row, d in
          if let binding = row.binding {
            HStack(spacing: 0) {
              AgentStateRail(state: row.state, hasPendingReview: center.review(d) == "待验收")
                .padding(.vertical, 6)
                .padding(.leading, 4)

              VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                  Image(
                    nsImage: AgentBarRenderer.mark(
                      binding.source == .codex ? .codex : .gravity,
                      height: 14
                    )
                  )
                  .interpolation(.high)
                  Text(binding.source.rawValue)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                  AgentStateBadge(state: row.state, confidence: row.confidence)
                }
                Text(verbatim: row.sessionLabel)
                  .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  .truncationMode(.middle).help(row.fullTitle)
                DeliveryActions(center: center, item: d, binding: binding)
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 7)
            }
            .background(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(dark ? 0.05 : 0.035))
            )
            .overlay(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.hairline(dark: dark), lineWidth: 0.5)
            )
          }
        }
      }
    }
  }
}
