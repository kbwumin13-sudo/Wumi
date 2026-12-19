import Darwin
import Foundation

extension Data {
  // Find line boundaries with libc, materializing only the selected records.
  func meterLines(_ marker: Data, prefix: Int = .max, alternate: Data? = nil) -> [Data] {
    func scan(_ first: UnsafeRawBufferPointer, _ second: UnsafeRawBufferPointer?) -> [Data] {
      withUnsafeBytes { raw in
        var found = [Data]()
        var start = 0
        guard let base = raw.baseAddress else { return found }
        while start < raw.count, let end = memchr(base + start, 10, raw.count - start) {
          let stop = base.distance(to: end)
          let count = Swift.min(prefix, stop - start)
          func matches(_ key: UnsafeRawBufferPointer) -> Bool {
            guard !key.isEmpty, count >= key.count else { return false }
            var offset = start
            let last = start + count - key.count
            while offset <= last,
              let hit = memchr(base + offset, Int32(key[0]), last - offset + 1)
            {
              if memcmp(hit, key.baseAddress!, key.count) == 0 { return true }
              offset = base.distance(to: hit) + 1
            }
            return false
          }
          if matches(first) || (second.map(matches) ?? false) {
            found.append(self[(startIndex + start)..<(startIndex + stop)])
          }
          start = stop + 1
        }
        return found
      }
    }
    return marker.withUnsafeBytes { first in
      guard let alternate else { return scan(first, nil) }
      return alternate.withUnsafeBytes { scan(first, $0) }
    }
  }
}

extension FileHandle {
  // Keep only selected complete records. A line can span several reads. Once
  // its prefix rules it out, skip to the next newline without buffering it.
  func readMeterLines(
    upToCount limit: Int, marker: Data, alternate: Data, blockSize: Int = 256 << 10
  ) throws -> (lines: [Data], bytes: Int) {
    precondition(blockSize > 0)
    var lines = [Data]()
    var bytes = 0
    var pending = Data()
    var skipping = false
    while bytes < limit {
      let chunk = try autoreleasepool { try read(upToCount: min(blockSize, limit - bytes)) }
      guard let chunk, !chunk.isEmpty else { break }
      bytes += chunk.count
      var begin = chunk.startIndex
      if skipping || !pending.isEmpty {
        let end = chunk.firstIndex(of: 10)
        if !skipping {
          pending.append(chunk[begin..<(end.map { $0 + 1 } ?? chunk.endIndex)])
          if end != nil {
            lines += pending.meterLines(marker, prefix: 256, alternate: alternate)
            pending = Data()
          } else if pending.count >= 256 {
            let head = pending.prefix(256)
            if head.range(of: marker) == nil && head.range(of: alternate) == nil {
              skipping = true
              pending = Data()
            }
          }
        }
        guard let end else { continue }
        skipping = false
        begin = end + 1
      }
      let rest = chunk[begin...]
      // Copy selected slices so they do not retain the entire read buffer.
      for line in rest.meterLines(marker, prefix: 256, alternate: alternate) {
        lines.append(line.withUnsafeBytes { Data($0) })
      }
      let tail = rest.lastIndex(of: 10).map { $0 + 1 } ?? begin
      if tail < chunk.endIndex { pending.append(chunk[tail...]) }
    }
    return (lines, bytes)
  }
}

public enum LocalAgentMeters {
  public static let additional: [UsageProvider] = [.gemini, .claude, .deepseek]
  private struct Record: Decodable {
    struct Body: Decodable {
      let model: String?
      let id: String?
      let usage: Counts?
      let turn, step: Int?
    }
    struct Counts: Decodable {
      let input_tokens, cache_read_input_tokens, cache_creation_input_tokens, output_tokens: Int?
      let input, output, cached, total, inputTokens, outputTokens, cacheReadTokens: Int?
    }
    let model: String?
    let type: String?
    let message, data: Body?
    let id, timestamp, requestId: String?
    let tokens: Counts?
  }

  public static func scan(_ source: UsageProvider, home: URL, now: Date, library: URL? = nil)
    -> UsageReport
  {
    let fm = FileManager.default
    let day = Calendar.current.startOfDay(for: now)
    var out = UsageReport(source, scope: source == .deepseek ? "今日变动的会话累计" : "今日可见会话")
    let base: String
    switch source {
    case .gemini: base = ".gemini/tmp"
    case .claude: base = ".claude/projects"
    case .deepseek: base = ".dsh/sessions"
    default: return out
    }
    let keys: Set<URLResourceKey> = [
      .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .contentModificationDateKey,
      .fileSizeKey, .isUbiquitousItemKey,
    ]
    let root = home.appendingPathComponent(base)
    guard
      let list = fm.enumerator(
        at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
    else { return out }
    var candidates = [(URL, Date, Int)]()
    for case let url as URL in list {
      guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true,
        values.isUbiquitousItem != true
      else {
        list.skipDescendants()
        continue
      }
      if values.isDirectory == true {
        if list.level >= 3
          || (source == .gemini && list.level == 2 && url.lastPathComponent != "chats")
          || (source == .claude && list.level == 2 && url.lastPathComponent != "subagents"
            && !url.lastPathComponent.contains("-"))
        {
          list.skipDescendants()
        }
        continue
      }
      guard values.isRegularFile == true, let time = values.contentModificationDate, time >= day,
        let size = values.fileSize, size > 0
      else { continue }
      if source == .gemini
        && (url.deletingLastPathComponent().lastPathComponent != "chats"
          || !url.lastPathComponent.hasPrefix("session-"))
      {
        continue
      }
      if source == .deepseek {
        guard
          url.lastPathComponent == "session.v4.jsonl.zstd"
            || url.lastPathComponent == "session.v4.jsonl"
        else { continue }
      } else if url.pathExtension != "jsonl" {
        continue
      }
      candidates.append((url, time, size))
    }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var seen = Set<String>()
    var budget = 32 << 20
    let marker = Data((source == .gemini ? "\"tokens\"" : "\"usage\"").utf8)
    for (url, time, size) in candidates.sorted(by: { $0.1 > $1.1 }).prefix(64) {
      guard budget > 0, let handle = try? FileHandle(forReadingFrom: url) else { continue }
      defer { try? handle.close() }
      let amount = min(size, 8 << 20, budget)
      if amount < size {
        guard url.pathExtension != "zstd" else { continue }
        try? handle.seek(toOffset: UInt64(size - amount))
      }
      guard let raw = try? handle.read(upToCount: amount) else { continue }
      let bytes: Data
      if url.pathExtension == "zstd" {
        guard let unpacked = inflate(raw, library: library, limit: min(budget, 16 << 20)) else {
          continue
        }
        bytes = unpacked
      } else {
        bytes = raw
      }
      budget -= bytes.count
      for line in bytes.meterLines(marker).reversed() {
        guard let record = try? JSONDecoder().decode(Record.self, from: line) else { continue }
        let stamp = record.timestamp.flatMap {
          parser.date(from: $0) ?? ISO8601DateFormatter().date(from: $0)
        }
        guard source == .deepseek || (stamp ?? .distantPast) >= day else { continue }
        let counts: Record.Counts
        let key: String
        switch source {
        case .gemini:
          guard record.type == "gemini", let v = record.tokens, let id = record.id else { continue }
          counts = v
          key = id
        case .claude:
          guard record.type == "assistant", let v = record.message?.usage,
            let id = record.message?.id
          else { continue }
          counts = v
          key = (record.requestId ?? "") + "|" + id
        case .deepseek:
          guard record.type == "assistant/message", let v = record.data?.usage,
            let turn = record.data?.turn, let step = record.data?.step
          else { continue }
          counts = v
          key = url.path + "|\(turn).\(step)"
        default: continue
        }
        let rawInput = counts.input_tokens ?? counts.input ?? counts.inputTokens
        let cached = counts.cache_read_input_tokens ?? counts.cached ?? counts.cacheReadTokens ?? 0
        let write = counts.cache_creation_input_tokens ?? 0
        guard let rawInput,
          [rawInput, cached, write].allSatisfy({ (0...1_000_000_000).contains($0) })
        else { continue }
        let input = rawInput + (source == .claude ? cached + write : 0)
        var output = counts.output_tokens ?? counts.output ?? counts.outputTokens
        if source == .gemini, let total = counts.total, total >= input { output = total - input }
        guard let output, output >= 0, output < 1 << 40, cached <= input, seen.insert(key).inserted
        else { continue }
        out.totals.add(input, cached, output)
        out.bill(
          model: record.model ?? record.message?.model ?? record.data?.model, input: input,
          cached: cached, output: output, write: write)
        out.hasTotals = true
        out.updated = max(out.updated ?? .distantPast, stamp ?? time)
      }
    }
    return out
  }

  // Only the signed, bundled Zstandard library. No external process or shell.
  private static func inflate(_ raw: Data, library: URL?, limit: Int) -> Data? {
    guard let library, let h = dlopen(library.path, RTLD_NOW | RTLD_LOCAL) else { return nil }
    defer { dlclose(h) }
    typealias Decompress =
      @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeRawPointer?, Int) -> Int
    guard let symbol = dlsym(h, "ZSTD_decompress") else { return nil }
    let decode = unsafeBitCast(symbol, to: Decompress.self)
    var result = Data(count: limit)
    let written = result.withUnsafeMutableBytes { dst in
      raw.withUnsafeBytes { src in
        decode(dst.baseAddress, dst.count, src.baseAddress, src.count)
      }
    }
    guard written >= 0, written <= limit else { return nil }
    result.count = written
    return result
  }
}

extension UsageReport {
  public static func account(
    _ provider: UsageProvider, data: Data, now: Date, previous: UsageReport? = nil
  ) throws -> Self {
    typealias Map = [String: Any]
    if provider == .deepseek { return try exported(provider, data: data, modified: now) }
    guard data.count < 1 << 20, let root = try JSONSerialization.jsonObject(with: data) as? Map
    else { throw Delivery.Issue.invalid }
    var result = Self(provider, scope: "账户")
    result.updated = now
    let iso = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func add(_ label: String, _ remaining: Double, _ time: String) {
      guard let date = fractional.date(from: time) ?? iso.date(from: time), date > now,
        (0...100).contains(remaining)
      else { return }
      var history =
        previous?.windows.first(where: { $0.id == label && $0.reset == date })?.points ?? []
      history = Array(history.suffix(60))
      history.append(.init(time: now, left: remaining))
      if let value = Allowance(id: label, reset: date, points: history) {
        if let i = result.windows.firstIndex(where: { $0.id == label }) {
          if value.latest.left < result.windows[i].latest.left { result.windows[i] = value }
        } else {
          result.windows.append(value)
        }
      }
    }
    switch provider {
    case .gemini:
      for b in root["buckets"] as? [Map] ?? [] {
        guard let model = b["modelId"] as? String,
          let remaining = b["remainingFraction"] as? Double, let reset = b["resetTime"] as? String
        else { continue }
        add(
          String(model.replacingOccurrences(of: "gemini-", with: "").prefix(32)), remaining * 100,
          reset)
      }
    case .claude:
      for (key, label) in [
        ("five_hour", "5 小时"), ("seven_day", "每周"), ("seven_day_sonnet", "Sonnet"),
      ] {
        guard let bucket = root[key] as? Map, let used = bucket["utilization"] as? Double,
          let reset = bucket["resets_at"] as? String
        else { continue }
        add(label, 100 - used, reset)
      }
    default: throw Delivery.Issue.invalid
    }
    guard !result.windows.isEmpty else { throw Delivery.Issue.invalid }
    result.windows.sort { $0.latest.left < $1.latest.left }
    return result
  }
}
