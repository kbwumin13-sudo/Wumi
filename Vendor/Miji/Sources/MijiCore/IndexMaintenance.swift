import Foundation
import CSQLite

public struct IndexMaintenanceReport: Equatable, Sendable {
    public var autoVacuumMode: Int
    public var freelistBefore: Int64
    public var freelistAfter: Int64
    public var ftsSegmentsBefore: Int
    public var mergedFTS: Bool
    public var reclaimedPages: Int64 { max(0, freelistBefore - freelistAfter) }
}

public struct IndexCompactionOptions: Equatable, Sendable {
    /// Apply `ContentIndexPolicy` so ineligible files keep their filename rows
    /// while stripping bloated machine/cache/log content blobs and FTS terms.
    public var smartContentFiltering = false
    /// Prune offline external roots with at most `maxTinyOfflineRootFiles` files
    /// (typically transient `.dmg` installer images captured by older builds).
    public var pruneTinyOfflineExternalRoots = false
    public var maxTinyOfflineRootFiles = 20

    public init(smartContentFiltering: Bool = false,
                pruneTinyOfflineExternalRoots: Bool = false,
                maxTinyOfflineRootFiles: Int = 20) {
        self.smartContentFiltering = smartContentFiltering
        self.pruneTinyOfflineExternalRoots = pruneTinyOfflineExternalRoots
        self.maxTinyOfflineRootFiles = maxTinyOfflineRootFiles
    }
}

public struct IndexCompactionProgress: Codable, Sendable {
    public var phase: String
    public var files: Int64
    public var contentFiles: Int64
    public var blobs: Int64
    public var databaseBytes: Int64
}

public struct IndexCompactionResult: Codable, Sendable {
    public var rootsKept: Int
    public var rootsPruned: Int
    public var filesKept: Int64
    public var contentFilesKept: Int64
    public var contentFilesStripped: Int64
    public var blobsKept: Int64
    public var sourceBytes: Int64
    public var destinationBytes: Int64
}

extension SearchDatabase {
    /// Lightweight idle-time maintenance: incrementally returns freelist pages
    /// to the OS when `auto_vacuum=INCREMENTAL` is active, and runs a bounded
    /// FTS5 segment merge when deletions/updates have fragmented the index.
    @discardableResult
    public func performIdleMaintenance(minFreelistPages: Int64 = 1024,
                                       maxVacuumPages: Int = 512,
                                       maxFTSSegments: Int = 8,
                                       ftsMergePages: Int = 64) throws -> IndexMaintenanceReport {
        try synchronized {
            let autoVacuum = Int(try pragmaInt64("PRAGMA auto_vacuum"))
            let freelistBefore = try pragmaInt64("PRAGMA freelist_count")
            var ftsSegments = 0
            do {
                let stmt = try prepare("SELECT count(DISTINCT segid) FROM content_fts_idx")
                defer { sqlite3_finalize(stmt) }
                if try next(stmt) { ftsSegments = Int(sqlite3_column_int64(stmt, 0)) }
            }

            var mergedFTS = false
            if ftsSegments > maxFTSSegments, ftsMergePages > 0 {
                // Negative page budget in FTS5 starts an incremental merge even
                // below the default automerge threshold, bounded to |N| pages.
                try run("INSERT INTO content_fts(content_fts, rank) VALUES('merge', ?)", [.integer(Int64(-ftsMergePages))])
                mergedFTS = true
            }

            let freelistMid = mergedFTS ? try pragmaInt64("PRAGMA freelist_count") : freelistBefore
            if autoVacuum == 2, freelistMid >= minFreelistPages, maxVacuumPages > 0 {
                try execute("PRAGMA incremental_vacuum(\(maxVacuumPages));")
            }

            let freelistAfter = try pragmaInt64("PRAGMA freelist_count")
            return IndexMaintenanceReport(
                autoVacuumMode: autoVacuum,
                freelistBefore: freelistBefore,
                freelistAfter: freelistAfter,
                ftsSegmentsBefore: ftsSegments,
                mergedFTS: mergedFTS
            )
        }
    }

    func pragmaInt64(_ pragma: String) throws -> Int64 {
        let stmt = try prepare(pragma)
        defer { sqlite3_finalize(stmt) }
        guard try next(stmt) else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    /// Rebuilds an existing v2 index into a compact, zero-fragmentation database
    /// with `auto_vacuum=INCREMENTAL`, preserving all filename rows and all
    /// eligible extracted content/OCR blobs without re-extracting source files.
    @discardableResult
    public static func compact(from sourceURL: URL, to destinationURL: URL,
                               options: IndexCompactionOptions = IndexCompactionOptions(),
                               progress: (IndexCompactionProgress) -> Void = { _ in }) throws -> IndexCompactionResult {
        guard sourceURL.standardizedFileURL != destinationURL.standardizedFileURL else {
            throw SearchDatabaseError(message: "压缩目标必须是另一个文件")
        }
        let walPath = sourceURL.path + "-wal"
        if let attributes = try? FileManager.default.attributesOfItem(atPath: walPath),
           let size = attributes[.size] as? NSNumber, size.int64Value > 0 {
            throw SearchDatabaseError(message: "请先退出写入进程并 checkpoint WAL，再执行索引压缩")
        }
        let sourceAttributes = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let sourceBytes = (sourceAttributes[.size] as? NSNumber)?.int64Value ?? 0

        let source = try SearchDatabase(url: sourceURL, readOnly: true, immutable: true)
        let version = try source.pragmaInt64("PRAGMA user_version")
        guard version == 2 else {
            throw SearchDatabaseError(message: "索引压缩仅支持版本2索引（当前版本：\(version)）")
        }

        // Reject non-empty destination to prevent accidental overwrite.
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            let existingSize = ((try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if existingSize > 0 {
                throw SearchDatabaseError(message: "压缩目标文件已存在且非空：\(destinationURL.path)")
            }
        }

        let destination = try SearchDatabase(url: destinationURL)
        try destination.execute("""
            PRAGMA foreign_keys=OFF;
            PRAGMA synchronous=OFF;
            PRAGMA cache_size=-131072;
            PRAGMA temp_store=MEMORY;
            DROP TRIGGER IF EXISTS content_insert;
            DROP TRIGGER IF EXISTS content_delete;
            DROP TRIGGER IF EXISTS files_delete;
            DROP TRIGGER IF EXISTS files_content_update;
            DROP TRIGGER IF EXISTS names_insert;
            DROP TRIGGER IF EXISTS names_delete;
            DROP TRIGGER IF EXISTS names_update;
            DROP INDEX IF EXISTS files_pending;
            DROP INDEX IF EXISTS files_generation;
            DROP INDEX IF EXISTS files_kind;
            DROP INDEX IF EXISTS files_extension;
            DROP INDEX IF EXISTS files_with_content;
            DROP INDEX IF EXISTS name_changes_revision;
            """)

        // Detect optional Wumi metadata table in source so both standalone Miji
        // and DirDesk/Wumi databases compact losslessly with one implementation.
        let hasWumiMetadata: Bool = try {
            let stmt = try source.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='wumi_file_metadata'")
            defer { sqlite3_finalize(stmt) }
            return try source.next(stmt)
        }()
        if hasWumiMetadata {
            try destination.execute("""
                CREATE TABLE IF NOT EXISTS wumi_file_metadata (
                  file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE,
                  created REAL, is_directory INTEGER, is_package INTEGER
                );
                """)
        }

        func report(_ phase: String, files: Int64, contentFiles: Int64, blobs: Int64) {
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
            progress(IndexCompactionProgress(phase: phase, files: files, contentFiles: contentFiles, blobs: blobs, databaseBytes: bytes))
        }

        // 1. Filter and copy roots.
        var keptRoots: [String: String] = [:] // id -> path
        var prunedRoots = 0
        do {
            let countStmt = try source.prepare("SELECT root_id, count(*) FROM files GROUP BY root_id")
            var rootFileCounts: [String: Int] = [:]
            while try source.next(countStmt) {
                rootFileCounts[source.text(countStmt, 0)] = Int(sqlite3_column_int64(countStmt, 1))
            }
            sqlite3_finalize(countStmt)

            let rootStmt = try source.prepare("SELECT id, payload, online, enabled FROM roots ORDER BY id")
            defer { sqlite3_finalize(rootStmt) }
            try destination.transaction {
                while try source.next(rootStmt) {
                    let id = source.text(rootStmt, 0)
                    let payload = source.text(rootStmt, 1)
                    let online = sqlite3_column_int64(rootStmt, 2)
                    let enabled = sqlite3_column_int64(rootStmt, 3)
                    let root = try source.decoder.decode(IndexedRoot.self, from: Data(payload.utf8))
                    let fileCount = rootFileCounts[id, default: 0]
                    if options.pruneTinyOfflineExternalRoots,
                       root.isExternal, online == 0, fileCount <= options.maxTinyOfflineRootFiles {
                        prunedRoots += 1
                        continue
                    }
                    keptRoots[id] = root.path
                    try destination.run("INSERT INTO roots(id,payload,online,enabled) VALUES(?,?,?,?)",
                                        [.string(id), .string(payload), .integer(online), .integer(enabled)])
                }
            }
        }
        report("roots", files: 0, contentFiles: 0, blobs: 0)

        // 2. Copy files (preserving IDs and filename rows; stripping ineligible content refs).
        var keptFileIDs = Set<Int64>()
        var keptBlobIDs = Set<Int64>()
        var filesKept: Int64 = 0
        var contentFilesKept: Int64 = 0
        var contentFilesStripped: Int64 = 0
        do {
            let columns = "id,root_id,relative_path,name,extension,kind,size,modified,inode,content_state,content_error,generation,content_id,name_search,pinyin_search,initials_search,path_search"
            let reader = try source.prepare("SELECT \(columns) FROM files ORDER BY id")
            defer { sqlite3_finalize(reader) }
            let insert = try destination.prepare("INSERT INTO files(\(columns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)")
            defer { sqlite3_finalize(insert) }

            try destination.execute("BEGIN IMMEDIATE")
            do {
                var batch = 0
                while try source.next(reader) {
                    let rootID = source.text(reader, 1)
                    guard let rootPath = keptRoots[rootID] else { continue }

                    let fid = sqlite3_column_int64(reader, 0)
                    let relPath = source.text(reader, 2)
                    let name = source.text(reader, 3)
                    let ext = source.text(reader, 4)
                    let kindRaw = source.text(reader, 5)
                    let kind = FileKind(rawValue: kindRaw) ?? .other
                    let size = sqlite3_column_int64(reader, 6)
                    let modified = sqlite3_column_double(reader, 7)
                    let inode = sqlite3_column_int64(reader, 8)
                    var contentState = source.text(reader, 9)
                    var contentError: Value = sqlite3_column_type(reader, 10) == SQLITE_NULL ? .null : .string(source.text(reader, 10))
                    let generation = sqlite3_column_int64(reader, 11)
                    var contentID: Value = sqlite3_column_type(reader, 12) == SQLITE_NULL ? .null : .integer(sqlite3_column_int64(reader, 12))

                    let eligible = ContentIndexPolicy.shouldExtractContent(
                        rootPath: rootPath, relativePath: relPath, name: name,
                        fileExtension: ext, kind: kind, size: size,
                        smartFiltering: options.smartContentFiltering
                    )
                    if options.smartContentFiltering && !eligible {
                        if case .integer = contentID { contentFilesStripped += 1 }
                        contentID = .null
                        contentState = "skipped"
                        contentError = .null
                    } else if case .integer(let cid) = contentID {
                        keptBlobIDs.insert(cid)
                        contentFilesKept += 1
                    }

                    if hasWumiMetadata { keptFileIDs.insert(fid) }
                    filesKept += 1

                    sqlite3_reset(insert)
                    sqlite3_clear_bindings(insert)
                    try destination.bind([
                        .integer(fid), .string(rootID), .string(relPath), .string(name),
                        .string(ext), .string(kindRaw), .integer(size), .real(modified),
                        .integer(inode), .string(contentState), contentError, .integer(generation),
                        contentID, .string(source.text(reader, 13)), .string(source.text(reader, 14)),
                        .string(source.text(reader, 15)), .string(source.text(reader, 16)),
                    ], to: insert)
                    try destination.done(insert)

                    batch += 1
                    if batch >= 5000 {
                        try destination.execute("COMMIT")
                        batch = 0
                        report("files", files: filesKept, contentFiles: contentFilesKept, blobs: 0)
                        try destination.execute("BEGIN IMMEDIATE")
                    }
                }
                try destination.execute("COMMIT")
            } catch {
                try? destination.execute("ROLLBACK")
                throw error
            }
        }
        report("files", files: filesKept, contentFiles: contentFilesKept, blobs: 0)

        // 3. Copy wumi_file_metadata if present.
        if hasWumiMetadata {
            let reader = try source.prepare("SELECT file_id, created, is_directory, is_package FROM wumi_file_metadata ORDER BY file_id")
            defer { sqlite3_finalize(reader) }
            let insert = try destination.prepare("INSERT INTO wumi_file_metadata(file_id,created,is_directory,is_package) VALUES(?,?,?,?)")
            defer { sqlite3_finalize(insert) }

            try destination.execute("BEGIN IMMEDIATE")
            do {
                var batch = 0
                while try source.next(reader) {
                    let fid = sqlite3_column_int64(reader, 0)
                    guard keptFileIDs.contains(fid) else { continue }
                    let created: Value = sqlite3_column_type(reader, 1) == SQLITE_NULL ? .null : .real(sqlite3_column_double(reader, 1))
                    let isDir: Value = sqlite3_column_type(reader, 2) == SQLITE_NULL ? .null : .integer(sqlite3_column_int64(reader, 2))
                    let isPkg: Value = sqlite3_column_type(reader, 3) == SQLITE_NULL ? .null : .integer(sqlite3_column_int64(reader, 3))
                    sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                    try destination.bind([.integer(fid), created, isDir, isPkg], to: insert)
                    try destination.done(insert)
                    batch += 1
                    if batch >= 10_000 {
                        try destination.execute("COMMIT")
                        batch = 0
                        try destination.execute("BEGIN IMMEDIATE")
                    }
                }
                try destination.execute("COMMIT")
            } catch {
                try? destination.execute("ROLLBACK")
                throw error
            }
            keptFileIDs.removeAll(keepingCapacity: false)
        }

        // 4. Copy referenced content_blobs verbatim (no re-extraction or re-compression).
        var blobsKept: Int64 = 0
        do {
            let reader = try source.prepare("SELECT id, digest, packed FROM content_blobs ORDER BY id")
            defer { sqlite3_finalize(reader) }
            let insert = try destination.prepare("INSERT INTO content_blobs(id,digest,packed) VALUES(?,?,?)")
            defer { sqlite3_finalize(insert) }

            try destination.execute("BEGIN IMMEDIATE")
            do {
                var batch = 0
                while try source.next(reader) {
                    let bid = sqlite3_column_int64(reader, 0)
                    guard keptBlobIDs.contains(bid) else { continue }
                    try autoreleasepool {
                        let digest = source.blob(reader, 1)
                        let packed = source.blob(reader, 2)
                        sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                        try destination.bind([.integer(bid), .blob(digest), .blob(packed)], to: insert)
                        try destination.done(insert)
                    }
                    blobsKept += 1
                    batch += 1
                    if batch >= 1000 {
                        try destination.execute("COMMIT")
                        batch = 0
                        report("blobs", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)
                        try checkFreeSpace(near: destinationURL)
                        try destination.execute("BEGIN IMMEDIATE")
                    }
                }
                try destination.execute("COMMIT")
            } catch {
                try? destination.execute("ROLLBACK")
                throw error
            }
            keptBlobIDs.removeAll(keepingCapacity: false)
        }
        report("blobs", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)

        // 5. Copy catalog_state revision (+1 so existing name caches cleanly refresh) & sqlite_sequence.
        try destination.transaction {
            var rev: Int64 = 1
            let revStmt = try source.prepare("SELECT revision FROM catalog_state WHERE id=1")
            if try source.next(revStmt) { rev = sqlite3_column_int64(revStmt, 0) + 1 }
            sqlite3_finalize(revStmt)
            try destination.run("UPDATE catalog_state SET revision=? WHERE id=1", [.integer(rev)])

            let seqStmt = try source.prepare("SELECT name, seq FROM sqlite_sequence")
            defer { sqlite3_finalize(seqStmt) }
            while try source.next(seqStmt) {
                let name = source.text(seqStmt, 0)
                let seq = sqlite3_column_int64(seqStmt, 1)
                if name == "files" || name == "content_blobs" {
                    try destination.run("UPDATE sqlite_sequence SET seq=? WHERE name=? AND seq<?",
                                        [.integer(seq), .string(name), .integer(seq)])
                }
            }
        }

        // 6. Bulk populate content_fts in batches, then optimize + verify.
        var indexedID: Int64 = 0
        var indexedBlobs: Int64 = 0
        while true {
            let endStmt = try destination.prepare("SELECT max(id), count(*) FROM (SELECT id FROM content_blobs WHERE id>? ORDER BY id LIMIT 2000)")
            try destination.bind([.integer(indexedID)], to: endStmt)
            _ = try destination.next(endStmt)
            let batchCount = sqlite3_column_int64(endStmt, 1)
            let last = sqlite3_column_type(endStmt, 0) == SQLITE_NULL ? indexedID : sqlite3_column_int64(endStmt, 0)
            sqlite3_finalize(endStmt)
            if batchCount == 0 { break }

            try destination.transaction {
                try destination.run("INSERT INTO content_fts(rowid,terms) SELECT id,miji_content(packed) FROM content_blobs WHERE id>? AND id<=? ORDER BY id",
                                    [.integer(indexedID), .integer(last)])
            }
            indexedID = last
            indexedBlobs += batchCount
            report("fts:\(indexedBlobs)/\(blobsKept)", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)
            try checkFreeSpace(near: destinationURL)
        }

        report("optimize-fts", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)
        try destination.run("INSERT INTO content_fts(content_fts) VALUES('optimize')")
        try destination.run("INSERT INTO content_fts(content_fts) VALUES('integrity-check')")

        // 7. Recreate all secondary indexes and triggers via authoritative schema.
        report("indexes", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)
        try destination.transaction { try destination.execute(Self.schema) }
        try destination.execute("PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA incremental_vacuum; PRAGMA wal_checkpoint(TRUNCATE);")

        // 8. Verify integrity and foreign keys.
        report("verify", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)
        let check = try destination.prepare("PRAGMA quick_check")
        let checkOK = try destination.next(check) && destination.text(check, 0) == "ok"
        sqlite3_finalize(check)
        guard checkOK else { throw SearchDatabaseError(message: "压缩后数据库完整性检查失败") }

        let fk = try destination.prepare("PRAGMA foreign_key_check")
        defer { sqlite3_finalize(fk) }
        guard try !destination.next(fk) else { throw SearchDatabaseError(message: "压缩后外键引用校验失败") }

        let after = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        guard sourceAttributes[.modificationDate] as? Date == after[.modificationDate] as? Date,
              sourceAttributes[.size] as? NSNumber == after[.size] as? NSNumber else {
            throw SearchDatabaseError(message: "压缩过程中源索引发生变化，未标记为可切换")
        }

        let destinationBytes = ((try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        report("complete", files: filesKept, contentFiles: contentFilesKept, blobs: blobsKept)
        return IndexCompactionResult(
            rootsKept: keptRoots.count,
            rootsPruned: prunedRoots,
            filesKept: filesKept,
            contentFilesKept: contentFilesKept,
            contentFilesStripped: contentFilesStripped,
            blobsKept: blobsKept,
            sourceBytes: sourceBytes,
            destinationBytes: destinationBytes
        )
    }

    private static func checkFreeSpace(near url: URL) throws {
        let space = try FileManager.default.attributesOfFileSystem(forPath: url.deletingLastPathComponent().path)
        if let free = space[.systemFreeSize] as? NSNumber, free.int64Value < 1_073_741_824 {
            throw SearchDatabaseError(message: "剩余磁盘空间不足 1 GiB，已中止压缩；原索引未修改")
        }
    }
}
