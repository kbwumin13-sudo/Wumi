import DirDeskCore
import Foundation

struct AgentReading: Equatable, Sendable {
  let id: AgentSessionViewModel.ID
  let binding: AgentBinding?
  let metadata: URL
  let location: String?
  let sessionName: String?
  let projectDirectory: URL?
  let status: AgentSnapshot
  let deliveries: [Delivery]
}

struct AgentSources: Sendable {
  let home: URL
  let codex: URL
  static let local: Self = {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let codex =
      ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
      ?? home.appendingPathComponent(".codex")
    return Self(home: home, codex: codex)
  }()
  func database(_ source: AgentBinding.Source) -> URL {
    DesktopSessionCatalog.database(source, home: home, codexHome: codex)
  }
}

/// Value-type cache is handed to a single utility task. Disabling activity discards its generation.
struct AgentActivityReader: Sendable {
  typealias ID = AgentSessionViewModel.ID
  private var catalogs = [AgentBinding.Source: [DesktopSessionCatalog.Entry]]()
  private var names = [AgentBinding.Source: [UUID: String]]()
  private var indexedFolders = AgentProjectIndex.Folders()
  private var projectIndex: AgentProjectIndex?
  private var matcher = AgentProjectLinks.Matcher(.init())
  private var cursors = [UUID: CodexActivityReader]()
  private(set) var readings = [AgentReading]()
  private(set) var deliveryReads = 0
  private(set) var bytesRead = 0

  mutating func refresh(
    sources: AgentSources, bindings: [AgentBinding], manual: [Delivery],
    changes: Set<ActivityWatch.Change>, folders: AgentProjectIndex.Folders = [:],
    retained: [AgentBinding] = [], excluded: Set<ID> = [], links: AgentProjectLinks = .init()
  ) {
    if links != matcher.rules { matcher = AgentProjectLinks.Matcher(links) }
    if folders != indexedFolders {
      indexedFolders = folders
      projectIndex = AgentProjectIndex(folders, home: sources.home)
    }
    let saved = Dictionary(
      retained.map { (ID(source: $0.source, session: $0.session), $0) },
      uniquingKeysWith: { _, last in last })
    let old = Dictionary(readings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var results = [AgentReading]()
    var seen = Set<ID>()
    bytesRead = 0
    deliveryReads = 0
    for source in AgentBinding.Source.allCases where changes.contains(.catalog(source)) {
      let entries = DesktopSessionCatalog.read(
        source, home: sources.home, codexHome: sources.codex, recent: true)
      catalogs[source] = entries
      var missing = Set((bindings + retained).compactMap { $0.source == source ? $0.session : nil })
      var titles = [UUID: String]()
      for entry in entries {
        missing.remove(entry.session)
        titles[entry.session] = entry.sessionName
      }
      if !missing.isEmpty {
        titles.merge(DesktopSessionCatalog.names(for: missing, source: source,
          database: sources.database(source))) { first, _ in first }
      }
      names[source] = titles
    }
    func read(
      _ id: ID, binding explicit: AgentBinding?, file: URL, workspace: URL?,
      snapshot: AgentSnapshot?
    ) {
      guard seen.insert(id).inserted else { return }
      let prior = old[id]
      let status: AgentSnapshot
      if let snapshot {
        status = snapshot
      } else if let prior, prior.metadata == file, !changes.contains(.session(id)),
        !changes.contains(.catalog(id.source))
      {
        status = prior.status
      } else if id.source == .codex {
        status = cursors[id.session, default: CodexActivityReader()].read(file, session: id.session)
        bytesRead += cursors[id.session]?.bytesRead ?? 0
      } else if let binding = explicit ?? saved[id] {
        status = AgentSnapshot.read(binding)
      } else {
        status = .unknown
      }
      var binding = explicit
      if binding == nil, !excluded.contains(id), let root = workspace,
        status.phase != .unknown || saved[id]?.root.path == root.path
      {
        let project = projectIndex?.project(for: root)
        let stored = saved[id]
        let candidate = stored?.root.path == root.path ? stored : prior?.binding
        if var existing = candidate, existing.root.path == root.path, existing.metadata == file {
          existing.project = project
          binding = existing
        } else {
          binding = AgentBinding(
            source: id.source, session: id.session, project: project,
            root: root, metadata: file)
        }
      }
      var deliveries = [Delivery]()
      if let binding {
        if prior?.binding?.id == binding.id, !changes.contains(.delivery(binding.id)) {
          deliveries = prior?.deliveries ?? []
        } else {
          deliveryReads += 1
          deliveries = (try? Delivery.discover(binding)) ?? []
          for item in manual where item.binding == binding.id {
            guard !deliveries.contains(where: { $0.path == item.path && $0.digest == item.digest }),
              (try? item.verify(root: binding.root)) != nil
            else { continue }
            deliveries.append(item)
          }
        }
      }
      results.append(
        AgentReading(
          id: id, binding: binding, metadata: file, location: workspace?.lastPathComponent,
          sessionName: names[id.source]?[id.session],
          projectDirectory: excluded.contains(id) ? nil : matcher.directory(for: id, task: binding?.root),
          status: status, deliveries: deliveries))
    }
    for binding in bindings {
      let id = ID(source: binding.source, session: binding.session)
      let entry =
        binding.source == .gravity
        ? catalogs[.gravity]?.first {
          $0.session == binding.session && $0.metadata == binding.metadata
        } : nil
      read(id, binding: binding, file: binding.metadata, workspace: nil, snapshot: entry?.status)
    }
    for source in AgentBinding.Source.allCases {
      for entry in catalogs[source] ?? [] {
        read(
          ID(source: source, session: entry.session), binding: nil, file: entry.metadata,
          workspace: entry.workspace, snapshot: entry.status)
      }
    }
    // Deliveries must remain reviewable when a thread leaves the bounded recent list.
    for binding in retained {
      let key = ID(source: binding.source, session: binding.session)
      guard !seen.contains(key), !excluded.contains(key) else { continue }
      read(key, binding: nil, file: binding.metadata, workspace: binding.root, snapshot: nil)
    }
    cursors = cursors.filter { seen.contains(ID(source: .codex, session: $0.key)) }
    readings = results
  }
}
