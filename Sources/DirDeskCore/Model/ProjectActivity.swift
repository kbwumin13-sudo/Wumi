import CryptoKit
import Darwin
import Foundation
import SQLite3

extension WorkspaceTab {
  public func reopened(in workspace: UUID) -> Self {
    var copy = self
    copy.id = UUID()
    copy.namedWorkspaceID = workspace
    let active = panes.firstIndex { $0.id == activePaneID } ?? 0
    for index in copy.panes.indices { copy.panes[index].id = UUID() }
    if !copy.panes.isEmpty { copy.activePaneID = copy.panes[active].id }
    return copy
  }
}

public struct AgentBinding: Identifiable, Codable, Equatable, Sendable {
  public enum Source: String, Codable, CaseIterable, Sendable {
    case codex = "Codex"
    case gravity = "Antigravity"
  }
  public let id: UUID
  public let source: Source
  public let session: UUID
  public var project: UUID?
  public let root: URL
  public let metadata: URL
  public let manifest: String
  public let alias: String?
  public init(
    source: Source, session: UUID, project: UUID?, root: URL, metadata: URL,
    manifest: String = "outputs/delivery.json", alias: String? = nil
  ) {
    id = UUID()
    self.source = source
    self.session = session
    self.project = project
    self.root = root.resolvingSymlinksInPath()
    self.metadata = metadata
    self.manifest = manifest
    self.alias = alias
  }
}

public struct AgentSnapshot: Sendable, Equatable {
  public enum Phase: String, Sendable {
    case running = "进行中"
    case waiting = "等我处理"
    case failed = "失败"
    case ended = "已结束"
    case cancelled = "已中断"
    case idle = "空闲"
    case unknown = "状态未知"
  }
  public let phase: Phase
  public let turn: String?
  public let timestamp: Date?
  public fileprivate(set) var startedAt: Date?
  public fileprivate(set) var heartbeat: Date?
  public fileprivate(set) var detail: String?
  public fileprivate(set) var inferred = false
  public static let unknown = Self(phase: .unknown, turn: nil, timestamp: nil)

  public static func read(_ binding: AgentBinding) -> Self {
    switch binding.source {
    case .gravity: return gravity(binding)
    case .codex:
      var reader = CodexActivityReader()
      return reader.read(binding.metadata, session: binding.session)
    }
  }

  public static func codex(_ data: Data, skipFirst: Bool = false) -> Self {
    var stream = CodexLifecycle()
    stream.consume(data, skipFirst: skipFirst)
    return stream.latest
  }

  fileprivate struct CodexLifecycle: Sendable {
    var latest = AgentSnapshot.unknown
    var pending = [String: String]()
    var resolved = Set<String>()
    var terminal = Set<String>()
    var lastEvent: Date?
    var outOfOrder = false

    // Project only structured lifecycle fields. Never retain prompts, commands or tool output.
    mutating func consume(_ data: Data, skipFirst: Bool) {
      struct Event: Decodable {
        struct Payload: Decodable {
          let type: String
          let turn_id: String?
          let call_id: String?
          let duration_ms: Double?
          let error: Failure?
          struct Failure: Decodable {
            let summary: String?
            init(from decoder: Decoder) throws {
              let value = try decoder.singleValueContainer()
              let raw =
                (try? value.decode(String.self)) ?? (try? value.decode(Message.self))?.message
              summary = raw.map {
                String($0.prefix(180)).split(whereSeparator: { $0.isWhitespace }).joined(
                  separator: " ")
              }
            }
            struct Message: Decodable { let message: String }
          }
        }
        let timestamp: String
        let type: String
        let payload: Payload
      }
      let iso = MeterTimestampParser()
      let events = [
        "task_started", "task_complete", "turn_aborted", "request_user_input",
        "exec_approval_request", "apply_patch_approval_request", "task_failed",
        "function_call_output", "server_request_resolved", "item_completed",
      ]
      let lines = data.meterLines(
        Data("\"event_msg\"".utf8), prefix: 145, alternate: Data("\"function_call_output\"".utf8))
      // A buffered writer can append an earlier request after its response.
      // Order only decoded lifecycle metadata, keeping equal timestamps stable.
      var timeline: [(Date, Event)] = []
      var needsOrdering = false
      let decoder = JSONDecoder()
      for line in lines {
        if skipFirst && line.startIndex == data.startIndex { continue }
        let prefix = String(decoding: line.prefix(190), as: UTF8.self)
        guard events.contains(where: prefix.contains),
          let e = try? decoder.decode(Event.self, from: line),
          let date = iso.date(from: e.timestamp)
        else { continue }
        if let previous = timeline.last, previous.0 > date { needsOrdering = true }
        timeline.append((date, e))
      }
      if needsOrdering { timeline.sort { $0.0 < $1.0 } }
      if let lastEvent, let first = timeline.first, first.0 < lastEvent {
        outOfOrder = true
        return
      }
      if let last = timeline.last { lastEvent = last.0 }
      for (date, e) in timeline {
        if e.type == "event_msg", e.payload.type == "item_completed" {
          guard let turn = e.payload.turn_id, !turn.isEmpty else { continue }
          if skipFirst && latest.phase == .unknown {
            // A long turn can start before the bounded tail. Only a turn-scoped event is evidence.
            latest = AgentSnapshot(phase: .running, turn: turn, timestamp: date, inferred: true)
          }
          if latest.turn == turn && latest.phase == .running { latest.heartbeat = date }
          continue
        }
        if e.type == "response_item" && e.payload.type == "function_call_output"
          || e.type == "event_msg" && e.payload.type == "server_request_resolved"
        {
          guard e.payload.turn_id == nil || e.payload.turn_id == latest.turn,
            let key = e.payload.call_id, pending.removeValue(forKey: key) != nil
          else { continue }
          resolved.insert(key)
          if pending.isEmpty && latest.phase == .waiting {
            latest = AgentSnapshot(
              phase: .running, turn: latest.turn, timestamp: date,
              startedAt: latest.startedAt, inferred: latest.inferred)
          } else if latest.phase == .waiting {
            latest.detail = pending.values.first
          }
          continue
        }
        guard e.type == "event_msg", let turn = e.payload.turn_id, !turn.isEmpty,
          !terminal.contains(turn)
        else { continue }
        let phase: Phase
        switch e.payload.type {
        case "task_started":
          guard latest.turn != turn else { continue }
          if let old = latest.turn { terminal.insert(old) }
          pending.removeAll()
          resolved.removeAll()
          phase = .running
        case "request_user_input", "exec_approval_request", "apply_patch_approval_request":
          guard turn == latest.turn, let key = e.payload.call_id, !key.isEmpty,
            !resolved.contains(key), pending[key] == nil
          else { continue }
          pending[key] =
            e.payload.type == "request_user_input"
            ? "等待补充信息"
            : e.payload.type == "exec_approval_request" ? "等待命令执行审批" : "等待文件修改审批"
          phase = .waiting
        case "task_complete", "turn_aborted", "task_failed":
          guard
            latest.turn == nil || latest.turn == turn
              || (latest.phase != .running && latest.phase != .waiting)
          else { continue }
          terminal.insert(turn)
          pending.removeAll()
          phase =
            e.payload.type == "task_complete"
            ? .ended : e.payload.type == "task_failed" ? .failed : .cancelled
        default: continue
        }
        var start = phase == .running ? date : latest.turn == turn ? latest.startedAt : nil
        if let ms = e.payload.duration_ms, ms >= 0, ms < 1e12, phase == .ended || phase == .failed {
          start = date.addingTimeInterval(-ms / 1000)
        }
        let detail =
          phase == .waiting
          ? pending.values.first : phase == .failed ? e.payload.error?.summary : nil
        latest = AgentSnapshot(
          phase: phase, turn: turn, timestamp: date, startedAt: start, detail: detail)
      }
    }
  }

  private static func gravity(_ binding: AgentBinding) -> Self {
    DesktopSessionCatalog.withDatabase(binding.metadata) { db in
      query(binding, db: db)
    } ?? .unknown
  }
  private static func query(_ binding: AgentBinding, db: OpaquePointer) -> Self {
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    let sql = """
      SELECT status, strftime('%s',last_modified_time),killed FROM conversation_summaries
      WHERE conversation_id=? AND source='' LIMIT 1
      """
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .unknown }
    return binding.session.uuidString.lowercased().withCString { id in
      guard
        sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
          == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_ROW
      else { return .unknown }
      return gravityRow(stmt, offset: 0)
    }
  }

  static func gravityRow(_ stmt: OpaquePointer?, offset: Int32) -> Self {
    let seconds = sqlite3_column_double(stmt, offset + 1)
    let timestamp = seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    if sqlite3_column_int(stmt, offset + 2) != 0 {
      return Self(phase: .cancelled, turn: nil, timestamp: timestamp)
    }
    guard let raw = sqlite3_column_text(stmt, offset) else { return .unknown }
    let phase: Phase
    switch String(cString: raw) {
    case "CASCADE_RUN_STATUS_RUNNING": phase = .running
    case "CASCADE_RUN_STATUS_IDLE": phase = .idle
    case "CASCADE_RUN_STATUS_FAILED": phase = .failed
    default: return .unknown
    }
    return Self(phase: phase, turn: nil, timestamp: timestamp)
  }
}

/// Serial, bounded, append-only reader. Retain decoded state and a cursor, never the JSONL bytes.
public struct CodexActivityReader: Sendable {
  private var stream = AgentSnapshot.CodexLifecycle()
  private var identity: UInt64?
  private var offset: UInt64 = 0
  private var size: UInt64 = 0
  private var modified: timespec?
  public private(set) var bytesRead = 0
  public init() {}

  public mutating func read(_ file: URL, session: UUID) -> AgentSnapshot {
    bytesRead = 0
    guard file.lastPathComponent.lowercased().hasSuffix(session.uuidString.lowercased() + ".jsonl")
    else { return .unknown }
    let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      identity = nil
      return .unknown
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0
    else {
      identity = nil
      return .unknown
    }
    let end = UInt64(info.st_size)
    let same = identity == info.st_ino
    if same, size == end, modified?.tv_sec == info.st_mtimespec.tv_sec,
      modified?.tv_nsec == info.st_mtimespec.tv_nsec
    {
      return stream.latest
    }
    let limit: UInt64 = 2 << 20
    let append = same && end > size && end - offset <= limit && stream.terminal.count < 512
    let from = append ? offset : end > limit ? end - limit : 0
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    do {
      try handle.seek(toOffset: from)
      guard let data = try handle.read(upToCount: Int(end - from)), data.count == end - from
      else {
        identity = nil
        return .unknown
      }
      bytesRead = data.count
      if !append { stream = .init() }
      stream.consume(data, skipFirst: !append && from > 0)
      if stream.outOfOrder {
        // A delayed lifecycle record crossed a read boundary. Reorder the bounded tail once.
        identity = nil
        let extra = bytesRead
        let result = read(file, session: session)
        bytesRead += extra
        return result
      }
      offset = from + UInt64(data.lastIndex(of: 10).map { $0 + 1 } ?? 0)
      identity = info.st_ino
      modified = info.st_mtimespec
      size = end
      return stream.latest
    } catch {
      identity = nil
      return .unknown
    }
  }
}

public struct Delivery: Codable, Identifiable, Hashable, Sendable {
  public let binding: UUID
  public let turn: String
  public let path: String
  public let revision: String
  public let digest: String
  public var id: String {
    [binding.uuidString, turn, path, revision, digest].map { "\($0.utf8.count):\($0)" }.joined()
  }
  public enum Issue: Error { case invalid, unavailable, changed }

  // Resolve each component through the already open parent, including the final file.
  private static func readChecked<T>(
    _ path: String, root: URL, limit: Int, read: (Int32, Int) throws -> T
  ) throws -> T {
    let parts = path.components(separatedBy: "/")
    guard !path.contains(":"), parts.count < 64,
      parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." && !$0.utf8.contains(0) })
    else { throw Issue.invalid }
    var fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { throw Issue.unavailable }
    defer { close(fd) }
    for (i, name) in parts.enumerated() {
      let next = openat(
        fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | (i == parts.count - 1 ? 0 : O_DIRECTORY))
      guard next >= 0 else { throw Issue.unavailable }
      close(fd)
      fd = next
    }
    var before = stat()
    var after = stat()
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
      before.st_flags & UInt32(SF_DATALESS) == 0, before.st_size > 0, before.st_size <= limit
    else { throw Issue.unavailable }
    let result = try read(fd, Int(before.st_size))
    guard fstat(fd, &after) == 0, before.st_size == after.st_size,
      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
      before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
    else { throw Issue.changed }
    return result
  }

  private static func contents(_ path: String, root: URL, limit: Int) throws -> Data {
    try readChecked(path, root: root, limit: limit) { fd, size in
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      guard let data = try file.read(upToCount: size + 1), data.count == size
      else { throw Issue.changed }
      return data
    }
  }

  // Discovery and background verification need only the digest. Keep the same
  // descriptor open from path traversal through the final metadata check.
  private static func fileDigest(_ path: String, root: URL) throws -> String {
    try readChecked(path, root: root, limit: 64 << 20) { fd, size in
      var hash = SHA256()
      var remaining = size
      try withUnsafeTemporaryAllocation(byteCount: min(size, 256 << 10), alignment: 16) { buffer in
        while remaining > 0 {
          let count = Darwin.read(fd, buffer.baseAddress, min(remaining, buffer.count))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw Issue.changed }
          hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
          remaining -= count
        }
      }
      return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
  }

  private static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  public static func manual(_ b: AgentBinding, path: String) throws -> Self {
    let digest = try fileDigest(path, root: b.root)
    return Self(binding: b.id, turn: "manual", path: path, revision: "manual", digest: digest)
  }
  public static func discover(_ b: AgentBinding) throws -> [Self] {
    struct List: Decodable {
      struct Item: Decodable { let path, revision: String }
      let schema: Int
      let sessionID, turnID: String
      let artifacts: [Item]
    }
    let bytes = try contents(b.manifest, root: b.root, limit: 65536)
    let list = try JSONDecoder().decode(List.self, from: bytes)
    guard list.schema == 1, !list.turnID.isEmpty, list.artifacts.count <= 16,
      UUID(uuidString: list.sessionID) == b.session
        || (b.alias == list.sessionID && !list.sessionID.isEmpty),
      Set(list.artifacts.map(\.path)).count == list.artifacts.count
    else { throw Issue.invalid }
    return try list.artifacts.map { item in
      let digest = try fileDigest(item.path, root: b.root)
      return Self(
        binding: b.id, turn: list.turnID, path: item.path, revision: item.revision,
        digest: digest)
    }
  }
  public static func external(_ b: AgentBinding, url: URL) throws -> Self {
    guard url.isFileURL else { throw Issue.invalid }
    let base = url.deletingLastPathComponent().resolvingSymlinksInPath()
    let digest = try fileDigest(url.lastPathComponent, root: base)
    return Self(
      binding: b.id, turn: "manual", path: base.appendingPathComponent(url.lastPathComponent).path,
      revision: "external", digest: digest)
  }
  private var external: Bool { turn == "manual" && revision == "external" && path.hasPrefix("/") }
  public func url(root: URL) -> URL {
    external ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
  }
  public func verifiedArchive(_ record: FileTransitItem, managedRoot: URL) throws -> Data {
    guard record.originalPath == nil, let path = record.managedPath,
      FileTransitRepository.isValidManagedPath(path)
    else { throw Issue.invalid }
    let data = try Self.contents(path, root: managedRoot, limit: 64 << 20)
    guard Self.hash(data) == digest else { throw Issue.changed }
    return data
  }
  public func verify(root: URL) throws {
    let target = url(root: root)
    let actual = try Self.fileDigest(
      external ? target.lastPathComponent : path,
      root: external ? target.deletingLastPathComponent() : root)
    guard actual == digest else { throw Issue.changed }
  }
  public func verifiedData(root: URL) throws -> Data {
    let target = url(root: root)
    let data = try Self.contents(
      external ? target.lastPathComponent : path,
      root: external ? target.deletingLastPathComponent() : root, limit: 64 << 20)
    guard Self.hash(data) == digest else { throw Issue.changed }
    return data
  }
}
