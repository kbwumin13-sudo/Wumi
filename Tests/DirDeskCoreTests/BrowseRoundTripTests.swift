import XCTest
@testable import DirDeskCore

final class BrowseRoundTripTests: XCTestCase {
    func testPathMatchPreservesLeafLinksAndResolvesParentAliases() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("real", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
        let file = dir.appendingPathComponent("文 件#%.txt")
        let link = dir.appendingPathComponent("link")
        try Data([1]).write(to: file)
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        var item = try XCTUnwrap(DirectoryLoader.item(at: file))
        item.name = "Display alias"
        let symlink = try XCTUnwrap(DirectoryLoader.item(at: link))
        let items = [symlink, item, item]
        var parents: [String: String] = [:]
        let target: Set<FileIdentity> = [.init(fallbackPath: alias.appendingPathComponent(file.lastPathComponent).path)]
        XCTAssertNil(FileSelectionMatcher.match(target, candidates: items, parents: &parents, resolveMissing: false))
        XCTAssertTrue(parents.isEmpty)
        XCTAssertEqual(FileSelectionMatcher.match(target, candidates: items, parents: &parents, resolveMissing: true), [item.id])
        XCTAssertEqual(FileSelectionMatcher.match(target, candidates: items, parents: &parents, resolveMissing: false), [item.id])
        let selectedLink: Set<FileIdentity> = [.init(fallbackPath: alias.appendingPathComponent("link").path)]
        XCTAssertEqual(FileSelectionMatcher.match(selectedLink, candidates: items, parents: &parents, resolveMissing: true), [symlink.id])
    }

    func testIdentitySurvivesRenameAndReplacementMatchesByPath() throws {
        func item(_ path: String, _ id: UInt8) -> FileItem {
            let key = FileIdentity(volumeIdentifier: Data([5]), resourceIdentifier: Data([id]), fallbackPath: path)
            return FileItem(id: key, url: URL(fileURLWithPath: path, isDirectory: false), name: path, isDirectory: false)
        }
        let prior = item("/tmp/first.txt", 1)
        let renamed = item("/tmp/moved.txt", 1)
        let replacement = item("/tmp/first.txt", 2)
        var parents = [String: String]()
        let matches = try XCTUnwrap(FileSelectionMatcher.match([prior.id], candidates: [
            renamed, replacement, item("/tmp/other/first.txt", 3), item("/tmp/hardlink", 1)
        ], parents: &parents, resolveMissing: true))
        XCTAssertEqual(matches, [renamed.id, replacement.id])
        XCTAssertEqual(matches.first { $0 == renamed.id }?.fallbackPath, renamed.url.path)
    }

    func testTiedSortValuesUseOriginalPathOrderForEveryKey() {
        let rows = ["b", "a", "d", "c"].map { directory -> FileItem in
            let path = "/tmp/\(directory)/report.txt"
            return FileItem(id: FileIdentity(fallbackPath: path), url: URL(fileURLWithPath: path, isDirectory: false),
                            name: "report.txt", isDirectory: false, size: 42)
        }
        for key in FileSortKey.allCases {
            for ascending in [true, false] {
                let result = FileSorter.sort(rows, options: FileSortOptions(key: key, ascending: ascending))
                let order = result.map { $0.url.deletingLastPathComponent().lastPathComponent }
                XCTAssertEqual(order, ascending ? ["a","b","c","d"] : ["d","c","b","a"], key.rawValue)
            }
        }
    }

    func testTagBatchObservesCancellationBeforeNextBatch() {
        var items = (0..<257).map { n -> FileItem in
            let path = "/tmp/unused-\(UUID().uuidString)-\(n)"
            return FileItem(id: FileIdentity(fallbackPath: path), url: URL(fileURLWithPath: path, isDirectory: false),
                            name: "item", isDirectory: false)
        }
        var probes = 0
        DirectoryLoader.fillTags(&items) { probes += 1; return probes == 2 }
        XCTAssertEqual(probes, 2)
    }
}
