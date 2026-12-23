import Foundation
import CSQLite

/// Half-open bounds, evaluated before either result list is limited.
public struct SearchConstraints: Equatable, Sendable {
    public var minBytes: Int64?
    public var maxBytes: Int64?
    public var since: Double?
    public var before: Double?
    public private(set) var directory: String?
    public init(directory: String? = nil) {
        if let directory, !directory.isEmpty { self.directory = directory.hasSuffix("/") ? directory : directory + "/" }
    }
    var hasRange: Bool { minBytes != nil || maxBytes != nil || since != nil || before != nil }
    public func accepts(size: Int64, modified: Double) -> Bool {
        if let maxBytes, size >= maxBytes { return false }
        return size >= (minBytes ?? 0) &&
        modified >= (since ?? -.infinity) && modified < (before ?? .infinity)
    }
}

public extension IndexedRoot {
    func relativeLocation(_ url: URL) -> String? {
        let prefix = path == "/" ? "/" : path + "/"
        let value = url.standardizedFileURL.path
        if value == path { return "" }
        guard value.hasPrefix(prefix) else { return nil }
        return String(value.dropFirst(prefix.count))
    }
}

public extension FileRecord {
    var contentCandidate: Bool { [.image,.document,.code].contains(kind) }
    var coverageLabel: String {
        switch contentState {
        case "done": return "正文已收录"
        case "deferred": return "尚未下载到本机"
        case "pending": return "等待提取"
        case "error": return "提取失败 · " + (contentError ?? "请重试")
        default:
            guard contentCandidate else { return "仅文件名 · 不支持此格式的正文" }
            let reason: String
            if ["log","jsonl","map"].contains(fileExtension) { reason = "日志或映射文件" }
            else if fileExtension == "txt" && size > ContentIndexPolicy.maxPlainTextBytes { reason = "TXT 超过 4 MiB" }
            else if (kind == .code || ["csv","tsv","json","xml","sql"].contains(fileExtension)) && size > ContentIndexPolicy.maxCodeAndDataBytes {
                reason = "代码或数据文件超过 1 MiB"
            } else { reason = "目录或文件规则，未记录具体原因" }
            return "仅文件名 · 按当前规则判断：" + reason
        }
    }
}

public extension SearchDatabase {
    /// Called on demand, not on the keystroke or incremental progress paths.
    func nameOnlyCount() throws -> Int {
        try synchronized {
            let st = try prepare("SELECT count(*) FROM files WHERE content_state='skipped' AND kind IN ('document','code','image') AND content_id IS NULL")
            defer { sqlite3_finalize(st) }
            return try next(st) ? Int(sqlite3_column_int64(st,0)) : 0
        }
    }

    func inspectedFile(rootID: String, path: String) throws -> FileRecord? {
        try synchronized {
            let st = try prepare("SELECT \(Self.fileColumns) FROM files f WHERE root_id=? AND relative_path=?")
            defer { sqlite3_finalize(st) }
            try bind([.string(rootID),.string(path)], to: st)
            return try next(st) ? fileRecord(st) : nil
        }
    }

    /// Keep the previous blob until the normal, signature-checked writer replaces it.
    @discardableResult
    func retryExtraction(_ file: FileRecord? = nil) throws -> Int {
        try synchronized {
            var sql = """
                UPDATE files SET content_state='pending',content_error=NULL
                WHERE root_id IN (SELECT id FROM roots WHERE enabled=1 AND online=1)
                """
            var parameters: [Value] = []
            if let file {
                sql += " AND id=? AND root_id=? AND relative_path=? AND inode=? AND size=? AND modified=? AND content_state IN ('error','done')"
                parameters = [.integer(file.id),.string(file.rootID),.string(file.relativePath),.integer(file.inode),.integer(file.size),.real(file.modified)]
            } else { sql += " AND content_state='error'" }
            try run(sql, parameters)
            return Int(sqlite3_changes(connection))
        }
    }
}

public extension SearchDatabase {
    /// Only used for opted-in grouping, after ranking, on a reader queue.
    func folded(_ hits: [SearchHit], cancelled: () -> Bool = {false}) throws -> [SearchHit] {
        guard hits.count > 1 else { return hits }
        return try synchronized {
            let st = try prepare("SELECT content_id FROM files WHERE id=? AND content_state='done' AND content_id IS NOT NULL")
            defer { sqlite3_finalize(st) }
            var seen = Set<Int64>()
            return try hits.filter { hit in
                if cancelled() { throw CancellationError() }
                guard hit.id > 0,hit.file.contentState == "done" else { return true }
                sqlite3_reset(st)
                try bind([.integer(hit.id)],to:st)
                return try !next(st) || seen.insert(sqlite3_column_int64(st,0)).inserted
            }
        }
    }
}
