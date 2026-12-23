import Foundation
import Darwin
import DiskArbitration

public struct ScanOptions: Sendable, Codable, Equatable {
    public var includeHidden = true
    public var excludeDevelopmentCaches = false
    public var contentFolders: [String: [String]] = [:]
    public var smartContentFiltering = true
    public init(includeHidden: Bool = true, excludeDevelopmentCaches: Bool = false, smartContentFiltering: Bool = true) {
        self.includeHidden = includeHidden
        self.excludeDevelopmentCaches = excludeDevelopmentCaches
        self.smartContentFiltering = smartContentFiltering
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        includeHidden = try values.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? true
        excludeDevelopmentCaches = try values.decodeIfPresent(Bool.self, forKey: .excludeDevelopmentCaches) ?? false
        contentFolders = try values.decodeIfPresent([String:[String]].self, forKey:.contentFolders) ?? [:]
        smartContentFiltering = try values.decodeIfPresent(Bool.self, forKey: .smartContentFiltering) ?? true
    }
}
public struct ScanResult: Sendable {
    public var count: Int
    public var complete: Bool
    public var errors: [String]
    public var preservingPaths: [String] = []
}

public enum VolumeIdentity {
    public static func root(for url: URL) throws -> IndexedRoot {
        let url = url.standardizedFileURL.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey, .volumeURLKey, .volumeIsInternalKey, .volumeIsRemovableKey])
        guard values.isDirectory == true else { throw NSError(domain: "Miji", code: 1, userInfo: [NSLocalizedDescriptionKey:"请选择文件夹或磁盘。"] ) }
        let volumePath = (values.allValues[.volumeURLKey] as? URL)?.path ?? "/"
        let relative = url.path == volumePath ? "" : String(url.path.dropFirst(volumePath == "/" ? 1 : volumePath.count + 1))
        return IndexedRoot(path: url.path, volumeUUID: values.volumeUUIDString, volumeRelativePath: relative, isExternal: values.volumeIsInternal == false || values.volumeIsRemovable == true || url.path.hasPrefix("/Volumes/"))
    }
    public static func refreshed(_ root: IndexedRoot) -> IndexedRoot {
        var root = root
        let manager = FileManager.default
        var candidate = URL(fileURLWithPath: root.path).standardizedFileURL.resolvingSymlinksInPath()
        root.path = candidate.path
        if root.isExternal, let uuid = root.volumeUUID {
            let mounts = manager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? []
            if let mount = mounts.first(where: { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == uuid }) {
                candidate = root.volumeRelativePath.isEmpty ? mount : mount.appendingPathComponent(root.volumeRelativePath)
                root.path = candidate.path
            } else { root.isOnline = false; return root }
        }
        var directory: ObjCBool = false
        root.isOnline = manager.fileExists(atPath: candidate.path, isDirectory: &directory) && directory.boolValue
        if root.isOnline, let expected = root.volumeUUID, let actual = try? candidate.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString, expected != actual { root.isOnline = false }
        return root
    }
    public static func externalVolumes() -> [URL] {
        (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsInternalKey,.volumeIsRemovableKey,.volumeIsBrowsableKey], options: [.skipHiddenVolumes]) ?? []).filter {
            let v = try? $0.resourceValues(forKeys: [.volumeIsInternalKey,.volumeIsRemovableKey,.volumeIsBrowsableKey])
            return $0.path.hasPrefix("/Volumes/") && v?.volumeIsBrowsable != false
                && (v?.volumeIsInternal == false || v?.volumeIsRemovable == true)
                && !isDiskImage($0)
        }
    }
    /// Mounted `.dmg` / `.sparseimage` installer volumes report "Disk Image"
    /// via DiskArbitration; skip them so transient app installers do not
    /// accumulate as permanent offline external roots.
    static func isDiskImage(_ url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String)?.lowercased() ?? ""
        let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String)?.lowercased() ?? ""
        return model.contains("disk image") || proto.contains("disk image")
    }
}

// The boot volume's logical tree includes Data firmlinks. Other roots retain
// their volume boundary; physical mount aliases are never followed from /.
struct ScanVolumePolicy {
    let root: IndexedRoot
    let dataVolumeUUID: String?
    init(root: IndexedRoot, dataVolumeUUID: String? = nil) {
        self.root = root
        self.dataVolumeUUID = dataVolumeUUID ?? (try? URL(fileURLWithPath: "/System/Volumes/Data").resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
    }
    func skipsDirectory(path: String, volumeUUID: String?) -> Bool {
        if root.path == "/" {
            if path == "/.nofollow" || path.hasPrefix("/.nofollow/") || path == "/System/Volumes" || path.hasPrefix("/System/Volumes/") || path == "/Volumes" || path.hasPrefix("/Volumes/") { return true }
            if let volumeUUID, volumeUUID == dataVolumeUUID { return false }
        }
        if let expected = root.volumeUUID, let actual = volumeUUID { return expected != actual }
        return false
    }
}

/// A restart can reopen the unfinished directory. Completed subtrees have
/// already been removed from this stack.
struct FileScanCheckpoint: Codable {
    var rootPath: String
    var scope: String
    var options: ScanOptions
    var generation: Int64
    var directories: [String] = []
    var currentDirectory: String?
    var started = false
    var count = 0
    var errors: [String] = []
    var preservingPaths: Set<String> = []

    func matches(root: IndexedRoot, scope: String, options: ScanOptions) -> Bool {
        rootPath == root.path && self.scope == scope && self.options == options && generation > 0
        && IndexRelativePath.validated(scope)
        && (directories + [currentDirectory].compactMap {$0} + Array(preservingPaths)).allSatisfy {
            IndexRelativePath.validated($0) && IndexRelativePath.contains(scope,$0)
        }
    }
}

/// Packed together so a broken or partial checkpoint cannot supply a cursor
/// without the ID bitmap that makes pruning safe. No file bodies are saved.
struct ScanProgressRecord: Codable {
    var packed: Data
    // An exact scan can finish after this snapshot but before the next one.
    // Journal its protection atomically with the event cursor and claims.
    var laterScopes: Set<String> = []
}

private struct TraversalSnapshot: Codable {
    struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64

        init(_ path: String) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            device = info.st_dev
            inode = info.st_ino
        }
    }
    let version: Int
    let database: Identity
    let root: Identity
    let rootID: String
    let volume: String?
    let ignored: [String]
    let traversal: FileScanCheckpoint
    let currentNames: [String]
    let seen: Data
    let seenCount: Int
    let protected: [String]
    let pruneAfter: String?
}

public final class FileScanner {
    private let database: SearchDatabase
    private let ignoredPaths: [String]
    public init(database: SearchDatabase, ignoredPaths: [String] = []) {
        self.database=database; self.ignoredPaths=ignoredPaths
    }
    public func scan(root: IndexedRoot, options: ScanOptions = ScanOptions(), cancelled: () -> Bool = {false}, progress: (Int) -> Void = {_ in}) throws -> ScanResult {
        try scan(root:root,relativePath:"",options:options,cancelled:cancelled,progress:progress)
    }
    public func scan(root: IndexedRoot, relativePath: String, options: ScanOptions = ScanOptions(), cancelled: () -> Bool = {false}, progress: (Int) -> Void = {_ in}) throws -> ScanResult {
        try session(root:root,relativePath:relativePath,options:options).advance(cancelled:cancelled,progress:progress)
    }
    func session(root: IndexedRoot, relativePath: String, options: ScanOptions) throws -> FileScanSession {
        guard IndexRelativePath.validated(relativePath) else {throw CocoaError(.fileReadInvalidFileName)}
        return FileScanSession(database:database,ignoredPaths:ignoredPaths,root:VolumeIdentity.refreshed(root),scope:IndexRelativePath.packageScope(relativePath),options:options)
    }
}

/// The enumerator survives pauses within a process. Across launches restore
/// only a complete, validated traversal and its associated pruning state.
final class FileScanSession {
    private let database: SearchDatabase
    private let pathFilter: IndexPathFilter
    private let ignoredPaths: [String]
    private var root: IndexedRoot
    private let base: URL
    private let volumePolicy: ScanVolumePolicy
    private var enumerator: FileManager.DirectoryEnumerator?
    // DirectoryEnumerator has no stable seek position. Remember only the
    // unfinished directory's visited entries and match their exact UTF-8 names
    // on reopen. New siblings are visited even if enumeration order changes.
    private var currentNames: [String] = []
    private var resumedNames = Set<Data>()
    private var restoredDirectories = Set<String>()
    private var queuedDirectories: Set<String>
    private var batch: [FileRecord] = []
    private let keys: Set<URLResourceKey> = [.isDirectoryKey,.isSymbolicLinkKey,.isRegularFileKey,.isUbiquitousItemKey,.ubiquitousItemDownloadingStatusKey,.isPackageKey,.volumeUUIDStringKey,.creationDateKey]
    private let excluded: Set<String> = ["node_modules",".git",".svn",".build",".venv","venv","__pycache__","DerivedData","Pods","Carthage",".Trash",".Trashes",".Spotlight-V100",".fseventsd"]
    private let userLibrary=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
    private let seen:FileIDSet
    // A concurrent scope owns reconciliation of these rows. Its newly inserted
    // IDs may be outside the whole scan's already enumerated directories.
    private var protection = ScanPathProtection()
    private var pruneAfter: String?
    private(set) var checkpoint: FileScanCheckpoint
    private(set) var finished = false
    private(set) var writes = ScanWriteStatistics()
    private(set) var pruned = 0
    private(set) var visitedLastAdvance = 0
    private(set) var rootAvailable = true
    let startedAt = ProcessInfo.processInfo.systemUptime

    init(database: SearchDatabase, ignoredPaths: [String], root: IndexedRoot, scope: String, options: ScanOptions) {
        self.database=database; self.pathFilter=IndexPathFilter(ignoredPaths:ignoredPaths)
        self.ignoredPaths=ignoredPaths
        self.root=root; self.base=URL(fileURLWithPath:root.path); self.volumePolicy=ScanVolumePolicy(root:root)
        self.checkpoint=FileScanCheckpoint(rootPath:root.path,scope:scope,options:options,generation:Int64(Date().timeIntervalSince1970*1_000_000))
        // A whole root sees most rows; a subtree scan stays small.
        self.seen=FileIDSet(largestID:scope.isEmpty ? ((try? database.largestFileID()) ?? 0) : 0)
        queuedDirectories=Set(self.checkpoint.directories)
    }
    func snapshot() throws -> ScanProgressRecord? {
        // A failed flush must never move the persisted frontier past its rows.
        guard checkpoint.started, !finished, batch.isEmpty, rootAvailable else { return nil }
        let payload = try TraversalSnapshot(version: 1, database: .init(database.url.path),
            root: .init(root.path), rootID: root.id, volume: root.volumeUUID, ignored: ignoredPaths.sorted(),
            traversal: checkpoint, currentNames: checkpoint.currentDirectory == nil ? [] : currentNames,
            seen: seen.bitmap, seenCount: seen.count,
            protected: protection.savedPaths, pruneAfter: pruneAfter)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try ScanProgressRecord(packed: ContentCodec.pack(encoder.encode(payload)))
    }

    func restore(_ record: ScanProgressRecord) -> Bool {
        guard !checkpoint.started,
              let raw = try? ContentCodec.unpack(record.packed),
              let saved = try? PropertyListDecoder().decode(TraversalSnapshot.self, from: raw),
              saved.version == 1, saved.database == (try? TraversalSnapshot.Identity(database.url.path)),
              saved.root == (try? TraversalSnapshot.Identity(root.path)),
              saved.rootID == root.id, saved.volume == root.volumeUUID, saved.ignored == ignoredPaths.sorted(),
              saved.traversal.started, saved.traversal.count >= saved.seenCount,
              saved.traversal.matches(root: root, scope: checkpoint.scope, options: checkpoint.options)
        else { return false }
        let scope = checkpoint.scope
        func valid(_ path: String) -> Bool {
            IndexRelativePath.validated(path) && IndexRelativePath.contains(scope, path)
        }
        if let after = saved.pruneAfter {
            guard saved.traversal.currentDirectory == nil, saved.traversal.directories.isEmpty,
                  valid(after) else { return false }
        }
        guard saved.traversal.currentDirectory != nil || saved.currentNames.isEmpty,
              saved.protected.allSatisfy(valid), record.laterScopes.allSatisfy(valid),
              seen.restore(bitmap: saved.seen, expectedCount: saved.seenCount) else { return false }
        checkpoint = saved.traversal
        queuedDirectories = Set(checkpoint.directories)
        restoredDirectories = queuedDirectories
        if let current = checkpoint.currentDirectory { restoredDirectories.insert(current) }
        currentNames = saved.currentNames
        resumedNames = Set(currentNames.map { Data($0.utf8) })
        for path in saved.protected { protection.insert(path) }
        for path in record.laterScopes { protection.insert(path) }
        pruneAfter = saved.pruneAfter
        return true
    }
    func matches(root: IndexedRoot, scope: String, options: ScanOptions) -> Bool {
        // Validate the stack on restore and each path on insertion, never on
        // every slice or priority event.
        checkpoint.rootPath == root.path && checkpoint.options == options
            && checkpoint.scope == IndexRelativePath.packageScope(scope)
            && checkpoint.generation > 0 && IndexRelativePath.validated(checkpoint.scope)
    }
    func preserveReconciledScope(_ scope: String) {
        guard !scope.isEmpty, IndexRelativePath.validated(scope) else { return }
        protection.insert(scope)
    }
    private func relative(_ url: URL) -> String? {
        let path=url.standardizedFileURL.path, prefix=root.path == "/" ? "/" : root.path+"/"
        if path == root.path {return ""}
        guard path.hasPrefix(prefix) else {return nil}
        let value=String(path.dropFirst(prefix.count))
        return IndexRelativePath.validated(value) ? value : nil
    }
    private func recordFailure(_ url: URL, _ error: Error) {
        let path = relative(url) ?? checkpoint.scope
        checkpoint.preservingPaths.insert(path)
        protection.insert(path)
        if checkpoint.errors.count < 8 {checkpoint.errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")}
    }
    private func excludedPath(_ url: URL, relative: String) -> Bool {
        // Enumerated URLs extend the canonical root and never cross a symlink.
        if pathFilter.ignores(canonical:url.path) {return true}
        let options=checkpoint.options
        guard !options.includeHidden || options.excludeDevelopmentCaches else {return false}
        let parts=relative.split(separator:"/")
        if !options.includeHidden && parts.contains(where:{$0.hasPrefix(".")}) {return true}
        return options.excludeDevelopmentCaches && (parts.contains(where:{excluded.contains(String($0))}) || url.path == userLibrary || url.path.hasPrefix(userLibrary+"/"))
    }
    /// Return whether to queue the directory, without traversing packages,
    /// symlinks or physical aliases of the logical boot-volume tree.
    private func visit(_ url: URL, name: String? = nil) throws -> Bool {
        // Foundation exposes virtual aliases such as /.nofollow/ with no
        // valid relative path. Ignore them as the original traversal did;
        // treating one as a read failure would preserve/requeue the whole root.
        guard let relative=relative(url),!relative.isEmpty else {return false}
        if excludedPath(url,relative:relative) {return false}
        let v=try url.resourceValues(forKeys:keys)
        if v.isSymbolicLink == true {return false}
        if v.isDirectory == true,volumePolicy.skipsDirectory(path:url.path,volumeUUID:v.volumeUUIDString) {return false}
        let kind=FileKind.classify(extension:url.pathExtension,isDirectory:v.isDirectory == true)
        let available=v.isUbiquitousItem != true || v.ubiquitousItemDownloadingStatus == .current || v.ubiquitousItemDownloadingStatus == .downloaded
        let signature=try FileSignature.read(canonical:url)
        let recordName = name ?? url.lastPathComponent
        let content = ContentIndexPolicy.shouldExtractContent(
            rootPath: root.path, relativePath: relative, name: recordName,
            fileExtension: url.pathExtension, kind: kind, size: signature.size,
            smartFiltering: checkpoint.options.smartContentFiltering, includedFolders: checkpoint.options.contentFolders[root.id]
        )
        batch.append(FileRecord(rootID:root.id,relativePath:relative,name:recordName,fileExtension:url.pathExtension.lowercased(),kind:kind,size:signature.size,modified:signature.modified,inode:signature.inode,contentState:content ? (available ? "pending" : "deferred") : "skipped",contentError:available ? nil : "文件尚未下载到本机",created:v.creationDate?.timeIntervalSince1970,isDirectory:v.isDirectory,isPackage:v.isPackage))
        checkpoint.count += 1
        return v.isDirectory == true && v.isPackage != true
    }
    private func queue(_ url: URL) {
        guard let path=relative(url),queuedDirectories.insert(path).inserted else {return}
        checkpoint.directories.append(path)
    }
    private func flush(_ progress: (Int)->Void) throws {
        if !batch.isEmpty {
            writes += try database.upsertScannedFiles(batch,generation:checkpoint.generation,seen:seen)
            batch.removeAll(keepingCapacity:true)
        }
        progress(checkpoint.count)
    }
    func advance(cancelled: ()->Bool, shouldYield: ()->Bool = { false }, maximumItems: Int = .max, progress: (Int)->Void) throws -> ScanResult {
        visitedLastAdvance=0
        let previous=root
        root=VolumeIdentity.refreshed(root)
        if !checkpoint.started || previous != root {try saveRootPreservingScanDate()}
        rootAvailable=root.enabled && root.isOnline && root.path == checkpoint.rootPath
        guard rootAvailable else {
            return ScanResult(count:checkpoint.count,complete:false,errors:["索引位置未连接或已停用"])
        }
        if !checkpoint.started && maximumItems > 0 && !cancelled() {
            if !checkpoint.scope.isEmpty {visitedLastAdvance += 1}
            let target=checkpoint.scope.isEmpty ? base : base.appendingPathComponent(checkpoint.scope)
            var info=stat()
            if lstat(target.path,&info) == 0 {
                if checkpoint.scope.isEmpty {checkpoint.directories=[""];queuedDirectories.insert("")}
                else {autoreleasepool {do {if try visit(target) {queue(target)}} catch {recordFailure(target,error)}}}
            } else if errno != ENOENT && errno != ENOTDIR {recordFailure(target,NSError(domain:NSPOSIXErrorDomain,code:Int(errno)))}
            checkpoint.started=true
        }
        while !cancelled() && !shouldYield() && visitedLastAdvance < maximumItems {
            if checkpoint.currentDirectory == nil {
                currentNames.removeAll(keepingCapacity: true)
                resumedNames.removeAll()
                checkpoint.currentDirectory=checkpoint.directories.popLast()
                if let path=checkpoint.currentDirectory {queuedDirectories.remove(path)}
            }
            guard let directory=checkpoint.currentDirectory else {break}
            try autoreleasepool {
                if enumerator == nil {
                    // A concurrent local reconciliation owns this subtree,
                    // including any saved work reopened after a relaunch.
                    // The parent still visits the directory entry itself.
                    if !directory.isEmpty, !protection.protectsRoot, protection.contains(directory) {
                        checkpoint.currentDirectory = nil
                        return
                    }
                    let url=directory.isEmpty ? base : base.appendingPathComponent(directory)
                    // Do not follow a directory that became a symlink while we
                    // were suspended. A missing directory is reconciled at end.
                    var info=stat()
                    if lstat(url.path,&info) != 0 {
                        if errno != ENOENT && errno != ENOTDIR {recordFailure(url,NSError(domain:NSPOSIXErrorDomain,code:Int(errno)))}
                        checkpoint.currentDirectory=nil;return
                    }
                    guard (info.st_mode & S_IFMT) == S_IFDIR else {checkpoint.currentDirectory=nil;return}
                    // An ancestor of a queued directory may have been replaced
                    // by a symlink during downtime. Never follow it or prune
                    // existing rows based on an ambiguous traversal.
                    if restoredDirectories.remove(directory) != nil,
                       url.resolvingSymlinksInPath().path != url.path {
                        protection.insert(directory)
                        checkpoint.currentDirectory = nil
                        return
                    }
                    var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants,.skipsPackageDescendants]
                    if !checkpoint.options.includeHidden {options.insert(.skipsHiddenFiles)}
                    enumerator=FileManager.default.enumerator(at:url,includingPropertiesForKeys:Array(keys),options:options,errorHandler:{[weak self] url,error in self?.recordFailure(url,error);return true})
                    if enumerator == nil {recordFailure(url,CocoaError(.fileReadNoPermission));checkpoint.currentDirectory=nil;return}
                }
                guard let url=enumerator?.nextObject() as? URL else {enumerator=nil;checkpoint.currentDirectory=nil;return}
                let name = url.lastPathComponent
                if !resumedNames.isEmpty, resumedNames.remove(Data(name.utf8)) != nil { return }
                currentNames.append(name)
                visitedLastAdvance += 1
                do {if try visit(url, name: name) {queue(url)}} catch {recordFailure(url,error)}
                if batch.count >= 300 {try flush(progress)}
            }
        }
        try autoreleasepool {try flush(progress)}
        let beforeFinish=root
        root=VolumeIdentity.refreshed(root)
        rootAvailable=root.enabled && root.isOnline && root.path == checkpoint.rootPath
        let reachedEnd=checkpoint.started && checkpoint.currentDirectory == nil && checkpoint.directories.isEmpty
            && !cancelled() && rootAvailable
        if reachedEnd && maximumItems > 0 {
            let scope = checkpoint.scope.isEmpty ? nil : checkpoint.scope
            // An exact-file scan can confirm its own row in the same turn that
            // visited it, even when the caller allotted only one item.
            let remaining = maximumItems - visitedLastAdvance
            var pruneBudget = scope == nil ? remaining : max(1, remaining)
            while !finished && pruneBudget > 0 && !cancelled() && !shouldYield() {
                let page = try database.pruneScanPage(rootID: root.id, scope: scope, after: pruneAfter, seen: seen,
                                                      protection: protection, maximumDeletes: pruneBudget,
                                                      shouldYield: shouldYield)
                pruneAfter = page.after
                pruned += page.removed
                pruneBudget -= page.removed
                visitedLastAdvance += min(page.removed, maximumItems - visitedLastAdvance)
                finished = page.finished
            }
            if finished && scope == nil && checkpoint.errors.isEmpty { root.lastScan = Date() }
        }
        root.lastError=checkpoint.errors.isEmpty ? nil : checkpoint.errors.joined(separator:"\n")
        if root != beforeFinish {try saveRootPreservingScanDate()}
        return ScanResult(count:checkpoint.count,complete:finished && checkpoint.errors.isEmpty,errors:checkpoint.errors,preservingPaths:Array(checkpoint.preservingPaths))
    }

    private func saveRootPreservingScanDate() throws {
        // Whole and scoped sessions can interleave. A scoped session may
        // have started before the latest completed whole scan.
        if let saved=try database.indexedRoot(id:root.id),
           let lastScan=saved.lastScan,
           root.lastScan.map({$0 < lastScan}) ?? true {
            root.lastScan=lastScan
        }
        try database.saveRoot(root)
    }

}
