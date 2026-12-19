import Foundation

public enum UsageProvider: String, CaseIterable, Codable, Sendable {
  case codex = "Codex"
  case gravity = "Antigravity"
  case gemini = "Gemini"
  case claude = "Claude"
  case deepseek = "DeepSeek"
}

public struct UsageTotals: Equatable, Sendable {
  public var input = 0
  public var cached = 0
  public var output = 0
  public var total: Int { input + output }
  public init() {}
  mutating func add(_ input: Int, _ cached: Int, _ output: Int) {
    guard (0...1_000_000_000_000).contains(input), (0...input).contains(cached),
      (0...1_000_000_000_000).contains(output)
    else { return }
    self.input += input
    self.cached += cached
    self.output += output
  }
}

public struct Allowance: Identifiable, Sendable {
  public struct Point: Hashable, Sendable {
    public let time: Date
    public let left: Double
    public init(time: Date, left: Double) {
      self.time = time
      self.left = left
    }
  }
  public enum Outlook: Equatable, Sendable {
    case expired, stale, insufficient, empty
    case fits(Double)
    case short(Date)
  }
  public let id: String
  public let reset: Date
  public let points: [Point]
  public var latest: Point { points.last! }
  public init?(id: String, reset: Date, points: [Point]) {
    var series = [Point]()
    for p in points.sorted(by: { $0.time < $1.time })
    where (0...100).contains(p.left) && p.time < reset {
      if let old = series.last {
        if p.time == old.time { continue }
        if p.left > old.left + 0.05 { series.removeAll() }
      }
      series.append(p)
    }
    guard !series.isEmpty else { return nil }
    self.id = id
    self.reset = reset
    self.points = series
  }
  public func outlook(at now: Date) -> Outlook {
    guard reset > now else { return .expired }
    guard (-60...1800).contains(now.timeIntervalSince(latest.time)) else { return .stale }
    guard latest.left > 0 else { return .empty }
    let recent = points.filter { latest.time.timeIntervalSince($0.time) <= 3600 }
    guard recent.count >= 4, let first = recent.first else { return .insufficient }
    let duration = latest.time.timeIntervalSince(first.time)
    let loss = first.left - latest.left
    guard duration >= 600, loss > 0.01 else { return .insufficient }
    let rate = loss / duration
    let remaining = latest.left - reset.timeIntervalSince(latest.time) * rate
    return remaining >= 0
      ? .fits(remaining) : .short(latest.time.addingTimeInterval(latest.left / rate))
  }
}

// Validate the UTC day once per run of same-day events. Convert via Unix
// milliseconds to preserve ISO8601DateFormatter's exact Date representation.
final class MeterTimestampParser {
  private let formatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  private var day = ""
  private var midnight = 0.0

  func date(from text: String) -> Date? {
    guard text.utf8.count == 24, text.hasPrefix("20") else { return formatter.date(from: text) }
    let bytes = Array(text.utf8)
    guard bytes[4] == 45, bytes[7] == 45, bytes[10] == 84, bytes[13] == 58,
      bytes[16] == 58, bytes[19] == 46, bytes[23] == 90,
      bytes.indices.allSatisfy({ index in
        switch index {
        case 4, 7, 10, 13, 16, 19, 23: return true
        default: return (48...57).contains(bytes[index])
        }
      })
    else { return formatter.date(from: text) }
    func pair(_ i: Int) -> Int { Int(bytes[i] - 48) * 10 + Int(bytes[i + 1] - 48) }
    let hour = pair(11), minute = pair(14), second = pair(17)
    guard hour < 24, minute < 60, second < 60 else { return formatter.date(from: text) }
    let prefix = text.prefix(10)
    if day != prefix {
      guard let start = formatter.date(from: prefix + "T00:00:00.000Z") else { return nil }
      day = String(prefix)
      midnight = start.timeIntervalSince1970
    }
    let millis = pair(20) * 10 + Int(bytes[22] - 48)
    let seconds = hour * 3600 + minute * 60 + second
    return Date(timeIntervalSince1970: midnight + Double(seconds) + Double(millis) / 1000)
  }
}

public struct UsageReport: Sendable {
  public let provider: UsageProvider
  public var windows = [Allowance]()
  public var quotaBars = [QuotaBarItem]()
  public var totals = UsageTotals()
  public var hasTotals = false
  public var partial = false
  public var balance: String?
  public var estimatedUSD: Double?
  public var pricedTokens = 0
  public var scope: String
  public var updated: Date?
  public init(_ p: UsageProvider, scope: String) {
    provider = p
    self.scope = scope
  }

  /// Use the same bounded source list for the menu and the local receipt check.
  /// Continuing a thread after midnight does not create a directory for today.
  public static func codexFiles(now: Date, home: URL? = nil) -> [URL] {
    let fm = FileManager.default
    let base =
      home ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let clock = Calendar.current
    let start = clock.startOfDay(for: now)
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyy/MM/dd"
    let keys: Set<URLResourceKey> = [
      .contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey, .isUbiquitousItemKey,
    ]
    var entries: [(URL, Date)] = []
    for offset in [0, -1] {
      guard let date = clock.date(byAdding: .day, value: offset, to: start) else { continue }
      let directory = base.appendingPathComponent("sessions/" + stamp.string(from: date))
      let files =
        (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
      for file in files
      where file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl" {
        guard let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true,
          info.isSymbolicLink == false, info.isUbiquitousItem != true
        else { continue }
        let modified = info.contentModificationDate ?? .distantPast
        if offset == 0 || modified >= start.addingTimeInterval(-3600) {
          entries.append((file, modified))
        }
      }
    }
    return entries.sorted { $0.1 > $1.1 }.map { $0.0 }
  }

  // Read only fields belonging to usage events. No model messages are decoded or persisted.
  public static func codex(files: [URL], now: Date) -> Self {
    struct Event: Decodable {
      struct Payload: Decodable {
        struct Info: Decodable {
          struct Tokens: Decodable {
            let input_tokens, cached_input_tokens, output_tokens: Int?
            var valid: Bool {
              [input_tokens, cached_input_tokens, output_tokens].allSatisfy { (0..<(1 << 42)).contains($0 ?? 0) }
            }
          }
          let total_token_usage: Tokens?
        }
        struct Limits: Decodable {
          struct Bucket: Decodable {
            let used_percent, resets_at: Double?
            let window_minutes: Int?
          }
          let limit_id: String?
          let primary, secondary: Bucket?
        }
        let type: String?
        let model: String?
        let info: Info?
        let rate_limits: Limits?
      }
      let timestamp, type: String
      let payload: Payload
    }
    let day = Calendar.current.startOfDay(for: now)
    var result = Self(.codex, scope: "今日会话")
    let eventKey = Data("\"token_count\"".utf8)
    let contextKey = Data("\"turn_context\"".utf8)
    let parser = MeterTimestampParser()
    var readings = [String: [Date: [Allowance.Point]]]()
    let dayName = String(
      format: "%04d-%02d-%02d", Calendar.current.component(.year, from: now),
      Calendar.current.component(.month, from: now), Calendar.current.component(.day, from: now))
    let decoder = JSONDecoder()
    // Keep the per-file ceiling at 24 MiB. When a cross-day tail is truncated,
    // reserve up to 2 MiB for a bounded search of the midnight boundary.
    func midnight(_ file: FileHandle, end: UInt64, budget: inout Int) -> Event.Payload.Info.Tokens?
    {
      var lower: UInt64 = 0
      var upper = end
      let block = 128 << 10
      var offset = end / 2
      for _ in 0..<16 {
        guard budget >= block, lower < upper else {break}
        let start = offset > UInt64(block / 2) ? offset - UInt64(block / 2) : 0
        guard (try? file.seek(toOffset: start)) != nil,
          let bytes = try? file.read(upToCount: block)
        else { return nil }
        budget -= bytes.count
        var before: Event.Payload.Info.Tokens?
        var hasToday = false
        for line in bytes.meterLines(eventKey, prefix: 256) {
          guard let record = try? decoder.decode(Event.self, from: line),
            record.type == "event_msg", record.payload.type == "token_count",
            let tokens = record.payload.info?.total_token_usage, tokens.valid,
            let time = parser.date(from: record.timestamp)
          else { continue }
          if time < day {
            if hasToday { return nil }
            before = tokens
          } else {
            hasToday = true
          }
        }
        if hasToday, let before { return before }
        if hasToday {
          upper = offset
        } else if before != nil {
          lower = offset + 1
        } else {
          // A long tool result can occupy an entire page. Move forward
          // without assigning it a timestamp or discarding either side.
          guard upper - offset > UInt64(block) else {return nil}
          offset += UInt64(block)
          continue
        }
        offset = lower + (upper - lower) / 2
      }
      return nil
    }
    var budget = 48 << 20
    var partial = false
    for url in files.prefix(64) {
      guard budget > 0, let h = try? FileHandle(forReadingFrom: url) else {
        partial = true
        continue
      }
      defer { try? h.close() }
      guard let length = try? h.seekToEnd() else { continue }
      let crossDay = !url.lastPathComponent.hasPrefix("rollout-" + dayName)
      let probing = crossDay && length > (24 << 20)
      let size = min(UInt64(min((probing ? 22 : 24) << 20, budget)), length)
      if size < length { partial = true }
      do { try h.seek(toOffset: length - size) } catch { continue }
      guard let batch = try? h.readMeterLines(
        upToCount: Int(size), marker: eventKey, alternate: contextKey), batch.bytes > 0
      else { continue }
      budget -= batch.bytes
      var last: Event.Payload.Info.Tokens?
      var baseline: Event.Payload.Info.Tokens?
      var baselineTime = Date.distantPast
      var newest = Date.distantPast
      let todayFile = !crossDay
      var currentModel: String?
      if size < length {
        do {
          try h.seek(toOffset: 0)
          if let head = try? h.read(upToCount: min(16 << 10, Int(length))) {
            for line in head.meterLines(contextKey, prefix: 256) {
              if let e = try? decoder.decode(Event.self, from: line),
                 e.type == "turn_context", let m = e.payload.model
              {
                currentModel = m
                break
              }
            }
          }
          try h.seek(toOffset: length - size)
        } catch {}
      }
      var previous: Event.Payload.Info.Tokens?
      for line in batch.lines {
        guard let e = try? decoder.decode(Event.self, from: line) else { continue }
        if e.type == "turn_context" {
          currentModel = e.payload.model
          continue
        }
        guard
          e.type == "event_msg", e.payload.type == "token_count",
          let t = parser.date(from: e.timestamp), t <= now.addingTimeInterval(60)
        else { continue }
        if let value = e.payload.info?.total_token_usage, value.valid {
          if t >= day, t >= newest, previous != nil || (todayFile && size == length),
            let input = value.input_tokens, let output = value.output_tokens,
            let cached = value.cached_input_tokens
          {
            result.bill(
              model: currentModel, input: input - max(0, previous?.input_tokens ?? 0),
              cached: cached - max(0, previous?.cached_input_tokens ?? 0),
              output: output - max(0, previous?.output_tokens ?? 0))
          }
          if t < day {
            if t >= baselineTime && newest < day {
              baselineTime = t
              baseline = value
              previous = value
            }
          } else if t >= newest {
            if previous == nil && (!todayFile || size < length) {
              // The first visible cumulative reading is a lower-bound anchor.
              // Never charge all of a previous day to the current one.
              baseline = value
              partial = true
              baselineTime = t
            } else {
              last = value
            }
            previous = value
            newest = t
          }
        }
        guard let rates = e.payload.rate_limits, rates.limit_id == "codex" else { continue }
        for b in [rates.primary, rates.secondary].compactMap({ $0 }) {
          guard let used = b.used_percent, let end = b.resets_at, let minutes = b.window_minutes,
            minutes > 0
          else { continue }
          let label =
            minutes == 10080 ? "每周" : minutes % 60 == 0 ? "\(minutes/60) 小时" : "\(minutes) 分钟"
          let reset = Date(timeIntervalSince1970: end)
          readings[label, default: [:]][reset, default: []].append(.init(time: t, left: 100 - used))
        }
      }
      if probing && baselineTime >= day && last != nil {
        // Billing stays limited to events with a known model in the visible tail.
        if let anchor = midnight(h, end: length - size, budget: &budget) { baseline = anchor }
      }
      if let value = last, todayFile || baseline != nil {
        result.totals.add(
          (value.input_tokens ?? 0) - (baseline?.input_tokens ?? 0),
          (value.cached_input_tokens ?? 0) - (baseline?.cached_input_tokens ?? 0),
          (value.output_tokens ?? 0) - (baseline?.output_tokens ?? 0))
        result.hasTotals = true
        result.updated = max(result.updated ?? .distantPast, newest)
      }
    }
    result.partial = partial || files.count > 64
    if result.partial { result.scope = "今日可见会话" }
    for (id, groups) in readings {
      let windows = groups.compactMap { Allowance(id: id, reset: $0.key, points: $0.value) }
      if let latest = windows.max(by: { $0.latest.time < $1.latest.time }) {
        result.windows.append(latest)
      }
    }
    result.windows.sort { $0.reset < $1.reset }
    return result
  }

  public static func gravity(samples: Data?, history: Data?, now: Date) -> Self {
    struct Series: Decodable {
      struct Sample: Decodable { let atMs, fraction: Double }
      let id: String
      let active: Bool
      let resetTimeMs: Double
      let curve: [Sample]
    }
    struct Request: Decodable {
      let id: String?
      let conversationId: String?
      let model: String?
      let stepIndex: Int?
      let source: String?
      let timestampMs: Double?
      let inputTokens, cacheReadTokens, outputTokens: Int?
    }
    var out = Self(.gravity, scope: "今日 App")
    let day = Calendar.current.startOfDay(for: now)
    let data = (try? JSONDecoder().decode([Series].self, from: samples ?? Data())) ?? []
    let groups = Dictionary(
      grouping: data.filter { $0.active && $0.resetTimeMs / 1000 > now.timeIntervalSince1970 },
      by: { $0.id.components(separatedBy: "::").dropLast().joined() })
    if groups.count == 1, let values = groups.values.first {
      for entry in values {
        let key = entry.id.components(separatedBy: "::").last ?? ""
        guard ["gemini-5h", "gemini-weekly"].contains(key) else { continue }
        let points = entry.curve.map {
          Allowance.Point(
            time: Date(timeIntervalSince1970: $0.atMs / 1000), left: $0.fraction * 100)
        }
        if let w = Allowance(
          id: key.hasSuffix("5h") ? "5 小时" : "每周",
          reset: Date(timeIntervalSince1970: entry.resetTimeMs / 1000), points: points)
        {
          out.windows.append(w)
        }
      }
    }
    out.windows.sort { $0.reset < $1.reset }
    var seen = Set<String>()
    if let history, let list = try? JSONDecoder().decode([Request].self, from: history) {
      for r in list where r.source == "app" {
        guard let time = r.timestampMs, let id = r.id, let input = r.inputTokens,
          let cache = r.cacheReadTokens, let output = r.outputTokens,
          input >= 0, cache >= 0, input < 1 << 40, cache < 1 << 40
        else { continue }
        let date = Date(timeIntervalSince1970: time / 1000)
        guard date >= day, date <= now, seen.insert(id).inserted else { continue }
        out.totals.add(input + cache, cache, output)
        out.bill(model: r.model, input: input + cache, cached: cache, output: output)
        out.hasTotals = true
        out.updated = max(out.updated ?? .distantPast, date)
      }
    }
    return out
  }
}

extension UsageReport {
  /// Explicit local exports. These do not imply a live login, nor an account-wide token total.
  public static func exported(_ provider: UsageProvider, data: Data, modified: Date) throws -> Self
  {
    typealias Map = [String: Any]
    guard data.count <= 4 << 20, let root = try JSONSerialization.jsonObject(with: data) as? Map
    else { throw Delivery.Issue.invalid }
    var out = Self(provider, scope: "本地快照")
    out.updated = modified
    func record(_ input: Int?, _ cache: Int?, _ output: Int?) {
      guard let input, let output, input >= 0, output >= 0, input < 1 << 40, output < 1 << 40 else {
        return
      }
      out.totals.add(input, min(input, max(0, cache ?? 0)), output)
      out.hasTotals = true
    }
    switch provider {
    case .claude:
      if let context = root["context_window"] as? Map {
        record(context["total_input_tokens"] as? Int, nil, context["total_output_tokens"] as? Int)
        out.scope = "当前上下文"
      }
      if let rates = root["rate_limits"] as? Map {
        for (key, name) in [("five_hour", "5 小时"), ("seven_day", "每周")] {
          guard let b = rates[key] as? Map, let used = b["used_percentage"] as? Double,
            let end = b["resets_at"] as? Double
          else { continue }
          if let window = Allowance(
            id: name, reset: Date(timeIntervalSince1970: end),
            points: [.init(time: modified, left: 100 - used)])
          {
            out.windows.append(window)
          }
        }
      }
    case .gemini:
      if let models = (root["stats"] as? Map)?["models"] as? [String: Map] {
        for m in models.values {
          guard let t = m["tokens"] as? Map else { continue }
          let input = t["prompt"] as? Int ?? t["input"] as? Int
          if let total = t["total"] as? Int, let input, total >= input, input >= 0 {
            record(input, t["cached"] as? Int, total - input)
          } else {
            record(input, t["cached"] as? Int, t["candidates"] as? Int)
          }
        }
      } else if let t = root["usageMetadata"] as? Map, let total = t["totalTokenCount"] as? Int,
        let input = t["promptTokenCount"] as? Int, input >= 0, total >= input
      {
        record(input, t["cachedContentTokenCount"] as? Int, total - input)
      }
    case .deepseek:
      if let info = root["balance_infos"] as? [Map] {
        let items = info.compactMap { row -> String? in
          guard let currency = row["currency"] as? String, ["CNY", "USD"].contains(currency),
            let amount = row["total_balance"] as? String, let number = Double(amount),
            number.isFinite
          else { return nil }
          return currency + " " + String(format: "%.2f", number)
        }
        if !items.isEmpty { out.balance = items.joined(separator: " · ") }
      }
      if let u = root["usage"] as? Map {
        record(
          u["prompt_tokens"] as? Int, u["prompt_cache_hit_tokens"] as? Int,
          u["completion_tokens"] as? Int)
      }
    default: throw Delivery.Issue.invalid
    }
    // Optional, provider-independent snapshots from a user's local exporter.
    // Group by reset first. No date or percentage is inferred from token counts.
    if let windows = root["quota_windows"] as? [Map] {
      for window in windows.prefix(6) {
        guard let label = window["label"] as? String, (1...24).contains(label.count),
          let reset = window["resets_at"] as? Double, reset.isFinite, reset > 0,
          reset < 4_102_444_800,
          let samples = window["samples"] as? [Map]
        else { continue }
        let points = samples.suffix(500).compactMap { sample -> Allowance.Point? in
          guard let at = sample["at"] as? Double, at > 0, at <= modified.timeIntervalSince1970 + 60,
            let left = sample["remaining_percent"] as? Double
          else { return nil }
          return .init(time: Date(timeIntervalSince1970: at), left: left)
        }
        if let w = Allowance(id: label, reset: Date(timeIntervalSince1970: reset), points: points) {
          out.windows.removeAll { $0.id == label }
          out.windows.append(w)
        }
      }
    }
    guard out.hasTotals || out.balance != nil || !out.windows.isEmpty else {
      throw Delivery.Issue.invalid
    }
    return out
  }
}

/// One day's aggregated token & estimated API cost for the Syrtis-style 3D daily bar chart.
public struct DailyUsagePoint: Identifiable, Equatable, Sendable {
  public let id: String        // "yyyy-MM-dd"
  public let date: Date
  public let tokens: Int
  public let costUSD: Double
  public let col: Int          // week index (0 = oldest week)
  public let row: Int          // day-of-week index (0 = Sun ... 6 = Sat)
  public var active: Bool { tokens > 0 }

  public init(id: String, date: Date, tokens: Int, costUSD: Double, col: Int, row: Int) {
    self.id = id
    self.date = date
    self.tokens = tokens
    self.costUSD = costUSD
    self.col = col
    self.row = row
  }
}

private final class CodexDaySummaryCache: @unchecked Sendable {
  struct Key: Hashable {
    let path: String
    let size: Int
    let mtime: TimeInterval
  }
  struct Value {
    let tokens: Int
    let costUSD: Double
  }
  static let shared = CodexDaySummaryCache()
  private let lock = NSLock()
  private var entries: [Key: Value] = [:]

  func get(_ key: Key) -> Value? {
    lock.lock()
    defer { lock.unlock() }
    return entries[key]
  }

  func set(_ key: Key, value: Value) {
    lock.lock()
    defer { lock.unlock() }
    if entries.count > 2048 { entries.removeAll(keepingCapacity: true) }
    entries[key] = value
  }
}

extension UsageReport {
  /// Aggregates trailing multi-week daily token totals and API-equivalent costs across Codex & Antigravity
  /// for the Syrtis-style interactive 3D bar chart. Past days are cached in memory by (path, size, mtime).
  public static func dailyHistory(
    weeks: Int = 10,
    now: Date = Date(),
    codexHome: URL? = nil,
    agyHistory: Data? = nil,
    todayOverride: (tokens: Int, cost: Double)? = nil
  ) -> [DailyUsagePoint] {
    let cal = Calendar.current
    let today = cal.startOfDay(for: now)
    let weekday = cal.component(.weekday, from: today) - 1  // 0 = Sun ... 6 = Sat
    let clampedWeeks = max(4, min(26, weeks))
    // Start on Sunday of `(clampedWeeks - 1)` weeks ago so columns align cleanly by week.
    let totalDaysBack = (clampedWeeks - 1) * 7 + weekday
    guard let gridStart = cal.date(byAdding: .day, value: -totalDaysBack, to: today) else {
      return []
    }

    let keyFmt = DateFormatter()
    keyFmt.locale = Locale(identifier: "en_US_POSIX")
    keyFmt.dateFormat = "yyyy-MM-dd"
    let pathFmt = DateFormatter()
    pathFmt.locale = Locale(identifier: "en_US_POSIX")
    pathFmt.dateFormat = "yyyy/MM/dd"

    var totalsByDay: [String: (tokens: Int, cost: Double)] = [:]

    // 1. Antigravity daily history (from usage-history-cache.json)
    struct AgyRecord: Decodable {
      let id: String?
      let model: String?
      let source: String?
      let timestampMs: Double?
      let inputTokens, cacheReadTokens, outputTokens: Int?
    }
    if let agyHistory, let list = try? JSONDecoder().decode([AgyRecord].self, from: agyHistory) {
      var seen = Set<String>()
      for r in list where r.source == "app" {
        guard let ms = r.timestampMs, let id = r.id,
          let input = r.inputTokens, let cache = r.cacheReadTokens, let output = r.outputTokens,
          input >= 0, cache >= 0, output >= 0, input < 1 << 40, cache < 1 << 40, output < 1 << 40
        else { continue }
        let date = Date(timeIntervalSince1970: ms / 1000)
        guard date >= gridStart, date <= now, seen.insert(id).inserted else { continue }
        let dayKey = keyFmt.string(from: date)
        let total = input + cache + output
        let cost =
          r.model.flatMap {
            SyrtisBilling.shared?.cost(model: $0, input: input + cache, cached: cache, output: output)
          } ?? 0
        var cur = totalsByDay[dayKey] ?? (0, 0)
        cur.tokens += total
        cur.cost += cost
        totalsByDay[dayKey] = cur
      }
    }

    // 2. Codex daily sessions (read final total_token_usage from tail of each rollout file, cached)
    let fm = FileManager.default
    let base =
      codexHome ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let keys: Set<URLResourceKey> = [
      .fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey,
      .isUbiquitousItemKey,
    ]
    let eventKey = Data("\"token_count\"".utf8)
    let contextKey = Data("\"turn_context\"".utf8)
    let decoder = JSONDecoder()

    struct TailEvent: Decodable {
      struct Payload: Decodable {
        struct Info: Decodable {
          struct Tokens: Decodable {
            let input_tokens, cached_input_tokens, output_tokens: Int?
          }
          let total_token_usage: Tokens?
        }
        let type: String?
        let model: String?
        let info: Info?
      }
      let type: String
      let payload: Payload
    }

    let todayKey = keyFmt.string(from: today)
    for offset in 0...totalDaysBack {
      guard let date = cal.date(byAdding: .day, value: offset, to: gridStart) else { continue }
      let dayKey = keyFmt.string(from: date)
      if dayKey == todayKey, todayOverride != nil { continue }
      let dir = base.appendingPathComponent("sessions/" + pathFmt.string(from: date))
      guard
        let files = try? fm.contentsOfDirectory(
          at: dir, includingPropertiesForKeys: Array(keys))
      else { continue }
      for file in files
      where file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl" {
        guard let info = try? file.resourceValues(forKeys: keys),
          info.isRegularFile == true, info.isSymbolicLink != true, info.isUbiquitousItem != true,
          let fsize = info.fileSize, fsize > 0
        else { continue }
        let mtime = info.contentModificationDate?.timeIntervalSince1970 ?? 0
        let cacheKey = CodexDaySummaryCache.Key(path: file.path, size: fsize, mtime: mtime)
        let summary: CodexDaySummaryCache.Value
        if let cached = CodexDaySummaryCache.shared.get(cacheKey) {
          summary = cached
        } else {
          guard let value = autoreleasepool(invoking: { () -> CodexDaySummaryCache.Value? in
            guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            var model: String?
            // Peek head 12 KB for initial model
            if let head = try? handle.read(upToCount: min(12 << 10, fsize)) {
              for line in head.meterLines(contextKey, prefix: 256) {
                if let e = try? decoder.decode(TailEvent.self, from: line),
                   e.type == "turn_context", let m = e.payload.model
                {
                  model = m
                  break
                }
              }
            }
            // Read tail 256 KB for final cumulative token_count
            let tailLen = min(256 << 10, fsize)
            try? handle.seek(toOffset: UInt64(fsize - tailLen))
            var lastTokens: TailEvent.Payload.Info.Tokens?
            if let tail = try? handle.read(upToCount: tailLen) {
              // Only the last valid reading and last named model contribute.
              // They can occur in either order. Escaped JSON still needs decoding.
              var tailModel: String?
              for line in tail.meterLines(eventKey, prefix: 256, alternate: contextKey).reversed() {
                if lastTokens != nil, line.range(of: contextKey) == nil, !line.contains(92) { continue }
                guard let e = try? decoder.decode(TailEvent.self, from: line) else { continue }
                if tailModel == nil, e.type == "turn_context", let m = e.payload.model {
                  tailModel = m
                } else if lastTokens == nil, e.type == "event_msg", e.payload.type == "token_count",
                  let t = e.payload.info?.total_token_usage
                {
                  lastTokens = t
                }
                if tailModel != nil && lastTokens != nil { break }
              }
              model = tailModel ?? model
            }
            let inp = max(0, lastTokens?.input_tokens ?? 0)
            let cac = min(inp, max(0, lastTokens?.cached_input_tokens ?? 0))
            let out = max(0, lastTokens?.output_tokens ?? 0)
            let tot = inp + out
            let cost =
              (tot > 0 ? model : nil).flatMap {
                SyrtisBilling.shared?.cost(model: $0, input: inp, cached: cac, output: out)
              } ?? 0
            return .init(tokens: tot, costUSD: cost)
          }) else { continue }
          summary = value
          CodexDaySummaryCache.shared.set(cacheKey, value: summary)
        }
        if summary.tokens > 0 {
          var cur = totalsByDay[dayKey] ?? (0, 0)
          cur.tokens += summary.tokens
          cur.cost += summary.costUSD
          totalsByDay[dayKey] = cur
        }
      }
    }

    if let todayOverride, todayOverride.tokens > 0 {
      totalsByDay[todayKey] = (todayOverride.tokens, todayOverride.cost)
    }

    var points: [DailyUsagePoint] = []
    points.reserveCapacity(totalDaysBack + 1)
    for offset in 0...totalDaysBack {
      guard let date = cal.date(byAdding: .day, value: offset, to: gridStart) else { continue }
      let dayKey = keyFmt.string(from: date)
      let val = totalsByDay[dayKey] ?? (0, 0)
      let col = offset / 7
      let row = offset % 7
      points.append(
        DailyUsagePoint(
          id: dayKey, date: date, tokens: val.tokens, costUSD: val.cost, col: col, row: row))
    }
    return points
  }
}
