import Foundation
import CoreServices
import CSQLite

/// A delivery boundary, never a new catalog root. The empty relative path
/// owns everything outside the independently watched direct children.
struct IndexWatchRegion: Equatable, Sendable {
    let rootID: String
    let rootPath: String
    let scope: String
    let children: [String]
    let exclusions: [String]

    var path: String { scope.isEmpty ? rootPath : Self.child(scope, of: rootPath) }
    var keys: [String] { [""] + children }
    private static func child(_ name: String, of base: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }

    // A stream rooted at /System also receives live events for the entire
    // Data volume through /System/Volumes/Data, including /Users. Keep the
    // logical /System tree in the remainder instead of duplicating delivery
    // or excluding Data-backed /System/Library firmlinks.
    static let systemChildren = ["Applications", "Users", "Library", "opt", "private", "usr"]

    static func plan(for root: IndexedRoot, ignoredPaths: [String], names: [String]? = nil) -> [Self] {
        let candidates = names ?? (root.path == "/" ? systemChildren : [])
        let children = Set(candidates.filter { name in
            guard !name.isEmpty, !name.contains("/"), IndexRelativePath.validated(name) else { return false }
            var info = stat()
            return lstat(child(name, of: root.path), &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
        }).sorted().prefix(8)
        let branches = Array(children)
        let delegated = branches.map { child($0, of: root.path) }
        // Only directories already ignored by the index are eligible. Never
        // exclude a file, a sibling prefix, an ancestor or a symbolic link.
        let ignored = ignoredPaths.reversed().filter { path in
            var info = stat()
            return path.hasPrefix(root.path == "/" ? "/" : root.path + "/") && path != root.path
                && lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
                && (IndexPathFilter.canonicalPath(path) == path || path == "/private/var" || path == "/private/tmp")
        }
        return (branches + [""]).map { scope in
            let base = scope.isEmpty ? root.path : child(scope, of: root.path)
            var exclude = scope.isEmpty ? delegated : []
            for dir in ignored where exclude.count < 8 {
                guard dir != base, IndexRelativePath.contains(base == "/" ? "" : base, dir),
                      !exclude.contains(where: { IndexRelativePath.contains($0, dir) }) else { continue }
                exclude.append(dir)
            }
            return Self(rootID: root.id, rootPath: root.path, scope: scope, children: branches, exclusions: exclude)
        }
    }

    /// Match the scanner's treatment of .app bundles before resolving any
    /// inner symlinks. Keep the newest ID and never collapse recovery flags.
    func coalesced(_ events: [FileChangeEvent]) -> [FileChangeEvent] {
        var result: [FileChangeEvent] = []
        var packages: [String: Int] = [:]
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        for event in events {
            guard !event.requiresFullScan, !event.historyDone, !event.mustScanSubDirs,
                  event.flags & UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) == 0,
                  event.path.hasPrefix(prefix),
                  let suffix = event.path.range(of: ".app/", options: .caseInsensitive) else {
                result.append(event)
                continue
            }
            let bundle = String(event.path[..<suffix.upperBound].dropLast())
            guard bundle.hasPrefix(prefix) else { result.append(event); continue }
            if let index = packages[bundle] {
                result[index].id = max(result[index].id, event.id)
            } else {
                packages[bundle] = result.count
                result.append(FileChangeEvent(path: bundle, flags: FileChangeEvent.exactFileFlag, id: event.id))
            }
        }
        return result
    }

    /// A lost stream must reconcile its entire coverage, even if the callback
    /// only names one file. Include deleted top-level entries from the catalog.
    func repairScopes(database: SearchDatabase) throws -> [String] {
        if !scope.isEmpty { return [scope] }
        guard !children.isEmpty else { return [""] }
        let current = try FileManager.default.contentsOfDirectory(atPath: rootPath)
        guard current.count <= 4096 else { return [""] }
        let known = try database.indexedTopLevelNames(rootID: rootID)
        let names = Set(current).union(known).subtracting(children)
        guard names.allSatisfy(IndexRelativePath.validated) else { return [""] }
        return names.sorted()
    }
}

extension SearchDatabase {
    /// Jump over each subtree in the covering path index. Listing the top
    /// level must not turn a gap in the remainder stream into a catalog scan.
    func indexedTopLevelNames(rootID: String) throws -> Set<String> {
        try synchronized {
            let stmt = try prepare("SELECT relative_path FROM files WHERE root_id=? AND relative_path>=? ORDER BY relative_path LIMIT 1")
            defer { sqlite3_finalize(stmt) }
            var lower = ""
            var names = Set<String>()
            while true {
                sqlite3_reset(stmt)
                try bind([.string(rootID), .string(lower)], to: stmt)
                guard try next(stmt) else { return names }
                let path = text(stmt, 0)
                guard !path.isEmpty, names.count <= 4096 else { throw CocoaError(.fileReadCorruptFile) }
                if let slash = path.utf8.firstIndex(of: 47) {
                    let top = String(decoding: path.utf8[..<slash], as: UTF8.self)
                    names.insert(top)
                    lower = top + "0" // first byte after the "top/" prefix
                } else {
                    names.insert(path)
                    lower = path + "\u{1}" // paths cannot contain NUL
                }
            }
        }
    }
}
