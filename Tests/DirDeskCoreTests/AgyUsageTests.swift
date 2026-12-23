import XCTest

@testable import DirDeskCore

final class AgyUsageTests: XCTestCase {
  func testBucketsAndHistoryBoundary() throws {
    let body =
      #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.85,"reset_time":"2026-12-19T00:00:00Z"},{"id":"3p-weekly","window":"weekly","remaining_fraction":1},{"id":"bad","remaining_fraction":3}]}]}}}"#
    let timestamp = ISO8601DateFormatter().date(from: "2026-12-18T21:00:00Z")!
    func sample(_ who: String, _ t: TimeInterval) throws -> AgyUsage {
      try .parse(Data(body.utf8), at: timestamp.addingTimeInterval(t), login: who)
    }
    let a = try sample("a", 0)
    let b = try sample("a", 300)
    let c = try sample("b", 600)
    XCTAssertEqual(a.buckets.count, 2)
    XCTAssertNil(a.buckets.last?.reset)
    let first = a.windows(previous: nil, series: [])
    XCTAssertEqual(first.count, 1)
    XCTAssertEqual(first.first?.latest.left, 85)
    let second = b.windows(previous: a, series: first)
    XCTAssertEqual(second.first?.points.count, 2)
    XCTAssertEqual(c.windows(previous: b, series: second).first?.points.count, 1)
    XCTAssertThrowsError(
      try AgyUsage.parse(
        Data(body.replacingOccurrences(of: "usage", with: "other").utf8), at: timestamp, login: "a")
    )
    XCTAssertThrowsError(
      try AgyUsage.parse(
        Data(body.replacingOccurrences(of: "SUCCESS", with: "ERROR").utf8), at: timestamp,
        login: "a"))
  }
  func testUnifiedAndLegacyLoginMarkersStaySeparate() async throws {
    let metadata = Data(#""mdat"<timedate>="same""#.utf8)
    let unified = try await AgyUsage.loginMarker { account in
      XCTAssertEqual(account, "antigravity-unified")
      return metadata
    }
    let legacy = try await AgyUsage.loginMarker { account in
      if account == "antigravity-unified" { throw AgyUsage.Failure.login }
      XCTAssertEqual(account, "antigravity")
      return metadata
    }
    XCTAssertNotEqual(unified, legacy)
  }

  func testMarkerFailureDoesNotSilentlyChangeAccounts() async throws {
    for failure in [AgyUsage.Failure.timeout, .login, .invalid] {
      do {
        _ = try await AgyUsage.loginMarker { account in
          if failure != .login { XCTAssertEqual(account, "antigravity-unified") }
          if failure == .invalid { return Data() }
          throw failure
        }
        XCTFail("Expected missing or unreadable metadata to fail")
      } catch let error as AgyUsage.Failure {
        XCTAssertEqual(error, failure)
      }
    }
  }

  func testRealUsageCommand() async throws {
    guard ProcessInfo.processInfo.environment["WUMI_VERIFY_AGY"] == "1" else {
      throw XCTSkip("Requires an existing signed-in agy installation")
    }
    let now = Date()
    let value = try await AgyUsage.fetch()
    XCTAssertGreaterThanOrEqual(value.observed, now)
    XCTAssertFalse(value.buckets.isEmpty)
    for b in value.buckets { print("AGY", value.observed, b.id, b.remaining, b.reset as Any) }
  }
}

extension AgyUsageTests {
  func testInvalidatesVerifiedExecutableOnReplacementAndRewrite() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let cache = VerifiedCLI()
    var checks = 0
    func check(_ url: URL) -> Bool {
      checks += 1
      return (try? Data(contentsOf: url)) == Data([1])
    }
    try Data([1]).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    XCTAssertTrue(cache.accepts(url, verify: check))
    XCTAssertTrue(cache.accepts(url, verify: check))
    XCTAssertEqual(checks, 1)
    try Data([2]).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    XCTAssertFalse(cache.accepts(url, verify: check))
    try Data([1]).write(to: url)
    XCTAssertTrue(cache.accepts(url, verify: check))
    try Data([2]).write(to: url)
    XCTAssertFalse(cache.accepts(url, verify: check))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    XCTAssertFalse(cache.accepts(url, verify: check))
  }
}
