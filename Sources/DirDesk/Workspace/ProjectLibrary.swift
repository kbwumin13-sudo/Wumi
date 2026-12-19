import AppKit
import Combine
import DirDeskCore
import SwiftUI

@MainActor
final class ProjectLibrary: ObservableObject {
  static let shared = ProjectLibrary()
  struct Scene: Codable {
    let window: UUID
    let tabs: [WorkspaceTab]
    let active: UUID
    let saved: Date
  }
  enum Resource: Codable, Hashable {
    case folder(URL)
    case document(URL)
    case application(String)
    case page(URL)
    var icon: String {
      switch self {
      case .folder: return "folder"
      case .application: return "app"
      case .page: return "globe"
      case .document: return "doc"
      }
    }
    var detail: String {
      switch self {
      case .document(let u), .folder(let u): return u.path
      case .application(let id): return id
      case .page(let u): return u.absoluteString
      }
    }
    var title: String {
      switch self {
      case .folder(let u), .document(let u): return u.lastPathComponent
      case .application(let id): return id
      case .page(let u): return u.host ?? u.absoluteString
      }
    }
  }
  struct Project: Codable {
    var resources: [Resource] = []
    var transit: Set<UUID>?
    var disabled: Set<Resource>?
    var template: Scene?
    var scenes: [UUID: Scene] = [:]
    var preferredWindow: UUID?
  }
  struct Storage: Codable {
    var schema = 1
    var projects: [UUID: Project] = [:]
  }
  private let file: URL
  @Published private(set) var storage = Storage()
  @Published var results: [Resource: String] = [:]
  @Published var warning = ""
  private(set) var readOnly = false
  private var active: Set<Resource> = []
  // NSURL may cache resource values across an atomic replacement.
  // Read the current directory entry, without following a replacement symlink.
  private struct DocumentKey: Hashable {
    let device: dev_t
    let inode: ino_t
    let created: Int
    let nanos: Int
    init?(_ url: URL) {
      var info = stat()
      guard url.isFileURL, url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
        info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 == 0,
        info.st_flags & UInt32(SF_DATALESS) == 0
      else { return nil }
      device = info.st_dev
      inode = info.st_ino
      created = info.st_birthtimespec.tv_sec
      nanos = info.st_birthtimespec.tv_nsec
    }
  }
  private var acceptedDocuments: [URL: DocumentKey] = [:]
  init(file: URL = ApplicationSupport.directory.appendingPathComponent("DirDesk/Projects-v1.json"))
  {
    self.file = file
    guard FileManager.default.fileExists(atPath: file.path) else { return }
    do {
      let value = try JSONDecoder().decode(Storage.self, from: Data(contentsOf: file))
      guard value.schema == 1 else { throw Delivery.Issue.invalid }
      storage = value
    } catch {
      readOnly = true
      warning = "项目附加记录损坏，已停止写入"
    }
  }
  private var focused: [UUID: UUID] = [:]
  func claim(_ project: UUID, window: UUID) { focused[project] = window }

  @discardableResult
  func change(_ id: UUID, _ edit: (inout Project) -> Void) -> Bool {
    guard !readOnly else { return false }
    var next = storage
    edit(&next.projects[id, default: Project()])
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      storage = next
      warning = ""
      return true
    } catch {
      warning = "项目记录未能保存"
      return false
    }
  }
  @discardableResult
  func save(_ model: WorkspaceModel, manual: Bool = false, project: UUID? = nil) -> Bool {
    guard
      let id = project ?? model.tabs.first(where: { $0.id == model.activeTabID })?.namedWorkspaceID,
      let w = NamedWorkspaceLibrary.shared.workspaces.first(where: { $0.id == id })
    else { return true }
    guard manual || w.saveMode == .dynamic else { return true }
    let tabs = model.tabs.filter { $0.namedWorkspaceID == id }.map(\.state)
    guard let first = tabs.first else { return true }
    let state = storage.projects[id]
    let old = state?.scenes[model.windowID]
    let active =
      tabs.first(where: { $0.id == model.activeTabID })?.id ?? tabs.first(where: {
        $0.id == old?.active
      })?.id ?? first.id
    let preferred = focused[id] == model.windowID || state?.preferredWindow == nil
    if !manual && old?.tabs == tabs && old?.active == active
      && (!preferred || state?.preferredWindow == model.windowID)
    {
      return true
    }
    let scene = Scene(window: model.windowID, tabs: tabs, active: active, saved: Date())
    return change(id) {
      if manual { $0.template = scene }
      if w.saveMode == .dynamic {
        $0.scenes[model.windowID] = scene
        if preferred { $0.preferredWindow = model.windowID }
      }
    }
  }
  func states(_ w: NamedWorkspaceLibrary.Workspace, window: UUID) -> ([WorkspaceTab], Int) {
    let p = storage.projects[w.id]
    let preferred = p?.preferredWindow.flatMap { p?.scenes[$0] }
    let scene =
      w.saveMode == .dynamic
      ? p?.scenes[window] ?? preferred ?? p?.scenes.values.max(by: { $0.saved < $1.saved })
        ?? p?.template
      : p?.template
    let tabs = scene?.tabs ?? [w.tab]
    let safe = tabs.filter { !$0.panes.isEmpty }
    return (
      safe.map { $0.reopened(in: w.id) }, safe.firstIndex(where: { $0.id == scene?.active }) ?? 0
    )
  }

  func duplicate(_ source: UUID, to id: UUID) {
    guard let existing = storage.projects[source] else { return }
    change(id) { copy in
      copy.resources = existing.resources
      copy.disabled = existing.disabled
      if let original = existing.template ?? existing.scenes.values.max(by: { $0.saved < $1.saved })
      {
        let index = original.tabs.firstIndex(where: { $0.id == original.active }) ?? 0
        let tabs = original.tabs.map { $0.reopened(in: id) }
        if tabs.indices.contains(index) {
          copy.template = Scene(window: UUID(), tabs: tabs, active: tabs[index].id, saved: Date())
        }
      }
    }
  }
  func start(_ id: UUID, controller: WorkspaceController, failedOnly: Bool = false) {
    guard let project = storage.projects[id] else { return }
    var files = Set<DocumentKey>()
    for resource in project.resources where project.disabled?.contains(resource) != true {
      if failedOnly && results[resource] != "失败" { continue }
      if case .document(let url) = resource, let key = DocumentKey(url),
        !files.insert(key).inserted
      {
        results[resource] = "同一文件"
        continue
      }
      launch(resource, controller: controller, project: id)
    }
  }
  func add(_ resources: [Resource], to id: UUID) {
    change(id) { p in
      for r in resources where !p.resources.contains(r) { p.resources.append(r) }
    }
  }
  func addFiles(_ urls: [URL], to id: UUID) {
    let entries = urls.compactMap { u -> Resource? in
      guard u.isFileURL else { return nil }
      let url = u.standardizedFileURL
      if url.pathExtension.lowercased() == "app" {
        return Bundle(url: url)?.bundleIdentifier.map(Resource.application)
      }
      return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        ? .folder(url) : .document(url)
    }
    add(entries, to: id)
  }
  func pick(_ id: UUID, application: Bool = false) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = !application
    panel.allowsMultipleSelection = true
    if application {
      panel.directoryURL = URL(fileURLWithPath: "/Applications")
      panel.allowedContentTypes = [.applicationBundle]
    }
    if panel.runModal() == .OK { addFiles(panel.urls, to: id) }
  }
  func remove(_ r: Resource, from id: UUID) {
    change(id) {
      $0.resources.removeAll { $0 == r }
      $0.disabled?.remove(r)
    }
  }
  func replace(_ old: Resource, with replacement: Resource, in id: UUID) {
    guard old != replacement, storage.projects[id]?.resources.contains(replacement) != true else {
      return
    }
    if change(
      id,
      { project in
        guard let i = project.resources.firstIndex(of: old) else { return }
        project.resources[i] = replacement
        if project.disabled?.remove(old) != nil { project.disabled?.insert(replacement) }
      })
    {
      results[replacement] = nil
    }
  }
  func repair(_ old: Resource, in id: UUID) {
    let panel = NSOpenPanel()
    panel.message = "重新定位 " + old.title + "，取消会保留原位置"
    let replacement: Resource
    switch old {
    case .folder:
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      guard panel.runModal() == .OK, let u = panel.url else { return }
      replacement = .folder(u)
    case .document:
      guard panel.runModal() == .OK, let u = panel.url else { return }
      replacement = .document(u)
    case .application:
      panel.allowedContentTypes = [.applicationBundle]
      guard panel.runModal() == .OK, let u = panel.url, let key = Bundle(url: u)?.bundleIdentifier
      else { return }
      replacement = .application(key)
    case .page(let u):
      let alert = NSAlert()
      alert.messageText = "重新指定 HTTPS 网页"
      let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
      field.stringValue = u.absoluteString
      alert.accessoryView = field
      alert.addButton(withTitle: "保存")
      alert.addButton(withTitle: "取消")
      guard alert.runModal() == .alertFirstButtonReturn, let page = URL(string: field.stringValue),
        page.scheme == "https", page.host != nil, page.user == nil, page.password == nil
      else { return }
      replacement = .page(page)
    }
    replace(old, with: replacement, in: id)
  }

  #if DEBUG || WUMI_ACCEPTANCE
    var openForValidation: ((URL) -> Bool)?
  #else
    private var openForValidation: ((URL) -> Bool)? { nil }
  #endif

  private var loadingFolders: [Resource: AnyCancellable] = [:]

  private func trackFolder(_ url: URL, in pane: PaneRuntime) {
    let resource = Resource.folder(url)
    if pane.loadState == .loaded {
      loadingFolders[resource] = nil
      results[resource] = "已定位"
      return
    }
    guard loadingFolders[resource] == nil else { return }
    results[resource] = "正在载入"
    loadingFolders[resource] = pane.$loadState
      .filter { $0 != .idle && $0 != .loading }
      .first()
      .timeout(.seconds(5), scheduler: DispatchQueue.main)
      .replaceEmpty(with: .failed("载入超时"))
      .receive(on: DispatchQueue.main)
      .sink { [weak self, weak pane] state in
        guard let self else { return }
        self.loadingFolders[resource] = nil
        let same = pane?.currentDirectory?.standardizedFileURL == url.standardizedFileURL
        self.results[resource] = same && state == .loaded ? "已定位" : "失败"
      }
  }

  func launch(
    _ r: Resource, controller: WorkspaceController, explicit: Bool = false, project: UUID? = nil
  ) {
    guard !active.contains(r) else { return }
    let ws = NSWorkspace.shared
    let url: URL
    var identity: DocumentKey?
    switch r {
    case .folder(let u):
      var isDirectory: ObjCBool = false
      guard u.isFileURL, FileManager.default.fileExists(atPath: u.path, isDirectory: &isDirectory),
        isDirectory.boolValue
      else {
        results[r] = "失败"
        return
      }
      if let tab = controller.model.tabs.first(where: {
        $0.panes.contains(where: {
          $0.currentDirectory?.standardizedFileURL == u.standardizedFileURL
        })
      }),
        let pane = tab.panes.first(where: {
          $0.currentDirectory?.standardizedFileURL == u.standardizedFileURL
        })
      {
        if explicit {
          controller.model.selectTab(tab.id)
          tab.activePaneID = pane.id
        }
        if pane.loadState == .idle { pane.load() }
        if case .failed = pane.loadState { pane.load() }
        trackFolder(u, in: pane)
      } else if FileManager.default.isReadableFile(atPath: u.path),
        let tab = controller.model.newTab(directory: u, activate: explicit)
      {
        if let project { tab.namedWorkspaceID = project }
        let pane = tab.activePane
        if pane.loadState == .idle { pane.load() }
        trackFolder(u, in: pane)
      } else {
        results[r] = "失败"
      }
      return
    case .application(let id):
      if !explicit, results[r] == "系统已受理",
        openForValidation != nil
          || !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
      {
        return
      }
      if openForValidation == nil,
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first
      {
        results[r] = explicit && app.activate() ? "已定位" : "已运行"
        return
      }
      guard let u = ws.urlForApplication(withBundleIdentifier: id) else {
        results[r] = "失败"
        return
      }
      url = u
    case .document(let u):
      guard u.isFileURL, FileManager.default.isReadableFile(atPath: u.path),
        let key = DocumentKey(u),
        [
          "pdf", "doc", "docx", "xlsx", "pptx", "txt", "md", "png", "jpg", "jpeg", "pages",
          "numbers", "key",
        ].contains(u.pathExtension.lowercased())
      else {
        results[r] = "失败"
        return
      }
      identity = key
      if !explicit, acceptedDocuments[u] == key, results[r] == "系统已受理" { return }
      url = u
    case .page(let u):
      guard u.scheme == "https", u.host != nil, u.user == nil, u.password == nil else {
        results[r] = "失败"
        return
      }
      url = u
    }
    if case .page = r, !explicit, results[r] == "系统已受理" { return }
    let documentID = identity
    if let sink = openForValidation {
      let success = sink(url)
      if success, let documentID { acceptedDocuments[url] = documentID }
      results[r] = success ? "系统已受理" : "失败"
      return
    }
    active.insert(r)
    results[r] = "正在请求"
    ws.open(url, configuration: .init()) { [weak self] _, error in
      DispatchQueue.main.async {
        self?.active.remove(r)
        if error == nil, let documentID { self?.acceptedDocuments[url] = documentID }
        self?.results[r] = error == nil ? "系统已受理" : "失败"
      }
    }
  }
}

struct ProjectMenu: View {
  @ObservedObject var library = ProjectLibrary.shared
  @ObservedObject var model: WorkspaceModel
  let controller: WorkspaceController
  let id: UUID
  var body: some View {
    let resources = library.storage.projects[id]?.resources ?? []
    if !library.warning.isEmpty { Text(library.warning) }
    Button("保存本窗口未分组标签到当前现场") {
      for t in model.tabs where t.namedWorkspaceID == nil { t.namedWorkspaceID = id }
      controller.saveBoundWorkspace()
    }
    Button("打开资源组（\(resources.count)）") {
      library.start(id, controller: controller)
    }.disabled(resources.isEmpty)
    Menu("编辑资源组") {
      Button("加入当前窗格目录及选中文档") {
        library.add(
          model.activeTab.panes.compactMap {
            $0.currentDirectory.map(ProjectLibrary.Resource.folder)
          }
            + model.activePane.selectedItems.map {
              $0.isBrowsableFolder ? .folder($0.url) : .document($0.url)
            }, to: id)
      }
      Button("添加应用…") {
        let p = NSOpenPanel()
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.applicationBundle]
        if p.runModal() == .OK, let u = p.url, let key = Bundle(url: u)?.bundleIdentifier {
          library.add([.application(key)], to: id)
        }
      }
      Button("添加 HTTPS 网页…") {
        let a = NSAlert()
        a.messageText = "输入可信网页地址"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 25))
        a.accessoryView = field
        a.addButton(withTitle: "添加")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn, let u = URL(string: field.stringValue),
          u.scheme == "https", u.host != nil
        else { return }
        library.add([.page(u)], to: id)
      }
      ForEach(resources, id: \.self) { r in
        Menu(r.title + "  " + (library.results[r] ?? "")) {
          Button("单独打开 / 重试") { library.launch(r, controller: controller, explicit: true) }
          Button("移到首位") {
            library.change(id) {
              $0.resources.removeAll { $0 == r }
              $0.resources.insert(r, at: 0)
            }
          }
          Button("重新定位…") { library.repair(r, in: id) }
          Button("移除") { library.remove(r, from: id) }
        }
      }
    }
  }
}
