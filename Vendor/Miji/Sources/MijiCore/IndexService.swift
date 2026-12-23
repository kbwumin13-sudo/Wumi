import Foundation
import AppKit
import CoreServices
import Darwin
import IOKit.ps
import os

public struct IndexProgress: Sendable {
    public var phase: String
    public var detail: String
    public var processed: Int
    public var busy: Bool
    public init(phase: String = "准备就绪", detail: String = "", processed: Int = 0, busy: Bool = false) { self.phase=phase; self.detail=detail; self.processed=processed; self.busy=busy }
}
public struct IndexingPreferences: Codable, Sendable, Equatable {
    public var images = true
    public var documents = true
    public var externalImages = true
    public var externalDocuments = true
    public var retainOffline = true
    public var includeHidden = true
    public var excludeDevelopmentCaches = false
    public var contentFolders: [String: [String]] = [:]
    public var smartContentFiltering = true
    public var autoAddExternal = true
    public var ignoredExternalVolumes: [String] = []
    public init() {}
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        images = try values.decodeIfPresent(Bool.self, forKey: .images) ?? true
        documents = try values.decodeIfPresent(Bool.self, forKey: .documents) ?? true
        externalImages = try values.decodeIfPresent(Bool.self, forKey: .externalImages) ?? true
        externalDocuments = try values.decodeIfPresent(Bool.self, forKey: .externalDocuments) ?? true
        retainOffline = try values.decodeIfPresent(Bool.self, forKey: .retainOffline) ?? true
        includeHidden = try values.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? true
        excludeDevelopmentCaches = try values.decodeIfPresent(Bool.self, forKey: .excludeDevelopmentCaches) ?? false
        contentFolders = try values.decodeIfPresent([String:[String]].self, forKey:.contentFolders) ?? [:]
        smartContentFiltering = try values.decodeIfPresent(Bool.self, forKey: .smartContentFiltering) ?? true
        autoAddExternal = try values.decodeIfPresent(Bool.self, forKey: .autoAddExternal) ?? true
        ignoredExternalVolumes = try values.decodeIfPresent([String].self, forKey: .ignoredExternalVolumes) ?? []
    }
}

/// Conditions under which heavy background work (content extraction, automatic
/// whole-root rescans) waits. Ordinary change tracking continues regardless.
struct IndexResourceState: Equatable {
    var lowPower = false
    var thermal = false
    var battery = false
    var constrained: Bool { lowPower || thermal || battery }
    var summary: String {
        var parts: [String] = []
        if battery { parts.append("使用电池") }
        if lowPower { parts.append("低电量模式") }
        if thermal { parts.append("温度过高") }
        return parts.isEmpty ? "电源正常" : parts.joined(separator:"、")
    }
    static func current() -> IndexResourceState {
        let info=ProcessInfo.processInfo
        var state=IndexResourceState()
        state.lowPower=info.isLowPowerModeEnabled
        state.thermal=info.thermalState == .serious || info.thermalState == .critical
        if let blob=IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type=IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() {
            state.battery=(type as String) == kIOPSBatteryPowerValue
        }
        return state
    }
}

public final class IndexService: @unchecked Sendable {
    public let database: SearchDatabase
    public var onProgress: ((IndexProgress) -> Void)?
    public var onChange: (() -> Void)?
    public var onContentChange: (() -> Void)?
    public var onIndexChange: ((IndexChange) -> Void)?
    private let lock = NSLock()
    // Background QoS runs on efficiency cores with throttled disk I/O, so indexing
    // yields to whatever the user is doing.
    private let work = DispatchQueue(label: "local.miji.index", qos: .background)
    private let control = DispatchQueue(label: "local.miji.control", qos: .utility)
    private let log = Logger(subsystem: "local.miji", category: "index")
    private var running = false
    private var executing = false
    private var scheduledWork: DispatchWorkItem?
    private var scheduleGeneration = 0
    private let scheduling: IndexWorkScheduling
    private var requested = false
    private var fullRequested = false
    private var userActive = false
    private var sleeping = false
    private var state: IncrementalIndexState
    private let stateURL: URL
    private let watchEvents: Bool
    private let partitionNames: [String]?
    // Owned by control. Callbacks from a retired layout cannot advance the
    // replacement streams' cursors.
    private struct Watches {
        let token: UUID
        let regions: [IndexWatchRegion]
        let streams: [FileWatcher]
        var needsRestart = false
    }
    private var watches: [String: Watches] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var processObservers: [NSObjectProtocol] = []
    private var paused = false
    private var stopped = false
    private var mutations = 0
    private var preferences = IndexingPreferences()
    // Only used on work. A suspended session keeps its enumerator within this process.
    private var scanSessions: [String:[String:FileScanSession]] = [:]
    private var localTurn = Set<String>()
    private var retryTurn = Set<String>()
    private var backlogOffsets: [String: Int] = [:]
    private var nextProgressSave: TimeInterval
    private var rootCursor = 0
    private var priorityTurn = true
    // Whether the last progress report said "busy"; a quiet run must still clear it.
    private var announcedBusy = false
    private var timer: DispatchSourceTimer?
    private var debounce: DispatchWorkItem?
    private var persistWork: DispatchWorkItem?
    private var stateDirty = false
    private var hasUncheckpointedScopes = false
    private var hasUncheckpointedCompletion = false
    private var lastPersisted: Data?
    private var unfoldedPendingRoots = Set<String>()
    private let ignoredPaths: [String]
    private var nextScanAfter = Date.distantPast
    private let rescanInterval: TimeInterval = 10
    private var lastMaintenance: TimeInterval = -.infinity
    private let maintenanceInterval: TimeInterval = 600
    /// Automatic whole-root rescans wait this long after the previous whole scan completed.
    let fullRescanCooldown: TimeInterval
    private let resources: () -> IndexResourceState
    private let resourceCheckInterval: TimeInterval
    private var resourceState = IndexResourceState()
    private var lastResourceCheck: TimeInterval = -.infinity
    private let extractor: (URL, @escaping () -> Bool) throws -> ExtractedContent
    // Accessed only by the single heavy worker.
    private let extractionReuse: ExtractionReuse?
    private static let heavyDocumentExtensions = ["pdf","pages","numbers","key","keynote","rtfd","doc","ppt","xls","docx","pptx","xlsx","epub"]
    static let heavyDocumentExtensionsSQL = heavyDocumentExtensions.map { "'" + $0 + "'" }.joined(separator:",")
    private static func isHeavy(_ file: FileRecord) -> Bool {
        file.kind == .image || Self.heavyDocumentExtensions.contains(file.fileExtension)
    }
    private enum ContentLane: CaseIterable { case light, heavy }
    private struct ContentPath: Hashable {
        var rootID: String
        var path: String
    }
    private struct ContentPool: Hashable {
        var rootID: String
        var lane: ContentLane
        var kind: FileKind
    }
    private struct FreshContent {
        var first: TimeInterval
        var ready: TimeInterval
    }
    private struct ContentClaim {
        var key: ContentPath
        var root: IndexedRoot
        var file: FileRecord
        var epoch: UInt64
    }
    private enum ExtractionResult {
        case done(Data), failed(String), changed, interrupted
    }
    private let lightWorker = DispatchQueue(label:"local.miji.index.light-content", qos:.background)
    private let heavyWorker = DispatchQueue(label:"local.miji.index.heavy-content", qos:.background)
    // The writer queue owns these claims. The lock protects only epoch and
    // lifecycle flags consulted by the workers, and the durable event inbox.
    private let extractionJobs = DispatchGroup()
    private var claims: [ContentLane:ContentClaim] = [:]
    private var contentEpoch: UInt64 = 0
    private var activeClaims = 0
    private var freshContent: [ContentPath:FreshContent] = [:]
    private var freshRuns: [ContentLane:Int] = [:]
    private var contentCursors: [ContentLane:Int] = [:]
    private var contentWake: DispatchWorkItem?
    private var contentWakeDeadline: TimeInterval?
    // Keep the first pending row in range until it changes state. This avoids
    // scanning the other lane's prefix again after each completion.
    private var pendingLowerBounds: [ContentPool:Int64] = [:]
    private var rootsNeedRefresh = true
    // Protected by the lifecycle lock and replaced with each refreshed root set.
    private var eventRootPaths: [String:String] = [:]
    private var currentRoots: [IndexedRoot] = []
    public convenience init(database: SearchDatabase, ignoredPaths: [String] = [], extractionWorker: URL? = nil) {
        self.init(database:database,ignoredPaths:ignoredPaths,extractor: { url,cancelled in
            let ext=url.pathExtension.lowercased()
            if let extractionWorker, FileKind.classify(extension:ext) == .image || Self.heavyDocumentExtensions.contains(ext) {
                return try IsolatedContentExtractor.extract(url:url,executable:extractionWorker,cancelled:cancelled)
            }
            return try ContentExtractor.extract(url:url,cancelled:cancelled)
        },reuseHeavyInputs:true)
    }
    init(database: SearchDatabase, ignoredPaths: [String] = [], extractor: @escaping (URL, @escaping () -> Bool) throws -> ExtractedContent,
         watchEvents: Bool = true, stateURL: URL? = nil, fullRescanCooldown: TimeInterval = 30 * 60,
         resources: (() -> IndexResourceState)? = nil, resourceCheckInterval: TimeInterval = 5,
         scheduling: IndexWorkScheduling = IndexWorkScheduling(), reuseHeavyInputs: Bool = false,
         partitionNames: [String]? = nil) {
        self.database = database
        self.scheduling = scheduling
        self.nextProgressSave = ProcessInfo.processInfo.systemUptime + scheduling.checkpointInterval
        let inboxURL=stateURL ?? database.url.appendingPathExtension("incremental.json")
        self.stateURL=inboxURL
        var state=IncrementalIndexState.read(inboxURL)
        state.migrateInterruptedScans()
        self.state=state
        self.watchEvents=watchEvents
        self.partitionNames=partitionNames
        self.ignoredPaths = ignoredPaths + [inboxURL.path,inboxURL.appendingPathExtension("tmp").path]
        self.extractor = extractor
        self.extractionReuse = reuseHeavyInputs ? ExtractionReuse() : nil
        self.fullRescanCooldown = fullRescanCooldown
        self.resources = resources ?? IndexResourceState.current
        self.resourceCheckInterval = resourceCheckInterval
    }
    private func locked<T>(_ block: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try block() }
    public func configure(_ preferences: IndexingPreferences) {
        let rescan=locked { () -> Bool in
            let old = self.preferences.contentFolders
            for (root, folders) in preferences.contentFolders where old[root] != folders {
                let added = folders.filter { !(old[root] ?? []).contains($0) }
                if !added.isEmpty {
                    enqueueScopes(added,rootID:root)
                    hasUncheckpointedScopes=true
                }
            }
            let changed=self.preferences.includeHidden != preferences.includeHidden
                || self.preferences.excludeDevelopmentCaches != preferences.excludeDevelopmentCaches
                || self.preferences.smartContentFiltering != preferences.smartContentFiltering
            if self.preferences != preferences { contentEpoch &+= 1 }
            self.preferences=preferences
            return changed
        }
        if rescan { requestScan() } else { wakeWork() }
    }
    public func start() {
        control.async { [weak self] in
            guard let self, self.timer == nil, !self.locked({self.stopped}) else { return }
            let timer=DispatchSource.makeTimerSource(queue:self.control)
            timer.schedule(deadline:.now()+30,repeating:30,leeway:.seconds(10))
            // Probe mount/root changes, power state and due rescans, and continue
            // pending extraction. This heartbeat never enumerates a root by itself.
            timer.setEventHandler { [weak self] in self?.wakeWork() }
            self.timer=timer;timer.resume()
            let center=NSWorkspace.shared.notificationCenter
            self.workspaceObservers=[
                center.addObserver(forName:NSWorkspace.willSleepNotification,object:nil,queue:nil) { [weak self] _ in self?.setSystemSleeping(true) },
                center.addObserver(forName:NSWorkspace.didWakeNotification,object:nil,queue:nil) { [weak self] _ in self?.setSystemSleeping(false) },
                center.addObserver(forName:NSWorkspace.didMountNotification,object:nil,queue:nil) { [weak self] _ in self?.wakeWork() },
                center.addObserver(forName:NSWorkspace.didUnmountNotification,object:nil,queue:nil) { [weak self] _ in self?.wakeWork() }
            ]
            let process=NotificationCenter.default
            self.processObservers=[
                process.addObserver(forName:.NSProcessInfoPowerStateDidChange,object:nil,queue:nil) { [weak self] _ in self?.resourcesMayHaveChanged() },
                process.addObserver(forName:ProcessInfo.thermalStateDidChangeNotification,object:nil,queue:nil) { [weak self] _ in self?.resourcesMayHaveChanged() }
            ]
        }
        wakeWork()
    }
    public func stop() {
        locked {
            stopped=true
            contentEpoch &+= 1
            scheduledWork?.cancel();scheduledWork=nil
            scheduleGeneration += 1
            if !executing { running=false }
        }
        control.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel();self.timer=nil;self.watches.removeAll();self.debounce?.cancel();self.debounce=nil
            for observer in self.workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            for observer in self.processObservers { NotificationCenter.default.removeObserver(observer) }
            self.workspaceObservers=[];self.processObservers=[]
        }
    }
    /// Host shutdown barrier: callbacks and helper cancellation complete before releasing ownership.
    public func stopAndWait() {
        stop()
        control.sync {}
        // First close submissions on the writer. Workers enqueue completion
        // before leaving the group, so the second writer barrier joins those too.
        work.sync { contentWake?.cancel();contentWake=nil;contentWakeDeadline=nil }
        extractionJobs.wait()
        work.sync { saveTraversalProgress() }
        locked {
            persistWork?.cancel();persistWork=nil
            if stateDirty { try? persistState() }
        }
    }
    public func setPaused(_ value: Bool) {
        locked {
            if value && !paused { contentEpoch &+= 1 }
            paused=value
        }
        if value { emit("已暂停","搜索现有索引仍然可用") } else { wakeWork() }
    }
    /// Finish the current valid extraction, then yield metadata and content work
    /// while the user is typing. No completed result is discarded to yield.
    public func setUserActive(_ value: Bool) {
        locked {
            userActive=value
            if value, scheduledWork != nil {
                scheduledWork?.cancel();scheduledWork=nil
                scheduleGeneration += 1
                if !executing {running=false}
            }
        }
        // Resuming input is not a volume change. Pending mount notifications
        // and explicit refresh requests still set rootsNeedRefresh.
        if !value {wakeWork(refreshRoots:false)}
    }
    func setSystemSleeping(_ value: Bool) {
        locked {
            if value && !sleeping { contentEpoch &+= 1 }
            sleeping=value
        }
        if !value { wakeWork() }
    }
    /// Explicit refresh remains a full reconciliation, with storm coalescing.
    public func requestScan() { locked { fullRequested=true }; wakeWork() }
    public func requestIncrementalUpdate() { wakeWork() }
    private func resourcesMayHaveChanged() {
        refreshResources(force:true)
        wakeWork()
    }
    private var canRunLocked: Bool { !stopped && !paused && !sleeping && !userActive && mutations == 0 }
    /// Caller holds lock. A generation also invalidates already submitted timer
    /// callbacks, including injected schedulers that cannot cancel their timer.
    private func prepareRunLocked(after delay: TimeInterval) -> (TimeInterval, DispatchWorkItem) {
        scheduledWork?.cancel()
        scheduleGeneration += 1
        let generation=scheduleGeneration
        let item=DispatchWorkItem { [weak self] in
            guard let self else { return }
            let begin=self.locked { () -> Bool in
                guard generation == self.scheduleGeneration else { return false }
                self.scheduledWork=nil
                guard self.canRunLocked else { self.running=false;return false }
                self.executing=true
                return true
            }
            if begin { self.run() }
        }
        scheduledWork=item;running=true
        return (delay,item)
    }
    private func enqueue(_ plan: (TimeInterval, DispatchWorkItem)?) {
        if let (delay,item)=plan { scheduling.enqueue(work,delay,item) }
    }
    private func wakeWork(refreshRoots: Bool = true, advanceScheduled: Bool = false) {
        let plan=locked { () -> (TimeInterval, DispatchWorkItem)? in
            guard !stopped else {return nil}
            if refreshRoots {rootsNeedRefresh=true}
            requested=true
            guard !executing,canRunLocked else { return nil }
            if !refreshRoots && !advanceScheduled && scheduledWork != nil {return nil}
            // An event or manual request can bring forward a delayed refresh.
            return prepareRunLocked(after:0)
        }
        enqueue(plan)
    }
    public func mutate(_ action: @escaping (SearchDatabase) throws -> Void, completion: @escaping (Error?) -> Void = {_ in}) {
        // Submit under the lifecycle lock so stopAndWait cannot pass a
        // writer barrier while an accepted mutation is still being enqueued.
        let accepted=locked { () -> Bool in
            guard !stopped else {return false}
            mutations += 1
            contentEpoch &+= 1
            work.async { [weak self] in self?.performMutation(action,completion:completion) }
            return true
        }
        if !accepted { completion(SearchDatabaseError(message:"索引已停止")) }
    }
    private func performMutation(_ action: (SearchDatabase) throws -> Void, completion: (Error?) -> Void) {
        var failure:Error?
        do {
            let before=try database.roots()
            try action(database)
            // Explicit retries can make older IDs pending below the cached cursor.
            pendingLowerBounds.removeAll()
            let after=try database.roots()
            // A disabled root has no active watcher. Re-enabling it must
            // reconcile changes made while it was outside the stream.
            for root in after where root.enabled && before.contains(where:{$0.id == root.id && !$0.enabled}) {
                try locked {
                    state.requestFull(rootID:root.id,immediate:true,reason:"重新启用索引位置")
                    try persistState()
                }
            }
            for id in Set(before.map(\.id) + after.map(\.id)) where before.first(where:{$0.id == id}) != after.first(where:{$0.id == id}) {
                onIndexChange?(IndexChange(rootID:id,relativePaths:[""],fullRescan:true))
            }
        } catch { failure=error }
        locked { mutations -= 1 }
        completion(failure);onChange?();wakeWork()
    }
    private var interrupted: Bool { locked { stopped || paused || sleeping || mutations > 0 } }
    private var yielding: Bool { interrupted || locked { userActive } }
    private func emit(_ phase: String, _ detail: String = "", count: Int = 0, busy: Bool = false) {
        locked { announcedBusy=busy }
        onProgress?(IndexProgress(phase:phase,detail:detail,processed:count,busy:busy))
    }
    /// Caller holds the lock. Identical states are not rewritten.
    private func persistState() throws {
        // Persist the complete inbox, including overlaps. A priority file can
        // checkpoint many times while a directory traversal is suspended.
        // Fold once before the next ordinary claim (or on crash replay).
        // enqueue() still enforces pendingCap even if no claims can run.
        announceRequests()
        stateDirty=true
        let data=try state.encoded()
        if data != lastPersisted {
            try IncrementalIndexState.write(data,to:stateURL)
            lastPersisted=data
        }
        stateDirty=false
        hasUncheckpointedScopes=false
        hasUncheckpointedCompletion=false
    }
    /// Caller holds the lock. Only appending scopes can introduce overlap.
    private func enqueueScopes(_ paths: [String], rootID: String) {
        // Package updates may span hundreds of callbacks. A waiting package
        // already covers those changes. Never deduplicate against inFlight:
        // an edit after the scanner passed the file must be replayable.
        var bundles = Set<String>()
        let additions = paths.filter { path in
            guard path.utf8.count >= 4, path.suffix(4).lowercased() == ".app" else { return true }
            return bundles.insert(path).inserted && state.roots[rootID]?.pending.contains(path) != true
        }
        guard !additions.isEmpty else { return }
        state.enqueue(additions,rootID:rootID)
        unfoldedPendingRoots.insert(rootID)
    }
    private func foldPending(_ rootID: String) {
        guard unfoldedPendingRoots.remove(rootID) != nil else {return}
        state.foldPending(rootID)
    }

    // Only the writer queue touches live traversals. Pack the possibly large
    // bitmap outside the lifecycle lock, then commit it with the event inbox.
    private func saveTraversalProgress() {
        var updated = false
        for (id, sessions) in scanSessions {
            for (scope, session) in sessions {
                guard locked({ state.roots[id]?.priorityInFlight != scope }) else { continue }
                let record: ScanProgressRecord
                do {
                    guard let snapshot = try session.snapshot() else { continue }
                    record = snapshot
                } catch {
                    log.error("Could not encode scan progress: \(error.localizedDescription)")
                    continue
                }
                locked {
                    guard state.roots[id]?.inFlight.contains(scope) == true else { return }
                    if state.roots[id]?.progress == nil { state.roots[id]?.progress = [:] }
                    state.roots[id]?.progress?[scope] = record
                    stateDirty = true
                    updated = true
                }
                log.info("scan checkpoint prepared: whole=\(scope.isEmpty), visited=\(session.checkpoint.count), bytes=\(record.packed.count)")
            }
        }
        if updated {
            do { try locked { try persistState() } }
            catch { log.error("Could not persist scan progress: \(error.localizedDescription)") }
        }
    }

    /// Restore before dispatching priority work, so even the first exact
    /// change after relaunch is protected from its parent traversal's prune.
    private func restoreTraversals(_ roots: [IndexedRoot], preferences prefs: IndexingPreferences) throws {
        var options = ScanOptions(includeHidden: prefs.includeHidden, excludeDevelopmentCaches: prefs.excludeDevelopmentCaches, smartContentFiltering: prefs.smartContentFiltering)
        options.contentFolders = prefs.contentFolders
        for root in roots where root.enabled && root.isOnline {
            guard let records = locked({ state.roots[root.id]?.progress }) else { continue }
            for (scope, record) in records where scanSessions[root.id]?[scope] == nil {
                let session = try FileScanner(database: database, ignoredPaths: ignoredPaths)
                    .session(root: root, relativePath: scope, options: options)
                if session.restore(record) {
                    scanSessions[root.id, default: [:]][scope] = session
                    log.notice("resumed scan: whole=\(scope.isEmpty), generation=\(session.checkpoint.generation), visited=\(session.checkpoint.count)")
                } else {
                    locked {
                        state.roots[root.id]?.progress?[scope] = nil
                        persistSoon()
                    }
                    log.notice("invalid or incompatible scan progress, restarting scope")
                }
            }
        }
    }
    /// Caller holds the lock. Batch inbox updates and progress through already
    /// durable scopes. An older checkpoint replays pending scans and events.
    private func persistSoon() {
        stateDirty=true
        guard persistWork == nil else { return }
        let item=DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.locked {
                self.persistWork=nil
                if self.stateDirty { try? self.persistState() }
            }
        }
        persistWork=item
        control.asyncAfter(deadline:.now()+30,execute:item)
    }
    @discardableResult
    private func refreshResources(force: Bool) -> IndexResourceState {
        let now=ProcessInfo.processInfo.systemUptime
        if !force, let cached=locked({ now-lastResourceCheck < resourceCheckInterval ? resourceState : nil }) { return cached }
        let value=resources()
        let changed=locked { () -> Bool in
            lastResourceCheck=now
            defer { resourceState=value }
            if value.constrained && !resourceState.constrained { contentEpoch &+= 1 }
            return resourceState != value
        }
        if changed {
            log.notice("background work \(value.constrained ? "deferred" : "resumed", privacy: .public): \(value.summary, privacy: .public)")
        }
        return value
    }
    /// Caller holds the lock.
    private func requestFull(_ rootID: String, immediate: Bool, reason: String) {
        state.requestFull(rootID:rootID,immediate:immediate,reason:reason)
        announceRequests()
    }
    /// Caller holds the lock. Logs whole-root requests, including ones made by state folding.
    private func announceRequests() {
        for request in state.announcements {
            let path=state.roots[request.rootID]?.path ?? request.rootID
            log.notice("whole-root rescan requested for \(path, privacy: .public) (\(request.immediate ? "immediate" : "deferred", privacy: .public)): \(request.reason, privacy: .public)")
        }
        state.announcements.removeAll()
    }

    /// Internal for fixtures: the inbox including changes not yet written, and whether a run is queued or active.
    var currentState: IncrementalIndexState { locked { state } }
    var isRunning: Bool { locked { running || activeClaims > 0 } }
    /// Lets the manually scheduled fixtures observe publication of a launched slice.
    func waitForContentSlice() {
        extractionJobs.wait()
        work.sync {}
    }

    /// Called by the watcher, and exposed internally for deterministic fixtures.
    /// Event IDs are checkpointed only together with their durable dirty scopes.
    func receiveEvents(_ events: [FileChangeEvent], from region: IndexWatchRegion? = nil) {
        guard !events.isEmpty else { return }
        let ordinary = events.allSatisfy(\.isOrdinaryFileChange)
        let rootPaths: [String: String]
        if let region {
            rootPaths = [region.rootID: region.rootPath]
        } else {
            let cached = locked { ordinary && !rootsNeedRefresh ? eventRootPaths : [:] }
            rootPaths = cached.isEmpty ? locked { state.roots.mapValues(\.path) }.mapValues(IndexPathFilter.canonicalPath) : cached
        }
        let filter=IndexPathFilter(ignoredPaths:ignoredPaths)
        let resolved=events.map { event -> (event: FileChangeEvent, path: String, ignored: Bool) in
            let path=IndexPathFilter.canonicalPath(event.path)
            return (event,path,filter.ignores(canonical:path))
        }
        // Drops invalidate the entire originating stream. Enumerate the
        // uncovered top level outside the lock and fall back on any ambiguity.
        func boundaryGap(_ event: FileChangeEvent, _ path: String) -> Bool {
            event.dropped || event.rootChanged ||
                (event.mustScanSubDirs && !event.idsWrapped && path == region?.path)
        }
        let gap = resolved.first { boundaryGap($0.event, $0.path) }?.event
        var repairs: [String]?
        if let region, gap != nil {
            if region.scope.isEmpty && events.contains(where: { $0.rootChanged }) {
                repairs = [""]
            } else {
                repairs = (try? region.repairScopes(database: database)) ?? [""]
            }
        }
        locked {
            guard !stopped else {return}
            if let region, state.roots[region.rootID]?.path != region.rootPath { return }
            if !ordinary { rootsNeedRefresh=true }
            // FSEvents may coalesce/reorder IDs within one callback. Test
            // against the checkpoint from before this batch, not an ID
            // advanced by another path in the same callback.
            let cursors: [String: UInt64]
            if let region, let entry = state.roots[region.rootID] {
                cursors = [region.rootID: entry.watchCursors?[region.scope] ?? entry.cursor]
            } else {
                cursors = state.roots.mapValues(\.cursor)
            }
            let latestID=events.lazy.map(\.id).filter { $0 != UInt64.max }.max() ?? 0
            var scopes:[String:[String]]=[:]
            var priority:[String:[String]]=[:]
            if let region, let repairs, let gap {
                if repairs.contains("") {
                    requestFull(region.rootID, immediate: false, reason: gap.recoveryDescription)
                } else if !repairs.isEmpty {
                    scopes[region.rootID] = repairs
                    let gaps = state.roots[region.rootID]?.gapScopes ?? []
                    state.roots[region.rootID]?.gapScopes = IndexRelativePath.coalescing(gaps + repairs)
                }
                log.notice("event recovery: stream=\(region.scope, privacy: .public), flags=\(gap.flags), id=\(gap.id), scopes=\(repairs.count), full=\(repairs.contains(""))")
            }
            for (event,path,ignored) in resolved {
                if repairs != nil && boundaryGap(event, path) && !event.idsWrapped { continue }
                let recovery=event.requiresFullScan
                var matched=false
                for (id,previous) in cursors {
                    if event.id > 0 && event.id <= previous && !recovery { continue }
                    guard let rootPath = rootPaths[id] else { continue }
                    if event.idsWrapped {
                        matched=true
                        requestFull(id,immediate:false,reason:event.recoveryDescription)
                    } else if recovery || (event.mustScanSubDirs && !ignored) {
                        // Dropped events and coalesced subtrees name the directory
                        // to rescan; FSEvents reports each watched root separately.
                        if let relative=IndexRelativePath.from(canonical:path,canonicalRoot:rootPath) {
                            matched=true
                            if relative.isEmpty { requestFull(id,immediate:false,reason:event.recoveryDescription) }
                            else { scopes[id,default:[]].append(IndexRelativePath.packageScope(relative)) }
                        } else if recovery, IndexRelativePath.from(canonical:rootPath,canonicalRoot:path) != nil {
                            // The event names an ancestor of this root.
                            matched=true
                            requestFull(id,immediate:false,reason:event.recoveryDescription)
                        }
                    } else if !event.historyDone, !ignored,
                              let relative=IndexRelativePath.from(canonical:path,canonicalRoot:rootPath), !relative.isEmpty {
                        // An event for the root directory itself only concerns its own
                        // metadata; added and removed children report their own paths.
                        let scope=IndexRelativePath.packageScope(relative)
                        scopes[id,default:[]].append(scope)
                        if event.isExactFile {priority[id,default:[]].append(scope)}
                    }
                }
                if recovery && !matched {
                    // A recovery event that names no root at all: reconcile every root.
                    for id in cursors.keys { requestFull(id,immediate:false,reason:event.recoveryDescription) }
                }
            }
            if let region {
                state.roots[region.rootID]?.advanceCursor(latestID, region: region)
            } else {
                for (id,previous) in cursors where latestID > previous {
                    state.roots[id]?.cursor=latestID
                }
            }
            for (id,paths) in scopes {enqueueScopes(paths,rootID:id)}
            if !scopes.isEmpty {hasUncheckpointedScopes=true}
            for (id,paths) in priority {
                // Keep the remaining paths in the regular inbox if the small
                // priority queue fills during a bulk update.
                var queue=state.roots[id]?.priority ?? []
                var known=Set(queue)
                for path in paths where queue.count < 128 && known.insert(path).inserted {queue.append(path)}
                state.roots[id]?.priority=queue
            }
            announceRequests()
            persistSoon()
        }
        control.async { [weak self] in
            guard let self, self.debounce == nil, !self.locked({self.stopped}) else { return }
            let item=DispatchWorkItem { [weak self] in
                guard let self else { return };self.debounce=nil
                // Keep priority over a scheduled maintenance pass without
                // turning every file write into a volume enumeration.
                self.wakeWork(refreshRoots:false,advanceScheduled:true)
            }
            // The stream already batches for 500 ms. Coalesce adjacent
            // callbacks without adding a second of latency to each change.
            self.debounce=item;self.control.asyncAfter(deadline:.now()+0.2,execute:item)
        }
    }
    private func updateWatchers(_ roots: [IndexedRoot]) {
        guard watchEvents else { return }
        let active = roots.filter { $0.enabled && $0.isOnline }
        control.async { [weak self] in
            guard let self, !self.locked({ self.stopped }) else { return }
            let ids = Set(active.map(\.id))
            self.watches = self.watches.filter { ids.contains($0.key) }
            for root in active {
                let plan = IndexWatchRegion.plan(for: root, ignoredPaths: self.ignoredPaths, names: self.partitionNames)
                if let installed = self.watches[root.id], installed.regions == plan, !installed.needsRestart,
                   self.locked({ self.state.roots[root.id]?.watchCursors != nil }) { continue }
                if self.attach(plan, to: root) { continue }
                // Never leave a hole when a child or exclusion list fails.
                let fallback = IndexWatchRegion(rootID: root.id, rootPath: root.path, scope: "", children: [], exclusions: [])
                if self.attach([fallback], to: root) {
                    self.log.error("Using a single unfiltered stream after partition setup failed")
                    continue
                }
                self.watches[root.id] = nil
                self.locked {
                    self.requestFull(root.id, immediate: false, reason: "文件监听启动失败")
                    self.persistSoon()
                }
                self.log.error("File watcher unavailable; retrying on the next refresh")
            }
        }
    }

    private func attach(_ regions: [IndexWatchRegion], to root: IndexedRoot) -> Bool {
        let keys = regions.map(\.scope)
        guard let cursors = locked({ state.roots[root.id]?.startingCursors(keys: keys) }) else { return false }
        let token = UUID()
        var streams: [FileWatcher] = []
        for region in regions {
            guard let since = cursors[region.scope] else { return false }
            let stream = FileWatcher(paths: [region.path], ignoredPaths: ignoredPaths, since: since, region: region) { [weak self] events in
                self?.control.async { [weak self] in
                    guard let self, self.watches[root.id]?.token == token else { return }
                    if events.contains(where: { $0.rootChanged || $0.idsWrapped }) {
                        self.watches[root.id]?.needsRestart = true
                    }
                    self.receiveEvents(events, from: region)
                }
            }
            guard stream.isWatching else { return false }
            streams.append(stream)
        }
        // Callbacks queue behind this transaction on control. An old callback
        // either ran before we read the cursors, or will be replayed by the new set.
        guard locked({ () -> Bool in
            guard !stopped, let current = state.roots[root.id], current.path == root.path,
                  current.startingCursors(keys: keys) == cursors else { return false }
            state.roots[root.id]?.watchCursors = cursors
            persistSoon()
            return true
        }) else { return false }
        watches[root.id] = Watches(token: token, regions: regions, streams: streams)
        log.notice("index watch active: boot=\(root.path == "/"), streams=\(streams.count), exclusions=\(regions.reduce(0) { $0 + $1.exclusions.count })")
        return true
    }
    /// Returns the current roots and whether their identity or availability changed.
    private func refreshRoots(preferences prefs: IndexingPreferences) throws -> (roots: [IndexedRoot], changed: Bool) {
        var roots=try database.roots()
        var changed=false
        if prefs.autoAddExternal {
            for url in VolumeIdentity.externalVolumes() {
                if let candidate=try? VolumeIdentity.root(for:url),
                   !prefs.ignoredExternalVolumes.contains(candidate.volumeUUID ?? candidate.path),
                   !roots.contains(where:{$0.volumeUUID == candidate.volumeUUID && $0.isExternal}) {
                    try database.saveRoot(candidate);roots.append(candidate);changed=true
                }
            }
        }
        let ids=Set(roots.map(\.id))
        scanSessions=scanSessions.filter {ids.contains($0.key)}
        localTurn.formIntersection(ids)
        retryTurn.formIntersection(ids)
        backlogOffsets = backlogOffsets.filter { ids.contains($0.key) }
        let manualFull=locked { () -> Bool in
            if fullRequested && Date() >= nextScanAfter {
                fullRequested=false
                nextScanAfter=Date().addingTimeInterval(rescanInterval)
                return true
            }
            return false
        }
        var refreshed:[IndexedRoot]=[]
        for existing in roots {
            let root=VolumeIdentity.refreshed(existing)
            if root != existing { changed=true }
            if root != existing {try database.saveRoot(root)}
            refreshed.append(root)
        }
        let canonical = Dictionary(uniqueKeysWithValues: refreshed.map {
            ($0.id, IndexPathFilter.canonicalPath($0.path))
        })
        try locked {
            eventRootPaths = canonical
            let oldRootCount=state.roots.count
            state.roots=state.roots.filter { ids.contains($0.key) }
            unfoldedPendingRoots.formIntersection(ids)
            var stateChanged=state.roots.count != oldRootCount || manualFull
            for root in refreshed {
                // An event batch can advance the cursor while mount probing
                // runs; read the event clock under the same lock.
                let currentID=FSEventsGetCurrentEventId()
                let existing=roots.first { $0.id == root.id }
                if let old=state.roots[root.id] {
                    let reset = (old.watchCursors?.values.max() ?? old.cursor) > currentID
                    if old.path != root.path || reset || (existing?.isOnline == false && root.isOnline) {
                        stateChanged=true
                        state.roots[root.id]?.path=root.path
                        state.roots[root.id]?.cursor=currentID
                        state.roots[root.id]?.watchCursors=nil
                        scanSessions.removeValue(forKey:root.id)
                        state.roots[root.id]?.progress=nil
                        state.roots[root.id]?.inFlight.removeAll { $0.isEmpty }
                        state.roots[root.id]?.runningFull=nil
                        requestFull(root.id,immediate:true,reason:old.path != root.path ? "索引位置路径变化" : reset ? "文件事件编号重置" : "索引位置重新连接")
                    }
                } else {
                    // First installation/migration has no replay cursor. Seed
                    // before scanning, so events during the scan are durable.
                    stateChanged=true
                    state.roots[root.id] = .init(path:root.path,cursor:currentID,pending:[])
                    requestFull(root.id,immediate:true,reason:"首次建立索引")
                }
                if manualFull {
                    requestFull(root.id,immediate:true,reason:"手动重建索引")
                    // An explicit rebuild restarts a whole scan that is already running.
                    if state.roots[root.id]?.inFlight.contains("") == true {
                        state.roots[root.id]?.inFlight.removeAll { $0.isEmpty }
                        state.roots[root.id]?.runningFull=nil
                        state.roots[root.id]?.progress?[""]=nil
                        scanSessions[root.id]?.removeValue(forKey:"")
                    }
                }
            }
            // Ordinary events retain their 30-second checkpoint batching.
            // A continuation with unchanged roots must not compact/encode and
            // flush that dirty inbox on every metadata time slice.
            if changed || stateChanged { try persistState() }
        }
        try restoreTraversals(refreshed, preferences: prefs)
        updateWatchers(refreshed)
        return (refreshed,changed)
    }
    /// Claim one exact change before advancing a broad traversal. Also record
    /// it in inFlight so an older Wumi can still replay it after a downgrade.
    private func nextPriorityScope(for root: IndexedRoot, probeBacklog: Bool = false) -> String? {
        let candidate: String? = locked {
            guard let entry = state.roots[root.id] else { return nil }
            if !probeBacklog { return entry.priorityInFlight ?? entry.priority?.first }
            // A home-directory traversal can last hours. Look for one cheap
            // leaf at the other end of the inbox without claiming a second
            // directory, changing its order or sidelining new file events.
            guard entry.priorityInFlight == nil, entry.priority?.isEmpty != false,
                  !entry.pending.isEmpty, entry.inFlight.contains(where: {
                      !$0.isEmpty && (scanSessions[root.id]?[$0]?.checkpoint.count ?? 0) >= 256
                  }) else { return nil }
            let offset = (backlogOffsets[root.id] ?? 0) % entry.pending.count
            backlogOffsets[root.id] = offset + 1
            let path = entry.pending[entry.pending.count - 1 - offset]
            return entry.inFlight.contains(path) ? nil : path
        }
        guard let path=candidate else {return nil}
        var info=stat()
        let url=URL(fileURLWithPath:root.path).appendingPathComponent(path)
        let exact: Bool
        if lstat(url.path,&info) == 0 {
            // The scanner treats an application as one leaf. Do not make
            // updates to it wait behind a long directory reconciliation.
            exact = (info.st_mode & S_IFMT) != S_IFDIR ||
                (url.pathExtension.lowercased() == "app" && (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true)
        } else {
            exact = errno == ENOENT || errno == ENOTDIR
        }
        return locked {
            guard var entry=state.roots[root.id] else {return nil}
            if probeBacklog {
                // Matching and compaction may have run while lstat was in progress.
                guard exact, entry.priorityInFlight == nil, entry.priority?.isEmpty != false,
                      entry.pending.contains(path) else { return nil }
            }
            if exact && entry.priorityInFlight == path {return path}
            if !exact {
                // The event became a directory or an unreadable path. Let
                // the ordinary sliced scanner reconcile it.
                entry.priority?.removeAll { $0 == path }
                if entry.priorityInFlight == path {
                    entry.priorityInFlight=nil
                    entry.inFlight.removeAll { $0 == path }
                    scanSessions[root.id]?.removeValue(forKey:path)
                }
                if !entry.pending.contains(path) {
                    entry.pending.append(path)
                    unfoldedPendingRoots.insert(root.id)
                }
            } else {
                entry.priority?.removeAll { $0 == path }
                entry.pending.removeAll { $0 == path }
                entry.progress?[path] = nil
                if entry.retryInFlight == path { entry.retryInFlight = nil }
                // The exact event can replace a directory whose traversal
                // has already passed its own entry.
                scanSessions[root.id]?.removeValue(forKey:path)
                if !entry.inFlight.contains(path) {entry.inFlight.append(path)}
                entry.priorityInFlight=path
            }
            if entry.priority?.isEmpty == true {entry.priority=nil}
            state.roots[root.id]=entry
            persistSoon()
            return exact ? path : nil
        }
    }
    /// A disjoint gap repair can share the ordinary local time slices with
    /// a long traversal. Overlapping ranges must still run sequentially.
    private func nextScope(for root: IndexedRoot, constrained: Bool, allowWhole: Bool = true) throws -> String? {
        try locked {
            // A live local session already owns its scope; do not repeatedly
            // sort a large inbox while just resuming that session.
            let priority=state.roots[root.id]?.priorityInFlight
            if state.roots[root.id]?.inFlight.contains(where:{ !$0.isEmpty && $0 != priority }) != true {
                foldPending(root.id);announceRequests()
            }
            guard var entry=state.roots[root.id] else { return nil }
            var startedFull=false
            let now=Date().timeIntervalSince1970
            if !entry.inFlight.contains(""), let full=entry.fullRescan,
               full.immediate || (!constrained && entry.lastFullScan.map { now-$0 >= fullRescanCooldown } ?? true) {
                entry.fullRescan=nil;entry.runningFull=full;entry.inFlight.append("");startedFull=true
                localTurn.insert(root.id)
                log.notice("whole-root scan started for \(root.path, privacy: .public): \(full.reason, privacy: .public)")
            }
            if !entry.inFlight.contains(where:{ !$0.isEmpty && $0 != entry.priorityInFlight }) {
                if let retry = entry.retries?.last, retry != priority,
                   entry.pending.isEmpty || retryTurn.contains(root.id) {
                    retryTurn.remove(root.id)
                    entry.retries?.removeLast()
                    if entry.retries?.isEmpty == true { entry.retries = nil }
                    entry.retryInFlight = retry
                    entry.inFlight.append(retry)
                    persistSoon()
                } else if !entry.pending.isEmpty {
                    retryTurn.insert(root.id)
                    entry.inFlight.append(entry.pending.removeFirst())
                    persistSoon()
                }
            }
            entry.claimIndependentRepair()
            state.roots[root.id]=entry
            if startedFull { try persistState() }
            let locals = entry.inFlight.filter { !$0.isEmpty && $0 != entry.priorityInFlight }
            if let local = locals.first, !allowWhole || !entry.inFlight.contains("") || localTurn.contains(root.id)
                || suspendedWhole(root.id, entry, constrained) {
                if locals.count > 1 {
                    state.roots[root.id]?.inFlight.removeAll { $0 == local }
                    state.roots[root.id]?.inFlight.append(local)
                }
                localTurn.remove(root.id)
                return local
            }
            if allowWhole, entry.inFlight.contains(""), !suspendedWhole(root.id, entry, constrained) {
                localTurn.insert(root.id);return ""
            }
            return nil
        }
    }
    /// A traversal with real progress can wait for power without being
    /// abandoned. A request not yet started goes back to the deferred queue.
    private func suspendedWhole(_ id: String, _ entry: IncrementalIndexState.Root, _ constrained: Bool) -> Bool {
        constrained && entry.runningFull?.immediate == false && scanSessions[id]?[""]?.checkpoint.started == true
    }
    private func hasMetadataWork(roots: [IndexedRoot], constrained: Bool) -> Bool {
        locked {
            let now=Date().timeIntervalSince1970
            return roots.contains { root in
                guard root.enabled,root.isOnline,let entry=state.roots[root.id] else { return false }
                if entry.inFlight.contains(where: { !$0.isEmpty }) || !entry.pending.isEmpty ||
                    entry.retries?.isEmpty == false || entry.priority?.isEmpty == false { return true }
                if entry.inFlight.contains("") { return !suspendedWhole(root.id, entry, constrained) }
                guard let full=entry.fullRescan else { return false }
                return full.immediate || (!constrained && entry.lastFullScan.map { now-$0 >= fullRescanCooldown } ?? true)
            }
        }
    }
    private func prioritizeContent(root: IndexedRoot, scope: String, now: TimeInterval) throws {
        let key=ContentPath(rootID:root.id,path:scope)
        guard try database.pendingFile(rootID:root.id,path:scope) != nil else {
            freshContent.removeValue(forKey:key)
            return
        }
        if freshContent[key] == nil && freshContent.count >= 4096 {return}
        let first=freshContent[key]?.first ?? now
        freshContent[key]=FreshContent(first:first,ready:min(now+0.25,first+1))
    }

    private func contentAllowed(_ kind: FileKind, root: IndexedRoot, preferences: IndexingPreferences) -> Bool {
        guard root.enabled && root.isOnline else {return false}
        if kind == .image {return preferences.images && (!root.isExternal || preferences.externalImages)}
        return preferences.documents && (!root.isExternal || preferences.externalDocuments)
    }

    private func selectContent(lane: ContentLane, preferences: IndexingPreferences, now: TimeInterval) throws -> (IndexedRoot, FileRecord)? {
        let roots=Dictionary(uniqueKeysWithValues:currentRoots.map { ($0.id,$0) })
        var fresh: (IndexedRoot, FileRecord)?
        for (key, time) in freshContent.sorted(by:{ $0.value.first < $1.value.first }) where time.ready <= now {
            guard let root=roots[key.rootID], let file=try database.pendingFile(rootID:key.rootID,path:key.path) else {
                freshContent.removeValue(forKey:key)
                continue
            }
            if !ContentIndexPolicy.shouldExtractContent(rootPath:root.path,relativePath:file.relativePath,name:file.name,fileExtension:file.fileExtension,kind:file.kind,size:file.size,smartFiltering:preferences.smartContentFiltering,includedFolders:preferences.contentFolders[root.id]) {
                try database.skipPendingContent(file:file)
                freshContent.removeValue(forKey:key)
                continue
            }
            if Self.isHeavy(file) == (lane == .heavy), contentAllowed(file.kind,root:root,preferences:preferences) {
                fresh=(root,file)
                break
            }
        }
        let freshRun=freshRuns[lane,default:0]
        if let fresh, freshRun < 3 {freshRuns[lane]=freshRun+1;return fresh}

        let kinds:[FileKind]=lane == .heavy ? [.image,.document] : [.document,.code]
        let pools=currentRoots.flatMap { root in
            kinds.filter {contentAllowed($0,root:root,preferences:preferences)}.map { (root,$0) }
        }
        for _ in pools {
            let cursor=contentCursors[lane,default:0] % pools.count
            contentCursors[lane]=(cursor+1)%pools.count
            let (root,kind)=pools[cursor]
            let pool=ContentPool(rootID:root.id,lane:lane,kind:kind)
            var after=pendingLowerBounds[pool,default:0]
            guard after != Int64.max else {continue}
            var firstPage=true
            while true {
                let pending=try database.pendingFiles(rootID:root.id,limit:32,kind:kind,heavy:lane == .heavy,afterID:after)
                if firstPage {
                    pendingLowerBounds[pool]=pending.first.map { $0.id-1 } ?? Int64.max
                    firstPage=false
                }
                for row in pending where freshContent[ContentPath(rootID:root.id,path:row.relativePath)] == nil {
                    if ContentIndexPolicy.shouldExtractContent(rootPath:root.path,relativePath:row.relativePath,name:row.name,fileExtension:row.fileExtension,kind:row.kind,size:row.size,smartFiltering:preferences.smartContentFiltering,includedFolders:preferences.contentFolders[root.id]) {
                        freshRuns[lane]=0
                        return (root,row)
                    }
                    try database.skipPendingContent(file:row)
                    pendingLowerBounds[pool]=max(pendingLowerBounds[pool,default:0], row.id)
                }
                guard let last=pending.last, pending.count == 32 else {break}
                after=last.id
            }
        }
        if fresh != nil {freshRuns[lane]=1}
        return fresh
    }

    private func launchContent(preferences: IndexingPreferences, epoch: UInt64) throws {
        let now=ProcessInfo.processInfo.systemUptime
        for lane in ContentLane.allCases where claims[lane] == nil && !yielding {
            guard let (root,file)=try selectContent(lane:lane,preferences:preferences,now:now) else {continue}
            let key=ContentPath(rootID:root.id,path:file.relativePath)
            let claim=ContentClaim(key:key,root:root,file:file,epoch:epoch)
            let accepted=locked { () -> Bool in
                guard canCommit(claim), !userActive else {return false}
                activeClaims += 1
                return true
            }
            guard accepted else {return}
            claims[lane]=claim
            let worker=lane == .heavy ? heavyWorker : lightWorker
            emit(file.kind == .image ? "正在识别图片" : "正在提取文档",file.name,busy:true)
            extractionJobs.enter()
            worker.async {
                defer {self.extractionJobs.leave()}
                let result=autoreleasepool { self.extract(claim) }
                self.work.async {
                    autoreleasepool { self.finishContent(lane:lane,claim:claim,result:result) }
                }
            }
        }
        let next=freshContent.values.lazy.map(\.ready).filter{$0 > now}.min()
        if next != contentWakeDeadline {
            contentWake?.cancel()
            contentWake=nil
            contentWakeDeadline=next
            if let next {
                let item=DispatchWorkItem { [weak self] in
                    self?.contentWakeDeadline=nil
                    self?.wakeWork(refreshRoots:false)
                }
                contentWake=item
                work.asyncAfter(deadline:.now()+max(0,next-now),execute:item)
            }
        }
    }

    private func claimCancelled(_ claim: ContentClaim) -> Bool {
        locked { !canCommit(claim) }
    }

    // Called with the lifecycle lock held.
    private func canCommit(_ claim: ContentClaim) -> Bool {
        contentEpoch == claim.epoch && !stopped && !paused && !sleeping && mutations == 0 && !resourceState.constrained
    }

    private enum ChangeStamp: Equatable {
        case present(device: Int32,inode: UInt64,seconds: Int,nanoseconds: Int)
        case inaccessible(Int32)

        var disappeared: Bool { self == .inaccessible(ENOENT) || self == .inaccessible(ENOTDIR) }
    }

    private func stamp(_ url: URL) -> ChangeStamp {
        var info=stat()
        guard lstat(url.path,&info) == 0 else {return .inaccessible(errno)}
        return .present(device:info.st_dev,inode:info.st_ino,seconds:info.st_ctimespec.tv_sec,nanoseconds:info.st_ctimespec.tv_nsec)
    }

    private func extract(_ claim: ContentClaim) -> (ExtractionResult, ChangeStamp?) {
        let url=URL(fileURLWithPath:claim.root.path).appendingPathComponent(claim.key.path)
        guard !claimCancelled(claim) else {return (.interrupted,nil)}
        let before=stamp(url)
        do {
            guard try FileSignature.read(url).matches(claim.file) else {return (.changed,before)}
            let reuse = Self.isHeavy(claim.file) ? extractionReuse : nil
            let key = reuse == nil ? nil : ExtractionReuse.key(url,file:claim.file,cancelled:{self.claimCancelled(claim)})
            if let key, let raw=reuse?.get(key) {
                guard stamp(url) == before else {return (.changed,before)}
                return (.done(raw),before)
            }
            guard !claimCancelled(claim) else {return (.interrupted,nil)}
            let content=try extractor(url,{ self.claimCancelled(claim) })
            guard !claimCancelled(claim) else {return (.interrupted,nil)}
            guard stamp(url) == before, try FileSignature.read(url).matches(claim.file) else {return (.changed,before)}
            let raw=try ContentCodec.encode(content)
            if let key, content.warning == nil {reuse?.save(raw,for:key)}
            return (.done(raw),before)
        } catch {
            guard !claimCancelled(claim) else {return (.interrupted,nil)}
            let after=stamp(url)
            if after != before || after.disappeared {return (.changed,before)}
            return (.failed(error.localizedDescription),before)
        }
    }

    private func finishContent(lane: ContentLane, claim: ContentClaim, result: (ExtractionResult, ChangeStamp?)) {
        defer {
            claims.removeValue(forKey:lane)
            locked {activeClaims -= 1}
            wakeWork(refreshRoots:false)
        }
        guard !claimCancelled(claim) else {return}
        let current=VolumeIdentity.refreshed(claim.root)
        guard current.isOnline, current.path == claim.root.path else {
            locked { rootsNeedRefresh=true }
            return
        }
        let url=URL(fileURLWithPath:current.path).appendingPathComponent(claim.key.path)
        do {
            var changed=false
            switch result.0 {
            case .interrupted: return
            case .changed:
                recheckChangedContent(claim,url:url)
                return
            case .done(let raw):
                guard stamp(url) == result.1 else {recheckChangedContent(claim,url:url);return}
                guard !claimCancelled(claim) else {return}
                changed=try database.completeContent(file:claim.file,raw:raw,requirePending:true)
            case .failed(let message):
                guard stamp(url) == result.1 else {recheckChangedContent(claim,url:url);return}
                guard !claimCancelled(claim) else {return}
                changed=try database.failPendingContent(file:claim.file,message:message)
            }
            if changed {
                freshContent.removeValue(forKey:claim.key)
                onContentChange?()
                onChange?()
            }
        } catch {emit("索引遇到问题",error.localizedDescription)}
    }

    private func recheckChangedContent(_ claim: ContentClaim, url: URL) {
        // Put the rescan ahead of another extraction attempt against the
        // obsolete row. The scan will submit the latest stable signature.
        let now=ProcessInfo.processInfo.systemUptime
        freshContent[claim.key]=FreshContent(first:freshContent[claim.key]?.first ?? now,ready:now+1)
        receiveEvents([FileChangeEvent(path:url.path,flags:FileChangeEvent.exactFileFlag)])
    }

    /// Scans one scope to completion, suspension (yielding) or abandonment (power constraints).
    private func scan(scope: String, root: IndexedRoot, preferences prefs: IndexingPreferences, deadline: TimeInterval, maximumItems: Int) throws -> Int {
        var options = ScanOptions(includeHidden: prefs.includeHidden, excludeDevelopmentCaches: prefs.excludeDevelopmentCaches, smartContentFiltering: prefs.smartContentFiltering)
        options.contentFolders = prefs.contentFolders
        let session:FileScanSession
        if let live=scanSessions[root.id]?[scope],!live.finished,live.matches(root:root,scope:scope,options:options) {session=live}
        else {
            // Before scanning newly arrived scopes, put their event cursor and
            // paths in the same durable checkpoint. Subsequent claims can
            // replay from that checkpoint until we save their progress.
            if !scope.isEmpty {
                try locked { if hasUncheckpointedScopes { try persistState() } }
            }
            guard let current=try database.indexedRoot(id:root.id) else {return 0}
            session=try FileScanner(database:database,ignoredPaths:ignoredPaths).session(root:current,relativePath:scope,options:options)
            scanSessions[root.id,default:[:]][scope]=session
        }
        let whole=scope.isEmpty
        if !whole, locked({ state.roots[root.id]?.inFlight.contains("") == true }) {
            // A local scope may be chosen before the whole scan's first turn.
            // Create its bookkeeping now so its later prune sees this scope too.
            if scanSessions[root.id]?[""]?.matches(root:root,scope:"",options:options) != true {
                scanSessions[root.id,default:[:]][""]=try FileScanner(database:database,ignoredPaths:ignoredPaths).session(root:root,relativePath:"",options:options)
            }
        }
        if !whole, let sessions=scanSessions[root.id] {
            for (other,active) in sessions where other != scope && IndexRelativePath.contains(other,scope) {
                active.preserveReconciledScope(scope)
                locked { _ = state.roots[root.id]?.progress?[other]?.laterScopes.insert(scope) }
            }
        }
        // Only automatic reconciliations give way to battery, Low Power Mode and heat.
        let deferrable=whole && !(locked { state.roots[root.id]?.runningFull?.immediate } ?? true)
        let phase=whole ? "正在建立文件目录" : "正在更新文件目录", detail=whole ? root.name : scope
        emit(phase,detail,count:session.checkpoint.count,busy:true)
        var announcedWrites=session.writes.inserted+session.writes.updated+session.writes.metadataWrites
        var announcedContentInvalidations=session.writes.contentInvalidations
        let initialWrites=session.writes
        func announceContentInvalidations() {
            guard session.writes.contentInvalidations != announcedContentInvalidations else {return}
            announcedContentInvalidations=session.writes.contentInvalidations
            onContentChange?()
        }
        let previousPruned=session.pruned
        // Publish work committed by earlier batches even if a later page fails.
        defer {
            announceContentInvalidations()
            if session.writes.inserted != initialWrites.inserted || session.writes.updated != initialWrites.updated {
                pendingLowerBounds=pendingLowerBounds.filter { $0.key.rootID != root.id }
            }
            let committedWrites=session.writes.inserted+session.writes.updated+session.writes.metadataWrites
            if committedWrites != announcedWrites || session.pruned != previousPruned {
                let change=IndexChange(rootID:root.id,relativePaths:[scope],fullRescan:whole && session.finished)
                autoreleasepool { self.onIndexChange?(change);self.onChange?() }
            }
        }
        let result=try session.advance(cancelled:{
            self.yielding || (deferrable && self.refreshResources(force:false).constrained)
        },shouldYield:{ self.scheduling.now() >= deadline },maximumItems:maximumItems) { count in
            guard !self.yielding else { return }
            self.emit(phase,detail,count:count,busy:true)
            announceContentInvalidations()
            // An unchanged rescan confirms seen IDs without changing the
            // catalog. Avoid waking every search view for those checkpoints.
            let writes=session.writes.inserted+session.writes.updated+session.writes.metadataWrites
            if writes != announcedWrites {
                announcedWrites=writes
                self.onIndexChange?(IndexChange(rootID:root.id,relativePaths:[scope],fullRescan:false))
                self.onChange?()
            }
        }
        if !session.rootAvailable {
            locked {rootsNeedRefresh=true}
        }
        if session.finished {
            try locked {
                // Incoming events go to a separate inbox while this scope is
                // inFlight. A long first scan can finish even under continuous
                // file changes.
                state.roots[root.id]?.inFlight.removeAll { $0 == scope }
                state.roots[root.id]?.progress?[scope] = nil
                if state.roots[root.id]?.priorityInFlight == scope {state.roots[root.id]?.priorityInFlight=nil}
                if state.roots[root.id]?.retryInFlight == scope {
                    state.roots[root.id]?.retryInFlight = nil
                } else if !result.complete {
                    // Never widen failures into the ancestor that just failed.
                    // A failed retry waits for fresh events or a future scan.
                    let retry = result.preservingPaths.filter { !$0.isEmpty && $0 != scope }
                    if !retry.isEmpty {
                        let existing = state.roots[root.id]?.retries ?? []
                        state.roots[root.id]?.retries = IndexRelativePath.coalescing(existing + retry)
                    }
                }
                if whole {
                    state.roots[root.id]?.lastFullScan=Date().timeIntervalSince1970
                    state.roots[root.id]?.runningFull=nil
                    try persistState()
                } else {
                    hasUncheckpointedCompletion=true
                    persistSoon()
                }
            }
            scanSessions[root.id]?.removeValue(forKey:scope)
            if !whole {try prioritizeContent(root:root,scope:scope,now:ProcessInfo.processInfo.systemUptime) }
            let seconds=ProcessInfo.processInfo.systemUptime-session.startedAt
            let writes=session.writes
            if whole {
                log.notice("whole-root scan finished for \(root.path, privacy: .public): \(result.count) items in \(Int(seconds))s, inserted \(writes.inserted), updated \(writes.updated), unchanged \(writes.unchanged), metadata \(writes.metadataWrites), pruned \(session.pruned), errors \(result.errors.count)")
            } else {
                log.debug("scope scan finished: \(result.count) items, inserted \(writes.inserted), updated \(writes.updated), pruned \(session.pruned)")
            }
        } else if deferrable && !session.checkpoint.started && !yielding && refreshResources(force:false).constrained {
            try locked {
                let request=state.roots[root.id]?.runningFull
                state.roots[root.id]?.inFlight.removeAll { $0.isEmpty }
                state.roots[root.id]?.runningFull=nil
                state.roots[root.id]?.progress?[""]=nil
                requestFull(root.id,immediate:false,reason:request?.reason ?? "电源受限时中止的整盘扫描")
                try persistState()
            }
            scanSessions[root.id]?.removeValue(forKey:scope)
            let summary=locked { resourceState.summary }
            log.notice("whole-root scan deferred for \(root.path, privacy: .public) after \(result.count) items: \(summary, privacy: .public)")
        }
        if !result.errors.isEmpty && !yielding { emit("部分位置无法读取",result.errors[0]) }
        if whole && session.finished { locked { nextScanAfter=Date().addingTimeInterval(rescanInterval) } }
        return session.visitedLastAdvance
    }
    private func run() {
        let activity=ProcessInfo.processInfo.beginActivity(options:.background,reason:"在本机建立文件全文和图片索引")
        var continuation=false
        var continuationDelay=scheduling.continuationDelay
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            let plan=locked { () -> (TimeInterval, DispatchWorkItem)? in
                executing=false;running=false
                guard canRunLocked else { return nil }
                if continuation || requested { return prepareRunLocked(after:requested ? scheduling.continuationDelay : continuationDelay) }
                if fullRequested { return prepareRunLocked(after:max(scheduling.continuationDelay,nextScanAfter.timeIntervalSinceNow)) }
                return nil
            }
            enqueue(plan)
        }
        do {
            guard !yielding else { return }
            let (prefs,refresh)=locked { () -> (IndexingPreferences,Bool) in
                requested=false
                let refresh=rootsNeedRefresh || (fullRequested && Date() >= nextScanAfter)
                rootsNeedRefresh=false
                return (preferences,refresh)
            }
            if refresh {
                pendingLowerBounds.removeAll()
                let refreshed=try refreshRoots(preferences:prefs)
                currentRoots=refreshed.roots
                if refreshed.changed {onChange?()}
            }
            let roots=currentRoots
            let constrained=refreshResources(force:refresh).constrained
            let deadline=scheduling.now()+scheduling.metadataSeconds
            let eligible=roots.filter { $0.enabled && $0.isOnline }
            // Share one deadline and item budget across all roots and scopes.
            // Completed small scopes can drain within the same slice; they do
            // not each pay the continuation delay. Missing scopes cost one item
            // too, so deletion-only queues cannot bypass the global bound.
            var remainingItems=max(1,scheduling.metadataItems)
            // Bound priority work independently and share the ordinary slice
            // budget, leaving time for a primary scan even under event storms.
            let priorityRoots=locked {
                eligible.filter { root in
                    guard let entry=state.roots[root.id] else {return false}
                    return entry.priorityInFlight != nil || !(entry.priority ?? []).isEmpty
                }
            }
            if !priorityRoots.isEmpty {
                let priorityLimit=remainingItems == 1 ? (priorityTurn ? 1 : 0) : min(4,remainingItems/2)
                priorityTurn.toggle()
                for turn in 0..<priorityLimit where !yielding && scheduling.now() < deadline {
                    let root=priorityRoots[(rootCursor+turn)%priorityRoots.count]
                    if let scope=nextPriorityScope(for:root) {
                        let count=try scan(scope:scope,root:root,preferences:prefs,deadline:deadline,maximumItems:1)
                        remainingItems -= max(1,count)
                    }
                }
            }
            // Share the same time and item budgets. Keep the expedited
            // file lane available even while a large local scan is active.
            let busyRoots = eligible.filter { root in
                scanSessions[root.id]?.contains { !$0.key.isEmpty && $0.value.checkpoint.count >= 256 } == true
            }
            if remainingItems >= 8, !busyRoots.isEmpty {
                for turn in 0..<2 where !yielding && scheduling.now() < deadline {
                    let root = busyRoots[(rootCursor + turn) % busyRoots.count]
                    if let path = nextPriorityScope(for: root, probeBacklog: true) {
                        _ = try scan(scope: path, root: root, preferences: prefs, deadline: deadline, maximumItems: 1)
                        remainingItems -= 1
                    }
                }
            }
            var advancedWhole=Set<String>()
            let hasLocalWork=locked {
                eligible.contains { root in
                    guard let entry=state.roots[root.id] else { return false }
                    return !entry.pending.isEmpty || entry.retries?.isEmpty == false || entry.inFlight.contains(where:{ !$0.isEmpty })
                }
            }
            var remainingWholeItems=hasLocalWork ? max(1,remainingItems/2) : remainingItems
            // Rotate the starting root independently of how many cheap scopes
            // happen to fit, so the same whole root cannot win every slice.
            let nextSliceRoot=eligible.isEmpty ? 0 : (rootCursor+1) % eligible.count
            var idleRoots=0
            while !eligible.isEmpty && !yielding && remainingItems > 0 && idleRoots < eligible.count && scheduling.now() < deadline {
                let index=rootCursor % eligible.count
                let root=eligible[index]
                rootCursor=(index+1) % eligible.count
                guard let scope=try nextScope(for:root,constrained:constrained,allowWhole:remainingWholeItems > 0 && !advancedWhole.contains(root.id)) else {
                    idleRoots += 1
                    continue
                }
                idleRoots=0
                // The whole-work quota is shared by every root, leaving room
                // for many local scopes even when several full scans are live.
                let limit=scope.isEmpty ? min(remainingItems,remainingWholeItems) : remainingItems
                let count=try scan(scope:scope,root:root,preferences:prefs,deadline:deadline,maximumItems:limit)
                remainingItems -= max(1,count)
                if scope.isEmpty {
                    remainingWholeItems -= max(1,count)
                    advancedWhole.insert(root.id)
                }
            }
            rootCursor=nextSliceRoot
            if ProcessInfo.processInfo.systemUptime >= nextProgressSave {
                nextProgressSave = ProcessInfo.processInfo.systemUptime + scheduling.checkpointInterval
                saveTraversalProgress()
            }
            // An immediate whole-volume reconciliation must continue even on
            // battery. Space out its slices, but never delay a queued priority
            // file. New file events can still advance the scheduled work.
            if constrained, !advancedWhole.isEmpty, priorityRoots.isEmpty {
                continuationDelay = max(continuationDelay, 0.45)
            }
            // Start at most one claim per lane. The writer remains free to
            // publish directory changes while an expensive helper runs.
            if !yielding && !constrained {
                let claimPolicy=locked { (preferences,contentEpoch) }
                try launchContent(preferences:claimPolicy.0,epoch:claimPolicy.1)
            }
            continuation=hasMetadataWork(roots:roots,constrained:refreshResources(force:false).constrained)
            let waitingForContent = !constrained && (!claims.isEmpty || contentWakeDeadline != nil)
            if !continuation && !yielding {
                // Publish a drained local queue. Cursor-only events still
                // wait for the timer so a quiet watcher can batch them.
                try locked { if hasUncheckpointedCompletion { try persistState() } }
                if !waitingForContent && !constrained {
                    let uptime = ProcessInfo.processInfo.systemUptime
                    if uptime - lastMaintenance >= maintenanceInterval {
                        lastMaintenance = uptime
                        _ = try? database.performIdleMaintenance()
                    }
                }
                if !waitingForContent && locked({announcedBusy}) { emit("索引已更新","新增或修改文件后会自动更新") }
            }
        } catch {
            locked {rootsNeedRefresh=true}
            emit("索引遇到问题",error.localizedDescription)
            onChange?()
        }
    }
}
