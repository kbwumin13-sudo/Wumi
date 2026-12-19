import CryptoKit
import XCTest
@testable import DirDeskCore

final class R2BackendTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  override func setUpWithError() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }
  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: root)
  }

  func testChunkBoundariesAndIncompleteRecords() throws {
    let file = root.appendingPathComponent("events")
    let a = Data("token_count".utf8), b = Data("turn_context".utf8)
    let text = ["", "token_count", "turn_context\r", "📄token_count",
                String(repeating: "a", count: 245) + "token_count",
                String(repeating: "a", count: 246) + "token_count",
                String(repeating: "x", count: 4096) + "turn_context",
                "turn_context" + String(repeating: "y", count: 4000),
                "token_count", "turn_context unfinished"].joined(separator: "\n")
    let data = Data(text.utf8)
    try data.write(to: file)
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    for offset in [0, 5, 29] {
      for limit in [240, 512, data.count] {
        let slice = data.dropFirst(offset).prefix(limit)
        let expected = slice.split(separator: 10, omittingEmptySubsequences: false).dropLast().filter {
          $0.prefix(256).range(of: a) != nil || $0.prefix(256).range(of: b) != nil
        }
        XCTAssertEqual(slice.meterLines(a, prefix: 256, alternate: b), Array(expected))
        for block in [1, 7, 255, 256, 257, 1024, 8192] {
          try handle.seek(toOffset: UInt64(offset))
          let batch = try handle.readMeterLines(upToCount: limit, marker: a, alternate: b, blockSize: block)
          XCTAssertEqual(batch.lines, Array(expected))
          XCTAssertEqual(batch.bytes, slice.count)
        }
      }
    }
  }

  func testTimestampMatchesFoundation() {
    let original = ISO8601DateFormatter()
    original.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let parser = MeterTimestampParser()
    let extra = ["2024-02-29T23:59:59.123456Z", "2026-12-19T11:11:11.456+08:00",
                 "2026-12-19T11:11:11Z", "bad date", "2026-02-29T23:59:59.123Z",
                 "2026-01-01T25:01:00.000Z", "2026-01-01T00:00:60.000Z"]
    for stamp in (0..<1000).map({ String(format: "2026-12-19T23:59:59.%03dZ", $0) }) + extra {
      XCTAssertEqual(parser.date(from: stamp), original.date(from: stamp), stamp)
    }
  }

  func testStreamingDigestAndManualVerification() throws {
    let file = root.appendingPathComponent("delivery")
    let binding = AgentBinding(source: .codex, session: UUID(), project: nil, root: root, metadata: root)
    for size in [1, 262143, 262144, 262145, 786455] {
      let data = Data(repeating: 0x2a, count: size)
      try data.write(to: file)
      let delivery = try Delivery.manual(binding, path: "delivery")
      let external = try Delivery.external(binding, url: file)
      XCTAssertEqual(delivery.digest, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
      for item in [delivery, external] {
        try item.verify(root: root)
        XCTAssertEqual(try item.verifiedData(root: root), data)
      }
      try Data(repeating: 0x2b, count: size).write(to: file)
      XCTAssertThrowsError(try delivery.verify(root: root))
      XCTAssertThrowsError(try external.verify(root: root))
    }
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    for invalid: UInt64 in [0, (64 << 20) + 1] {
      try handle.truncate(atOffset: invalid)
      XCTAssertThrowsError(try Delivery.manual(binding, path: "delivery"))
    }
  }

  func testHistoryUsesLastValidTotalAndCacheInvalidates() throws {
    let now = Date()
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy/MM/dd"
    let dir = root.appendingPathComponent("sessions/" + formatter.string(from: now))
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("rollout-example.jsonl")
    func counter(_ n: Int) -> String {
      "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(n),\"output_tokens\":1}}}}\n"
    }
    let context = "{\"type\":\"turn_context\",\"payload\":{\"model\":\"test\"}}\n"
    for count in [12, 345] {
      let text = context + counter(1) + counter(count) + context + "\"token_count\"\n" + counter(7).dropLast()
      try Data(text.utf8).write(to: url)
      for _ in 0..<2 {
        XCTAssertEqual(UsageReport.dailyHistory(now: now, codexHome: root).last?.tokens, count + 1)
      }
    }
  }
}
