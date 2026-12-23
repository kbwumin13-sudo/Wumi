import Darwin
import Foundation
import Security

public struct QuotaBarItem: Identifiable, Sendable {
  public enum GroupKind: String, Sendable {
    case gemini
    case claudeGPT
    case standard
  }

  public let id: String
  public let groupTitle: String?
  public let label: String
  public let remaining: Double
  public let reset: Date?
  public let allowance: Allowance?
  public let groupKind: GroupKind

  public init(
    id: String,
    groupTitle: String?,
    label: String,
    remaining: Double,
    reset: Date?,
    allowance: Allowance?,
    groupKind: GroupKind
  ) {
    self.id = id
    self.groupTitle = groupTitle
    self.label = label
    self.remaining = remaining
    self.reset = reset
    self.allowance = allowance
    self.groupKind = groupKind
  }
}

/// Syrtis 2.13.2 agent_antigravity.rs, Tier 0. No private RPC, login extraction or fallback prompt.
public struct AgyUsage: Sendable {
  public struct Bucket: Sendable, Identifiable {
    public let id: String
    public let group: String
    public let label: String
    public let remaining: Double
    public let reset: Date?
  }
  public let buckets: [Bucket]
  public let observed: Date
  private let login: String

  public static func parse(_ data: Data, at: Date, login: String) throws -> Self {
    struct Response: Decodable {
      struct Command: Decodable {
        struct Body: Decodable {
          struct Group: Decodable {
            struct Limit: Decodable {
              let id, window, name, reset_time: String?
              let remaining_fraction: Double?
            }
            let name: String?
            let buckets: [Limit]?
          }
          let groups: [Group]?
        }
        let name: String?
        let data: Body?
      }
      let status: String?
      let command: Command?
    }
    guard data.count <= 262144 else { throw Failure.invalid }
    let value = try JSONDecoder().decode(Response.self, from: data)
    guard value.status == "SUCCESS", value.command?.name == "usage",
      let groups = value.command?.data?.groups
    else { throw Failure.invalid }
    let iso = ISO8601DateFormatter()
    let fraction = ISO8601DateFormatter()
    fraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var seen = Set<String>()
    var parsed = [Bucket]()
    for group in groups {
      for b in group.buckets ?? [] {
        guard let id = b.id, !id.isEmpty, let left = b.remaining_fraction, (0...1).contains(left),
          seen.insert(id).inserted
        else { continue }
        let end = b.reset_time.flatMap { iso.date(from: $0) ?? fraction.date(from: $0) }
        if b.reset_time != nil && (end ?? .distantPast) <= at { continue }
        let label = b.window == "weekly" ? "每周" : b.window == "5h" ? "5 小时" : b.name ?? id
        parsed.append(
          Bucket(
            id: id, group: group.name ?? "Antigravity", label: label, remaining: left * 100,
            reset: end))
      }
    }
    guard !parsed.isEmpty else { throw Failure.invalid }
    return Self(
      buckets: parsed.sorted { ($0.reset ?? .distantFuture) < ($1.reset ?? .distantFuture) },
      observed: at, login: login)
  }

  public func windows(previous: Self?, series: [Allowance]) -> [Allowance] {
    buckets.compactMap { b in
      guard let reset = b.reset else { return nil }
      let label = b.id.hasPrefix("gemini-") ? b.label : b.group + " · " + b.label
      let same =
        previous?.login == login
        && previous?.buckets.contains(where: { $0.id == b.id && $0.reset == reset }) == true
      var points =
        same
        ? Array(
          (series.first(where: { $0.id == label && $0.reset == reset })?.points ?? []).suffix(287))
        : []
      points.append(.init(time: observed, left: b.remaining))
      return Allowance(id: label, reset: reset, points: points)
    }
  }

  /// Display-ready quota bars covering ALL Antigravity model pools (Gemini + Claude & GPT),
  /// including untouched 100% pools whose `reset_time` is nil.
  public func displayBars(previous: Self?, series: [Allowance]) -> [QuotaBarItem] {
    let live = windows(previous: previous, series: series)
    let ordered = buckets.sorted { lhs, rhs in
      let lg = lhs.id.hasPrefix("gemini-") ? 0 : 1
      let rg = rhs.id.hasPrefix("gemini-") ? 0 : 1
      if lg != rg { return lg < rg }
      let lw = lhs.label == "5 小时" ? 0 : (lhs.label == "每周" ? 1 : 2)
      let rw = rhs.label == "5 小时" ? 0 : (rhs.label == "每周" ? 1 : 2)
      if lw != rw { return lw < rw }
      return lhs.id < rhs.id
    }
    return ordered.map { b in
      let isGemini = b.id.hasPrefix("gemini-") || b.group.localizedCaseInsensitiveContains("gemini")
      let groupTitle = isGemini ? "Gemini" : Self.shortGroupTitle(b.group)
      let kind: QuotaBarItem.GroupKind = isGemini ? .gemini : .claudeGPT
      let allowanceLabel = b.id.hasPrefix("gemini-") ? b.label : b.group + " · " + b.label
      let matchedAllowance = b.reset.flatMap { reset in
        live.first(where: { $0.id == allowanceLabel && $0.reset == reset })
      }
      return QuotaBarItem(
        id: b.id,
        groupTitle: groupTitle,
        label: b.label,
        remaining: b.remaining,
        reset: b.reset,
        allowance: matchedAllowance,
        groupKind: kind
      )
    }
  }

  /// Instant local snapshot reader for `~/.gemini/antigravity/plugin_data/agy-powertools/quota-snapshots.json`
  /// merged with `quota-samples.json` curves so Gemini + Claude/GPT pools show immediately before live `agy` completes.
  public static func snapshotBars(
    snapshots: Data?,
    curves: [Allowance],
    now: Date = Date()
  ) -> [QuotaBarItem] {
    guard let snapshots, snapshots.count <= 262144,
      let root = try? JSONSerialization.jsonObject(with: snapshots) as? [String: Any]
    else { return [] }
    let accounts = root.values.compactMap { $0 as? [String: Any] }
    guard
      let latest = accounts.max(by: {
        (($0["observedAt"] as? NSNumber)?.doubleValue ?? 0)
          < (($1["observedAt"] as? NSNumber)?.doubleValue ?? 0)
      }),
      let rawBuckets = latest["buckets"] as? [[String: Any]]
    else { return [] }

    let observedMs = (latest["observedAt"] as? NSNumber)?.doubleValue
    let observed = observedMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? now
    var items: [QuotaBarItem] = []
    var seen = Set<String>()
    for b in rawBuckets {
      guard let bucketId = b["bucketId"] as? String, !bucketId.isEmpty,
        seen.insert(bucketId).inserted
      else { continue }
      let fraction = (b["remainingFraction"] as? NSNumber)?.doubleValue
      let percent = (b["remainingPercent"] as? NSNumber)?.doubleValue
      guard let left = fraction.map({ $0 * 100 }) ?? percent, (0...100).contains(left) else {
        continue
      }
      let windowRaw = b["window"] as? String ?? ""
      let label = windowRaw == "5h" ? "5 小时" : (windowRaw == "weekly" ? "每周" : windowRaw)
      let groupName = b["groupName"] as? String ?? "Antigravity"
      let isGemini =
        bucketId.hasPrefix("gemini-") || groupName.localizedCaseInsensitiveContains("gemini")
      let groupTitle = isGemini ? "Gemini" : shortGroupTitle(groupName)
      let resetMs = (b["resetTimeMs"] as? NSNumber)?.doubleValue
      let reset = resetMs.map { Date(timeIntervalSince1970: $0 / 1000) }
      if let reset, reset <= now { continue }
      let allowance: Allowance?
      if let reset {
        if let existing = curves.first(where: { $0.id == label && abs($0.reset.timeIntervalSince(reset)) < 120 }) {
          var pts = existing.points
          if observed > existing.latest.time {
            pts.append(.init(time: observed, left: left))
          }
          allowance = Allowance(id: groupTitle + " · " + label, reset: reset, points: pts)
        } else {
          allowance = Allowance(
            id: groupTitle + " · " + label, reset: reset,
            points: [.init(time: observed, left: left)])
        }
      } else {
        allowance = nil
      }
      items.append(
        QuotaBarItem(
          id: bucketId,
          groupTitle: groupTitle,
          label: label,
          remaining: left,
          reset: reset,
          allowance: allowance,
          groupKind: isGemini ? .gemini : .claudeGPT
        ))
    }
    return items.sorted { lhs, rhs in
      let lg = lhs.groupKind == .gemini ? 0 : 1
      let rg = rhs.groupKind == .gemini ? 0 : 1
      if lg != rg { return lg < rg }
      let lw = lhs.label == "5 小时" ? 0 : (lhs.label == "每周" ? 1 : 2)
      let rw = rhs.label == "5 小时" ? 0 : (rhs.label == "每周" ? 1 : 2)
      if lw != rw { return lw < rw }
      return lhs.id < rhs.id
    }
  }

  private static func shortGroupTitle(_ raw: String) -> String {
    let lower = raw.lowercased()
    if lower.contains("claude") && lower.contains("gpt") { return "Claude / GPT" }
    if lower.contains("claude") { return "Claude" }
    if lower.contains("gpt") { return "GPT" }
    if lower.contains("gemini") { return "Gemini" }
    return raw.replacingOccurrences(of: " Models", with: "")
      .replacingOccurrences(of: " models", with: "")
  }

  public enum Failure: Error { case unavailable, invalid, login, timeout, offline, changed }
  public static func fetch() async throws -> Self {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let paths = [
      "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
      "/Applications/Antigravity.app/Contents/Resources/app/bin/agy", home.path + "/.local/bin/agy",
      home.path + "/.antigravity/bin/agy",
      home.path + "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
    ]
    guard
      let url = paths.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() }).first(
        where: signedCLI)
    else { throw Failure.unavailable }
    try Task.checkCancellation()
    let before = try await marker()
    guard signedCLI(url) else { throw Failure.unavailable }
    let bytes = try await run(
      url, ["usage", "--json"], limit: 35)
    let after = try await marker()
    guard before == after else { throw Failure.changed }
    return try parse(bytes, at: Date(), login: after)
  }

  private static let verification = VerifiedCLI()
  private static func signedCLI(_ url: URL) -> Bool {
    verification.accepts(url, verify: validateSignature)
  }
  private static func validateSignature(_ url: URL) -> Bool {
    guard FileManager.default.isExecutableFile(atPath: url.path) else { return false }
    let flags = SecCSFlags(rawValue: 0)
    var binary: SecStaticCode?
    var requirement: SecRequirement?
    let constraint =
      "anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\" and identifier \"cli\""
    guard SecStaticCodeCreateWithPath(url as CFURL, flags, &binary) == errSecSuccess, let binary,
      SecRequirementCreateWithString(constraint as CFString, flags, &requirement) == errSecSuccess,
      let requirement
    else { return false }
    return SecStaticCodeCheckValidity(binary, flags, requirement) == errSecSuccess
  }
  private static func marker() async throws -> String {
    try await loginMarker { account in
      try await run(
        URL(fileURLWithPath: "/usr/bin/security"),
        ["find-generic-password", "-s", "gemini", "-a", account], limit: 3)
    }
  }

  static func loginMarker(read: (String) async throws -> Data) async throws -> String {
    // agy 1.6.2 uses a unified entry. Only fall back on an absent item.
    for account in ["antigravity-unified", "antigravity"] {
      let raw: Data
      do {
        raw = try await read(account)
      } catch Failure.login {
        continue
      }
      guard let line = String(decoding: raw, as: UTF8.self).split(separator: "\n").first(where: {
        $0.contains("\"mdat\"<timedate>")
      }) else { throw Failure.invalid }
      return account + ":" + line
    }
    throw Failure.login
  }
  private static func run(_ url: URL, _ args: [String], limit: TimeInterval) async throws -> Data {
    try Task.checkCancellation()
    let process = Process()
    let pipe = Pipe()
    process.executableURL = url
    process.arguments = args
    process.currentDirectoryURL = FileManager.default.temporaryDirectory
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardOutput = pipe
    // Nonblocking reads keep the deadline effective even if a helper inherits stdout.
    let fd = pipe.fileHandleForReading.fileDescriptor
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw Failure.unavailable }
    defer { try? pipe.fileHandleForReading.close() }
    try process.run()
    let end = ProcessInfo.processInfo.systemUptime + limit
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    do {
      while true {
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.systemUptime < end else { throw Failure.timeout }
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
          guard data.count + count <= 262144 else { throw Failure.invalid }
          data.append(contentsOf: buffer.prefix(count))
          continue
        }
        if count < 0 && errno != EAGAIN && errno != EINTR { throw Failure.offline }
        if !process.isRunning {
          if url.path == "/usr/bin/security", process.terminationStatus == 44 {
            throw Failure.login // errSecItemNotFound
          }
          guard process.terminationStatus == 0 else { throw Failure.offline }
          return data
        }
        try await Task.sleep(nanoseconds: 120_000_000)
      }
    } catch {
      if process.isRunning { process.terminate() }
      throw error
    }
  }
}

/// One successful verification per unchanged executable, in memory only.
/// Device, inode, generation, data and metadata change times all participate;
/// re-signing, replacement, writes and chmod invalidate the previous result.
final class VerifiedCLI: @unchecked Sendable {
  private struct Version: Equatable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let generation: UInt32
    let size: off_t
    let changed, changedNS, modified, modifiedNS: Int
    init?(_ url: URL) {
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_size > 0, access(url.path, X_OK) == 0
      else { return nil }
      path = url.path
      device = info.st_dev
      inode = info.st_ino
      generation = info.st_gen
      size = info.st_size
      changed = info.st_ctimespec.tv_sec
      changedNS = info.st_ctimespec.tv_nsec
      modified = info.st_mtimespec.tv_sec
      modifiedNS = info.st_mtimespec.tv_nsec
    }
  }
  private let lock = NSLock()
  private var verified: Version?
  func accepts(_ url: URL, verify: (URL) -> Bool) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let current = Version(url) else {
      verified = nil
      return false
    }
    if current == verified { return true }
    verified = nil
    guard verify(url), Version(url) == current else { return false }
    verified = current
    return true
  }
}
