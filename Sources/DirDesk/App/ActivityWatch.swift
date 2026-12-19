import Darwin
import DirDeskCore
import Foundation

/// One descriptor per unique path. Coalesce bursts without delaying a busy
/// session indefinitely. Metadata changes never schedule delivery verification.
@MainActor
final class ActivityWatch {
  enum Change: Hashable, Sendable {
    case projects
    case catalog(AgentBinding.Source)
    case session(AgentSessionViewModel.ID)
    case delivery(UUID)
  }
  private var owners: [String: Set<Change>] = [:]
  private var sources: [String: DispatchSourceFileSystemObject] = [:]
  private var dirty: Set<Change> = []
  private var pending: DispatchWorkItem?
  private var epoch = 0
  private let update: (Set<Change>) -> Void
  var count: Int { sources.count }

  init(update: @escaping (Set<Change>) -> Void) { self.update = update }

  func replace(_ bindings: [AgentBinding], discovery: AgentSources? = nil) {
    epoch += 1
    pending?.cancel()
    pending = nil
    dirty.removeAll()
    watched = bindings
    unlinked = [:]
    rebuild(discovery)
  }

  private var watched = [AgentBinding]()
  private var unlinked = [Change: URL]()

  private func rebuild(_ discovery: AgentSources?) {
    owners.removeAll()
    for (change, file) in unlinked { track(file, change: change, wal: false) }
    for binding in watched {
      for path in [binding.root.path, binding.root.appendingPathComponent("outputs").path] {
        owners[path, default: []].insert(.delivery(binding.id))
      }
      let key = AgentSessionViewModel.ID(source: binding.source, session: binding.session)
      if binding.source == .gravity && discovery?.database(.gravity) == binding.metadata {
        continue
      }
      track(binding.metadata, change: .session(key), wal: binding.source == .gravity)
    }
    if let discovery {
      for source in AgentBinding.Source.allCases {
        track(discovery.database(source), change: .catalog(source), wal: true)
      }
    }
    reconcile()
  }

  private func track(_ url: URL, change: Change, wal: Bool) {
    owners[url.path, default: []].insert(change)
    owners[url.deletingLastPathComponent().path, default: []].insert(change)
    if wal { owners[url.path + "-wal", default: []].insert(change) }
  }

  // Keep pending events and shared descriptors when desktop sessions appear or leave.
  func updateDiscovered(_ readings: [AgentReading], sources: AgentSources) {
    let bindings = readings.compactMap(\.binding)
    var logs = [Change: URL]()
    for row in readings where row.binding == nil && row.id.source == .codex {
      logs[.session(row.id)] = row.metadata
    }
    guard watched != bindings || unlinked != logs else { return }
    watched = bindings
    unlinked = logs
    rebuild(sources)
  }

  private func reconcile() {
    for path in sources.keys.filter({ owners[$0] == nil }) {
      sources.removeValue(forKey: path)?.cancel()
    }
    attachMissing()
  }

  func attachMissing() {
    for path in owners.keys where sources[path] == nil {
      let fd = Darwin.open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { continue }
      let source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
      source.setCancelHandler { close(fd) }
      source.setEventHandler { [weak self] in
        guard let self, let current = self.sources[path],
          current.handle == fd
        else { return }
        if !current.data.intersection([.rename, .delete, .revoke]).isEmpty {
          self.sources.removeValue(forKey: path)?.cancel()
        }
        self.dirty.formUnion(self.owners[path] ?? [])
        guard self.pending == nil else { return }
        let version = self.epoch
        let work = DispatchWorkItem { [weak self] in
          guard let self, self.epoch == version else { return }
          let affected = self.dirty
          self.dirty.removeAll()
          self.pending = nil
          self.update(affected)
        }
        self.pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
      }
      sources[path] = source
      source.resume()
    }
  }
}
