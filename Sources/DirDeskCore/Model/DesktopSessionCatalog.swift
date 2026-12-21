import Foundation
import SQLite3

/// Bounded desktop metadata for automatic association. No conversation text or tool payloads.
public struct DesktopSessionCatalog {
  /// A project's identity is its first directory below a configured parent, independent
  /// of the saved Wumi workspace. Session roots already have symlinks resolved.
  public struct ProjectsRoot: Sendable {
    private let parent: URL
    private let prefix: String

    public init?(_ url: URL) {
      guard url.isFileURL, url.path.hasPrefix("/"), url.path != "/" else { return nil }
      parent = url.standardizedFileURL.resolvingSymlinksInPath()
      guard parent.path != "/" else { return nil }
      prefix = parent.path + "/"
    }

    public func projectDirectory(for directory: URL) -> URL? {
      guard directory.isFileURL else { return nil }
      let path = directory.path
      guard path.hasPrefix(prefix) else { return nil }
      let name = path.dropFirst(prefix.count).prefix { $0 != "/" }
      guard !name.isEmpty, !name.hasPrefix(".") else { return nil }
      return parent.appendingPathComponent(String(name), isDirectory: true)
    }
  }

  public struct Entry: Equatable, Sendable {
    public let session: UUID
    public let updated: Date
    public let metadata: URL
    public let workspace: URL?
    public var location: String? { workspace?.lastPathComponent }
    public let status: AgentSnapshot?
    public let sessionName: String?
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
      let name = nameExpression(source, db: db)
      let query =
        source == .codex
        ? """
        SELECT id,updated_at,rollout_path,cwd,\(name) FROM threads
        WHERE originator='Codex Desktop' AND archived=0 AND attached_thread_parent_id IS NULL
        ORDER BY updated_at DESC LIMIT \(limit)
        """
        : """
        SELECT conversation_id,strftime('%s',last_modified_time),NULL,workspace_uris,
          status,strftime('%s', last_modified_time),killed,\(name)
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
          .init(session: id, updated: date, metadata: path, workspace: folder, status: status,
            sessionName: cleanName(text(source == .codex ? 4 : 7))))
      }
      return entries
    } ?? []
  }

  // Codex threads.title can be the entire first prompt. Never use it or a message preview.
  // Older catalogs without the optional display-name column must still yield activity.
  private static func nameExpression(_ source: AgentBinding.Source, db: OpaquePointer) -> String {
    let table = source == .codex ? "threads" : "conversation_summaries"
    let column = source == .codex ? "name" : "title"
    guard sqlite3_table_column_metadata(db, nil, table, column, nil, nil, nil, nil, nil) == SQLITE_OK
    else { return "NULL" }
    return "substr(\(table).\(column),1,256)"
  }

  private static func cleanName(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let name = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    return name.isEmpty ? nil : name
  }

  /// Older bound and retained sessions can outlive the discovery window. Query only their IDs.
  public static func names(for ids: Set<UUID>, source: AgentBinding.Source, database: URL) -> [UUID: String] {
    guard !ids.isEmpty else { return [:] }
    return withDatabase(database) { db in
      let name = nameExpression(source, db: db)
      guard name != "NULL" else { return [:] }
      let sql = source == .codex
        ? "SELECT \(name) FROM threads WHERE id=? AND originator='Codex Desktop' AND attached_thread_parent_id IS NULL"
        : "SELECT \(name) FROM conversation_summaries WHERE conversation_id=? AND source='' AND coalesce(nesting_depth,0)=0"
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
      var result = [UUID: String]()
      for id in ids {
        sqlite3_reset(statement)
        id.uuidString.lowercased().withCString { key in
          guard sqlite3_bind_text(statement, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0)
          else { return }
          result[id] = cleanName(String(cString: value))
        }
      }
      return result
    } ?? [:]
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
