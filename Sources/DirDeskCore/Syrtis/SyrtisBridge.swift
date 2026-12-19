import Darwin
import Foundation

public struct QuotaSample: Sendable {
  let atMs: Int64
  let usedPercent: Double
}

extension Allowance {
  private var duration: Double? {
    let tail = id.components(separatedBy: " · ").last ?? id
    if tail == "每周" { return 604800 }
    if tail.hasSuffix(" 小时"), let n = Double(tail.dropLast(3)), n > 0, n <= 744 { return n * 3600 }
    if tail.hasSuffix(" 分钟"), let n = Double(tail.dropLast(3)), n > 0, n <= 44640 { return n * 60 }
    return nil
  }
  public var windowPace: UsagePace? {
    guard let duration else { return nil }
    return UsagePace.compute(
      usedPercent: 100 - latest.left, duration: duration,
      untilReset: reset.timeIntervalSince(latest.time))
  }
  public var recentTrend: QuotaTrend? {
    guard let duration, reset.timeIntervalSince1970 < 4_102_444_800, reset.timeIntervalSince1970 > 0
    else { return nil }
    func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
    let start = reset.addingTimeInterval(-duration)
    let samples = points.filter { $0.time >= start }.map {
      QuotaSample(atMs: ms($0.time), usedPercent: 100 - $0.left)
    }
    guard samples.count >= 4, let first = samples.first, let last = samples.last,
      last.atMs - first.atMs >= 600000
    else { return nil }
    return QuotaTrendFold.trend(
      usedPercent: 100 - latest.left, windowStartMs: ms(start), windowEndMs: ms(reset),
      nowMs: ms(latest.time), samples: samples)
  }
}

/// Pricing uses the same local LiteLLM table as Syrtis. No account or network access.
public final class SyrtisBilling: @unchecked Sendable {
  typealias Price =
    @convention(c) (UnsafePointer<Double>, Int, Int64, Int64, Int64, Int64, Int64, UInt8) -> Double
  private let handle: UnsafeMutableRawPointer
  private let price: Price
  private let catalog: [String: [Double]]
  public static let shared: SyrtisBilling? = {
    guard let lib = Bundle.main.privateFrameworksURL?.appendingPathComponent("libWumiBilling.dylib")
    else { return nil }
    let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".config/tokscale/cache/pricing-litellm.json")
    return SyrtisBilling(library: lib, table: cache)
  }()
  init?(library: URL, table: URL) {
    guard let h = dlopen(library.path, RTLD_NOW | RTLD_LOCAL) else { return nil }
    guard let entry = dlsym(h, "wumi_price_v1"),
      let size = try? table.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 24 << 20,
      let data = try? Data(contentsOf: table),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rows = object["data"] as? [String: [String: Any]]
    else {
      dlclose(h)
      return nil
    }
    handle = h
    price = unsafeBitCast(entry, to: Price.self)
    var values = [String: [Double]]()
    for (name, row) in rows {
      values[name.lowercased()] = SyrtisRateLayout.fields.map { row[$0] as? Double ?? Double.nan }
    }
    catalog = values
  }
  deinit { dlclose(handle) }
  public func cost(model: String, input: Int, cached: Int, output: Int, write: Int = 0) -> Double? {
    let key = model.lowercased().replacingOccurrences(of: " (high)", with: "").replacingOccurrences(
      of: " (low)", with: ""
    ).replacingOccurrences(of: " ", with: "-")
    let normalized = key.hasPrefix("gemini-") && key.hasSuffix("-n") ? String(key.dropLast(2)) : key
    guard input >= 0, cached >= 0, output >= 0, write >= 0, cached <= input,
      write <= input - cached,
      let rates = catalog[key] ?? catalog[normalized] ?? catalog["gemini/" + normalized] ?? catalog[
        "openai/" + normalized] ?? catalog["anthropic/" + normalized], rates.count == 15
    else { return nil }
    let v = price(
      rates, rates.count, Int64(input - cached - write), Int64(output), Int64(cached), Int64(write),
      0, SyrtisRateLayout.wide.contains(normalized) ? 1 : 0)
    return v.isFinite && v >= 0 ? v : nil
  }
}

extension UsageReport {
  mutating func bill(model: String?, input: Int, cached: Int, output: Int, write: Int = 0) {
    guard let model, input >= 0, output >= 0, input < 1 << 42, output < 1 << 42,
      let amount = SyrtisBilling.shared?.cost(
        model: model, input: input, cached: cached, output: output, write: write)
    else { return }
    estimatedUSD = (estimatedUSD ?? 0) + amount
    pricedTokens += input + output
  }
}
