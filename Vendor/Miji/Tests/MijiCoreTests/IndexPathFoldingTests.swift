import XCTest
@testable import MijiCore

final class IndexPathFoldingTests: XCTestCase {
    func testPreservesUnicodeAndWholeComponents() {
        let paths = ["a/b", "a/b/x", "a/bc", "a/bc", "a/../d", "/abc", "café", "cafe\u{301}/d", "目录/文件"]
        XCTAssertEqual(IndexRelativePath.coalescing(paths), ["a/b", "a/bc", "café", "目录/文件"].sorted())
        XCTAssertEqual(IndexRelativePath.coalescing(paths + [""]), [""])
        XCTAssertFalse(IndexRelativePath.validated("/\u{301}absolute"))
    }

    func testDepthAndReductionOrder() {
        let combining = ["a/\u{301}b/x", "a/\u{301}b/y"]
        XCTAssertEqual(IndexRelativePath.compacting(combining, limit: 1, minimumDepth: 2), combining)
        let paths = ["a/b/c/x", "a/b/c/y", "a/b/d/x", "a/b/d/y", "e/f/x", "e/f/y"]
        XCTAssertEqual(IndexRelativePath.compacting(paths, limit: 5, minimumDepth: 2),
                       ["a/b/c", "a/b/d/x", "a/b/d/y", "e/f/x", "e/f/y"])
        XCTAssertEqual(IndexRelativePath.compacting(paths, limit: 2, minimumDepth: 2), ["a/b", "e/f"])
    }
}
