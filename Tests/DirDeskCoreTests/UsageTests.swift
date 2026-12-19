import XCTest

@testable import DirDeskCore

final class UsageTests: XCTestCase {
  func testPace() {
    let now = Date()
    func window(_ left: [Double], _ reset: Double) -> Allowance {
      Allowance(
        id: "test", reset: now.addingTimeInterval(reset),
        points: left.enumerated().map {
          .init(time: now.addingTimeInterval(Double($0.offset - 3) * 300), left: $0.element)
        })!
    }
    XCTAssertEqual(window([90, 89, 88, 87], 1800).outlook(at: now), .fits(81))
    XCTAssertEqual(
      window([6, 5, 4, 3], 1800).outlook(at: now), .short(now.addingTimeInterval(900)))
    XCTAssertEqual(window([6, 5, 99, 98], 1800).outlook(at: now), .insufficient)
    XCTAssertEqual(window([5, 5, 5, 5], 1800).outlook(at: now), .insufficient)
    XCTAssertEqual(window([6, 5, 4, 3], 1800).outlook(at: now.addingTimeInterval(2000)), .expired)
  }
  func testExports() throws {
    func read(_ provider: UsageProvider, _ value: String) throws -> UsageReport {
      try .exported(provider, data: Data(value.utf8), modified: Date(timeIntervalSince1970: 100))
    }
    let claude = try read(
      .claude,
      #"{"rate_limits":{"five_hour":{"used_percentage":22,"resets_at":123456}},"context_window":{"total_input_tokens":48,"total_output_tokens":3}}"#
    )
    XCTAssertEqual(claude.windows.first?.latest.left, 78)
    XCTAssertEqual(claude.totals.total, 51)
    XCTAssertEqual(
      try read(
        .gemini, #"{"stats":{"models":{"model":{"tokens":{"total":100,"prompt":73,"cached":50}}}}}"#
      ).totals.total, 100)
    let ds = try read(
      .deepseek,
      #"{"balance_infos":[{"total_balance":"12.30","currency":"CNY"}],"usage":{"prompt_tokens":37,"completion_tokens":90,"prompt_cache_hit_tokens":30}}"#
    )
    XCTAssertEqual(ds.balance, "CNY 12.30")
    XCTAssertEqual(ds.totals.total, 127)
    XCTAssertThrowsError(try read(.gemini, "{}"))
  }
  func testLocalReports() throws {
    guard ProcessInfo.processInfo.environment["WUMI_LOCAL_USAGE"] == "1" else {
      throw XCTSkip("Requires local usage data")
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let dir = home.appendingPathComponent(".gemini/antigravity/plugin_data/agy-powertools")
    let history = try Data(contentsOf: dir.appendingPathComponent("usage-history-cache.json"))
    let samples = try Data(contentsOf: dir.appendingPathComponent("quota-samples.json"))
    let now = Date()
    let ag = UsageReport.gravity(samples: samples, history: history, now: now)
    let records = try XCTUnwrap(JSONSerialization.jsonObject(with: history) as? [[String: Any]])
    let dates = records.filter { $0["source"] as? String == "app" }
      .compactMap { ($0["timestampMs"] as? NSNumber)?.doubleValue }
      .map { Date(timeIntervalSince1970: $0 / 1000) }.filter { $0 <= now }
    let last = try XCTUnwrap(dates.max())
    let latestDay = UsageReport.gravity(samples: samples, history: history, now: last)
    XCTAssertGreaterThan(latestDay.totals.total, 0)
    XCTAssertEqual(ag.hasTotals, Calendar.current.isDate(last, inSameDayAs: now))
    if !ag.hasTotals { XCTAssertEqual(ag.totals.total, 0) }
    let files = UsageReport.codexFiles(now: Date())
    let codex = UsageReport.codex(files: files, now: Date())
    XCTAssertGreaterThan(codex.totals.total, 0)
    for r in [ag, codex] {
      XCTAssertFalse(r.windows.isEmpty)
      print(
        "USAGE", r.provider, r.totals,
        r.windows.map { ($0.id, $0.latest.left, $0.points.count, $0.outlook(at: Date())) })
    }
  }
}
extension UsageTests {
  func testOptionalSeries() throws {
    let json =
      #"{"quota_windows":[{"label":"5h","resets_at":3000,"samples":[{"at":100,"remaining_percent":33},{"at":400,"remaining_percent":30},{"at":700,"remaining_percent":28},{"at":1000,"remaining_percent":26}]}]}"#
    for provider in [UsageProvider.claude, .gemini, .deepseek] {
      let time = Date(timeIntervalSince1970: 1000)
      let report = try UsageReport.exported(provider, data: Data(json.utf8), modified: time)
      let window = try XCTUnwrap(report.windows.first)
      guard case .fits = window.outlook(at: time) else {
        return XCTFail("Expected budget through reset")
      }
    }
  }
}

extension UsageTests {
  func testCrossDayOnlyCountsNewTokens() throws {
    let today = Calendar.current.startOfDay(for: Date())
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let f = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: f) }
    func event(_ sec: Double, _ n: Int) -> String {
      let row: [String: Any] = [
        "timestamp": iso.string(from: today.addingTimeInterval(sec)), "type": "event_msg",
        "payload": [
          "type": "token_count",
          "info": [
            "total_token_usage": [
              "input_tokens": n * 10, "cached_input_tokens": n * 4, "output_tokens": n,
            ]
          ],
          "rate_limits": [
            "limit_id": "codex",
            "primary": [
              "window_minutes": 10080, "used_percent": 20.0,
              "resets_at": today.timeIntervalSince1970 + 86000,
            ],
          ],
        ],
      ]
      return String(
        decoding: try! JSONSerialization.data(withJSONObject: row, options: .sortedKeys),
        as: UTF8.self) + "\n"
    }
    let data = event(-30, 100) + event(30, 110) + event(60, 110)
    try Data(data.utf8).write(to: f)
    let r = UsageReport.codex(files: [f], now: today.addingTimeInterval(70))
    XCTAssertEqual(r.totals.total, 110)
    XCTAssertEqual(r.totals.cached, 40)
    XCTAssertEqual(r.windows.first?.latest.left, 80)
    try Data((event(10, 5000) + event(50, 5010)).utf8).write(to: f)
    let tail = UsageReport.codex(files: [f], now: today.addingTimeInterval(70))
    XCTAssertEqual(tail.totals.total, 110)
    XCTAssertTrue(tail.partial)
    XCTAssertEqual(tail.windows.first?.latest.left, 80)
    // Midnight is outside the retained tail. The first visible event must not
    // be charged as today's entire cumulative total or silently skipped.
    let file = try FileHandle(forWritingTo: f)
    defer { try? file.close() }
    try file.truncate(atOffset: 0)
    try file.seek(toOffset: 2 << 20)
    try file.write(contentsOf: Data(("\n" + event(-1, 5000) + event(10, 5005)).utf8))
    try file.seek(toOffset: 26 << 20)
    try file.write(contentsOf: Data(("\n" + event(30, 5010) + event(60, 5020)).utf8))
    let long = UsageReport.codex(files: [f], now: today.addingTimeInterval(70))
    XCTAssertEqual(long.totals.total, 220)
    XCTAssertTrue(long.partial)
  }

  func testContinuingSessionWithoutTodayDirectory() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let now = Date()
    let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: now))
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.dateFormat = "yyyy/MM/dd"
    let dir = home.appendingPathComponent("sessions/" + fmt.string(from: yesterday))
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("rollout-test.jsonl")
    try Data([10]).write(to: file)
    try fm.createSymbolicLink(
      at: dir.appendingPathComponent("rollout-link.jsonl"), withDestinationURL: file)
    XCTAssertEqual(
      UsageReport.codexFiles(now: now, home: home).map { $0.resolvingSymlinksInPath().path },
      [file.resolvingSymlinksInPath().path])
  }
}
