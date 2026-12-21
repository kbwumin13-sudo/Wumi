import XCTest
import CoreServices
@testable import MijiCore

final class IndexWatchRegionTests: XCTestCase {
    private var base: URL!
    private var root: IndexedRoot!
    private var db: SearchDatabase!
    private var journal: URL!
    private let names = ["Applications", "Users"]
    private let loss = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("wumi-regions-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("root")
        for name in names + ["Users/ignored", "AppsPreviouslyPresent"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        root = try VolumeIdentity.root(for: folder)
        db = try SearchDatabase(url: base.appendingPathComponent("fixture.sqlite"))
        try db.saveRoot(root)
        journal = base.appendingPathComponent("events.json")
        var initial = IncrementalIndexState()
        initial.roots[root.id] = .init(path: root.path, cursor: 10, pending: [])
        try initial.write(journal)
    }

    override func tearDownWithError() throws {
        db = nil
        try FileManager.default.removeItem(at: base)
    }

    private func url(_ relative: String) -> URL {
        URL(fileURLWithPath: root.path).appendingPathComponent(relative)
    }

    private func make(live: Bool = false) -> IndexService {
        IndexService(database: db, ignoredPaths: [url("Users/ignored").path],
                     extractor: { _,_ in ExtractedContent() }, watchEvents: live,
                     stateURL: journal, resources: { IndexResourceState() }, partitionNames: names)
    }

    private func region(_ name: String) throws -> IndexWatchRegion {
        let plan = IndexWatchRegion.plan(for: root, ignoredPaths: [url("Users/ignored").path], names: names)
        return try XCTUnwrap(plan.first { $0.scope == name })
    }

    func testPartitionGapAndDelayedSiblingSurviveRestartWithoutLosingCursor() throws {
        let apps = try region("Applications"), users = try region("Users")
        let service = make()
        service.setPaused(true)
        let drop = FileChangeEvent(path: root.path, flags: loss, id: 200)
        service.receiveEvents([drop], from: apps)
        service.receiveEvents([FileChangeEvent(path: url("Users/late.txt").path, flags: FileChangeEvent.exactFileFlag, id: 90)], from: users)
        service.stopAndWait()
        let replay = make()
        defer { replay.stopAndWait() }
        let saved = try XCTUnwrap(replay.currentState.roots[root.id])
        XCTAssertNil(saved.fullRescan)
        XCTAssertEqual(saved.pending, ["Applications","Users/late.txt"])
        XCTAssertEqual(saved.watchCursors, ["":10,"Applications":200,"Users":90])
        XCTAssertEqual(saved.cursor,10)
        XCTAssertEqual(saved.startingCursors(keys:[""]), ["":10])
        XCTAssertEqual(saved.startingCursors(keys:apps.keys), saved.watchCursors)
        replay.receiveEvents([FileChangeEvent(path: url("Users/old").path,id: 89)], from: users)
        XCTAssertFalse(replay.currentState.roots[root.id]!.pending.contains("Users/old"))
    }

    func testRemainderGapIncludesDeletedFoldersAndNewTopLevelSiblings() throws {
        let remaining = try region("")
        XCTAssertEqual(Set(remaining.exclusions),Set(names.map {url($0).path}))
        XCTAssertEqual(try region("Users").exclusions, [url("Users/ignored").path])
        for entry in ["AppsPreviouslyPresent/old","Users/keep","Applications/keep","A","A-b/file","A/file","A0/child"] {
            try db.upsertFiles([FileRecord(rootID: root.id,relativePath:entry,name:"example",fileExtension:"",kind:.other,size:0,modified:1)],generation:1)
        }
        try FileManager.default.removeItem(at: url("AppsPreviouslyPresent"))
        try Data().write(to: url("Users-new"))
        let service = make()
        service.setPaused(true)
        defer {service.stopAndWait()}
        service.receiveEvents([FileChangeEvent(path: root.path,flags: loss,id: 20)], from: remaining)
        let state = try XCTUnwrap(service.currentState.roots[root.id])
        XCTAssertNil(state.fullRescan)
        XCTAssertEqual(Set(state.pending), ["A","A-b","A0","AppsPreviouslyPresent","Users-new"])
        XCTAssertEqual(state.watchCursors?[""], 20)
    }

    func testCollapsePackagesKeepsRecoveryFlagsMaximumIDAndSiblingPaths() throws {
        let apps = try region("Applications")
        var burst = (0..<3237).map { i in
            FileChangeEvent(path:url("Applications/Update.app/Resources/\(i)").path,
                            flags:FileChangeEvent.exactFileFlag,id:UInt64(3500-i))
        }
        burst.append(FileChangeEvent(path:url("Applications/Update.app-old/doc").path,flags:FileChangeEvent.exactFileFlag,id:3550))
        burst.append(FileChangeEvent(path:apps.path,flags:loss,id:3600))
        let result = apps.coalesced(burst)
        XCTAssertEqual(result.count,3)
        XCTAssertEqual(result[0].path,url("Applications/Update.app").path)
        XCTAssertEqual(result[0].id,3500)
        XCTAssertEqual(result[1].path,url("Applications/Update.app-old/doc").path)
        XCTAssertTrue(result[2].dropped)
    }

    func testUnknownCoverageKeepsFullRecoveryAndDoesNotCancelExistingWork() throws {
        let service = make()
        service.setPaused(true)
        defer {service.stopAndWait()}
        let single = IndexWatchRegion.plan(for:root,ignoredPaths:[],names:[])[0]
        service.receiveEvents([FileChangeEvent(path:root.path,flags:loss,id:91)],from:single)
        let first = try XCTUnwrap(service.currentState.roots[root.id]?.fullRescan)
        XCTAssertFalse(first.immediate)
        service.receiveEvents([FileChangeEvent(path:root.path,flags:loss,id:98)],from:try region("Users"))
        XCTAssertEqual(service.currentState.roots[root.id]?.fullRescan,first)
        XCTAssertTrue(service.currentState.roots[root.id]!.pending.contains("Users"))
    }

    func testRealStreamsMoveBetweenRegionsNewSiblingsAndReplayDuringDowntime() throws {
        try FileManager.default.removeItem(at:journal)
        var prefs = IndexingPreferences()
        prefs.autoAddExternal=false; prefs.images=false; prefs.documents=false
        func launch() -> IndexService {
            let service=make(live:true)
            service.configure(prefs)
            service.start()
            return service
        }
        func waitFor(_ label:String,_ condition:() throws -> Bool) throws {
            let end=Date().addingTimeInterval(15)
            while Date() < end {
                if try condition() {return}
                Thread.sleep(forTimeInterval:0.1)
            }
            XCTFail("Timeout: " + label)
        }
        func paths() throws -> Set<String> { Set(try db.catalogBatch().map { $0.file.relativePath }) }
        var service=launch()
        defer {service.stopAndWait()}
        try waitFor("initial scan and watches") {
            let entry = service.currentState.roots[self.root.id]
            return entry?.lastFullScan != nil && entry?.watchCursors?.count == 3
        }
        let initial = service.currentState.roots[root.id]?.lastFullScan
        try Data("one".utf8).write(to:url("Users/first.txt"))
        try Data().write(to:url("Users/ignored/not-indexed.txt"))
        try FileManager.default.createDirectory(at:url("Users-new"),withIntermediateDirectories:true)
        try Data().write(to:url("Users-new/sibling"))
        try waitFor("fresh file and new root sibling") {
            try paths().isSuperset(of:["Users/first.txt","Users-new/sibling"])
        }
        try FileManager.default.moveItem(at:url("Users/first.txt"),to:url("Applications/moved.txt"))
        try waitFor("cross-region rename") {
            let found=try paths()
            return !found.contains("Users/first.txt") && found.contains("Applications/moved.txt")
        }
        service.stopAndWait()
        try FileManager.default.removeItem(at:url("Applications/moved.txt"))
        try Data().write(to:url("Users/offline.txt"))
        service=launch()
        try waitFor("restart gap") {
            let found=try paths()
            return !found.contains("Applications/moved.txt") && found.contains("Users/offline.txt")
        }
        XCTAssertFalse(try paths().contains("Users/ignored/not-indexed.txt"))
        XCTAssertEqual(initial,service.currentState.roots[root.id]?.lastFullScan)
        XCTAssertNil(service.currentState.roots[root.id]?.fullRescan)
    }
}

extension IndexWatchRegionTests {
    func testDroppedRegionRepairsRenamesWithoutWaitingForBusySiblingOrRebuildingCatalog() throws {
        let apps = try region("Applications")
        try Data("old".utf8).write(to:url("Applications/old.txt"))
        try Data("keep".utf8).write(to:url("Users/keep.txt"))
        _ = try FileScanner(database:db).scan(root:root)
        let keep = try XCTUnwrap(db.catalogBatch().first { $0.file.name == "keep.txt" }?.file)
        _ = try db.completeContent(file:keep, content:ExtractedContent(text:"RETAINED_BODY"))
        for i in 0..<80 { try Data().write(to:url("Users/long-\(i).txt")) }
        var state = IncrementalIndexState.read(journal)
        state.roots[root.id]?.pending = ["Users"]
        try state.write(journal)
        var policy = IndexWorkScheduling()
        policy.metadataItems = 2
        policy.continuationDelay = 0.08
        let service = IndexService(database:db, extractor:{_,_ in ExtractedContent()}, watchEvents:false,
                                   stateURL:journal,resources:{IndexResourceState()},scheduling:policy)
        defer { service.stopAndWait() }
        var prefs = IndexingPreferences()
        prefs.autoAddExternal=false; prefs.documents=false; prefs.images=false
        service.configure(prefs)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, service.currentState.roots[root.id]?.inFlight.contains("Users") != true {
            Thread.sleep(forTimeInterval:0.01)
        }
        XCTAssertTrue(service.currentState.roots[root.id]!.inFlight.contains("Users"))
        try FileManager.default.moveItem(at:url("Applications/old.txt"),to:url("Applications/new.txt"))
        service.receiveEvents([FileChangeEvent(path:root.path,flags:loss,id:500)],from:apps)
        let end = Date().addingTimeInterval(2)
        var found = Set<String>()
        repeat {
            Thread.sleep(forTimeInterval:0.05)
            found = Set(try db.catalogBatch().map { $0.file.name })
        } while Date()<end && (found.contains("old.txt") || !found.contains("new.txt"))
        XCTAssertTrue(found.contains("new.txt"))
        XCTAssertFalse(found.contains("old.txt"))
        XCTAssertTrue(service.currentState.roots[root.id]!.inFlight.contains("Users"))
        XCTAssertNil(service.currentState.roots[root.id]?.fullRescan)
        XCTAssertNil(service.currentState.roots[root.id]?.runningFull)
        XCTAssertNotNil(try db.storedContent(fileID:keep.id))
    }
}

extension IndexWatchRegionTests {
    func testOverlappingRepairWaitsAndDoesNotLoseSecondGap() {
        var entry = IncrementalIndexState.Root(path: "/", cursor: 30, pending: ["Users","Applications"],
                                                inFlight: ["","Users/me"])
        entry.gapScopes = ["Users","Applications"]
        entry.claimIndependentRepair()
        XCTAssertEqual(entry.inFlight, ["","Users/me","Applications"])
        XCTAssertEqual(entry.pending, ["Users"])
        entry.pending.append("Applications")
        entry.gapScopes?.append("Applications")
        entry.claimIndependentRepair()
        XCTAssertEqual(entry.pending, ["Users","Applications"])
        entry.inFlight.removeAll { $0 == "Applications" }
        entry.claimIndependentRepair()
        XCTAssertEqual(entry.inFlight, ["","Users/me","Applications"])
        XCTAssertEqual(entry.pending, ["Users"])
    }

    func testPackageAcrossCallbacksKeepsOnePendingClaimAndUnrelatedFile() throws {
        let apps = try region("Applications")
        let service = make()
        service.setPaused(true)
        defer { service.stopAndWait() }
        for i in 1...100 {
            let item = FileChangeEvent(path:url("Applications/Updates.app/Contents/f\(i)").path,
                                       flags:FileChangeEvent.exactFileFlag,id:UInt64(50+i))
            service.receiveEvents(apps.coalesced([item]),from:apps)
        }
        let state = try XCTUnwrap(service.currentState.roots[root.id])
        XCTAssertEqual(state.pending,["Applications/Updates.app"])
        XCTAssertEqual(state.priority,["Applications/Updates.app"])
        XCTAssertEqual(state.watchCursors?["Applications"],150)
        let other = FileChangeEvent(path:url("Applications/other.txt").path,flags:FileChangeEvent.exactFileFlag,id:151)
        service.receiveEvents(apps.coalesced([other]),from:apps)
        XCTAssertEqual(service.currentState.roots[root.id]?.pending.count,2)
    }

    func testRootGapCannotSuppressCounterWrapOrUnknownRemainder() throws {
        let service = make()
        service.setPaused(true)
        defer {service.stopAndWait()}
        let apps = try region("Applications")
        service.receiveEvents([FileChangeEvent(path: apps.path, flags: loss | UInt32(kFSEventStreamEventFlagEventIdsWrapped),id:0)],from: apps)
        XCTAssertNotNil(service.currentState.roots[root.id]?.fullRescan)
        let rest = try region("")
        try FileManager.default.removeItem(at:URL(fileURLWithPath:root.path))
        XCTAssertThrowsError(try rest.repairScopes(database:db))
    }
}

extension IndexWatchRegionTests {
    func testSystemFirmlinksAreCoveredByRemainderWithoutASecondDataStream() throws {
        try FileManager.default.createDirectory(at:url("System/Library/AssetsV2"),withIntermediateDirectories:true)
        let plan = IndexWatchRegion.plan(for:root,ignoredPaths:[],names:IndexWatchRegion.systemChildren)
        XCTAssertFalse(plan.contains { $0.scope == "System" })
        let rest = try XCTUnwrap(plan.first { $0.scope.isEmpty })
        XCTAssertFalse(rest.exclusions.contains(url("System").path))
        XCTAssertTrue(try rest.repairScopes(database:db).contains("System"))
        XCTAssertEqual(Set(plan.map(\.scope)), ["", "Users", "Applications"])
    }
}
