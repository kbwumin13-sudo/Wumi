import AppKit
import DirDeskCore
import SwiftUI

/// Status links never grant access to a different task manifest or edit a saved workspace.
struct AgentProjectLinks: Codable, Equatable, Sendable {
  typealias ID = AgentSessionViewModel.ID
  var schema = 1
  var parents: [URL] = []
  var folders: [URL] = []
  var sessions: [ID: URL] = [:]

  struct Matcher: Sendable {
    let rules: AgentProjectLinks
    private let parents: [DesktopSessionCatalog.ProjectsRoot]

    init(_ rules: AgentProjectLinks) {
      self.rules = rules
      parents = rules.parents.compactMap(DesktopSessionCatalog.ProjectsRoot.init)
    }

    func directory(for id: ID, task: URL?) -> URL? {
      if let pinned = rules.sessions[id] { return pinned }
      guard let task else { return nil }
      let path = task.path
      var best: URL?
      for parent in parents {
        if let child = parent.projectDirectory(for: task),
          child.path.count > (best?.path.count ?? 0)
        {
          best = child
        }
      }
      for folder in rules.folders where path == folder.path || path.hasPrefix(folder.path + "/") {
        if folder.path.count > (best?.path.count ?? 0) { best = folder }
      }
      return best
    }
  }
}

@MainActor
final class AgentProjectLinkStore: NSObject, ObservableObject, NSWindowDelegate {
  typealias ID = AgentProjectLinks.ID
  enum Target {
    case parent, folder
    case session(ID)
  }

  private let file: URL
  private let home: URL
  private var manager: NSWindow?
  private var unreadable = false
  var changed: (() -> Void)?
  @Published private(set) var rules = AgentProjectLinks()
  @Published private(set) var warning: String?

  init(file: URL, home: URL) {
    self.file = file
    self.home = home
    super.init()
    do {
      let saved = try JSONDecoder().decode(AgentProjectLinks.self, from: Data(contentsOf: file))
      let urls = saved.parents + saved.folders + Array(saved.sessions.values)
      guard saved.schema == 1,
        urls.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") && $0.path != "/" })
      else { throw CocoaError(.fileReadCorruptFile) }
      rules = saved
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return
    } catch {
      unreadable = true
      warning = "项目关联记录不可读，已暂停写入。"
    }
  }

  @discardableResult
  func set(_ target: Target, directory: URL?, replacing previous: URL? = nil) -> Bool {
    guard !unreadable else { return false }
    let root = directory.flatMap { DesktopSessionCatalog.localDirectory($0, home: home) }
    if directory != nil && root == nil {
      warning = "请选择可用的本地项目目录，不能使用主目录或磁盘根目录。"
      return false
    }
    var next = rules
    func edit(_ folders: inout [URL]) {
      if let previous { folders.removeAll { $0 == previous } }
      if let root, !folders.contains(root) { folders.append(root) }
    }
    switch target {
    case .parent: edit(&next.parents)
    case .folder: edit(&next.folders)
    case .session(let id): next.sessions[id] = root
    }
    warning = nil
    guard next != rules else { return true }
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      rules = next
      changed?()
      return true
    } catch {
      warning = "无法保存项目关联，原有设置未更改。"
      return false
    }
  }

  func choose(_ target: Target, replacing previous: URL? = nil, start: URL? = nil) {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.canCreateDirectories = true
    picker.allowsMultipleSelection = false
    picker.directoryURL = previous ?? start ?? rules.parents.first
    picker.prompt = "关联"
    switch target {
    case .parent: picker.message = "将这个目录下的每个一级文件夹识别为独立项目，今后新建的也会生效。"
    case .folder: picker.message = "将这个文件夹及其子目录中的会话归入同一个项目。"
    case .session: picker.message = "只为这个会话指定项目。交付文件仍从原任务目录核对。"
    }
    if case .session = target {
      StatusItemController.shared.hide()
      activateApp()
    }
    guard picker.runModal() == .OK, let url = picker.url else { return }
    if !set(target, directory: url, replacing: previous) {
      showManager()
    } else if case .session = target, manager?.isVisible != true {
      StatusItemController.shared.details()
    }
  }

  func windowWillClose(_ notification: Notification) {
    manager = nil
  }

  func showManager() {
    StatusItemController.shared.hide()
    if let manager {
      manager.makeKeyAndOrderFront(nil)
    } else {
      let window = NSWindow(
        contentViewController: NSHostingController(rootView: AgentProjectManager(store: self)))
      window.title = "Agent 项目关联"
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.identifier = NSUserInterfaceItemIdentifier("Wumi.AgentProjects")
      window.styleMask = [.titled, .closable, .resizable]
      window.setContentSize(NSSize(width: 504, height: 390))
      window.contentMinSize = NSSize(width: 450, height: 300)
      window.center()
      manager = window
      window.makeKeyAndOrderFront(nil)
    }
    activateApp()
  }
}

private struct AgentProjectManager: View {
  @ObservedObject var store: AgentProjectLinkStore

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("按文件夹显示项目").font(.title3.bold())
      Text("添加父目录后，每个一级子目录都会自动成为项目。也可以单独添加其他文件夹。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("添加父目录…", systemImage: "folder.badge.plus") { store.choose(.parent) }
          .accessibilityIdentifier("AgentProjects.AddParent")
        Button("添加单个项目…", systemImage: "plus") { store.choose(.folder) }
          .accessibilityIdentifier("AgentProjects.AddFolder")
      }
      if let warning = store.warning {
        Text(warning).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      List {
        Section("自动识别子项目") {
          ForEach(store.rules.parents, id: \.self) { row($0, target: .parent) }
          if store.rules.parents.isEmpty { Text("还没有父目录").foregroundStyle(.secondary) }
        }
        if !store.rules.folders.isEmpty {
          Section("单独添加的项目") {
            ForEach(store.rules.folders, id: \.self) { row($0, target: .folder) }
          }
        }
        if !store.rules.sessions.isEmpty {
          Section("单独指定的会话") {
            ForEach(
              store.rules.sessions.keys.sorted { $0.session.uuidString < $1.session.uuidString },
              id: \.self
            ) { id in
              if let url = store.rules.sessions[id] {
                row(
                  url, target: .session(id),
                  suffix: " · " + id.source.rawValue + " · "
                    + String(id.session.uuidString.suffix(6)))
              }
            }
          }
        }
      }
      .listStyle(.inset)
      Text("只影响 Agent 状态和项目跳转。移除关联会保留工作区、文件和验收记录。")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(18)
    .frame(minWidth: 450, idealWidth: 504, minHeight: 300, idealHeight: 390)
  }

  private func row(_ url: URL, target: AgentProjectLinkStore.Target, suffix: String = "")
    -> some View
  {
    HStack(spacing: 10) {
      Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
      VStack(alignment: .leading, spacing: 2) {
        Text(url.lastPathComponent + suffix).fontWeight(.medium).lineLimit(1)
        Text((url.path as NSString).abbreviatingWithTildeInPath)
          .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }.help(url.path)
      Spacer()
      Button("更改…") { store.choose(target, replacing: url) }
      Button(suffix.isEmpty ? "移除" : "恢复自动") { store.set(target, directory: nil, replacing: url) }
    }.buttonStyle(.borderless).padding(.vertical, 4)
  }
}
