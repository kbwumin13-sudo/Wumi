import XCTest
@testable import MijiCore

final class ContentMaintenanceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MijiMaintenance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testContentIndexPolicyKeepsUserDocsImagesAndSkipsSystemCachesAndLogs() {
        XCTAssertTrue(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/Documents/report.pdf",
            name: "report.pdf", fileExtension: "pdf", kind: .document, size: 12 * 1024 * 1024))
        XCTAssertTrue(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/Pictures/receipt.png",
            name: "receipt.png", fileExtension: "png", kind: .image, size: 5 * 1024 * 1024))
        XCTAssertTrue(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/Library/Mobile Documents/com~apple~CloudDocs/notes.md",
            name: "notes.md", fileExtension: "md", kind: .document, size: 10_000))
        XCTAssertTrue(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/projects/app/Sources/main.swift",
            name: "main.swift", fileExtension: "swift", kind: .code, size: 20_000))

        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "usr/local/texlive/doc/manual.pdf",
            name: "manual.pdf", fileExtension: "pdf", kind: .document, size: 50_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "opt/homebrew/lib/pkg/index.js",
            name: "index.js", fileExtension: "js", kind: .code, size: 5_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/Library/Containers/com.app/Data/icon.png",
            name: "icon.png", fileExtension: "png", kind: .image, size: 4_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/.vscode/extensions/a/bundle.json",
            name: "bundle.json", fileExtension: "json", kind: .code, size: 4_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/projects/web/node_modules/pkg/index.js",
            name: "index.js", fileExtension: "js", kind: .code, size: 1_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/work/openviking/sessions/s1/tool-results/output.txt",
            name: "output.txt", fileExtension: "txt", kind: .document, size: 1_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/work/codex/sessions/2026/rollout.jsonl",
            name: "rollout.jsonl", fileExtension: "jsonl", kind: .code, size: 1_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/projects/app/app.min.js",
            name: "app.min.js", fileExtension: "js", kind: .code, size: 5_000))
        XCTAssertFalse(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/projects/app/big.csv",
            name: "big.csv", fileExtension: "csv", kind: .document, size: 2 * 1024 * 1024))

        XCTAssertTrue(ContentIndexPolicy.shouldExtractContent(
            rootPath: "/", relativePath: "Users/alice/work/codex/sessions/2026/rollout.jsonl",
            name: "rollout.jsonl", fileExtension: "jsonl", kind: .code, size: 2 * 1024 * 1024,
            smartFiltering: false))
    }

    func testLegacyPreferencesDecodeDefaultsSmartFilteringToTrue() throws {
        let legacyJSON = Data(#"{"images":true,"documents":true,"includeHidden":true,"excludeDevelopmentCaches":false}"#.utf8)
        let prefs = try JSONDecoder().decode(IndexingPreferences.self, from: legacyJSON)
        XCTAssertTrue(prefs.smartContentFiltering)
        XCTAssertTrue(prefs.includeHidden)
        XCTAssertFalse(prefs.excludeDevelopmentCaches)

        let legacyScanJSON = Data(#"{"includeHidden":true,"excludeDevelopmentCaches":false}"#.utf8)
        let scan = try JSONDecoder().decode(ScanOptions.self, from: legacyScanJSON)
        XCTAssertTrue(scan.smartContentFiltering)
    }

    func testNewDatabaseEnablesIncrementalAutoVacuumAndIdleMaintenanceReclaimsPages() throws {
        let dbURL = root.appendingPathComponent("auto.sqlite")
        let db = try SearchDatabase(url: dbURL)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let indexedRoot = try VolumeIdentity.root(for: folder)
        try db.saveRoot(indexedRoot)

        var records: [FileRecord] = []
        for i in 0..<25 {
            records.append(FileRecord(rootID: indexedRoot.id, relativePath: "f\(i).txt", name: "f\(i).txt",
                                      fileExtension: "txt", kind: .document, size: 1000, modified: 1, inode: Int64(i + 1),
                                      contentState: "pending"))
        }
        try db.upsertFiles(records, generation: 1)
        let pending = try db.pendingFiles(rootID: indexedRoot.id, limit: 100)
        for (i, file) in pending.enumerated() {
            let payload = String(repeating: "token\(i)_alpha_beta_gamma_\(i) ", count: 400)
            _ = try db.completeContent(file: file, content: ExtractedContent(text: payload))
        }
        try db.removeRoot(id: indexedRoot.id)

        let report = try db.performIdleMaintenance(minFreelistPages: 1, maxVacuumPages: 10_000, maxFTSSegments: 1, ftsMergePages: 32)
        XCTAssertEqual(report.autoVacuumMode, 2)
        XCTAssertGreaterThan(report.freelistBefore, 0)
        XCTAssertGreaterThan(report.reclaimedPages, 0)
        XCTAssertEqual(report.freelistAfter, 0)
    }

    func testCompactPreservesFilenamesAndEligibleContentWhileStrippingNoiseAndTinyOfflineRoots() throws {
        let srcURL = root.appendingPathComponent("src.sqlite")
        let dstURL = root.appendingPathComponent("dst.sqlite")
        let db = try SearchDatabase(url: srcURL)

        let mainRoot = IndexedRoot(id: "root-main", path: "/", volumeUUID: "boot", isExternal: false, isOnline: true, enabled: true)
        let externalDisk = IndexedRoot(id: "root-ext", path: "/Volumes/MacData", volumeUUID: "ext1", isExternal: true, isOnline: false, enabled: true)
        let dmgRoot = IndexedRoot(id: "root-dmg", path: "/Volumes/Installer 1.0", volumeUUID: "dmg1", isExternal: true, isOnline: false, enabled: true)
        try db.saveRoot(mainRoot)
        try db.saveRoot(externalDisk)
        try db.saveRoot(dmgRoot)

        var files: [FileRecord] = [
            FileRecord(rootID: mainRoot.id, relativePath: "Users/alice/Documents/paper.md", name: "paper.md",
                       fileExtension: "md", kind: .document, size: 200, modified: 1, inode: 1, contentState: "pending"),
            FileRecord(rootID: mainRoot.id, relativePath: "Users/alice/Pictures/receipt.png", name: "receipt.png",
                       fileExtension: "png", kind: .image, size: 400, modified: 1, inode: 2, contentState: "pending"),
            FileRecord(rootID: mainRoot.id, relativePath: "Users/alice/proj/node_modules/pkg/index.js", name: "index.js",
                       fileExtension: "js", kind: .code, size: 500, modified: 1, inode: 3, contentState: "pending"),
            FileRecord(rootID: mainRoot.id, relativePath: "Users/alice/codex/sessions/2026/rollout.jsonl", name: "rollout.jsonl",
                       fileExtension: "jsonl", kind: .code, size: 500, modified: 1, inode: 4, contentState: "pending"),
            FileRecord(rootID: dmgRoot.id, relativePath: "ReadMe.txt", name: "ReadMe.txt",
                       fileExtension: "txt", kind: .document, size: 50, modified: 1, inode: 5, contentState: "skipped"),
        ]
        for i in 0..<25 {
            files.append(FileRecord(rootID: externalDisk.id, relativePath: "archive/file\(i).md", name: "file\(i).md",
                                    fileExtension: "md", kind: .document, size: 100, modified: 1, inode: Int64(100 + i),
                                    contentState: "skipped"))
        }
        try db.upsertFiles(files, generation: 1)

        for f in try db.pendingFiles(rootID: mainRoot.id, limit: 20) {
            if f.name == "paper.md" {
                _ = try db.completeContent(file: f, content: ExtractedContent(text: "偏微分方程期末论文核心结论"))
            } else if f.name == "receipt.png" {
                _ = try db.completeContent(file: f, content: ExtractedContent(text: "成都高铁发票凭证", labels: ["票据", "文档"]))
            } else {
                _ = try db.completeContent(file: f, content: ExtractedContent(text: "NOISE_ONLY_TOKEN_\(f.name)"))
            }
        }
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE);")

        let preserved = try SearchDatabase.compact(from: srcURL, to: root.appendingPathComponent("preserved.sqlite"))
        XCTAssertEqual(preserved.rootsKept, 3)
        XCTAssertEqual(preserved.filesKept, Int64(files.count))
        XCTAssertEqual(preserved.contentFilesKept, 4)
        XCTAssertEqual(preserved.contentFilesStripped, 0)
        let result = try SearchDatabase.compact(from: srcURL, to: dstURL, options: .init(smartContentFiltering: true, pruneTinyOfflineExternalRoots: true))
        XCTAssertEqual(result.rootsKept, 2)
        XCTAssertEqual(result.rootsPruned, 1)
        XCTAssertEqual(result.contentFilesKept, 2)
        XCTAssertEqual(result.contentFilesStripped, 2)
        XCTAssertEqual(result.blobsKept, 2)

        let compacted = try SearchDatabase(url: dstURL, readOnly: true)
        let nameHits = try compacted.search("rollout.jsonl", options: SearchOptions(scope: .name))
        XCTAssertEqual(nameHits.count, 1)

        let docHits = try compacted.search("偏微分方程期末论文", options: SearchOptions(scope: .content))
        XCTAssertEqual(docHits.map(\.file.name), ["paper.md"])

        let imgHits = try compacted.search("成都高铁发票", options: SearchOptions(scope: .content))
        XCTAssertEqual(imgHits.map(\.file.name), ["receipt.png"])

        let noiseHits = try compacted.search("NOISE_ONLY_TOKEN", options: SearchOptions(scope: .content))
        XCTAssertTrue(noiseHits.isEmpty)
    }
}
