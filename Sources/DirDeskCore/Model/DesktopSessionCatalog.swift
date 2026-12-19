import Foundation
import SQLite3

/// Bounded desktop metadata for automatic association. No conversation text or tool payloads.
public struct DesktopSessionCatalog {
  public struct Entry: Equatable, Sendable {
    public let session: UUID
    public let updated: Date
    public let metadata: URL
    public let workspace: URL?
    public var location: String? { workspace?.lastPathComponent }
    public let status: AgentSnapshot?
  }
  public static func database(_ source: AgentBinding.Source, home: URL, codexHome: URL) -> URL {
    source == .codex
      ? codexHome.appendingPathComponent("state_5.sqlite")
      : home.appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
  }
  public static func read(
    _ source: AgentBinding.Source, home: URL, codexHome: URL,
    recent: Bool = false
  ) -> [Entry] {
    let file = database(source, home: home, codexHome: codexHome)
    return withDatabase(file) { db in
      let limit = recent ? 8 : 50
      let query =
        source == .codex
        ? """
        SELECT id,updated_at,rollout_path,cwd FROM threads
        WHERE originator='Codex Desktop' AND archived=0 AND attached_thread_parent_id IS NULL
        ORDER BY updated_at DESC LIMIT \(limit)
        """
        : """
        SELECT conversation_id,strftime('%s',last_modified_time),NULL,workspace_uris,
          status,strftime('%s', last_modified_time),killed
        FROM conversation_summaries WHERE source='' AND coalesce(nesting_depth,0)=0
        ORDER BY last_modified_time DESC LIMIT \(limit)
        """
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
      func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
      var entries = [Entry]()
      // Concurrent threads often share one root. Resolve and validate it once per query.
      var roots = [URL: URL]()
      func local(_ url: URL) -> URL? {
        if let cached = roots[url] { return cached }
        guard let root = localDirectory(url, home: home) else { return nil }
        roots[url] = root
        return root
      }
      let prefix = codexHome.appendingPathComponent("sessions").resolvingSymlinksInPath().path + "/"
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let id = text(0).flatMap(UUID.init(uuidString:)) else { continue }
        let date = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        let status = source == .gravity ? AgentSnapshot.gravityRow(stmt, offset: 4) : nil
        if recent && date.timeIntervalSinceNow < -86400 && status?.phase != .running { continue }
        var path = file
        var folder: URL?
        if source == .codex {
          guard let raw = text(2) else { continue }
          path = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
          guard path.path.hasPrefix(prefix),
            path.lastPathComponent.lowercased().hasSuffix(id.uuidString.lowercased() + ".jsonl")
          else { continue }
          if let cwd = text(3), cwd.hasPrefix("/") {
            folder = local(URL(fileURLWithPath: cwd, isDirectory: true))
          }
        } else if let value = text(3),
          let refs = try? JSONDecoder().decode([String].self, from: Data(value.utf8)),
          refs.count == 1
        {
          if let url = URL(string: refs[0]) {
            folder = local(url)
          }
        }
        entries.append(
          .init(session: id, updated: date, metadata: path, workspace: folder, status: status))
      }
      return entries
    } ?? []
  }

  /// Reject remote authorities, ambiguous relative paths, placeholders and overly broad roots.
  public static func localDirectory(_ url: URL, home: URL) -> URL? {
    guard url.isFileURL, url.path.hasPrefix("/"), url.user == nil, url.password == nil,
      url.port == nil, url.query == nil, url.fragment == nil,
      ["", "localhost"].contains(url.host?.lowercased() ?? ""),
      !url.path.utf8.contains(0)
    else { return nil }
    let root = URL(fileURLWithPath: url.path, isDirectory: true).standardizedFileURL
      .resolvingSymlinksInPath()
    guard root.pathComponents.count > 2,
      root.path != home.standardizedFileURL.resolvingSymlinksInPath().path,
      let values = try? root.resourceValues(forKeys: [
        .isDirectoryKey, .volumeIsLocalKey, .isUbiquitousItemKey,
      ]),
      values.isDirectory == true, values.volumeIsLocal == true, values.isUbiquitousItem != true
    else { return nil }
    return root
  }

  /// Checkpointed WAL databases can lack sidecars. Read them without creating any,
  /// retrying through SQLite's normal locking if a writer arrived during the query.
  static func withDatabase<T>(_ file: URL, read: (OpaquePointer) -> T) -> T? {
    func query(_ path: String, flags: Int32) -> T? {
      var db: OpaquePointer?
      defer { sqlite3_close(db) }
      guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else { return nil }
      sqlite3_busy_timeout(db, 150)
      return read(db)
    }
    func quiet() -> Bool {
      !FileManager.default.fileExists(atPath: file.path + "-wal")
        && !FileManager.default.fileExists(atPath: file.path + "-journal")
    }
    var before = stat()
    var after = stat()
    if quiet(), stat(file.path, &before) == 0 {
      let result = query(
        file.absoluteString + "?immutable=1&mode=ro", flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
      if quiet(), stat(file.path, &after) == 0, before.st_ino == after.st_ino,
        before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
      {
        return result
      }
    }
    return query(file.path, flags: SQLITE_OPEN_READONLY)
  }
}
