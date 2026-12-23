import AppKit
import DirDeskCore
import SwiftUI

private final class FilePanelWindow: NSWindow {
  lazy var animator = WumiWindowSpringAnimator(window: self)
  var localizedTitle: (() -> String)?
  func showPanel() {
    title = localizedTitle?() ?? title
    NotificationCenter.default.addObserver(
      self, selector: #selector(updateTitle), name: .dirDeskLanguageChanged, object: nil)
    let goal = frame
    alphaValue = 0
    makeKeyAndOrderFront(nil)
    animator.animate(
      from: goal.offsetBy(dx: 0, dy: WumiMotion.systemReduceMotion ? 0 : 8), to: goal, alpha: 1)
  }
  @objc private func updateTitle() { if let localizedTitle { title = localizedTitle() } }
  override func close() {
    animator.stop()
    NotificationCenter.default.removeObserver(self, name: .dirDeskLanguageChanged, object: nil)
    super.close()
    contentView = nil
    FilePanels.open.removeValue(forKey: ObjectIdentifier(self))
  }
}
@MainActor enum FilePanels {
  static var open: [ObjectIdentifier: NSWindow] = [:]
  @discardableResult static func show<V: View>(
    _ title: @autoclosure @escaping () -> String, _ view: V, width: CGFloat = 660,
    height: CGFloat = 460
  ) -> NSWindow {
    let w = FilePanelWindow(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
    )
    w.isReleasedWhenClosed = false
    open[ObjectIdentifier(w)] = w
    w.localizedTitle = title
    let host = NSHostingView(rootView: ProjectFileSurface(content: view))
    host.sizingOptions = []
    w.contentView = host
    w.contentMinSize = NSSize(width: 480, height: 330)
    let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: width + 60, height: height + 80)
    w.setContentSize(
      NSSize(width: min(width, screen.width - 36), height: min(height, screen.height - 70)))
    w.center()
    w.showPanel()
    return w
  }
  static func folders(multiple: Bool = true) -> [URL] {
    let p = NSOpenPanel()
    p.canChooseDirectories = true
    p.canChooseFiles = false
    p.allowsMultipleSelection = multiple
    return p.runModal() == .OK ? p.urls : []
  }
}

struct SmartRule: Codable, Equatable, Identifiable {
  var id: UUID
  var name: String
  var project: UUID?
  var roots: [URL]
  var visual: LightningVisualQuery?
  var expression: String
  var sensitive: Bool
  var sort: String
  var descending: Bool
  var widths: [Double]

  @MainActor func open() {
    LightningSearchPresenter.show(scope: nil, workspace: [], rule: self) { url, reveal in
      if reveal { FileOpenRouter.reveal(url) } else { FileOpenRouter.open(url) }
    }
  }
}

@MainActor final class ProjectFileSettings: ObservableObject {
  static let shared = ProjectFileSettings()
  struct Settings: Codable {
    var version = 1
    var rules: [SmartRule] = []
    var roots: [UUID: [URL]] = [:]
  }
  @Published private(set) var value = Settings()
  private let file = ApplicationSupport.directory.appendingPathComponent(
    "DirDesk/ProjectFiles-v1.json")
  private var readError: Error?
  init() {
    do {
      if FileManager.default.fileExists(atPath: file.path) {
        let data = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
        guard data.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        value = data
      }
    } catch { readError = error }
  }
  @discardableResult func change(_ update: (inout Settings) -> Void) -> Bool {
    do {
      if let readError { throw readError }
      var next = value
      update(&next)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      value = next
      return true
    } catch {
      NSAlert(error: error).runModal()
      return false
    }
  }

  func edit(_ source: SmartRule, parent: NSWindow?, saved: @escaping (SmartRule) -> Void = { _ in })
  {
    guard let parent, parent.attachedSheet == nil else {
      NSSound.beep()
      return
    }
    var draft = source
    if !NamedWorkspaceLibrary.shared.workspaces.contains(where: { $0.id == draft.project }) {
      draft.project = nil
    }
    let sheet = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 432, height: 300), styleMask: [.titled],
      backing: .buffered, defer: false)
    sheet.title = L("Save Smart Folder")
    let editor = SmartRuleEditor(rule: draft) { [weak sheet] result in
      guard let sheet, let owner = sheet.sheetParent else { return }
      if let rule = result {
        guard
          self.change({ settings in
            if let i = settings.rules.firstIndex(where: { $0.id == rule.id }) {
              settings.rules[i] = rule
            } else {
              settings.rules.append(rule)
            }
          })
        else { return }
        saved(rule)
      }
      owner.endSheet(sheet)
    }
    sheet.contentView = NSHostingView(rootView: editor)
    parent.beginSheet(sheet)
  }
}

private struct SmartRuleEditor: View {
  @State var rule: SmartRule
  let finish: (SmartRule?) -> Void
  @ObservedObject private var projects = NamedWorkspaceLibrary.shared
  @FocusState private var focus: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(L("Save Smart Folder"), systemImage: "folder.badge.gearshape").font(.headline)
      TextField(L("Smart Folder Name"), text: $rule.name).focused($focus).controlSize(.large)
      Picker(L("Save"), selection: $rule.project) {
        Text(L("Sidebar")).tag(UUID?.none)
        ForEach(projects.workspaces) { w in Text(L("Project") + " · " + w.name).tag(Optional(w.id))
        }
      }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
      if rule.roots.isEmpty {
        Label(L("Search all locations on this Mac?"), systemImage: "desktopcomputer")
      } else {
        Text(LF("Folders: %lld", rule.roots.count)).font(.subheadline).foregroundStyle(.secondary)
        ScrollView {
          VStack(alignment: .leading, spacing: 9) {
            ForEach(rule.roots, id: \.self) { url in
              Label(url.path, systemImage: "folder").font(.callout).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }.frame(height: min(132, CGFloat(rule.roots.count) * 48 + 16)).projectFileList()
      }
      HStack {
        Spacer()
        Button(L("Cancel")) { finish(nil) }.keyboardShortcut(.cancelAction)
        Button(L("Save")) {
          rule.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
          finish(rule)
        }.keyboardShortcut(.defaultAction).disabled(
          rule.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }.padding(20).frame(width: 432).fixedSize(horizontal: false, vertical: true).onAppear {
      focus = true
    }
  }
}
struct SmartSaveButton: View {
  @ObservedObject var model: LightningSearchModel
  var body: some View {
    Button {
      if let draft = model.ruleDraft() {
        ProjectFileSettings.shared.edit(draft, parent: model.window) { rule in
          model.savedRule = rule
          model.isPinned = true
        }
      }
    } label: {
      Image(systemName: model.savedRule == nil ? "folder.badge.plus" : "folder.badge.gearshape")
    }
    .keyboardShortcut("s", modifiers: .command)
    .buttonStyle(WumiCapsuleChipStyle(selected: model.savedRule != nil, horizontalPadding: 7))
    .disabled(model.isSearchBlocked || model.syntaxError != nil)
    .help(L("Save Smart Folder")).accessibilityLabel(L("Save Smart Folder")).padding(.leading, 8)
  }
}
struct SmartActions: View {
  let rule: SmartRule
  var body: some View {
    Button(L("Edit Criteria…")) { rule.open() }
    Button(L("Rename or Move…")) {
      ProjectFileSettings.shared.edit(
        rule, parent: FileOpenRouter.delegate?.activeController?.window)
    }
    Button(L("Remove Rule"), role: .destructive) {
      ProjectFileSettings.shared.change { $0.rules.removeAll { $0.id == rule.id } }
    }
  }
}
struct SmartSidebar: View {
  @ObservedObject var settings = ProjectFileSettings.shared
  @ObservedObject var projects = NamedWorkspaceLibrary.shared
  var body: some View {
    ForEach(
      settings.value.rules.filter { rule in !projects.workspaces.contains { $0.id == rule.project }
      }
    ) { rule in
      Button {
        rule.open()
      } label: {
        HStack(spacing: 7) {
          Image(systemName: "folder.badge.gearshape").foregroundStyle(.tint).frame(width: 17)
          Text(rule.name).lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 0)
        }.padding(.horizontal, 10).frame(height: 28).contentShape(Rectangle())
      }
      .buttonStyle(
        WumiInteractiveButtonStyle(
          cornerRadius: 8, hoverOpacity: 0.08, pressOpacity: 0.14, pressScale: 0.98)
      )
      .help(rule.name + "\n" + rule.roots.map(\.path).joined(separator: "\n"))
      .contextMenu { SmartActions(rule: rule) }
    }
  }
}
struct ProjectFileMenu: View {
  let project: UUID
  @ObservedObject var settings = ProjectFileSettings.shared
  var body: some View {
    Button(L("Recent Changes")) { ProjectChanges.show(project) }
    ForEach(settings.value.rules.filter { $0.project == project }) { rule in
      Menu(rule.name) {
        Button(L("Open")) { rule.open() }
        SmartActions(rule: rule)
      }
    }
  }
}
