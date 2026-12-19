import XCTest

@testable import DirDeskCore

final class SyrtisTests: XCTestCase {
  func testUpstreamTrendAndPace() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let points = [60.0, 58, 56, 54].enumerated().map {
      Allowance.Point(time: now.addingTimeInterval(Double($0.offset - 3) * 300), left: $0.element)
    }
    let window = try XCTUnwrap(
      Allowance(id: "5 小时", reset: now.addingTimeInterval(10800), points: points))
    let trend = try XCTUnwrap(window.recentTrend)
    XCTAssertTrue(trend.runsOutEarly)
    XCTAssertEqual(trend.projectedUsedPercent, 118, accuracy: 0.001)
    let pace = try XCTUnwrap(window.windowPace)
    XCTAssertEqual(pace.expectedUsedPercent, 40, accuracy: 0.001)
    XCTAssertFalse(pace.willLastToReset)
    XCTAssertNotNil(pace.etaSeconds)
  }
  func testSyrtisLibrary() throws {
    guard let path = ProcessInfo.processInfo.environment["WUMI_BILLING"] else {
      throw XCTSkip("Requires built billing library")
    }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let table =
      #"{"data":{"gemini/gemini-4-neon":{"input_cost_per_token":0.01,"output_cost_per_token":0.04,"cache_read_input_token_cost":0.001},"gpt-5.4":{"input_cost_per_token":0.001,"input_cost_per_token_above_272k_tokens":0.002,"output_cost_per_token":0.01}}}"#
    try Data(table.utf8).write(to: tmp)
    let engine = try XCTUnwrap(SyrtisBilling(library: URL(fileURLWithPath: path), table: tmp))
    XCTAssertEqual(
      try XCTUnwrap(engine.cost(model: "Gemini 4 Neon (High)", input: 100, cached: 80, output: 20)),
      1.08, accuracy: 0.00001)
    XCTAssertEqual(
      try XCTUnwrap(engine.cost(model: "gpt-5.4", input: 273000, cached: 0, output: 10)), 546.1,
      accuracy: 0.00001)
    XCTAssertNil(engine.cost(model: "unknown", input: 100, cached: 80, output: 20))
    XCTAssertNil(engine.cost(model: "gpt-5.4", input: 100, cached: 80, output: 20))
  }
}
