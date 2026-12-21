import XCTest
import CSQLite
import CoreServices
@testable import MijiCore

/// Rescans confirm unchanged rows without rewriting them, and whole-root rescans
/// are requested per root and wait for their cool-down and for power.
final class ScanSchedulingTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var db: SearchDatabase!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("miji-scan-\(UUID().uuidString)")
        source = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt", "sub/c.txt"] { try write(name, name) }
        db = try SearchDatabase(url: directory.appendingPathComponent("index.sqlite"))
    }

    override func tearDownWithError() throws {
        db = nil
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.appendingPathComponent("sub").path)
        try FileManager.default.removeItem(at: directory)
    }

    private func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: source.appendingPathComponent(path))
    }

    private func savedRoot() throws -> IndexedRoot {
        let root = try VolumeIdentity.root(for: source)
        try db.saveRoot(root)
        return root
    }

    private func scalar(_ sql: String) throws -> Int64 {
        let statement = try db.prepare(sql)
        defer { sqlite3_finalize(statement) }
        XCTAssertTrue(try db.next(statement))
        return sqlite3_column_int64(statement, 0)
    }

    private func paths() throws -> [String] {
        let statement = try db.prepare("SELECT relative_path FROM files ORDER BY relative_path")
        defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while try db.next(statement) { result.append(db.text(statement, 0)) }
        return result
    }

    private func id(_ path: String) throws -> Int64 {
        let statement = try db.prepare("SELECT id FROM files WHERE relative_path=?")
        defer { sqlite3_finalize(statement) }
        try db.bind([.string(path)], to: statement)
        XCTAssertTrue(try db.next(statement))
        return sqlite3_column_int64(statement, 0)
    }

    func testRescanOfUnchangedTreeWritesNoFileRows() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        XCTAssertTrue(try scanner.scan(root: root).complete)
        XCTAssertEqual(try paths(), ["a.txt", "b.txt", "sub", "sub/c.txt"])
        let generation = try scalar("SELECT max(generation) FROM files")
        let revision = try scalar("SELECT revision FROM catalog_state")
        try db.execute("""
            CREATE TEMP TABLE writes(n INTEGER);
            CREATE TEMP TRIGGER files_insert_probe AFTER INSERT ON files BEGIN INSERT INTO writes VALUES(1); END;
            CREATE TEMP TRIGGER files_update_probe AFTER UPDATE ON files BEGIN INSERT INTO writes VALUES(2); END;
            CREATE TEMP TRIGGER files_delete_probe AFTER DELETE ON files BEGIN INSERT INTO writes VALUES(3); END;
            CREATE TEMP TRIGGER metadata_insert_probe AFTER INSERT ON wumi_file_metadata BEGIN INSERT INTO writes VALUES(4); END;
            CREATE TEMP TRIGGER metadata_update_probe AFTER UPDATE ON wumi_file_metadata BEGIN INSERT INTO writes VALUES(5); END;
            """)
        for _ in 0..<2 { XCTAssertTrue(try scanner.scan(root: root).complete) }
        XCTAssertEqual(try scalar("SELECT count(*) FROM writes"), 0)
        XCTAssertEqual(try scalar("SELECT max(generation) FROM files"), generation)
        XCTAssertEqual(try scalar("SELECT revision FROM catalog_state"), revision)
        XCTAssertNotNil(try db.roots().first?.lastScan)
    }

    func testRescanWritesOnlyChangesAndPrunesDeletedFiles() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        _ = try scanner.scan(root: root)
        let a = try id("a.txt"), c = try id("sub/c.txt")
        try write("a.txt", "a longer body")
        try write("d.txt", "new")
        try FileManager.default.removeItem(at: source.appendingPathComponent("b.txt"))
        let session = try scanner.session(root: root, relativePath: "", options: ScanOptions())
        XCTAssertTrue(try session.advance(cancelled: { false }, progress: { _ in }).complete)
        XCTAssertEqual(session.writes.inserted, 1)
        XCTAssertEqual(session.writes.updated, 1)
        XCTAssertEqual(session.writes.unchanged, 2)
        XCTAssertEqual(session.pruned, 1)
        XCTAssertEqual(try paths(), ["a.txt", "d.txt", "sub", "sub/c.txt"])
        XCTAssertEqual(try id("a.txt"), a)
        XCTAssertEqual(try id("sub/c.txt"), c)
        XCTAssertEqual(try scalar("SELECT size FROM files WHERE relative_path='a.txt'"), 13)
    }

    func testScopeScanPrunesOnlyInsideItsScope() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        _ = try scanner.scan(root: root)
        try FileManager.default.removeItem(at: source.appendingPathComponent("sub/c.txt"))
        try FileManager.default.removeItem(at: source.appendingPathComponent("b.txt"))
        XCTAssertTrue(try scanner.scan(root: root, relativePath: "sub").complete)
        XCTAssertEqual(try paths(), ["a.txt", "b.txt", "sub"])
        // A deleted file's own path is a valid scope that removes just its row.
        XCTAssertTrue(try scanner.scan(root: root, relativePath: "b.txt").complete)
        XCTAssertEqual(try paths(), ["a.txt", "sub"])
    }

    func testUnreadableDirectoryKeepsItsRows() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        _ = try scanner.scan(root: root)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: source.appendingPathComponent("sub").path)
        let result = try scanner.scan(root: root)
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.preservingPaths, ["sub"])
        XCTAssertEqual(try paths(), ["a.txt", "b.txt", "sub", "sub/c.txt"])
    }

    func testEventsRequestWholeRootRescansOnlyForTheirRoot() throws {
        let first = source.appendingPathComponent("sub").resolvingSymlinksInPath().path
        let second = directory.appendingPathComponent("other").resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
        let stateURL = directory.appendingPathComponent("state.json")
        var seeded = IncrementalIndexState()
        seeded.roots = ["first": .init(path: first, cursor: 10, pending: []), "second": .init(path: second, cursor: 10, pending: [])]
        try seeded.write(stateURL)
        let service = IndexService(database: db, extractor: { _, _ in ExtractedContent() }, watchEvents: false, stateURL: stateURL)
        defer { service.stopAndWait() }
        func entry(_ id: String) -> IncrementalIndexState.Root? { service.currentState.roots[id] }

        // A changed stream root (an ejected volume, say) concerns that root only.
        service.receiveEvents([FileChangeEvent(path: first, flags: UInt32(kFSEventStreamEventFlagRootChanged))])
        XCTAssertNotNil(entry("first")?.fullRescan)
        XCTAssertEqual(entry("first")?.fullRescan?.immediate, false)
        XCTAssertNil(entry("second")?.fullRescan)

        // Dropped events below a root rescan that subtree, not the whole root.
        let dropped = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs)
        service.receiveEvents([FileChangeEvent(path: second + "/deep/er", flags: dropped, id: 20)])
        XCTAssertEqual(entry("second")?.pending, ["deep/er"])
        XCTAssertNil(entry("second")?.fullRescan)

        // The root directory's own metadata event queues nothing; the cursor still advances.
        service.receiveEvents([FileChangeEvent(path: second, id: 30)])
        XCTAssertEqual(entry("second")?.pending, ["deep/er"])
        XCTAssertNil(entry("second")?.fullRescan)
        XCTAssertEqual(entry("second")?.cursor, 30)

        // Ordinary file events keep the per-path inbox.
        service.receiveEvents([FileChangeEvent(path: second + "/x.txt", id: 31)])
        XCTAssertEqual(entry("second")?.pending, ["deep/er", "x.txt"])

        // A recovery event that names no root still reconciles every root.
        service.receiveEvents([FileChangeEvent(path: directory.appendingPathComponent("elsewhere").path,
                                               flags: UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagMustScanSubDirs), id: 40)])
        XCTAssertNotNil(entry("second")?.fullRescan)
        XCTAssertEqual(entry("second")?.pending, ["deep/er", "x.txt"], "整盘请求不会吞掉单独的路径队列")
    }

    func testLegacyInboxAndSavedTraversalBecomeAFullRequestPlusPaths() throws {
        let stateURL = directory.appendingPathComponent("legacy.json")
        var legacy = IncrementalIndexState()
        let checkpoint = FileScanCheckpoint(rootPath: source.path, scope: "", options: ScanOptions(), generation: 7, directories: ["sub"], currentDirectory: "", started: true, count: 3)
        legacy.roots = [
            "whole": .init(path: source.path, cursor: 5, pending: [""], inFlight: ["kept"], scan: checkpoint),
            "paths": .init(path: directory.path, cursor: 5, pending: ["p"], inFlight: [""]),
            "quiet": .init(path: directory.path, cursor: 5, pending: ["q"]),
        ]
        try legacy.write(stateURL)
        let service = IndexService(database: db, extractor: { _, _ in ExtractedContent() }, watchEvents: false, stateURL: stateURL)
        defer { service.stopAndWait() }
        let state = service.currentState
        XCTAssertEqual(state.roots["whole"]?.pending, ["kept"])
        XCTAssertEqual(state.roots["whole"]?.inFlight, [])
        XCTAssertNil(state.roots["whole"]?.scan)
        XCTAssertEqual(state.roots["whole"]?.fullRescan?.immediate, false)
        XCTAssertEqual(state.roots["paths"]?.pending, ["p"])
        XCTAssertNotNil(state.roots["paths"]?.fullRescan)
        XCTAssertNil(state.roots["quiet"]?.fullRescan)
        XCTAssertEqual(state.roots["quiet"]?.cursor, 5)
    }

    func testAutomaticWholeRootRescanWaitsForCooldownAndPower() throws {
        let root = try savedRoot()
        let stateURL = directory.appendingPathComponent("state.json")
        let power = PowerBox()
        let extracted = Counter()
        var preferences = IndexingPreferences()
        preferences.autoAddExternal = false
        func service(cooldown: TimeInterval) -> IndexService {
            let service = IndexService(database: db, extractor: { _, _ in extracted.increment(); return ExtractedContent(text: "正文") },
                                       watchEvents: false, stateURL: stateURL, fullRescanCooldown: cooldown,
                                       resources: { power.state })
            service.configure(preferences)
            return service
        }
        func settle(_ service: IndexService, _ condition: @escaping () throws -> Bool = { true }) throws {
            let deadline = Date().addingTimeInterval(15)
            Thread.sleep(forTimeInterval: 1.3)
            while Date() < deadline {
                if !service.isRunning, try condition() { return }
                Thread.sleep(forTimeInterval: 0.05)
            }
            XCTFail("index service did not settle")
        }

        // A new root is indexed immediately, content included.
        let first = service(cooldown: 3600)
        first.start()
        try settle(first) { try self.scalar("SELECT count(*) FROM files") == 4 && extracted.value >= 3 }
        XCTAssertNotNil(first.currentState.roots[root.id]?.lastFullScan)
        XCTAssertNil(first.currentState.roots[root.id]?.fullRescan)

        // Dropped events request a reconciliation, which waits for the cool-down,
        // while ordinary changes keep flowing.
        first.receiveEvents([FileChangeEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs))])
        try write("e.txt", "e")
        first.receiveEvents([FileChangeEvent(path: root.path + "/e.txt")])
        try settle(first) { try self.paths().contains("e.txt") }
        XCTAssertNotNil(first.currentState.roots[root.id]?.fullRescan)
        XCTAssertEqual(first.currentState.roots[root.id]?.inFlight, [])
        first.stopAndWait()

        // On battery: no automatic reconciliation and no extraction, but changes are still indexed.
        power.state = IndexResourceState(battery: true)
        let calls = extracted.value
        let second = service(cooldown: 0)
        second.start()
        try write("f.txt", "f")
        second.receiveEvents([FileChangeEvent(path: root.path + "/f.txt")])
        try settle(second) { try self.paths().contains("f.txt") }
        XCTAssertNotNil(second.currentState.roots[root.id]?.fullRescan)
        XCTAssertEqual(extracted.value, calls)

        // Back on power, the waiting reconciliation and the extraction run.
        power.state = IndexResourceState()
        let before = second.currentState.roots[root.id]?.lastFullScan ?? 0
        second.requestIncrementalUpdate()
        try settle(second) { (second.currentState.roots[root.id]?.lastFullScan ?? 0) > before && extracted.value > calls }
        XCTAssertNil(second.currentState.roots[root.id]?.fullRescan)
        second.stopAndWait()
    }

    func testAbandonedReconciliationKeepsQueuedPaths() throws {
        let root = try savedRoot()
        try write("queued.txt", "q")
        let stateURL = directory.appendingPathComponent("state.json")
        var seeded = IncrementalIndexState()
        seeded.roots = [root.id: .init(path: root.path, cursor: FSEventsGetCurrentEventId(), pending: ["queued.txt"])]
        seeded.requestFull(rootID: root.id, immediate: false, reason: "测试丢事件")
        try seeded.write(stateURL)
        // On power when the reconciliation starts, on battery right after.
        let checks = Counter()
        var preferences = IndexingPreferences()
        preferences.autoAddExternal = false
        let service = IndexService(database: db, extractor: { _, _ in ExtractedContent() }, watchEvents: false, stateURL: stateURL,
                                   fullRescanCooldown: 0, resources: { checks.increment(); return IndexResourceState(battery: checks.value > 1) },
                                   resourceCheckInterval: 0)
        service.configure(preferences)
        service.start()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, service.isRunning || (try? paths().contains("queued.txt")) != true {
            Thread.sleep(forTimeInterval: 0.05)
        }
        service.stopAndWait()
        XCTAssertEqual(try paths(), ["queued.txt"], "放弃的整盘扫描不能吞掉排队的路径")
        XCTAssertNotNil(service.currentState.roots[root.id]?.fullRescan)
        XCTAssertNil(service.currentState.roots[root.id]?.runningFull)
        XCTAssertNil(service.currentState.roots[root.id]?.lastFullScan)
    }

    func testInterruptedScanKeepsItsUrgencyAcrossRelaunch() throws {
        let stateURL = directory.appendingPathComponent("state.json")
        var saved = IncrementalIndexState()
        saved.roots = ["new": .init(path: source.path, cursor: 5, pending: [], inFlight: [""],
                                    runningFull: .init(requested: 1, immediate: true, reason: "首次建立索引")),
                       "auto": .init(path: directory.path, cursor: 5, pending: [], inFlight: [""],
                                     runningFull: .init(requested: 1, immediate: false, reason: "用户态丢事件"))]
        try saved.write(stateURL)
        let service = IndexService(database: db, extractor: { _, _ in ExtractedContent() }, watchEvents: false, stateURL: stateURL)
        defer { service.stopAndWait() }
        XCTAssertEqual(service.currentState.roots["new"]?.fullRescan?.immediate, true)
        XCTAssertEqual(service.currentState.roots["new"]?.fullRescan?.reason, "首次建立索引")
        XCTAssertEqual(service.currentState.roots["auto"]?.fullRescan?.immediate, false)
        XCTAssertNil(service.currentState.roots["new"]?.runningFull)
        XCTAssertEqual(service.currentState.roots["new"]?.inFlight, [])
    }

    func testManyYieldBoundariesKeepSeenRowsAndPruneOnlyAfterTraversal() throws {
        let root=try savedRoot()
        let scanner=FileScanner(database:db)
        _ = try scanner.scan(root:root)
        let retained=try id("a.txt")
        try FileManager.default.removeItem(at:source.appendingPathComponent("b.txt"))
        for index in 0..<30 { try write("item\(index).txt","body") }
        let session=try scanner.session(root:root,relativePath:"",options:ScanOptions())
        var slices=0
        repeat {
            let result=try session.advance(cancelled:{ false },maximumItems:2,progress:{ _ in })
            slices += 1
            if !session.finished {
                XCTAssertFalse(result.complete)
                if session.checkpoint.currentDirectory != nil || !session.checkpoint.directories.isEmpty {
                    XCTAssertTrue(try paths().contains("b.txt"),"遍历结束前不能 prune")
                }
                XCTAssertNil(try db.roots().first?.lastError)
            }
            XCTAssertLessThan(slices,100)
        } while !session.finished && slices < 100
        XCTAssertGreaterThan(slices,10)
        XCTAssertEqual(try paths().count,33)
        XCTAssertFalse(try paths().contains("b.txt"))
        XCTAssertEqual(try id("a.txt"),retained)
        XCTAssertEqual(session.pruned,1)
    }

    func testPruneYieldsAtDeadlineAndResumesWithInterleavedChanges() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        let stale = (0..<300).map { "z-stale-\($0).txt" }
        for name in stale { try write(name, name) }
        try write("zz-keep.txt", "body")
        _ = try scanner.scan(root: root)
        for name in stale + ["zz-keep.txt"] {
            try FileManager.default.removeItem(at: source.appendingPathComponent(name))
        }

        let session = try scanner.session(root: root, relativePath: "", options: ScanOptions())
        let initial = try session.advance(cancelled: { false }, shouldYield: {
            session.checkpoint.started && session.checkpoint.currentDirectory == nil && session.checkpoint.directories.isEmpty
        }, progress: { _ in })
        XCTAssertFalse(initial.complete)
        XCTAssertEqual(session.pruned, 0)
        XCTAssertEqual(try paths().filter { stale.contains($0) }.count, stale.count)

        _ = try session.advance(cancelled: { false }, maximumItems: 1, progress: { _ in })
        XCTAssertFalse(session.finished)
        XCTAssertEqual(session.pruned, 1)

        session.preserveReconciledScope("zz-keep.txt")
        let keptID = try id("zz-keep.txt")
        try write("sub/after.txt", "new after traversal")
        session.preserveReconciledScope("sub")
        XCTAssertTrue(try scanner.scan(root: root, relativePath: "sub").complete)

        XCTAssertTrue(try session.advance(cancelled: { false }, progress: { _ in }).complete)
        XCTAssertEqual(session.pruned, stale.count)
        XCTAssertEqual(try id("zz-keep.txt"), keptID)
        XCTAssertEqual(try paths(), ["a.txt", "b.txt", "sub", "sub/after.txt", "sub/c.txt", "zz-keep.txt"])
    }

    func testWholePrunePreservesInterleavedScopeInsertAndScopePrunesDeletion() throws {
        let root=try savedRoot()
        let scanner=FileScanner(database:db)
        _ = try scanner.scan(root:root)
        try FileManager.default.removeItem(at:source.appendingPathComponent("b.txt"))
        let whole=try scanner.session(root:root,relativePath:"",options:ScanOptions())
        // Suspend exactly after the traversal, before its final prune. The live
        // session must retain its seen set across this and later local scans.
        let result=try whole.advance(cancelled:{
            whole.checkpoint.started && whole.checkpoint.currentDirectory == nil && whole.checkpoint.directories.isEmpty
        },progress:{ _ in })
        XCTAssertFalse(result.complete)
        XCTAssertFalse(whole.finished)
        try FileManager.default.removeItem(at:source.appendingPathComponent("sub/c.txt"))
        try write("sub/after.txt","new after whole traversal")
        whole.preserveReconciledScope("sub")
        XCTAssertTrue(try scanner.scan(root:root,relativePath:"sub").complete)
        XCTAssertTrue(try whole.advance(cancelled:{ false },progress:{ _ in }).complete)
        XCTAssertEqual(try paths(),["a.txt","sub","sub/after.txt"])
        XCTAssertEqual(whole.pruned,1,"整盘仍然会删除局部范围之外的过期行")
    }

    func testScheduledSlicesFinishContentWithoutCancellingValidExtractionAndThenStayIdle() throws {
        let root=try savedRoot()
        for index in 0..<20 { try write("item\(index).txt","body") }
        let scheduler=ManualIndexScheduler()
        let clock=SliceClock()
        var policy=scheduler.policy(clock:clock)
        policy.metadataItems=2
        let calls=Counter()
        var service:IndexService!
        service=IndexService(database:db,extractor:{ _,cancelled in
            calls.increment()
            // A long OCR is allowed to cross the deadline and finish. Typing
            // affects the next batch, not the current result's validity.
            clock.advance(10)
            if calls.value == 1 { service.setUserActive(true) }
            XCTAssertFalse(cancelled())
            return ExtractedContent(text:"finished")
        },watchEvents:false,resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait();service=nil }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        service.waitForContentSlice()
        XCTAssertEqual(calls.value,1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM files WHERE content_state='done'"),1)
        XCTAssertFalse(service.isRunning)
        XCTAssertEqual(scheduler.pendingCount,0,"输入期间不应轮询")
        service.setUserActive(false)
        var turns=0
        while scheduler.runNext(),turns < 200 {
            service.waitForContentSlice()
            turns += 1
        }
        XCTAssertLessThan(turns,200)
        XCTAssertGreaterThan(turns,10)
        XCTAssertEqual(try paths().count,24)
        XCTAssertEqual(calls.value,23)
        XCTAssertEqual(try scalar("SELECT count(*) FROM files WHERE content_state='pending'"),0)
        XCTAssertNotNil(service.currentState.roots[root.id]?.lastFullScan)
        XCTAssertFalse(service.isRunning)
        XCTAssertTrue(scheduler.delays.contains { $0 == policy.continuationDelay })
        let enqueued=scheduler.enqueueCount
        XCTAssertFalse(scheduler.runNext())
        XCTAssertEqual(scheduler.enqueueCount,enqueued,"静止状态不应安排空转 continuation")
    }

    func testLocalEventsAndManualRefreshProgressWhileWholeScanYields() throws {
        let root=try savedRoot()
        for index in 0..<40 { try write("item\(index).txt","body") }
        let stateURL=directory.appendingPathComponent("state.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:[])
        state.requestFull(rootID:root.id,immediate:false,reason:"automatic test")
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock()
        var policy=scheduler.policy(clock:clock);policy.metadataItems=1
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertNotNil(service.currentState.roots[root.id]?.runningFull)
        try write("urgent.txt","urgent")
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("urgent.txt").path)])
        service.requestIncrementalUpdate()
        XCTAssertTrue(scheduler.runNext())
        XCTAssertTrue(try paths().contains("urgent.txt"),"局部更新在下一个轮次即可处理")
        XCTAssertNotNil(service.currentState.roots[root.id]?.runningFull)
        service.requestScan()
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots[root.id]?.runningFull?.immediate,true)
        var turns=0
        while scheduler.runNext(),turns < 200 { turns += 1 }
        XCTAssertLessThan(turns,200)
        XCTAssertNotNil(service.currentState.roots[root.id]?.lastFullScan)
        XCTAssertEqual(try paths().count,45)
        XCTAssertTrue(try paths().contains("urgent.txt"),"整盘 prune 不能误删局部新增")
    }

    func testShortExactScopesDrainWithinOneSliceAndShareOneBudgetAcrossRoots() throws {
        let first=try savedRoot()
        let other=directory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        let second=try VolumeIdentity.root(for:other)
        try db.saveRoot(second)
        let pending=(0..<100).map { "event\($0).txt" }
        for path in pending {
            try write(path,"first")
            try Data("second".utf8).write(to:other.appendingPathComponent(path))
        }
        let stateURL=directory.appendingPathComponent("many-scopes.json")
        var state=IncrementalIndexState()
        for root in [first,second] { state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:pending) }
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=12
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(try scalar("SELECT count(*) FROM files"),12,"条数预算必须由所有根和scope共享")
        XCTAssertEqual(service.currentState.roots[first.id]?.pending.count,94)
        XCTAssertEqual(service.currentState.roots[second.id]?.pending.count,94)
        XCTAssertEqual(service.currentState.roots[first.id]?.inFlight,[])
        XCTAssertEqual(service.currentState.roots[second.id]?.inFlight,[])
        var turns=0
        while scheduler.runNext(),turns < 30 { turns += 1 }
        XCTAssertLessThan(turns,30)
        XCTAssertEqual(try scalar("SELECT count(*) FROM files"),200)
        XCTAssertFalse(service.isRunning)
    }

    func testMixedWholeAndExactScopesBothProgressWithinOneGlobalSliceBudget() throws {
        let root=try savedRoot()
        let pending=(0..<100).map { "event\($0).txt" }
        for path in pending { try write(path,"event") }
        let stateURL=directory.appendingPathComponent("mixed-scopes.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:pending)
        state.requestFull(rootID:root.id,immediate:false,reason:"mixed test")
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=20
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var wholeCount=0
        service.onProgress={ progress in if progress.phase == "正在建立文件目录" { wholeCount=max(wholeCount,progress.processed) } }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(wholeCount,10)
        XCTAssertEqual(service.currentState.roots[root.id]?.pending.count,90,"同片应完成10个精确局部scope")
        XCTAssertNotNil(service.currentState.roots[root.id]?.runningFull)
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight,[""])
        XCTAssertTrue(scheduler.runNext())
        XCTAssertGreaterThan(wholeCount,10,"连续局部事件不能饿死全盘扫描")
        XCTAssertLessThanOrEqual(service.currentState.roots[root.id]?.pending.count ?? 100,80)
        var turns=0
        while scheduler.runNext(),turns < 50 { turns += 1 }
        XCTAssertLessThan(turns,50)
        XCTAssertEqual(try paths().count,104)
        XCTAssertNotNil(service.currentState.roots[root.id]?.lastFullScan)
    }

    func testMultipleWholeRootsShareQuotaAndRotateWithoutStarvingLocalScopes() throws {
        let first=try savedRoot()
        let other=directory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        let second=try VolumeIdentity.root(for:other)
        try db.saveRoot(second)
        let pending=(0..<100).map { "event\($0).txt" }
        for path in pending {
            try write(path,"first")
            try Data("second".utf8).write(to:other.appendingPathComponent(path))
        }
        let stateURL=directory.appendingPathComponent("multiple-whole.json")
        var state=IncrementalIndexState()
        for root in [first,second] {
            state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:pending)
            state.requestFull(rootID:root.id,immediate:false,reason:"multi whole test")
        }
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=20
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var wholeCounts:[String:Int]=[:]
        service.onProgress={ progress in
            if progress.phase == "正在建立文件目录" { wholeCounts[progress.detail]=max(wholeCounts[progress.detail] ?? 0,progress.processed) }
        }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(wholeCounts.values.reduce(0,+),10,"多个全盘根必须共享半片预算")
        XCTAssertEqual(service.currentState.roots.values.reduce(0) { $0+$1.pending.count },190,"剩余10项预算应处理局部scope")
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(wholeCounts.values.filter { $0 > 0 }.count,2,"下片必须轮到另一个全盘根")
        XCTAssertEqual(service.currentState.roots.values.reduce(0) { $0+$1.pending.count },180)
    }

    func testShortScopeDrainStopsAtInjectedClockDeadline() throws {
        let root=try savedRoot()
        let pending=(0..<100).map { "event\($0).txt" }
        for path in pending { try write(path,"event") }
        let stateURL=directory.appendingPathComponent("timed-scopes.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:pending)
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0.001)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=100;policy.metadataSeconds=0.01
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        let completed=try scalar("SELECT count(*) FROM files")
        XCTAssertGreaterThan(completed,1)
        XCTAssertLessThan(completed,10,"不能在循环中重置每个scope的截止时间")
        XCTAssertEqual(Int(completed)+(service.currentState.roots[root.id]?.pending.count ?? 0),100)
        XCTAssertEqual(scheduler.pendingCount,1)
    }

    func testLargeLocalContinuationDoesNotFlushEventInboxEverySliceButStopSavesReplay() throws {
        let root=try savedRoot()
        let large=source.appendingPathComponent("000-large")
        try FileManager.default.createDirectory(at:large,withIntermediateDirectories:true)
        for index in 0..<100 { try Data("body".utf8).write(to:large.appendingPathComponent("file\(index).txt")) }
        let stateURL=directory.appendingPathComponent("batched-events.json")
        var state=IncrementalIndexState()
        let backlog=(0..<8_100).map { "Users/me/events\($0)/document.txt" }
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:["000-large"]+backlog)
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=2
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight,["000-large"])
        let durable=try Data(contentsOf:stateURL)
        for index in 0..<8 {
            service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("arrival\(index).txt").path)])
            XCTAssertTrue(scheduler.runNext())
            XCTAssertEqual(try Data(contentsOf:stateURL),durable,"续片不得提前flush原本应批量保存的事件")
        }
        XCTAssertEqual(service.currentState.roots[root.id]?.pending.count,8_108)
        service.stopAndWait()
        XCTAssertNotEqual(try Data(contentsOf:stateURL),durable)
        var replay=IncrementalIndexState.read(stateURL)
        replay.migrateInterruptedScans()
        let replayPaths=Set(replay.roots[root.id]?.pending ?? [])
        XCTAssertEqual(replay.roots[root.id]?.inFlight, ["000-large"])
        XCTAssertNotNil(replay.roots[root.id]?.progress?["000-large"], "未完成局部扫描应带进度恢复")
        XCTAssertTrue(Set(backlog).isSubset(of:replayPaths))
        for index in 0..<8 { XCTAssertTrue(replayPaths.contains("arrival\(index).txt")) }
    }

    func testActualRootAdditionImmediatelyPersistsWhileLocalScanIsSuspended() throws {
        let root=try savedRoot()
        let large=source.appendingPathComponent("000-large")
        try FileManager.default.createDirectory(at:large,withIntermediateDirectories:true)
        for index in 0..<20 { try Data("body".utf8).write(to:large.appendingPathComponent("file\(index).txt")) }
        let stateURL=directory.appendingPathComponent("new-root.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:["000-large"])
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=1
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        let other=directory.appendingPathComponent("new-root")
        try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        var newRoot=try VolumeIdentity.root(for:other)
        newRoot.enabled=false // Keep nextScope from writing on behalf of this root.
        try db.saveRoot(newRoot)
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("arrival.txt").path)])
        XCTAssertTrue(scheduler.runNext())
        let durable=IncrementalIndexState.read(stateURL)
        XCTAssertEqual(durable.roots[newRoot.id]?.path,newRoot.path)
        XCTAssertEqual(durable.roots[newRoot.id]?.fullRescan?.immediate,true)
        XCTAssertEqual(durable.roots[root.id]?.pending,["arrival.txt"])
        XCTAssertEqual(durable.roots[root.id]?.inFlight,["000-large"])
    }

    func testStopAndWaitCancelsScheduledContinuationWithoutWaitingForItsDelay() throws {
        _ = try savedRoot()
        let scheduler=ManualIndexScheduler(),clock=SliceClock()
        var policy=scheduler.policy(clock:clock);policy.metadataItems=1;policy.continuationDelay=3600
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,
                                 resources:{ IndexResourceState() },scheduling:policy)
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false;prefs.documents=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertTrue(service.isRunning)
        let started=ProcessInfo.processInfo.systemUptime
        service.stopAndWait()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-started,1)
        XCTAssertFalse(service.isRunning)
        XCTAssertFalse(scheduler.runNext())
    }

    func testStopAndWaitCancelsActiveExtractionAtItsCancellationBoundary() throws {
        _ = try savedRoot()
        try write("heavy.png","fixture")
        let entered=expectation(description:"both extractors entered")
        entered.expectedFulfillmentCount=2
        let exited=Counter()
        let service=IndexService(database:db,extractor:{ _,cancelled in
            entered.fulfill()
            while !cancelled() { Thread.sleep(forTimeInterval:0.001) }
            exited.increment()
            throw CancellationError()
        },watchEvents:false,resources:{ IndexResourceState() })
        var prefs=IndexingPreferences();prefs.autoAddExternal=false
        service.configure(prefs)
        wait(for:[entered],timeout:3)
        let start=ProcessInfo.processInfo.systemUptime
        service.stopAndWait()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-start,1)
        XCTAssertEqual(exited.value,2)
        XCTAssertFalse(service.isRunning)
        XCTAssertEqual(try scalar("SELECT count(*) FROM files WHERE content_state='done'"),0)
        service.mutate({_ in XCTFail("A stopped writer accepted a mutation")},completion:{XCTAssertNotNil($0)})
    }

    func testRealWatcherPublishesMetadataAndLightContentWhileHeavyLaneIsBusy() throws {
        _ = try savedRoot()
        try write("heavy.png","fixture")
        let heavyEntered=DispatchSemaphore(value:0)
        let releaseHeavy=DispatchSemaphore(value:0)
        let heavyCalls=Counter()
        let landed=expectation(description:"new light document searchable")
        landed.assertForOverFulfill=false
        let service=IndexService(database:db,extractor:{url,cancelled in
            if ["png","pdf"].contains(url.pathExtension) {
                heavyCalls.increment()
                heavyEntered.signal()
                while !cancelled() && releaseHeavy.wait(timeout:.now()+0.02) == .timedOut {}
            }
            return ExtractedContent(text:url.lastPathComponent == "arrival.txt" ? "WATCHLIGHTTOKEN" : "fixture body")
        },resources:{IndexResourceState()})
        defer {releaseHeavy.signal();service.stopAndWait()}
        service.onContentChange={
            if (try? self.db.search("WATCHLIGHTTOKEN",options:SearchOptions(scope:.content)).count) == 1 {
                landed.fulfill()
            }
        }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false
        service.configure(prefs)
        service.start()
        XCTAssertEqual(heavyEntered.wait(timeout:.now()+4),.success)
        try write("arrival.txt","new file while OCR waits")
        try write("second.pdf","second heavy fixture")
        wait(for:[landed],timeout:5)
        XCTAssertEqual(heavyCalls.value,1,"A second heavy extraction must wait for the first lane claim")
        XCTAssertTrue(try paths().contains("arrival.txt"))
        XCTAssertEqual(FileWatcher.deliveryLatency,0.5)
    }

    func testStaleExtractionFailureDoesNotPublishAfterFileReplacement() throws {
        let root=try savedRoot()
        try write("replace.pdf","original document")
        try db.execute("""
            CREATE TEMP TABLE stale_errors(n INTEGER);
            CREATE TEMP TRIGGER stale_claim_probe AFTER UPDATE ON files
            WHEN new.relative_path='replace.pdf' AND new.content_state='error'
            BEGIN INSERT INTO stale_errors VALUES(1); END;
            """)
        let oldEntered=DispatchSemaphore(value:0)
        let replaceCommitted=DispatchSemaphore(value:0)
        let attempts=Counter(),notifications=Counter()
        let landed=expectation(description:"replacement body committed")
        landed.assertForOverFulfill=false
        let service=IndexService(database:db,extractor:{url,_ in
            guard url.lastPathComponent == "replace.pdf" else {return ExtractedContent(text:"fixture")}
            attempts.increment()
            if attempts.value == 1 {
                oldEntered.signal()
                _=replaceCommitted.wait(timeout:.now()+4)
                throw SearchDatabaseError(message:"stale failure")
            }
            return ExtractedContent(text:"REPLACEMENTTOKEN")
        },watchEvents:false,resources:{IndexResourceState()})
        defer {replaceCommitted.signal();service.stopAndWait()}
        service.onContentChange={
            if (try? self.db.search("REPLACEMENTTOKEN",options:SearchOptions(scope:.content)).count) == 1 {
                notifications.increment()
                landed.fulfill()
            }
        }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false
        service.configure(prefs)
        XCTAssertEqual(oldEntered.wait(timeout:.now()+4),.success)
        let original=try XCTUnwrap(db.pendingFile(rootID:root.id,path:"replace.pdf"))
        let replacement=source.appendingPathComponent("replace.pdf")
        try Data("updated document".utf8).write(to:replacement,options:.atomic)
        replaceCommitted.signal()
        wait(for:[landed],timeout:6)
        XCTAssertEqual(attempts.value,2)
        XCTAssertGreaterThanOrEqual(notifications.value,1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM stale_errors"),0)
        XCTAssertEqual(try id("replace.pdf"),original.id)
    }

    func testHeavyReuseRequiresIdenticalBytesAndPreservesDistinctFileRows() throws {
        let root=try savedRoot()
        try write("copy-a.png","same data")
        try write("copy-b.png","same data")
        try write("distinct.png","new bytes")
        let calls=Counter()
        let done=expectation(description:"three independent image rows committed")
        done.assertForOverFulfill=false
        let service=IndexService(database:db,extractor:{url,_ in
            calls.increment()
            return ExtractedContent(text:try String(contentsOf:url,encoding:.utf8))
        },watchEvents:false,resources:{IndexResourceState()},reuseHeavyInputs:true)
        defer {service.stopAndWait()}
        service.onContentChange={
            if (try? self.db.search("same",options:SearchOptions(kind:.image,scope:.content)).count) == 2,
               (try? self.db.search("bytes",options:SearchOptions(kind:.image,scope:.content)).count) == 1 {
                done.fulfill()
            }
        }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false
        service.configure(prefs)
        wait(for:[done],timeout:5)
        XCTAssertEqual(calls.value,2)
        XCTAssertEqual(try db.pendingFiles(rootID:root.id,kind:.image).count,0)
        XCTAssertNotEqual(try id("copy-a.png"),try id("copy-b.png"))
    }

    func testExactEventsBypassBroadLocalTraversalAndKeepClaimOnShutdown() throws {
        let root=try savedRoot()
        for index in 0..<40 {try write("sub/file\(index).txt","fixture")}
        let stateURL=directory.appendingPathComponent("priority.json")
        var state=IncrementalIndexState()
        let cursor=FSEventsGetCurrentEventId()
        state.roots[root.id] = .init(path:root.path,cursor:cursor,pending:["sub"])
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=2
        func makeService() -> IndexService {
            IndexService(database:db,extractor:{_,_ in ExtractedContent()},watchEvents:false,stateURL:stateURL,
                         resources:{IndexResourceState()},scheduling:policy)
        }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false;prefs.documents=false
        let service=makeService()
        defer {service.stopAndWait()}
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight,["sub"])
        try write("sub/arrival.txt","exact change during broad traversal")
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("sub/arrival.txt").path,flags:FileChangeEvent.exactFileFlag)])
        XCTAssertTrue(scheduler.runNext())
        XCTAssertTrue(try paths().contains("sub/arrival.txt"))
        XCTAssertLessThan(try paths().count,10)
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight,["sub"])

        try write("sub/resume.txt","exact change awaiting restart")
        service.onProgress={ [weak service] progress in
            if progress.detail == "sub/resume.txt" {service?.setPaused(true)}
        }
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("sub/resume.txt").path,flags:FileChangeEvent.exactFileFlag)])
        XCTAssertTrue(scheduler.runNext())
        service.stopAndWait()
        let durable=IncrementalIndexState.read(stateURL)
        XCTAssertEqual(durable.roots[root.id]?.cursor,cursor)
        XCTAssertEqual(durable.roots[root.id]?.priorityInFlight,"sub/resume.txt")
        XCTAssertTrue(durable.roots[root.id]?.inFlight.contains("sub/resume.txt") == true)
        XCTAssertFalse(try paths().contains("sub/resume.txt"))

        let replay=makeService()
        defer {replay.stopAndWait()}
        replay.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertTrue(try paths().contains("sub/resume.txt"))
        XCTAssertLessThan(try paths().count,10)
    }

    func testCheckpointAndDatabaseFailuresLeaveLocalWorkReplayable() throws {
        let root=try savedRoot()
        let arrival="arrival.txt"
        try write(arrival,"new file")
        let journal=directory.appendingPathComponent("checkpoint-retry.json")
        let staging=journal.appendingPathExtension("tmp")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:1,pending:["a.txt","b.txt","sub/c.txt"])
        try state.write(journal)
        let cursor=FSEventsGetCurrentEventId()
        XCTAssertGreaterThan(cursor,1)
        let scheduler=ManualIndexScheduler()
        var policy=scheduler.policy(clock:SliceClock(step:0));policy.metadataItems=2
        func makeService() -> IndexService {
            IndexService(database:db,extractor:{_,_ in ExtractedContent()},watchEvents:false,stateURL:journal,
                         resources:{IndexResourceState()},scheduling:policy)
        }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false;prefs.documents=false
        var first:IndexService?=makeService()
        first?.configure(prefs)
        first?.receiveEvents([FileChangeEvent(path:source.appendingPathComponent(arrival).path,
                                             flags:FileChangeEvent.exactFileFlag,id:cursor)])
        try FileManager.default.createDirectory(at:staging,withIntermediateDirectories:false)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertFalse(try paths().contains(arrival))
        XCTAssertEqual(IncrementalIndexState.read(journal).roots[root.id]?.cursor,1)
        try FileManager.default.removeItem(at:staging)

        try db.execute("""
            CREATE TEMP TRIGGER fail_arrival BEFORE INSERT ON files
            WHEN NEW.relative_path='arrival.txt'
            BEGIN SELECT RAISE(ABORT,'injected database failure'); END
            """)
        first?.requestIncrementalUpdate()
        XCTAssertTrue(scheduler.runNext())
        XCTAssertFalse(try paths().contains(arrival))
        let durable=try Data(contentsOf:journal)
        let claimed=IncrementalIndexState.read(journal).roots[root.id]
        XCTAssertEqual(claimed?.cursor,cursor)
        XCTAssertEqual(claimed?.priorityInFlight,arrival)
        XCTAssertEqual(claimed?.inFlight,[arrival])

        try db.execute("DROP TRIGGER fail_arrival")
        first?.requestIncrementalUpdate()
        XCTAssertTrue(scheduler.runNext())
        XCTAssertTrue(try paths().contains(arrival))
        XCTAssertEqual(try Data(contentsOf:journal),durable,"Durable work should cover committed and unstarted scopes")
        first?.stop()
        first=nil

        let resumed=makeService()
        defer {resumed.stopAndWait()}
        resumed.configure(prefs)
        for _ in 0..<10 where scheduler.runNext() {}
        XCTAssertEqual(try paths(),["a.txt",arrival,"b.txt","sub/c.txt"])
        let settled=IncrementalIndexState.read(journal).roots[root.id]
        XCTAssertEqual(settled?.pending,[])
        XCTAssertEqual(settled?.inFlight,[])
        XCTAssertNil(settled?.priority)
        XCTAssertNil(settled?.priorityInFlight)
    }

    func testIdleWatcherCursorAloneKeepsBatchedCheckpoint() throws {
        let root=try savedRoot()
        let journal=directory.appendingPathComponent("idle-cursor.json")
        let ignored=source.appendingPathComponent("ignored.txt")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:1,pending:[])
        try state.write(journal)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        let service=IndexService(database:db,ignoredPaths:[ignored.path],extractor:{_,_ in ExtractedContent()},
                                 watchEvents:false,stateURL:journal,resources:{IndexResourceState()},
                                 scheduling:scheduler.policy(clock:clock))
        defer {service.stopAndWait()}
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false;prefs.documents=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())

        let cursor=FSEventsGetCurrentEventId()
        XCTAssertGreaterThan(cursor,1)
        service.receiveEvents([FileChangeEvent(path:ignored.path,flags:FileChangeEvent.exactFileFlag,id:cursor)])
        service.requestIncrementalUpdate()
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots[root.id]?.cursor,cursor)
        XCTAssertEqual(service.currentState.roots[root.id]?.pending,[])
        XCTAssertEqual(IncrementalIndexState.read(journal).roots[root.id]?.cursor,1)
        service.stopAndWait()
        XCTAssertEqual(IncrementalIndexState.read(journal).roots[root.id]?.cursor,cursor)
    }

    func testIdleCheckpointFailureKeepsCompletedScopeReplayable() throws {
        let root=try savedRoot()
        let journal=directory.appendingPathComponent("idle-checkpoint.json")
        let staging=journal.appendingPathExtension("tmp")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:["b.txt"])
        try state.write(journal)
        try FileManager.default.createDirectory(at:staging,withIntermediateDirectories:false)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        let service=IndexService(database:db,extractor:{_,_ in ExtractedContent()},watchEvents:false,stateURL:journal,
                                 resources:{IndexResourceState()},scheduling:scheduler.policy(clock:clock))
        defer {service.stopAndWait()}
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false;prefs.documents=false
        var phases:[String]=[]
        service.onProgress={phases.append($0.phase)}
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(try paths(),["b.txt"])
        XCTAssertEqual(IncrementalIndexState.read(journal).roots[root.id]?.pending,["b.txt"])
        XCTAssertEqual(phases.last,"索引遇到问题")
        XCTAssertFalse(phases.contains("索引已更新"))

        try FileManager.default.removeItem(at:staging)
        service.requestIncrementalUpdate()
        XCTAssertTrue(scheduler.runNext())
        let checkpoint=IncrementalIndexState.read(journal).roots[root.id]
        XCTAssertEqual(checkpoint?.pending,[])
        XCTAssertEqual(checkpoint?.inFlight,[])
        XCTAssertEqual(try paths(),["b.txt"])
    }

    func testExactReplacementRestartsSuspendedDirectoryScope() throws {
        let root=try savedRoot()
        try FileManager.default.createDirectory(at:source.appendingPathComponent("target"),withIntermediateDirectories:true)
        for index in 0..<5 {try write("target/child\(index).txt","old")}
        let stateURL=directory.appendingPathComponent("priority-replacement.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:["target"])
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock(step:0)
        var policy=scheduler.policy(clock:clock);policy.metadataItems=2
        let service=IndexService(database:db,extractor:{_,_ in ExtractedContent()},watchEvents:false,stateURL:stateURL,
                                 resources:{IndexResourceState()},scheduling:policy)
        defer {service.stopAndWait()}
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false;prefs.documents=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight,["target"])

        let url=source.appendingPathComponent("target")
        try FileManager.default.removeItem(at:url)
        try Data("replacement".utf8).write(to:url,options:.atomic)
        service.receiveEvents([FileChangeEvent(path:url.path,flags:FileChangeEvent.exactFileFlag)])
        var turns=0
        while scheduler.runNext(),turns<30 {turns += 1}
        XCTAssertLessThan(turns,30)
        let hits=try db.search("target",options:SearchOptions(scope:.name))
        XCTAssertEqual(hits.map(\.file.kind),[.other])
        XCTAssertFalse(try paths().contains(where:{$0.hasPrefix("target/")}))
    }

    func testPendingContentWithInaccessibleParentFailsWithoutRequeue() throws {
        guard geteuid() != 0 else {throw XCTSkip("Root can traverse unreadable directories")}
        let root=try savedRoot()
        XCTAssertTrue(try FileScanner(database:db).scan(root:root,relativePath:"sub").complete)
        let sub=source.appendingPathComponent("sub")
        try FileManager.default.setAttributes([.posixPermissions:0],ofItemAtPath:sub.path)
        defer {try? FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:sub.path)}
        let stateURL=directory.appendingPathComponent("permission-content.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:[])
        try state.write(stateURL)
        let settled=expectation(description:"Permission error is committed")
        let service=IndexService(database:db,extractor:{_,_ in XCTFail("Inaccessible file reached extractor"); return ExtractedContent()},
                                 watchEvents:false,stateURL:stateURL,resources:{IndexResourceState()})
        defer {service.stopAndWait()}
        service.onContentChange={settled.fulfill()}
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.images=false
        service.configure(prefs)
        wait(for:[settled],timeout:3)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM files WHERE relative_path='sub/c.txt' AND content_state='error'"),1)
        XCTAssertTrue(service.currentState.roots[root.id]?.pending.isEmpty == true)
    }

    func testContentNotificationsFollowCommittedSuccessOrFailureOnly() throws {
        _ = try savedRoot()
        let scheduler=ManualIndexScheduler(),clock=SliceClock(),notifications=Counter()
        let service=IndexService(database:db,extractor:{url,_ in
            if url.lastPathComponent=="a.txt" {throw SearchDatabaseError(message:"fixture extraction failure")}
            return ExtractedContent(text:"fresh indexed body")
        },watchEvents:false,resources:{IndexResourceState()},scheduling:scheduler.policy(clock:clock))
        defer {service.stopAndWait()}
        service.onContentChange={notifications.increment()}
        var prefs=IndexingPreferences();prefs.autoAddExternal=false
        service.configure(prefs)
        var turns=0
        while scheduler.runNext(),turns<100 {
            service.waitForContentSlice()
            turns += 1
        }
        XCTAssertLessThan(turns,100)
        XCTAssertEqual(notifications.value,3)
        XCTAssertEqual(try scalar("SELECT count(*) FROM files WHERE content_state='error'"),1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM files WHERE content_state='done'"),2)
        prefs.documents=false;prefs.images=false;service.configure(prefs)
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("sub").path)])
        service.configure(prefs) // Advance the queued scope without waiting for the event debounce.
        turns=0
        while scheduler.runNext(),turns<100 {
            service.waitForContentSlice()
            turns += 1
        }
        XCTAssertLessThan(turns,100)
        XCTAssertEqual(notifications.value,3,"Unchanged metadata scans do not invalidate content queries")
    }

    func testChangedScanInvalidatesStoredBodyWithExtractionDisabled() throws {
        let root=try savedRoot()
        _ = try FileScanner(database:db).scan(root:root)
        let file=try db.pendingFiles(rootID:root.id).first(where:{$0.name=="c.txt"})!
        _ = try db.completeContent(file:file,content:ExtractedContent(text:"SCAN_STALE_BODY"))
        let scheduler=ManualIndexScheduler(),clock=SliceClock(),notifications=Counter(),extractions=Counter()
        let service=IndexService(database:db,extractor:{_,_ in extractions.increment();return ExtractedContent()},watchEvents:false,resources:{IndexResourceState()},scheduling:scheduler.policy(clock:clock))
        defer {service.stopAndWait()}
        service.onContentChange={notifications.increment()}
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        func drain() {var turns=0;while scheduler.runNext(),turns<100 {turns += 1};XCTAssertLessThan(turns,100)}
        drain();XCTAssertEqual(notifications.value,0)
        XCTAssertFalse(try db.search("SCAN_STALE_BODY",options:SearchOptions(scope:.content)).isEmpty)
        try write("sub/c.txt","replacement without the old indexed keyword")
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("sub/c.txt").path)]);service.configure(prefs);drain()
        XCTAssertEqual(notifications.value,1)
        XCTAssertEqual(extractions.value,0)
        XCTAssertEqual(try scalar("SELECT content_id IS NULL FROM files WHERE relative_path='sub/c.txt'"),1)
        XCTAssertTrue(try db.search("SCAN_STALE_BODY",options:SearchOptions(scope:.content)).isEmpty)
        service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent("sub/c.txt").path)]);service.configure(prefs);drain()
        XCTAssertEqual(notifications.value,1,"Unchanged rescans preserve the body cache")
    }

    func testUnchangedYieldedScanDoesNotAnnounceCatalogChanges() throws {
        let root=try savedRoot()
        _ = try FileScanner(database:db).scan(root:root)
        let stateURL=directory.appendingPathComponent("quiet-state.json")
        var state=IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path,cursor:FSEventsGetCurrentEventId(),pending:[])
        state.requestFull(rootID:root.id,immediate:false,reason:"unchanged scan")
        try state.write(stateURL)
        let scheduler=ManualIndexScheduler(),clock=SliceClock()
        var policy=scheduler.policy(clock:clock);policy.metadataItems=1
        let service=IndexService(database:db,extractor:{ _,_ in ExtractedContent() },watchEvents:false,stateURL:stateURL,
                                 resources:{ IndexResourceState() },scheduling:policy)
        defer { service.stopAndWait() }
        let catalog=Counter(),changes=Counter()
        service.onIndexChange={ _ in catalog.increment() }
        service.onChange={ changes.increment() }
        var prefs=IndexingPreferences();prefs.autoAddExternal=false;prefs.documents=false;prefs.images=false
        service.configure(prefs)
        var turns=0
        while scheduler.runNext(),turns < 50 { turns += 1 }
        XCTAssertLessThan(turns,50)
        XCTAssertGreaterThan(turns,1)
        XCTAssertEqual(catalog.value,0)
        XCTAssertEqual(changes.value,0)
        XCTAssertNotNil(service.currentState.roots[root.id]?.lastFullScan)
    }

    func testInboxFoldsIntoDirectoriesButNeverIntoShallowAncestors() {
        // Three changed files in each of 3,000 directories: just enough of them fold
        // into their directory to fit the limit, and every change stays covered.
        let clustered = (0..<3_000).flatMap { i in (0..<3).map { "Users/me/Library/c\(i)/f\($0)" } }
        let folded = IndexRelativePath.compacting(clustered)
        XCTAssertLessThanOrEqual(folded.count, 8_192)
        XCTAssertTrue(folded.allSatisfy { $0.hasPrefix("Users/me/Library/c") && $0.split(separator: "/").count >= 4 })
        let cover = Set(folded)
        XCTAssertTrue(clustered.allSatisfy { cover.contains($0) || cover.contains(($0 as NSString).deletingLastPathComponent) })
        // One file in each of 9,000 directories cannot fold below four components:
        // the paths stay exact rather than becoming a scan of "Users/me" or "Users/me/Library".
        let scattered = (0..<9_000).map { "Users/me/Library/c\($0)/f" }
        let kept = IndexRelativePath.compacting(scattered)
        XCTAssertEqual(kept.count, 9_000)
        XCTAssertFalse(kept.contains { $0.split(separator: "/").count < 4 })
    }

    func testOverflowingInboxBecomesOneDeferredWholeRootRequest() {
        var state = IncrementalIndexState()
        state.roots = ["r": .init(path: "/", cursor: 1, pending: [])]
        state.enqueue((0..<(IncrementalIndexState.pendingCap + 10)).map { "Users/me/x\($0)/f" }, rootID: "r")
        XCTAssertEqual(state.roots["r"]?.pending, [])
        XCTAssertEqual(state.roots["r"]?.fullRescan?.immediate, false)
        XCTAssertEqual(state.roots["r"]?.fullRescan?.reason, "变更路径过多，改为整盘核对")
        XCTAssertEqual(state.announcements.count, 1)
        // A modest inbox only folds.
        state.enqueue(["Users/me/a/b/one", "Users/me/a/b/two"], rootID: "r")
        state.compactPending(above: 0)
        XCTAssertEqual(state.roots["r"]?.pending, ["Users/me/a/b/one", "Users/me/a/b/two"])
    }
}

private final class PowerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = IndexResourceState()
    var state: IndexResourceState {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

private final class SliceClock: @unchecked Sendable {
    private let lock=NSLock()
    private var value:TimeInterval=0
    private let step:TimeInterval
    init(step:TimeInterval = 0.01) { self.step=step }
    var now:TimeInterval { lock.lock();defer { lock.unlock() };value += step;return value }
    func advance(_ seconds:TimeInterval) { lock.lock();value += seconds;lock.unlock() }
}

private final class ManualIndexScheduler: @unchecked Sendable {
    private let lock=NSLock()
    private var items:[(DispatchQueue,DispatchWorkItem)]=[]
    private(set) var delays:[TimeInterval]=[]
    var enqueueCount:Int { lock.lock();defer { lock.unlock() };return delays.count }
    var pendingCount:Int { lock.lock();defer { lock.unlock() };return items.filter { !$0.1.isCancelled }.count }
    func policy(clock:SliceClock) -> IndexWorkScheduling {
        var policy=IndexWorkScheduling()
        policy.now={ clock.now }
        policy.enqueue={ [self] queue,delay,item in
            lock.lock();items.append((queue,item));delays.append(delay);lock.unlock()
        }
        return policy
    }
    @discardableResult func runNext() -> Bool {
        let next:(DispatchQueue,DispatchWorkItem)?={
            lock.lock();defer { lock.unlock() }
            while !items.isEmpty {
                let item=items.removeFirst()
                if !item.1.isCancelled { return item }
            }
            return nil
        }()
        guard let (queue,item)=next else { return false }
        queue.sync { item.perform() }
        return true
    }
}

extension ScanSchedulingTests {
    func testOrdinaryFileBurstAcrossRoots() throws {
        let radius = 55
        let main = try savedRoot()
        let stateURL = directory.appendingPathComponent("batch.json")
        var state = IncrementalIndexState()
        for n in 0..<radius {
            let url = n == 0 ? source! : directory.appendingPathComponent("folder-\(n)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let entry = try VolumeIdentity.root(for:url)
            if n > 0 { try db.saveRoot(entry) }
            state.roots[entry.id] = .init(path:entry.path, cursor:FSEventsGetCurrentEventId(), pending:[])
        }
        try state.write(stateURL)
        let scheduler = ManualIndexScheduler()
        let service = IndexService(database:db,extractor:{_,_ in ExtractedContent()}, watchEvents:false,
                                   stateURL:stateURL,resources:{IndexResourceState()},
                                   scheduling:scheduler.policy(clock:SliceClock(step:0)))
        defer {service.stopAndWait()}
        var prefs = IndexingPreferences()
        prefs.autoAddExternal=false
        prefs.images=false
        prefs.documents=false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots.count,radius)
        for n in 0...30 {
            let name = "update-\(n).txt"
            try write(name,"new")
            let start = ProcessInfo.processInfo.systemUptime
            service.receiveEvents([FileChangeEvent(path:source.appendingPathComponent(name).path,flags:FileChangeEvent.exactFileFlag)])
            let ingest = ProcessInfo.processInfo.systemUptime - start
            for _ in 0..<300 where scheduler.pendingCount == 0 { usleep(5000) }
            let begin = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(scheduler.runNext())
            let run = ProcessInfo.processInfo.systemUptime - begin
            XCTAssertTrue(try paths().contains(name))
            XCTAssertTrue(service.currentState.roots[main.id]?.pending.isEmpty == true)
            print("EVENTMS",n,ingest*1000,run*1000)
        }
    }
}

extension ScanSchedulingTests {
    func testOnlyOrdinaryFileBatchesMayReuseRootIdentity() {
        let regular = FileChangeEvent.exactFileFlag
        XCTAssertTrue(FileChangeEvent(path: "/a", flags: regular).isOrdinaryFileChange)
        XCTAssertFalse(FileChangeEvent(path: "/a").isOrdinaryFileChange)
        for flag in [kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagItemIsSymlink,
                     kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagEventIdsWrapped,
                     kFSEventStreamEventFlagHistoryDone, kFSEventStreamEventFlagRootChanged,
                     kFSEventStreamEventFlagMount, kFSEventStreamEventFlagUnmount] {
            XCTAssertFalse(FileChangeEvent(path: "/a", flags: regular | UInt32(flag)).isOrdinaryFileChange)
        }
    }
}

extension ScanSchedulingTests {
    func testPriorityCheckpointsDuringLargeTraversalPreserveInboxAndReplay() throws {
        let root = try savedRoot()
        try FileManager.default.createDirectory(at: source.appendingPathComponent("000"), withIntermediateDirectories: true)
        for i in 0..<80 { try write("000/file\(i)", "body") }
        let journal = directory.appendingPathComponent("burst.json")
        let backlog = (0..<10_788).map { "Users/me/dir\($0)/item" }
        var state = IncrementalIndexState()
        state.roots[root.id] = .init(path: root.path, cursor: 1, pending: ["000"] + backlog)
        try state.write(journal)
        let scheduler = ManualIndexScheduler()
        var policy = scheduler.policy(clock: SliceClock(step: 0))
        policy.metadataItems = 2
        let service = IndexService(database: db, extractor: { _,_ in ExtractedContent() },
                                   watchEvents: false, stateURL: journal, resources: { IndexResourceState() },
                                   scheduling: policy)
        defer { service.stopAndWait() }
        var prefs = IndexingPreferences()
        prefs.autoAddExternal = false
        prefs.documents = false
        prefs.images = false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight, ["000"])
        let started = ProcessInfo.processInfo.systemUptime
        for i in 0..<12 {
            service.receiveEvents([
                FileChangeEvent(path: source.appendingPathComponent("a.txt").path,
                                flags: FileChangeEvent.exactFileFlag, id: UInt64(i + 2)),
                FileChangeEvent(path: source.appendingPathComponent("queued/sub\(i)").path, id: UInt64(i + 2))
            ])
            XCTAssertTrue(scheduler.runNext())
        }
        print("Priority checkpoint burst ms", (ProcessInfo.processInfo.systemUptime - started) * 1000)
        XCTAssertTrue(try paths().contains("a.txt"))
        var replay = IncrementalIndexState.read(journal)
        let durable = try XCTUnwrap(replay.roots[root.id])
        XCTAssertEqual(durable.cursor, 13)
        XCTAssertEqual(durable.priorityInFlight, "a.txt")
        replay.migrateInterruptedScans()
        let restored = try XCTUnwrap(replay.roots[root.id])
        XCTAssertEqual(restored.priority, ["a.txt"])
        XCTAssertEqual(Set(restored.pending), Set(backlog + ["000", "a.txt"] + (0..<12).map { "queued/sub\($0)" }))
    }
}

extension ScanSchedulingTests {
    func testBatterySpacesWholeSlicesButInputAndPriorityChangesStillProgress() throws {
        let root = try savedRoot()
        for i in 0..<20 { try write("item\(i).txt", "test") }
        let scheduler = ManualIndexScheduler()
        var policy = scheduler.policy(clock: SliceClock(step: 0))
        policy.metadataItems = 2
        let service = IndexService(database: db, extractor: { _,_ in ExtractedContent() },
                                   watchEvents: false, resources: { IndexResourceState(battery: true) },
                                   scheduling: policy)
        defer { service.stopAndWait() }
        var prefs = IndexingPreferences()
        prefs.autoAddExternal = false
        service.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertGreaterThan(try XCTUnwrap(scheduler.delays.last), policy.continuationDelay)
        service.setUserActive(true)
        XCTAssertFalse(scheduler.runNext())
        try write("urgent.txt", "new")
        service.receiveEvents([FileChangeEvent(path: source.appendingPathComponent("urgent.txt").path,
                                               flags: FileChangeEvent.exactFileFlag)])
        service.setUserActive(false)
        XCTAssertEqual(scheduler.delays.last, 0)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertTrue(try paths().contains("urgent.txt"))
        XCTAssertEqual(scheduler.delays.last, policy.continuationDelay)
        for _ in 0..<80 where scheduler.runNext() {}
        XCTAssertNotNil(service.currentState.roots[root.id]?.lastFullScan)
        XCTAssertEqual(try paths().count, 25)
    }
}

extension ScanSchedulingTests {
    func testFailuresDoNotRegenerateParentAheadOfLargeInbox() throws {
        let root = try savedRoot()
        let parent = "A/B/C/D"
        let blocked = (0..<3).map { source.appendingPathComponent("\(parent)/protected\($0)") }
        for dir in blocked {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("retain".utf8).write(to: dir.appendingPathComponent("note.txt"))
        }
        _ = try FileScanner(database: db).scan(root: root)
        defer {
            for dir in blocked { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        }
        for dir in blocked { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: dir.path) }
        try write("later.txt", "new")
        let journal = directory.appendingPathComponent("backlog.json")
        var seed = IncrementalIndexState()
        seed.roots[root.id] = .init(path: root.path, cursor: 1, pending: [parent, "later.txt"] + (0..<10_788).map { "var/db/e\($0)" })
        try seed.write(journal)
        let scheduler = ManualIndexScheduler()
        var policy = scheduler.policy(clock: SliceClock(step: 0))
        policy.metadataItems = 12
        let service = IndexService(database: db, extractor: {_,_ in ExtractedContent()}, watchEvents: false,
                                   stateURL: journal, resources: { IndexResourceState() }, scheduling: policy)
        defer { service.stopAndWait() }
        var visits = 0
        service.onProgress = { if $0.detail == parent && $0.processed == 0 { visits += 1 } }
        var prefs = IndexingPreferences()
        prefs.autoAddExternal = false
        prefs.documents = false
        service.configure(prefs)
        for _ in 0..<5 { XCTAssertTrue(scheduler.runNext()) }
        XCTAssertEqual(visits, 1)
        XCTAssertTrue(try paths().contains("later.txt"))
        XCTAssertEqual(try paths().filter { $0.hasSuffix("/note.txt") }.count, 3)
        XCTAssertLessThan(try XCTUnwrap(service.currentState.roots[root.id]?.pending.count), 10_788)
    }

    func testRestartResumesWholeWithSeenIDsAndKeepsNewEvents() throws {
        let root = try savedRoot()
        let journal = directory.appendingPathComponent("restart.json")
        for n in 0..<20 { try write("file\(n).txt", "data") }
        _ = try FileScanner(database: db).scan(root: root)
        let keep = try id("a.txt")
        try FileManager.default.removeItem(at: source.appendingPathComponent("b.txt"))
        let scheduler = ManualIndexScheduler()
        var policy = scheduler.policy(clock: SliceClock(step: 0))
        policy.metadataItems = 5
        func make() -> IndexService {
            IndexService(database: db, extractor: {_,_ in ExtractedContent()}, watchEvents: false,
                         stateURL: journal, resources: { IndexResourceState() }, scheduling: policy)
        }
        var prefs = IndexingPreferences()
        prefs.autoAddExternal = false
        prefs.documents = false
        let first = make()
        first.configure(prefs)
        for _ in 0..<3 { XCTAssertTrue(scheduler.runNext()) }
        first.stopAndWait()
        XCTAssertTrue(try paths().contains("b.txt"))
        let second = make()
        defer { second.stopAndWait() }
        var initial: Int?
        second.onProgress = { if $0.phase == "正在建立文件目录", initial == nil { initial = $0.processed } }
        second.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(initial, 15)
        try write("new.txt", "event")
        second.receiveEvents([FileChangeEvent(path: source.appendingPathComponent("new.txt").path, flags:FileChangeEvent.exactFileFlag)])
        for _ in 0..<40 where scheduler.runNext() {}
        XCTAssertNotNil(second.currentState.roots[root.id]?.lastFullScan)
        XCTAssertTrue(try paths().contains("new.txt"))
        XCTAssertEqual(try id("a.txt"), keep)
        XCTAssertFalse(try paths().contains("b.txt"))
        XCTAssertEqual(try paths().count, 24)
    }
}

extension ScanSchedulingTests {
    func testMidDirectoryRestartSkipsCompletedEntriesAndPicksUpNewSiblings() throws {
        let root = try savedRoot()
        for n in 0..<25 { try write("sub/n\(n).txt", "row") }
        let scanner = FileScanner(database: db)
        func make() throws -> FileScanSession {
            try scanner.session(root: root, relativePath: "sub", options: ScanOptions())
        }
        var session = try make()
        for _ in 0..<3 {
            _ = try session.advance(cancelled: {false}, maximumItems: 4, progress: {_ in})
            XCTAssertEqual(session.writes.unchanged, 0)
            let snapshot = try XCTUnwrap(session.snapshot())
            session = try make()
            XCTAssertTrue(session.restore(snapshot))
        }
        try write("sub/aaa.txt", "after relaunch")
        XCTAssertTrue(try session.advance(cancelled: {false}, progress: {_ in}).complete)
        XCTAssertEqual(try paths().count, 28)
        XCTAssertTrue(try paths().contains("sub/aaa.txt"))
        XCTAssertEqual(session.writes.unchanged, 0)
    }

    func testRestartDuringPrunePreservesSeenAndLaterScopeAndRejectsInvalidRecord() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        for name in ["gone1","gone2","gone3","retained"] {try write(name,"sample")}
        _ = try scanner.scan(root: root)
        let kept = try id("a.txt")
        for name in ["gone1","gone2","gone3","retained"] {
            try FileManager.default.removeItem(at: source.appendingPathComponent(name))
        }
        func make() throws -> FileScanSession {
            try scanner.session(root: root, relativePath: "", options: ScanOptions())
        }
        let first = try make()
        first.preserveReconciledScope("retained")
        _ = try first.advance(cancelled: {false}, shouldYield: {
            first.checkpoint.started && first.checkpoint.currentDirectory == nil && first.checkpoint.directories.isEmpty
        }, progress: {_ in})
        _ = try first.advance(cancelled: {false}, maximumItems: 1, progress: {_ in})
        XCTAssertEqual(first.pruned, 1)
        var snapshot = try XCTUnwrap(first.snapshot())
        var corrupt = snapshot
        corrupt.packed = Data(corrupt.packed.dropLast())
        XCTAssertFalse(try make().restore(corrupt))
        let changed = try scanner.session(root: root, relativePath: "", options: ScanOptions(includeHidden: false))
        XCTAssertFalse(changed.restore(snapshot))
        let different = try scanner.session(root: root, relativePath: "sub", options: ScanOptions())
        XCTAssertFalse(different.restore(snapshot))
        let other = try SearchDatabase(url: directory.appendingPathComponent("different.sqlite"))
        XCTAssertFalse(try FileScanner(database: other).session(root: root, relativePath: "", options: ScanOptions()).restore(snapshot))
        try write("sub/late.txt","live")
        _ = try scanner.scan(root: root, relativePath: "sub/late.txt")
        snapshot.laterScopes.insert("sub/late.txt")
        let second = try make()
        XCTAssertTrue(second.restore(snapshot))
        XCTAssertTrue(try second.advance(cancelled: {false}, progress: {_ in}).complete)
        XCTAssertEqual(second.pruned, 2)
        XCTAssertEqual(second.writes.unchanged, 0, "恢复清理时不能从头枚举")
        XCTAssertEqual(try id("a.txt"), kept)
        XCTAssertEqual(try paths(), ["a.txt","b.txt","retained","sub","sub/c.txt","sub/late.txt"])
    }
}

extension ScanSchedulingTests {
    func testPeriodicCheckpointWithoutGracefulShutdownAndRealCursorReset() throws {
        let root = try savedRoot()
        for n in 0..<40 { try write("item\(n).txt", "data") }
        let journal = directory.appendingPathComponent("periodic.json")
        let scheduler = ManualIndexScheduler()
        var policy = scheduler.policy(clock: SliceClock(step: 0))
        policy.metadataItems = 5
        policy.checkpointInterval = 0
        var prefs = IndexingPreferences()
        prefs.autoAddExternal = false
        prefs.documents = false
        func make() -> IndexService {
            IndexService(database: db, extractor: {_,_ in ExtractedContent()}, watchEvents: false,
                         stateURL: journal, resources: { IndexResourceState() }, scheduling: policy)
        }
        for cycle in 0..<3 {
            let service = make()
            var initial: Int?
            service.onProgress = { if initial == nil && $0.phase == "正在建立文件目录" { initial = $0.processed } }
            service.configure(prefs)
            XCTAssertTrue(scheduler.runNext())
            XCTAssertEqual(initial, cycle * 5)
            service.stop() // no stopAndWait checkpoint
            let state = IncrementalIndexState.read(journal)
            XCTAssertNotNil(state.roots[root.id]?.progress?[""])
            XCTAssertEqual(try paths().count, (cycle + 1) * 5)
        }
        var rolledBack = IncrementalIndexState.read(journal)
        rolledBack.roots[root.id]?.cursor = UInt64.max
        try rolledBack.write(journal)
        let reset = make()
        defer { reset.stopAndWait() }
        var afterReset: Int?
        reset.onProgress = { if afterReset == nil && $0.phase == "正在建立文件目录" { afterReset = $0.processed } }
        reset.configure(prefs)
        XCTAssertTrue(scheduler.runNext())
        XCTAssertEqual(afterReset, 0)
        XCTAssertEqual(reset.currentState.roots[root.id]?.runningFull?.reason,"文件事件编号重置")
        XCTAssertNil(reset.currentState.roots[root.id]?.fullRescan)
        for _ in 0..<50 where scheduler.runNext() {}
        XCTAssertEqual(try paths().count, 44)
        XCTAssertNil(reset.currentState.roots[root.id]?.progress?[""])
    }
}

extension ScanSchedulingTests {
    func testLargeLocalTraversalDoesNotBlockSmallInboxOrDuplicateWholeSubtree() throws {
        let root = try savedRoot()
        let scanner = FileScanner(database: db)
        for i in 0..<420 { try write("sub/item\(i).txt", "body") }
        try write("y-deleted.txt","old")
        _ = try scanner.scan(root: root)
        try FileManager.default.removeItem(at: source.appendingPathComponent("y-deleted.txt"))
        try write("z-arrival.txt","new")
        let journal = directory.appendingPathComponent("large-local.json")
        var state = IncrementalIndexState()
        state.roots[root.id] = .init(path:root.path, cursor:1, pending:["sub","y-deleted.txt","z-arrival.txt"])
        try state.write(journal)
        let scheduler = ManualIndexScheduler()
        var policy = scheduler.policy(clock: SliceClock(step: 0))
        policy.metadataItems = 64
        let service = IndexService(database: db, extractor: {_,_ in ExtractedContent()}, watchEvents: false,
                                   stateURL: journal, resources: { IndexResourceState() }, scheduling: policy)
        defer { service.stopAndWait() }
        var prefs = IndexingPreferences()
        prefs.autoAddExternal = false
        prefs.documents = false
        service.configure(prefs)
        for _ in 0..<5 { XCTAssertTrue(scheduler.runNext()) }
        XCTAssertEqual(service.currentState.roots[root.id]?.inFlight, ["sub"])
        XCTAssertTrue(try paths().contains("z-arrival.txt"))
        XCTAssertFalse(try paths().contains("y-deleted.txt"))
        for _ in 0..<20 where scheduler.runNext() {}
        let whole = try scanner.session(root:root,relativePath:"",options:ScanOptions())
        whole.preserveReconciledScope("sub")
        XCTAssertTrue(try whole.advance(cancelled:{false},progress:{_ in}).complete)
        XCTAssertEqual(whole.checkpoint.count, 4, "The separate traversal already owns all 421 children")
        XCTAssertEqual(try paths().count,425)
    }
}
