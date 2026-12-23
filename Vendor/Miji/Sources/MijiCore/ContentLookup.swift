import Foundation
import Darwin
import CSQLite

public struct LookupProgress: Sendable {
    public var matches = [SearchHit]()
    public var checked = 0
    public var bytesRead: Int64 = 0
    public var candidates = 0
    public var unavailable = 0
    public var partial = 0
    public var limited = false
    public init() {}
}

extension SearchDatabase {
    /// Use files_pending(root_id,content_state,kind,id). End each read transaction
    /// before touching files, so the live writer can checkpoint during a long search.
    func lookupBatch(root: IndexedRoot, state: String, kind: FileKind, after: Int64) throws -> [FileRecord] {
        try synchronized {
            let st = try prepare("SELECT \(Self.fileColumns) FROM files f WHERE root_id=? AND content_state=? AND kind=? AND id<? ORDER BY id DESC LIMIT 32")
            defer { sqlite3_finalize(st) }
            try bind([.string(root.id),.string(state),.string(kind.rawValue),.integer(after)],to:st)
            var rows = [FileRecord]()
            while try next(st) { rows.append(fileRecord(st)) }
            return rows
        }
    }
}

/// No directory choice, no file-system enumeration and no persisted temporary bodies.
public enum ContentLookup {
    public static func run(query: String, database: SearchDatabase, options: SearchOptions,
                           nameEngine: NameSearchEngine? = nil, fileURL: URL? = nil, preferences: IndexingPreferences = .init(),
                           continueIndexed: Bool = false, existing: [SearchHit] = [], absoluteFolder:String? = nil,
                           cancelled: @escaping () -> Bool = { false },
                           progress: (LookupProgress) -> Void = { _ in }) throws -> LookupProgress {
        let terms = QueryParser.parse(query).terms
        let words = terms.filter { $0.field == .text }
        guard words.contains(where: { !$0.isExcluded }) else { throw SearchDatabaseError(message:"请先输入正文关键词") }
        var result = LookupProgress()
        let deadline = ProcessInfo.processInfo.systemUptime + 2.0
        let budget: Int64 = 32 * 1024 * 1024
        func expired() -> Bool { ProcessInfo.processInfo.systemUptime >= deadline }
        var lastUpdate = Date()
        var seen = Set((fileURL == nil ? existing : []).map(\.path))
        func inFolder(_ path:String)->Bool {
            guard let absoluteFolder,absoluteFolder != "/" else{return true}
            return path.hasPrefix(absoluteFolder+"/")
        }
        var examined = Set<Int64>()
        let storage = database.url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
        if cancelled() { throw CancellationError() }
        let roots = try database.roots().filter { $0.enabled && (options.rootID == nil || $0.id == options.rootID) }
        func examine(_ row: FileRecord, root: IndexedRoot, prefixOnly: Bool = false) throws {
            if cancelled() { throw CancellationError() }
            if Date().timeIntervalSince(lastUpdate) > 0.15 {
                progress(result)
                lastUpdate = Date()
            }
            try autoreleasepool {
                let rel = row.relativePath, kind = row.kind, ext = row.fileExtension
                guard ContentExtractor.isText(ext), options.kind == nil || options.kind == kind,
                      options.excludedKind != kind, options.constraints.directory.map({rel.hasPrefix($0)}) ?? true,
                      options.constraints.accepts(size:row.size,modified:row.modified) else { return }
                for term in terms where term.field != .text {
                    let found: Bool
                    switch term.field {
                    case .ext: found = ext == term.value
                    case .kind: found = kind.rawValue == QueryParser.kindValue(term.value)
                    default: found = QueryParser.normalize(rel).contains(term.value)
                    }
                    if found == term.isExcluded { return }
                }
                // Reuse the directory exclusions while relaxing only extension and size rules.
                if fileURL == nil && !ContentIndexPolicy.shouldExtractContent(rootPath:root.path,relativePath:rel,
                    name:row.name,fileExtension:"txt",kind:.document,size:0) { return }
                let url = URL(fileURLWithPath:root.path).appendingPathComponent(rel)
                let path = url.path
                guard inFolder(path), !seen.contains(path), !path.hasPrefix(storage+"/"),
                      preferences.includeHidden || !rel.split(separator:"/").contains(where:{$0.hasPrefix(".")}),
                      !preferences.excludeDevelopmentCaches || !path.hasPrefix(library+"/") else { return }
                guard url.standardizedFileURL.resolvingSymlinksInPath().path == path,
                      let meta = try? FileSignature.metadata(path:path), meta.isRegular, meta.flags & UInt32(SF_DATALESS) == 0,
                      meta.signature.matches(row),
                      let values = try? url.resourceValues(forKeys:[.isUbiquitousItemKey,.ubiquitousItemDownloadingStatusKey]),
                      values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current ||
                      values.ubiquitousItemDownloadingStatus == .downloaded else { result.unavailable += 1; return }
                guard examined.insert(row.id).inserted else { return }
                let limit = prefixOnly ? 64 * 1024 : ExtractionLimits.textBytes
                let bytes = min(Int64(limit),row.size)
                guard bytes <= budget-result.bytesRead else { result.limited = true; return }
                result.bytesRead += bytes
                let body: ExtractedContent
                do {
                    if prefixOnly && row.size > limit {
                        let context = ExtractionContext(cancelled:cancelled)
                        let data = try boundedFileData(url,limit:limit,context:context,truncate:true)
                        context.append(try decodeDocumentText(data,context:context,truncated:true))
                        body = context.result()
                    } else {
                        body = try ContentExtractor.extract(url:url,cancelled:cancelled)
                    }
                }
                catch { if cancelled() { throw CancellationError() }; result.unavailable += 1; return }
                guard (try? FileSignature.metadata(path:path).signature) == meta.signature else { result.unavailable += 1; return }
                result.checked += 1
                if body.warning != nil {
                    result.partial += 1
                    // A missing excluded word in a prefix proves nothing about the rest.
                    if words.contains(where: \.isExcluded) { return }
                }
                let matches = SearchDatabase.bodyHits(body.text, words.map(\.value), hanTerms:false)
                let labels = QueryParser.normalize(body.labels.joined(separator:"\n"))
                let name = QueryParser.normalize(url.lastPathComponent)
                var romanized: (String,String)?
                var bodyTerms = [String]()
                for (i,word) in words.enumerated() {
                    var found = matches[i] || labels.contains(word.value)
                    if matches[i] && !word.isExcluded { bodyTerms.append(word.value) }
                    if !found && options.scope == .all {
                        found = name.contains(word.value)
                        if !found && word.value.utf8.allSatisfy({$0 < 128}) {
                            if romanized == nil { romanized = SearchDatabase.pinyin(name) }
                            if let romanized { found = romanized.0.contains(word.value) || romanized.1.contains(word.value) }
                        }
                    }
                    if found == word.isExcluded { return }
                }
                var temporary = row
                temporary.id = -row.id; temporary.contentState = "temporary"; temporary.contentError = body.warning
                var hit = SearchDatabase.hit(file:temporary,root:root,content:body,terms:terms,scope:options.scope,bodyTerms:bodyTerms)
                hit.matchedIn = "本次查到 · " + hit.matchedIn
                if let range = bodyTerms.compactMap({ body.text.range(of:$0,options:.caseInsensitive) }).min(by:{$0.lowerBound < $1.lowerBound}) {
                    hit.temporaryLine = 1 + body.text[..<range.lowerBound].utf8.reduce(0) { $1 == 10 ? $0+1 : $0 }
                }
                seen.insert(path)
                result.matches.append(hit)
            }
        }
        if let fileURL {
            guard let root = roots.filter({$0.relativeLocation(fileURL) != nil}).max(by:{$0.path.count < $1.path.count}),
                  root.isOnline,let path = root.relativeLocation(fileURL),
                  let file = try database.inspectedFile(rootID:root.id,path:path), ContentExtractor.isText(file.fileExtension)
            else { throw SearchDatabaseError(message:"只支持已登记、可读取的本地文本文件") }
            try examine(file,root:root)
            return result
        }
        // Round-robin roots so a large system disk cannot starve a small external disk.
        struct Cursor { let root: IndexedRoot; let state: String; let kind: FileKind; var after: Int64 = .max }
        var cursors = [Cursor]()
        for root in roots {
            guard root.isOnline, preferences.documents, !root.isExternal || preferences.externalDocuments else { continue }
            if cancelled() { throw CancellationError() }
            if expired() { result.limited = true; return result }
            let current = VolumeIdentity.refreshed(root)
            guard current.isOnline, current.path == root.path else { continue }
            for state in ["skipped","pending","error"] {
                for kind in [FileKind.document,.code] where options.kind == nil || kind == options.kind {
                    cursors.append(Cursor(root:root,state:state,kind:kind))
                }
            }
        }
        // Keep 32 slots for other types, older rows and retries. Read only a
        // prefix for large files in crowded scopes, and report partial coverage.
        if let nameEngine, options.kind == nil || options.kind == .document {
            let documents = cursors.filter { $0.kind == .document && $0.state == "skipped" }.map { $0.root.id }
            let ids = try nameEngine.lookupCandidates(options:options,roots:documents,cancelled:cancelled)
            let rows = try database.nameHits(ids:ids,query:"",cancelled:cancelled)
            for hit in rows where ["skipped","pending","error"].contains(hit.file.contentState) {
                if result.checked >= 96 { break }
                if expired() { result.limited = true; return result }
                result.candidates += 1
                try examine(hit.file,root:hit.root,prefixOnly:rows.count > 128)
                if result.matches.count >= options.limit { result.limited = true; return result }
            }
        }
        while !cursors.isEmpty {
            if cancelled() { throw CancellationError() }
            var cursor = cursors.removeFirst()
            let batch = try database.lookupBatch(root:cursor.root,state:cursor.state,kind:cursor.kind,after:cursor.after)
            for file in batch {
                if expired() || result.candidates >= 16_384 || result.checked >= 128 || result.bytesRead >= budget {
                    result.limited = true
                    return result
                }
                result.candidates += 1
                try examine(file,root:cursor.root)
                if result.matches.count >= options.limit { result.limited = true; return result }
            }
            if batch.count == 32, let last = batch.last {
                cursor.after = last.id
                cursors.append(cursor)
            }
        }
        if continueIndexed {
            progress(result)
            let indexed: [SearchHit]
            do {
                indexed = try database.searchImpl(query,options:options,includeNames:false,exhaustive:true,
                    cancelled:{cancelled() || expired()})
            } catch {
                if cancelled() { throw CancellationError() }
                result.limited = true
                return result
            }
            for hit in indexed where inFolder(hit.path) && seen.insert(hit.path).inserted { result.matches.append(hit) }
            result.limited = result.limited || indexed.count == options.limit || result.matches.count > options.limit
            result.matches = Array(result.matches.prefix(options.limit))
        }
        if cancelled() { throw CancellationError() }
        return result
    }
}
