import DirDeskCore
import Foundation

/// Use only saved project folders. Focus, window order and identical leaf names are not evidence.
struct AgentProjectIndex: Sendable {
  typealias Folders = [UUID: Set<URL>]
  private var owners = [String: Set<UUID>]()

  @MainActor static func folders(
    _ workspaces: [NamedWorkspaceLibrary.Workspace], _ storage: ProjectLibrary.Storage
  ) -> Folders {
    var result = Folders()
    for workspace in workspaces {
      let project = storage.projects[workspace.id]
      let tabs = project?.template?.tabs ?? [workspace.tab]
      for tab in tabs {
        for pane in tab.panes {
          if let root = pane.history.current?.directoryURL {
            result[workspace.id, default: []].insert(root)
          }
        }
      }
      for resource in project?.resources ?? [] where project?.disabled?.contains(resource) != true {
        if case .folder(let root) = resource { result[workspace.id, default: []].insert(root) }
      }
    }
    return result
  }

  init(_ folders: Folders, home: URL) {
    for (project, urls) in folders {
      for url in urls {
        if let root = DesktopSessionCatalog.localDirectory(url, home: home) {
          owners[root.path, default: []].insert(project)
        }
      }
    }
  }

  func project(for root: URL) -> UUID? {
    guard !owners.isEmpty else { return nil }
    var path = root.path
    while path.count > 1 {
      if let matches = owners[path] { return matches.count == 1 ? matches.first : nil }
      path = (path as NSString).deletingLastPathComponent
    }
    return nil
  }
}
