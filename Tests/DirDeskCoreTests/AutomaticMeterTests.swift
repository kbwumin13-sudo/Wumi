import XCTest

@testable import DirDeskCore

final class AutomaticMeterTests: XCTestCase {
  func testAutomaticDiscoveryAndAccounting() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let time = Date()
    let stamp = ISO8601DateFormatter().string(from: time)
    func save(_ path: String, _ data: Data) throws {
      let url = root.appendingPathComponent(path)
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
    }
    let g =
      #"{"id":"g","type":"gemini","timestamp":"STAMP","tokens":{"input":49,"output":10,"thoughts":4,"total":63,"cached":21}}"#
      .replacingOccurrences(of: "STAMP", with: stamp)
    try save(".gemini/tmp/test/chats/session-test.jsonl", Data((g + "\n" + g + "\n").utf8))
    let claude =
      #"{"type":"assistant","requestId":"one","timestamp":"STAMP","message":{"id":"msg","usage":{"input_tokens":120,"cache_read_input_tokens":101,"cache_creation_input_tokens":2,"output_tokens":21}}}"#
      .replacingOccurrences(of: "STAMP", with: stamp)
    try save(".claude/projects/test/chat.jsonl", Data((claude + "\n" + claude + "\n").utf8))
    let a = LocalAgentMeters.scan(.gemini, home: root, now: time)
    let b = LocalAgentMeters.scan(.claude, home: root, now: time)
    XCTAssertEqual(a.totals.total, 63)
    XCTAssertEqual(a.totals.cached, 21)
    XCTAssertEqual(b.totals.total, 244)
    XCTAssertEqual(b.totals.cached, 101)
    let bytes = try XCTUnwrap(
      Data(
        base64Encoded:
          "KLUv/QRYDQMAQsYUGYA5bTwoii9Uj+/fNeUgGQECT4hizFGJfgKAlJIZlmAS8oAg4jrsZ3EZx+C8moil8GNUMbrjEpxNfl12VsW50RmPictpwN1MBK74VXbR5zSLGwUDAEuRj00bWC61B+hz40k="
      ))
    try save(".dsh/sessions/p/session-1/session.v4.jsonl.zstd", bytes)
    let d = LocalAgentMeters.scan(.deepseek, home: root, now: time)
    XCTAssertFalse(d.hasTotals)
    let path =
      ProcessInfo.processInfo.environment["WUMI_TEST_ZSTD"]
      ?? "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib"
    if fm.fileExists(atPath: path) {
      let c = LocalAgentMeters.scan(
        .deepseek, home: root, now: time, library: URL(fileURLWithPath: path))
      XCTAssertEqual(c.totals.total, 909)
      XCTAssertEqual(c.totals.cached, 101)
    }
  }
  func testAccountParsingNoNetwork() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let a = try UsageReport.account(
      .gemini,
      data: Data(
        #"{"buckets":[{"modelId":"gemini-flash","remainingFraction":0.69,"resetTime":"2030-01-01T00:00:00Z"}]}"#
          .utf8), now: now)
    XCTAssertEqual(a.windows.first?.latest.left, 69)
    let b = try UsageReport.account(
      .claude,
      data: Data(#"{"five_hour":{"utilization":34,"resets_at":"2030-01-01T00:00:00.000Z"}}"#.utf8),
      now: now)
    XCTAssertEqual(b.windows.first?.latest.left, 66)
    let c = try UsageReport.account(
      .deepseek, data: Data(#"{"balance_infos":[{"currency":"CNY","total_balance":"4.20"}]}"#.utf8),
      now: now)
    XCTAssertEqual(c.balance, "CNY 4.20")
    XCTAssertTrue(c.windows.isEmpty)
    for p in LocalAgentMeters.additional {
      XCTAssertThrowsError(try UsageReport.account(p, data: Data("{}".utf8), now: now))
    }
  }
}
extension AutomaticMeterTests {
  func testConfirmationRejectsUserInterruption() {
    let before: [UInt32] = [1, 2, 3, 4]
    for mask in 0..<128 {
      var after = before
      for index in 0..<4 where mask & (1 << index) != 0 { after[index] += 1 }
      XCTAssertEqual(
        PanelJumpPolicy.canConfirm(
          before: before, after: after, expired: mask & 16 != 0,
          modified: mask & 32 != 0, stillFront: mask & 64 == 0), mask == 0)
    }
  }
  func testPanelSafetyBoundaries() {
    XCTAssertTrue(PanelJumpPolicy.native(role: "AXWindow", identifier: "open-panel"))
    XCTAssertTrue(PanelJumpPolicy.native(role: "AXSheet", identifier: "save-panel"))
    XCTAssertFalse(PanelJumpPolicy.native(role: "AXGroup", identifier: "open-panel"))
    XCTAssertFalse(PanelJumpPolicy.native(role: "AXSheet", identifier: "custom"))
    for mask in 0..<8 {
      let permitted = PanelJumpPolicy.accepts(
        role: "AXTextField", subrole: nil, identifier: "PathTextField", sheetID: "GoToWindow",
        newSheet: mask & 1 != 0,
        changedField: mask & 2 != 0, stillFront: mask & 4 != 0)
      XCTAssertEqual(permitted, mask == 7)
    }
    for sheet in [nil, "save-panel", "open-panel", "GoToWindow2"] {
      XCTAssertFalse(
        PanelJumpPolicy.accepts(
          role: "AXTextField", subrole: nil,
          identifier: "PathTextField", sheetID: sheet, newSheet: true, changedField: true,
          stillFront: true))
    }
    for name in [
      "", "Unknown", "saveAsNameTextField", "Search", "SaveAsName", "fileName", "password",
    ] {
      XCTAssertFalse(
        PanelJumpPolicy.accepts(
          role: "AXTextField", subrole: nil, identifier: name, sheetID: "GoToWindow",
          newSheet: true, changedField: true,
          stillFront: true))
    }
  }
}
