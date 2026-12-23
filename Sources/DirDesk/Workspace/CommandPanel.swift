import AppKit
import DirDeskCore
import SwiftUI

@MainActor final class CommandPanel: NSPanel, NSSearchFieldDelegate, ObservableObject {
  struct Entry: Identifiable {
    let id = UUID()
    let title: String
    let info: String
    let reason: String?
    let run: () -> Void
  }
  private let field = NSSearchField()
  private var all: [Entry] = []
  @Published var matches: [Entry] = []
  @Published private(set) var index = 0
  var selectedID: UUID? {
    guard matches.indices.contains(index), matches[index].reason == nil else { return nil }
    return matches[index].id
  }
  private weak var source: WorkspaceController?
  private weak var focus: NSResponder?
  private var valid: () -> Bool = { false }
  static func show(_ controller: WorkspaceController) {
    guard let parent = controller.window, parent.attachedSheet == nil else { return }
    let width = min(600, max(380, parent.contentLayoutRect.width - 52))
    let height = min(420, max(245, parent.contentLayoutRect.height - 66))
    let panel = CommandPanel(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: [.titled, .closable, .resizable],
      backing: .buffered, defer: false)
    panel.title = L("Command Palette")
    panel.source = controller
    panel.focus = parent.firstResponder
    panel.populate(controller)
    panel.field.placeholderString = L("Search commands, projects or folders")
    panel.field.delegate = panel
    if let cell = panel.field.cell as? NSSearchFieldCell {
      cell.searchButtonCell?.setAccessibilityLabel(L("Search"))
      cell.cancelButtonCell?.setAccessibilityLabel(L("Clear Search"))
    }
    panel.contentMinSize = NSSize(width: 380, height: 220)
    panel.field.autoresizingMask = [.width, .minYMargin]
    panel.field.frame = NSRect(x: 16, y: height - 48, width: width - 32, height: 32)
    panel.field.controlSize = .large
    let host = NSHostingView(rootView: CommandResults(panel: panel))
    host.sizingOptions = []
    host.autoresizingMask = [.width, .height]
    host.frame = NSRect(x: 0, y: 7, width: width, height: height - 64)
    panel.contentView?.addSubview(panel.field)
    panel.contentView?.addSubview(host)
    panel.initialFirstResponder = panel.field
    parent.beginSheet(panel) { [weak panel] _ in
      panel?.contentView = nil
      panel?.all = []
      panel?.matches = []
    }
  }
  func populate(_ c: WorkspaceController) {
    let pane = c.activePane
    let tab = c.model.activeTab
    let selection = c.selection.map(\.url)
    let dirs = tab.panes.map(\.currentDirectory)
    let id = tab.namedWorkspaceID
    let identities = pane.selectedIDs
    valid = { [weak c] in
      guard let c else { return false }
      return c.model.activeTab === tab && c.activePane === pane && tab.namedWorkspaceID == id
        && tab.panes.map(\.currentDirectory) == dirs && pane.selectedIDs == identities
        && c.selection.map(\.url) == selection
    }
    let info =
      selection.first.map {
        $0.lastPathComponent
          + (selection.count > 1 ? " · " + LF("%lld items", selection.count) : "")
      } ?? L("No Selection")
    func add(
      _ title: String, _ hint: String = "", _ reason: String? = nil, _ run: @escaping () -> Void
    ) {
      all.append(.init(title: title, info: hint, reason: reason, run: run))
    }
    let pair = tab.directoryPair == nil ? L("Two folder panes required") : nil
    let context = dirs.compactMap { $0?.lastPathComponent }.joined(separator: " ↔ ")
    add(tab.pair == nil ? L("Link Panes") : L("Unlink Panes"), context, pair) { tab.togglePair() }
    add(L("Compare Folders"), context, pair) { tab.compare() }
    add(L("File Operations")) { OperationLog.shared.show() }
    if let id {
      add(
        L("Recent Changes"),
        NamedWorkspaceLibrary.shared.workspaces.first { $0.id == id }?.name ?? ""
      ) {
        ProjectChanges.show(id)
      }
    }
    for (label, cmd) in [
      (L("Quick Look"), ShortcutCommand.quickLook), (L("Batch Rename"), .batchRename),
    ] {
      let binding =
        AppModel.shared.configuration.shortcutTable.bindings(for: cmd).first?.displayString ?? ""
      let unavailable =
        selection.isEmpty
        ? L("No Selection")
        : cmd == .batchRename && !c.selection.allSatisfy(\.allowsRenaming)
          ? L("Selection cannot be renamed") : nil
      add(label, binding + "  " + info, unavailable) { c.perform(cmd) }
    }
    let store = FileTransitStore.shared
    add(L("Add to File Transit"), info, selection.isEmpty ? L("No Selection") : nil) {
      store.collection = id
      store.add(selection, project: id)
      FloatingFilesController.shared.showCollection()
    }
    let ids = store.items.filter { item in
      id.map { ProjectLibrary.shared.storage.projects[$0]?.transit?.contains(item.id) == true }
        ?? true
    }.map(\.id)
    add(
      L("Check and Export…"), L("File Transit") + " · " + LF("%lld items", ids.count),
      ids.isEmpty ? L("No staged files") : nil
    ) {
      CheckedExport.show(ids, project: id)
    }
    for w in NamedWorkspaceLibrary.shared.workspaces {
      add(L("Switch Project") + " · " + w.name) { c.openNamedWorkspace(w.id) }
    }
    for rule in ProjectFileSettings.shared.value.rules {
      add(L("Smart Folder") + " · " + rule.name) { rule.open() }
    }
    for node in LibraryModel.shared.bookmarks.nodes {
      if let t = node.target, t.kind == .folder {
        add(L("Go to Bookmark") + " · " + node.displayTitle, t.url.path) { pane.open(t.url) }
      }
    }
    if let id, let p = ProjectLibrary.shared.storage.projects[id] {
      for r in p.resources where p.disabled?.contains(r) != true {
        if case .folder(let u) = r {
          add(L("Project Folder") + " · " + u.lastPathComponent, u.path) { pane.open(u) }
        }
      }
    }
    matches = all
    index = matches.firstIndex { $0.reason == nil } ?? 0
  }
  func controlTextDidChange(_ obj: Notification) {
    let terms = field.stringValue.split(separator: " ").map(String.init)
    matches = all.filter { row in
      terms.allSatisfy { (row.title + " " + row.info).localizedCaseInsensitiveContains($0) }
    }
    index = matches.firstIndex { $0.reason == nil } ?? 0
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard !textView.hasMarkedText() else { return false }
    switch selector {
    case #selector(NSResponder.moveUp(_:)):
      index = matches.indices.last { $0 < index && matches[$0].reason == nil } ?? index
    case #selector(NSResponder.moveDown(_:)):
      index = matches.indices.first { $0 > index && matches[$0].reason == nil } ?? index
    case #selector(NSResponder.insertNewline(_:)): execute(selectedID)
    case #selector(NSResponder.cancelOperation(_:)): cancelOperation(nil)
    default: return false
    }
    return true
  }
  override func cancelOperation(_ sender: Any?) {
    guard let parent = sheetParent else { return }
    parent.endSheet(self)
    if let focus { parent.makeFirstResponder(focus) }
  }
  func execute(_ id: UUID?) {
    guard let id, let item = matches.first(where: { $0.id == id }), item.reason == nil else {
      NSSound.beep()
      return
    }
    let check = valid
    cancelOperation(nil)
    DispatchQueue.main.async { [weak source] in
      guard check() else {
        source?.presentError(L("Selection changed. Select again."))
        return
      }
      item.run()
    }
  }
}

struct CommandResults: View {
  @ObservedObject var panel: CommandPanel
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  var body: some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(spacing: 2) {
          ForEach(panel.matches) { row in
            let active = panel.selectedID == row.id
            Button {
              panel.execute(row.id)
            } label: {
              HStack(spacing: 9) {
                Image(systemName: active ? "return" : "chevron.right").frame(width: 17)
                  .foregroundStyle(active ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                  Text(row.title).fontWeight(active ? .medium : .regular).lineLimit(2)
                  if let hint = row.reason ?? (row.info.isEmpty ? nil : row.info) {
                    Text(hint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                      .truncationMode(.middle)
                  }
                }
                Spacer(minLength: 0)
              }.padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
            }.buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 9, pressScale: 0.985))
              .background(
                active ? Color.accentColor.opacity(0.15) : .clear,
                in: RoundedRectangle(cornerRadius: 9)
              )
              .animation(
                WumiMotion.resolve(WumiMotion.micro, reduceMotion: reduceMotion), value: active
              )
              .help([row.title, row.reason ?? row.info].joined(separator: "\n"))
              .accessibilityAddTraits(active ? .isSelected : [])
              .disabled(row.reason != nil)
          }
        }.padding(.horizontal, 12)
      }.overlay {
        if panel.matches.isEmpty {
          ContentUnavailableView(L("No matching commands"), systemImage: "magnifyingglass")
        }
      }
      .onChange(of: panel.selectedID ?? panel.matches.first?.id) { _, id in
        if let id { reader.scrollTo(id) }
      }
    }
  }
}
