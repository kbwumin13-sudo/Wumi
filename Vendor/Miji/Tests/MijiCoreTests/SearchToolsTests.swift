import XCTest
@testable import MijiCore

final class SearchToolsTests: XCTestCase {
    private var base: URL!
    private var folder: URL!
    private var db: SearchDatabase!
    private var root: IndexedRoot!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        folder = base.appendingPathComponent("课程")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        db = try SearchDatabase(url:base.appendingPathComponent("index/data.sqlite"))
        root = try VolumeIdentity.root(for:folder)
        try db.saveRoot(root)
    }
    override func tearDownWithError() throws {
        db = nil
        if let base { try FileManager.default.removeItem(at:base) }
    }
    func testTemporaryLookupNoWritesAndScope() throws {
        let phrase = "异方差稳健标准误"
        for (file,size) in [("甲.csv",1048576),("乙.csv",1048577),("丙.log",80),("丁.md",150)] {
            let text = "列一\n" + phrase
            try (text + String(repeating:" ",count:size-text.utf8.count)).write(to:folder.appendingPathComponent(file),atomically:true,encoding:.utf8)
        }
        try "无关".write(to:folder.appendingPathComponent("无关.md"),atomically:true,encoding:.utf8)
        let outside = base.appendingPathComponent("外部.txt")
        try phrase.write(to:outside,atomically:true,encoding:.utf8)
        try FileManager.default.createSymbolicLink(at:folder.appendingPathComponent("链接.txt"),withDestinationURL:outside)
        _ = try FileScanner(database:db).scan(root:root)
        for file in try db.pendingFiles(rootID:root.id,limit:20) {
            _ = try db.completeContent(file:file,content:ContentExtractor.extract(url:folder.appendingPathComponent(file.name)))
        }
        XCTAssertEqual(try db.nameOnlyCount(),2)
        let opts = SearchOptions(scope:.content)
        XCTAssertEqual(try db.search(phrase,options:opts).count,2)
        let changes = db.dataChangeCount()
        let reader = try SearchDatabase(url:db.url,readOnly:true)
        let result = try ContentLookup.run(query:phrase,database:reader,options:opts,continueIndexed:true)
        XCTAssertEqual(Set(result.matches.map(\.file.name)),["甲.csv","乙.csv","丙.log","丁.md"])
        XCTAssertEqual(result.matches.filter { $0.temporaryLine == 2 && $0.id < 0 }.count,2)
        let csv = try ContentLookup.run(query:"\"\(phrase)\" ext:csv -path:甲",database:reader,options:opts)
        XCTAssertEqual(csv.matches.map(\.file.name),["乙.csv"])
        XCTAssertEqual(try ContentLookup.run(query:phrase+" -列一",database:reader,options:opts).matches.count,0)
        XCTAssertThrowsError(try ContentLookup.run(query:phrase,database:reader,options:opts,cancelled:{true}))
        XCTAssertEqual(db.dataChangeCount(),changes)
        XCTAssertEqual(try db.search(phrase,options:opts).count,2)
        XCTAssertEqual(try db.roots().count,1)
    }
    func testRangesBeforeTopKAndGroups() throws {
        var rows = (0..<555).map { n in
            FileRecord(rootID:root.id,relativePath:"资料旧/报告\(n).md",name:"报告\(n).md",fileExtension:"md",kind:.document,size:2,modified:30)
        }
        for n in 1...3 {
            rows.append(FileRecord(rootID:root.id,relativePath:"资料/报告\(n).md",name:"报告\(n).md",fileExtension:"md",kind:.document,size:Int64(n),modified:Double(n)))
        }
        try db.upsertFiles(rows,generation:1)
        for row in try db.pendingFiles(rootID:root.id,limit:600) where row.relativePath.hasPrefix("资料/") {
            _ = try db.completeContent(file:row,content:ExtractedContent(text:"回归系数"))
        }
        let engine = try NameSearchEngine(databaseURL:db.url)
        try engine.load()
        var opts = SearchOptions(rootID:root.id,scope:.name,limit:1)
        opts.constraints = SearchConstraints(directory:"资料")
        opts.constraints.minBytes = 2; opts.constraints.maxBytes = 3
        opts.constraints.since = 2; opts.constraints.before = 3
        let ids = try engine.search("报告",options:opts)
        XCTAssertEqual(try db.nameHits(ids:ids,query:"报告").map(\.file.relativePath),["资料/报告2.md"])
        opts.scope = .content
        XCTAssertEqual(try db.searchSupplementary("回归系数",options:opts).map(\.id),ids)
        opts.constraints = SearchConstraints(directory:"资料"); opts.limit = 600
        let group = try db.searchSupplementary("回归系数",options:opts)
        XCTAssertEqual(group.count,3)
        XCTAssertEqual(try db.folded(group).count,1)
        opts.scope = .name
        XCTAssertEqual(try engine.search("报告",options:opts).count,3)
    }
    func testAutomaticSearchBudgetAndExplicitScope() throws {
        for n in 0..<135 {
            try "短样本文本".write(to:folder.appendingPathComponent("\(n).log"),atomically:true,encoding:.utf8)
        }
        _ = try FileScanner(database:db).scan(root:root)
        let opts = SearchOptions(scope:.content)
        let result = try ContentLookup.run(query:"无匹配",database:db,options:opts)
        XCTAssertTrue(result.limited)
        XCTAssertLessThanOrEqual(result.checked,128)
        XCTAssertLessThanOrEqual(result.bytesRead,32*1024*1024)
        XCTAssertTrue(result.matches.isEmpty)
        var disabled = IndexingPreferences()
        disabled.documents = false
        XCTAssertEqual(try ContentLookup.run(query:"样本",database:db,options:opts,preferences:disabled).checked,0)
        root.isOnline = false
        try db.saveRoot(root)
        XCTAssertEqual(try ContentLookup.run(query:"样本",database:db,options:opts).checked,0)
    }

    func testStableBodyEncoding() throws {
        let value = ExtractedContent(text:"课堂调查", labels:["笔记"], pages:3,warning:"部分",
                                     pageRanges:[.init(page:2,utf8Offset:0,utf8Length:12)])
        let canonical = try ContentCodec.encode(value)
        XCTAssertEqual(try JSONDecoder().decode(ExtractedContent.self,from:canonical),value)
        for _ in 0..<50 { XCTAssertEqual(try ContentCodec.encode(value),canonical) }
    }

    func testScopedRulesAndRetryRetention() throws {
        for sub in ["项目","项目旧"] {
            let dir = folder.appendingPathComponent(sub)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            try "单独收录".write(to:dir.appendingPathComponent("记录.log"),atomically:true,encoding:.utf8)
        }
        var options = ScanOptions()
        options.contentFolders = [root.id:["项目"]]
        _ = try FileScanner(database:db).scan(root:root,options:options)
        let pending = try db.pendingFiles(rootID:root.id,limit:10)
        XCTAssertEqual(pending.map(\.relativePath),["项目/记录.log"])
        let row = try XCTUnwrap(pending.first)
        _ = try db.completeContent(file:row,content:ExtractedContent(text:"旧正文"))
        XCTAssertEqual(try db.retryExtraction(),0)
        XCTAssertEqual(try db.retryExtraction(row),1)
        XCTAssertEqual(try db.storedContent(fileID:row.id)?.text,"旧正文")
        try db.failContent(file:row,message:"失败")
        root.isOnline = false; try db.saveRoot(root)
        XCTAssertEqual(try db.retryExtraction(),0)
        XCTAssertEqual(try db.retryExtraction(row),0)
        XCTAssertEqual(try db.storedContent(fileID:row.id)?.text,"旧正文")
        root.isOnline = true; try db.saveRoot(root)
        XCTAssertEqual(try db.retryExtraction(),1)
        XCTAssertEqual(try db.nameOnlyCount(),1)
    }

    func testRecentTextBeatsNewerCatalogIDsWithoutWriting() throws {
        let target = folder.appendingPathComponent("课堂调查.csv")
        try ("指标,数值\n异方差稳健标准误,0.3\n"+String(repeating:"x,1\n",count:270000))
            .write(to:target,atomically:true,encoding:.utf8)
        let scanner = FileScanner(database:db)
        _ = try scanner.scan(root:root)
        for n in 0..<180 {
            try "无关的运行记录".write(to:folder.appendingPathComponent("记录\(n).log"),atomically:true,encoding:.utf8)
        }
        _ = try scanner.scan(root:root)
        let engine = try NameSearchEngine(databaseURL:db.url)
        try engine.load()
        let before = db.dataChangeCount()
        let value = try ContentLookup.run(query:"异方差稳健标准误",database:db,
            options:.init(scope:.content),nameEngine:engine)
        XCTAssertEqual(value.matches.map(\.file.name),["课堂调查.csv"])
        XCTAssertEqual(value.matches.first?.temporaryLine,2)
        XCTAssertLessThanOrEqual(value.checked,128)
        XCTAssertLessThanOrEqual(value.bytesRead,32*1024*1024)
        XCTAssertEqual(db.dataChangeCount(),before)
        XCTAssertEqual(try db.statistics().indexedContent,0)
        XCTAssertThrowsError(try engine.lookupCandidates(options:.init(),roots:[root.id],cancelled:{true}))
    }
}
