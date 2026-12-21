import AppKit
import DirDeskCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class UsageDashboard: ObservableObject {
  static let shared = UsageDashboard()
  @Published var reports: [UsageReport] = []
  @Published var dailyHistory: [DailyUsagePoint] = []
  @Published var loading = false
  @Published var error = ""
  @Published var refreshed: Date?
  @Published var active = Set(
    (UserDefaults.standard.stringArray(forKey: "WumiMeterServices") ?? []).compactMap(
      UsageProvider.init(rawValue:)))

  private var work: Task<Void, Never>?
  private var historyWork: Task<Void, Never>?
  private var generation = 0
  private var timer: Timer?
  @Published private(set) var agy: AgyUsage?
  @Published private(set) var agyBusy = false
  @Published private(set) var agyIssue: String?
  private var liveWindows: [Allowance] = []
  private var liveAgyBars: [QuotaBarItem] = []
  private var agyTask: Task<Void, Never>?
  private var agyTimer: Timer?
  private var agyAttempt: Date?
  private var agyEpoch = 0
  private var invalidLogin = false
  private var retryTask: Task<Void, Never>?
  private var wakeToken: NSObjectProtocol?

  /// Tightest active quota remaining across primary providers (Codex + Antigravity 5h/weekly),
  /// used by the unified menu bar ring gauge.
  var tightestRemaining: Double? {
    let all = reports
      .filter { $0.provider == .codex || $0.provider == .gravity }
      .flatMap { report -> [Double] in
        if !report.quotaBars.isEmpty {
          return report.quotaBars.compactMap { bar in
            if let reset = bar.reset, reset <= Date() { return nil }
            return bar.remaining
          }
        }
        return report.windows.compactMap { w in
          w.reset > Date() ? w.latest.left : nil
        }
      }
    return all.min()
  }

  func startQuota() {
    guard ActivityCenter.shared.enabled else { return }
    if agyTimer == nil {
      wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          self?.refresh(force: true)
        }
      }
      let timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
        Task { @MainActor in
          self?.requestQuota()
          self?.refreshCodexLive(force: false)
        }
      }
      timer.tolerance = 8
      agyTimer = timer
    }
    requestQuota()
  }

  private func requestQuota(force: Bool = false, retrying: Bool = false) {
    guard ActivityCenter.shared.enabled, !agyBusy else { return }
    if let last = agyAttempt, Date().timeIntervalSince(last) < (force ? 8 : 175) { return }
    if !retrying {
      retryTask?.cancel()
      retryTask = nil
    }
    agyAttempt = Date()
    agyBusy = true
    let epoch = agyEpoch
    agyTask = Task(priority: .utility) { [weak self] in
      let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Wumi Antigravity quota")
      defer { ProcessInfo.processInfo.endActivity(activity) }
      let response: Result<AgyUsage, Error>
      do { response = .success(try await AgyUsage.fetch()) } catch { response = .failure(error) }
      guard let self, !Task.isCancelled, self.agyEpoch == epoch else { return }
      self.agyBusy = false
      switch response {
      case .success(let value):
        let prev = self.agy
        self.liveWindows = value.windows(previous: prev, series: self.liveWindows)
        self.liveAgyBars = value.displayBars(previous: prev, series: self.liveWindows)
        self.agy = value
        self.agyIssue = nil
        self.invalidLogin = false
        if let index = self.reports.firstIndex(where: { $0.provider == .gravity }) {
          self.reports[index].windows = self.liveWindows
          self.reports[index].quotaBars = self.liveAgyBars
        }
        StatusItemController.shared.updateIcon()
      case .failure(let error):
        switch error as? AgyUsage.Failure {
        case .login, .changed:
          self.invalidLogin = true
          self.agy = nil
          self.liveWindows = []
          self.liveAgyBars = []
          if let index = self.reports.firstIndex(where: { $0.provider == .gravity }) {
            self.reports[index].windows = []
            self.reports[index].quotaBars = []
          }
          self.agyIssue = "请核对 agy 登录"
        case .unavailable:
          self.agyIssue = "未找到已签名的 agy"
        default:
          self.agyIssue = retrying ? "刷新失败" : "稍后重试"
          if !retrying {
            self.retryTask = Task { @MainActor [weak self] in
              do { try await Task.sleep(nanoseconds: 45_000_000_000) } catch { return }
              guard let self, self.agyEpoch == epoch else { return }
              self.requestQuota(force: true, retrying: true)
            }
          }
        }
      }
    }
  }

  private func refreshCodexLive(force: Bool) {
    guard ActivityCenter.shared.enabled else { return }
    let requested = generation
    let existing = reports.first(where: { $0.provider == .codex })?.windows ?? []
    Task { @MainActor [weak self] in
      let live = await AccountMeters.shared.codexLiveQuota(previous: existing, force: force)
      guard let self, requested == self.generation, let live, !live.isEmpty,
        let idx = self.reports.firstIndex(where: { $0.provider == .codex })
      else { return }
      self.reports[idx].windows = live
      self.reports[idx].quotaBars = Self.standardBars(from: live)
      StatusItemController.shared.updateIcon()
    }
  }

  func appear() {
    refresh()
    if timer == nil {
      timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
        Task { @MainActor in self?.refresh() }
      }
      timer?.tolerance = 4
    }
  }

  func disappear() {
    timer?.invalidate()
    timer = nil
  }

  func toggle(_ provider: UsageProvider) {
    guard LocalAgentMeters.additional.contains(provider) else { return }
    if active.contains(provider) {
      active.remove(provider)
    } else {
      let alert = NSAlert()
      alert.messageText = "自动读取 " + provider.rawValue + " 用量"
      let explanation: String
      switch provider {
      case .gemini:
        explanation = "使用 Gemini CLI 现有登录和 Google 项目标识，向 cloudcode-pa.googleapis.com 查询额度。"
      case .claude:
        explanation = "使用 Claude Code 现有登录（环境、钥匙串或本地登录文件），向 api.anthropic.com 查询额度。"
      default:
        explanation = "使用 DEEPSEEK_API_KEY（应用环境或本机 .dsh/.env），向 api.deepseek.com 查询 API 余额。"
      }
      alert.informativeText = explanation + " 仅在本机汇总会话 Token，不上传对话、不调用模型、不保存密钥。可随时关闭。"
      alert.addButton(withTitle: "启用自动读取")
      alert.addButton(withTitle: "取消")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
      active.insert(provider)
    }
    UserDefaults.standard.set(active.map(\.rawValue), forKey: "WumiMeterServices")
    work?.cancel()
    loading = false
    generation += 1
    Task {
      await AccountMeters.shared.reset()
      refresh(force: true)
    }
  }

  func stop() {
    retryTask?.cancel()
    retryTask = nil
    if let wakeToken { NSWorkspace.shared.notificationCenter.removeObserver(wakeToken) }
    wakeToken = nil
    agyEpoch += 1
    agyTask?.cancel()
    agyTimer?.invalidate()
    agyTimer = nil
    agyTask = nil
    agyAttempt = nil
    agyBusy = false
    agyIssue = nil
    agy = nil
    liveWindows = []
    liveAgyBars = []
    generation += 1
    work?.cancel()
    historyWork?.cancel()
    loading = false
    Task { await AccountMeters.shared.reset() }
    disappear()
    reports = []
    dailyHistory = []
    refreshed = nil
    error = ""
  }

  func refresh(force: Bool = false) {
    if force { requestQuota(force: true) } else { startQuota() }
    guard ActivityCenter.shared.enabled, !loading else { return }
    if !force, let refreshed, Date().timeIntervalSince(refreshed) < 20 { return }
    loading = true
    let requested = generation
    let selected = active
    let cached = reports
    work = Task {
      let (items, agyHistoryData) = await Task.detached(priority: .utility) {
        Self.read(selected)
      }.value
      guard requested == generation, !Task.isCancelled else { return }

      reports = items.map { reading in
        if reading.provider == .gravity, self.agy != nil || self.invalidLogin {
          var live = reading
          live.windows = self.liveWindows
          live.quotaBars = self.liveAgyBars
          return live
        }
        guard selected.contains(reading.provider),
          let old = cached.first(where: { $0.provider == reading.provider })
        else { return reading }
        var value = reading
        value.windows = old.windows
        value.quotaBars = old.quotaBars
        value.balance = old.balance
        return value
      }
      refreshed = Date()
      StatusItemController.shared.updateIcon()

      // Refresh multi-day history in parallel for the 3D chart
      let daily = reports.filter {
        $0.hasTotals && ($0.provider == .codex || $0.provider == .gravity)
      }
      let todayTokens = daily.reduce(0) { $0 + $1.totals.total }
      let todayCost = daily.compactMap(\.estimatedUSD).reduce(0, +)
      historyWork?.cancel()
      historyWork = Task { @MainActor [weak self] in
        let pts = await Task.detached(priority: .utility) {
          UsageReport.dailyHistory(
            weeks: 10,
            now: Date(),
            agyHistory: agyHistoryData,
            todayOverride: todayTokens > 0 ? (todayTokens, todayCost) : nil
          )
        }.value
        guard let self, !Task.isCancelled, self.generation == requested else { return }
        self.dailyHistory = pts
      }

      // Refresh Codex live quota + enabled additional providers in parallel
      let codexPrev = reports.first(where: { $0.provider == .codex })?.windows ?? []
      await withTaskGroup(of: Void.self) { group in
        group.addTask {
          guard !Task.isCancelled else { return }
          if let liveCodex = await AccountMeters.shared.codexLiveQuota(previous: codexPrev, force: force),
            !liveCodex.isEmpty
          {
            await MainActor.run {
              guard !Task.isCancelled, self.generation == requested,
                let idx = self.reports.firstIndex(where: { $0.provider == .codex })
              else { return }
              self.reports[idx].windows = liveCodex
              self.reports[idx].quotaBars = Self.standardBars(from: liveCodex)
              StatusItemController.shared.updateIcon()
            }
          }
        }
        for provider in selected {
          group.addTask {
            guard !Task.isCancelled else { return }
            let quota = await AccountMeters.shared.reading(provider)
            await MainActor.run {
              guard !Task.isCancelled, self.generation == requested,
                let i = self.reports.firstIndex(where: { $0.provider == provider })
              else { return }
              self.reports[i].balance = quota?.balance
              let wins = quota?.windows ?? []
              self.reports[i].windows = wins
              self.reports[i].quotaBars = Self.standardBars(from: wins)
            }
          }
        }
      }
      if requested == generation { loading = false }
    }
  }

  nonisolated private static func standardBars(from windows: [Allowance]) -> [QuotaBarItem] {
    windows.map { w in
      QuotaBarItem(
        id: w.id,
        groupTitle: nil,
        label: w.id,
        remaining: w.latest.left,
        reset: w.reset,
        allowance: w,
        groupKind: .standard
      )
    }
  }

  nonisolated private static func read(_ selected: Set<UsageProvider>) -> ([UsageReport], Data?) {
    let fm = FileManager.default
    let now = Date()
    let sorted = UsageReport.codexFiles(now: now)
    let ag = fm.homeDirectoryForCurrentUser.appendingPathComponent(
      ".gemini/antigravity/plugin_data/agy-powertools")
    func load(_ url: URL) -> Data? {
      guard
        let v = try? url.resourceValues(forKeys: [
          .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey,
        ]),
        v.isRegularFile == true, v.isSymbolicLink != true, v.isUbiquitousItem != true,
        (v.fileSize ?? Int.max) <= 16 << 20
      else { return nil }
      return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    var codexReport = UsageReport.codex(files: sorted, now: now)
    codexReport.quotaBars = standardBars(from: codexReport.windows)

    let samplesData = load(ag.appendingPathComponent("quota-samples.json"))
    let historyData = load(ag.appendingPathComponent("usage-history-cache.json"))
    let snapshotsData = load(ag.appendingPathComponent("quota-snapshots.json"))
    var gravityReport = UsageReport.gravity(samples: samplesData, history: historyData, now: now)
    let snapBars = AgyUsage.snapshotBars(snapshots: snapshotsData, curves: gravityReport.windows, now: now)
    if !snapBars.isEmpty {
      gravityReport.quotaBars = snapBars
    } else {
      gravityReport.quotaBars = gravityReport.windows.map { w in
        QuotaBarItem(
          id: "gemini-" + w.id,
          groupTitle: "Gemini",
          label: w.id,
          remaining: w.latest.left,
          reset: w.reset,
          allowance: w,
          groupKind: .gemini
        )
      }
    }

    var reports: [UsageReport] = [codexReport, gravityReport]
    let library = Bundle.main.privateFrameworksURL?.appendingPathComponent("libzstd.1.dylib")
    for provider in LocalAgentMeters.additional where selected.contains(provider) {
      var extra = LocalAgentMeters.scan(
        provider, home: fm.homeDirectoryForCurrentUser, now: now, library: library)
      extra.quotaBars = standardBars(from: extra.windows)
      reports.append(extra)
    }
    return (reports, historyData)
  }
}

extension UsageProvider {
  fileprivate var ink: Color {
    switch self {
    case .codex: return Color(nsColor: .systemTeal)
    case .gravity: return Color(red: 0.42, green: 0.47, blue: 0.96)
    case .claude: return Color(red: 0.87, green: 0.48, blue: 0.32)
    case .gemini: return Color(red: 0.56, green: 0.44, blue: 0.94)
    case .deepseek: return Color(red: 0.24, green: 0.57, blue: 0.96)
    }
  }

  fileprivate var barGradient: LinearGradient {
    LinearGradient(
      colors: [ink.opacity(0.84), ink],
      startPoint: .leading,
      endPoint: .trailing
    )
  }
}

private let claudeGPTInk = Color(red: 0.89, green: 0.49, blue: 0.38)
private let claudeGPTGradient = LinearGradient(
  colors: [Color(red: 0.85, green: 0.44, blue: 0.35), Color(red: 0.94, green: 0.58, blue: 0.40)],
  startPoint: .leading,
  endPoint: .trailing
)
private let amber = Color(nsColor: .systemOrange)
private let emerald = Color(nsColor: .systemGreen)
private let crimson = Color(nsColor: .systemRed)

private func compactUsage(_ n: Int) -> String {
  switch n {
  case 1_000_000_000...: return String(format: "%.2fB", Double(n) / 1_000_000_000)
  case 1_000_000...: return String(format: "%.2fM", Double(n) / 1_000_000)
  case 1000...: return String(format: "%.1fK", Double(n) / 1000)
  default: return String(n)
  }
}

private func priceText(_ value: Double?) -> String {
  guard let value else { return "—" }
  return value > 0 && value < 0.01 ? "<$0.01" : String(format: "$%.2f", value)
}

private struct CircleMenuIcon: View {
  let symbol: String
  var size: CGFloat = 26
  var fontSize: CGFloat = 12
  @State private var hovering = false

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: fontSize, weight: .medium))
      .foregroundStyle(hovering ? .primary : .secondary)
      .frame(width: size, height: size)
      .background(
        Circle()
          .fill(Color.primary.opacity(hovering ? 0.09 : 0))
      )
      .contentShape(Circle())
      .animation(WumiMotion.micro, value: hovering)
      .onHover { hovering = $0 }
  }
}

private struct StatusPill: View {
  let text: String
  let color: Color
  var emphasized: Bool = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let dark = colorScheme == .dark
    Text(text)
      .font(.system(size: 10, weight: emphasized ? .semibold : .medium))
      .foregroundStyle(emphasized ? color : color.opacity(dark ? 0.92 : 0.88))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(
        Capsule()
          .fill(color.opacity(emphasized ? (dark ? 0.18 : 0.14) : (dark ? 0.12 : 0.09)))
      )
      .lineLimit(1)
  }
}

/// Unified quota bar row with Syrtis-grade pace marker, burn projection, and multi-pool support.
private struct QuotaBarLine: View {
  let bar: QuotaBarItem
  let providerTint: Color
  let providerGradient: LinearGradient
  let now: Date
  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var tint: Color {
    bar.groupKind == .claudeGPT ? claudeGPTInk : providerTint
  }

  private var gradient: LinearGradient {
    bar.groupKind == .claudeGPT ? claudeGPTGradient : providerGradient
  }

  private var expired: Bool {
    guard let reset = bar.reset else { return false }
    return now >= reset
  }

  private func formatReset(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M/d HH:mm"
    return f.string(from: date)
  }

  /// Unified Syrtis-aligned depletion ETA copy ("预计 <时间> 用完").
  /// Uses amber when projected to run out before reset, and calm provider tint when safe past reset.
  private var projection: (text: String?, color: Color, emphasized: Bool) {
    if expired { return ("等待重置", .secondary, false) }
    guard let reset = bar.reset else {
      return (bar.remaining >= 99.5 ? "满额" : nil, .secondary, false)
    }
    let left = bar.remaining
    if left <= 0 { return ("已用完", amber, true) }

    if let allowance = bar.allowance {
      let remainingToReset = reset.timeIntervalSince(allowance.latest.time)
      if let trend = allowance.recentTrend, trend.direction == .rising,
        trend.projectedDeltaPercent > 0.01, remainingToReset > 0
      {
        let eta = allowance.latest.time.addingTimeInterval(
          remainingToReset * allowance.latest.left / trend.projectedDeltaPercent)
        if eta <= now {
          return ("可能提前用完", amber, true)
        }
        let early = eta < reset
        return ("预计 " + formatReset(eta) + " 用完", early ? amber : tint, early)
      }
      if let pace = allowance.windowPace {
        if let eta = pace.etaSeconds {
          let etaDate = allowance.latest.time.addingTimeInterval(eta)
          if etaDate > now {
            return ("预计 " + formatReset(etaDate) + " 用完", amber, true)
          }
          return ("可能提前用完", amber, true)
        }
        if pace.willLastToReset {
          if pace.actualUsedPercent > 0.5, pace.expectedUsedPercent > 0.5, remainingToReset > 0 {
            let elapsedFraction = pace.expectedUsedPercent / 100.0
            let remainingFraction = max(0.0001, 1.0 - elapsedFraction)
            let elapsedSeconds = remainingToReset * (elapsedFraction / remainingFraction)
            let ratePerSec = pace.actualUsedPercent / max(1, elapsedSeconds)
            let secondsToEmpty = left / ratePerSec
            if secondsToEmpty.isFinite, secondsToEmpty > 0, secondsToEmpty <= 30 * 86400 {
              let etaDate = allowance.latest.time.addingTimeInterval(secondsToEmpty)
              return ("预计 " + formatReset(etaDate) + " 用完", tint, false)
            }
          }
          return ("可用到重置", tint, false)
        }
      }
    }
    return (nil, .secondary, false)
  }

  var body: some View {
    let left = max(0, min(100, bar.remaining))
    let p = projection
    let dark = colorScheme == .dark
    let warning = left < 15 && !expired
    let fillFraction = expired ? 0 : left / 100

    VStack(spacing: 3.5) {
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text(bar.label)
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
              .fill(Color.primary.opacity(dark ? 0.08 : 0.055))
          )
          .lineLimit(1)

        Text(expired ? "—" : left.formatted(.number.precision(.fractionLength(0...1))) + "%")
          .font(.system(size: 12.5, weight: .semibold, design: .rounded))
          .foregroundStyle(warning ? amber : .primary)
          .monospacedDigit()
          .contentTransition(.numericText())
          .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: left)

        Spacer(minLength: 4)

        if let text = p.text {
          Text(text)
            .font(.system(size: 10.5, weight: p.emphasized ? .semibold : .medium))
            .foregroundStyle(p.color)
            .lineLimit(1)
        }
        if let reset = bar.reset {
          if p.text != nil {
            Text("·")
              .font(.system(size: 10))
              .foregroundStyle(.tertiary)
          }
          Text(formatReset(reset) + " 重置")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
        }
      }
      .lineLimit(1)
      .minimumScaleFactor(0.84)

      GeometryReader { g in
        let width = g.size.width
        ZStack(alignment: .leading) {
          Capsule()
            .fill(Color.primary.opacity(dark ? 0.11 : 0.085))
            .frame(height: 5.5)
          Capsule()
            .fill(
              warning
                ? LinearGradient(
                  colors: [amber.opacity(0.85), amber], startPoint: .leading, endPoint: .trailing)
                : gradient
            )
            .frame(width: max(fillFraction > 0 ? 5.5 : 0, width * fillFraction), height: 5.5)
            .animation(
              WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion),
              value: fillFraction
            )

          if let pace = bar.allowance?.windowPace, !expired {
            let expectedLeft = max(0, min(1, 1 - pace.expectedUsedPercent / 100))
            let markerColor: Color = pace.stage.isDeficit
              ? amber
              : (dark ? Color.white.opacity(0.92) : Color.primary.opacity(0.75))
            Capsule()
              .fill(markerColor)
              .frame(width: 2, height: hovering ? 10.5 : 9.5)
              .shadow(color: Color.black.opacity(dark ? 0.45 : 0.18), radius: 1, y: 0.5)
              .offset(x: max(0, min(width - 2, (width - 2) * expectedLeft)))
              .animation(
                WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion),
                value: expectedLeft
              )
              .animation(WumiMotion.micro, value: hovering)
          }
        }
        .frame(height: 10.5)
      }
      .frame(height: 9.5)
    }
    .padding(.horizontal, 4)
    .padding(.vertical, 0.5)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(Color.primary.opacity(hovering ? (dark ? 0.045 : 0.035) : 0))
    )
    .padding(.horizontal, -4)
    .animation(WumiMotion.micro, value: hovering)
    .onHover { hovering = $0 }
    .help(
      (bar.groupTitle.map { $0 + " · " } ?? "") + bar.label
        + " · 剩余 " + left.formatted(.number.precision(.fractionLength(0...1))) + "%"
    )
  }
}

private struct DeliveryFileRow: View {
  let item: Delivery
  let binding: AgentBinding
  @ObservedObject var center: ActivityCenter
  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var reviewState: String { center.review(item) }
  private var reviewColor: Color {
    switch reviewState {
    case "已验收": return emerald
    case "需修改": return crimson
    default: return amber
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    let accepted = reviewState == "已验收"
    HStack(spacing: 6) {
      Button {
        center.perform("预览", item, binding)
      } label: {
        HStack(spacing: 6.5) {
          Image(
            nsImage: NSWorkspace.shared.icon(
              for: UTType(filenameExtension: (item.path as NSString).pathExtension) ?? .data)
          )
          .resizable()
          .frame(width: 16, height: 16)
          Text((item.path as NSString).lastPathComponent)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("预览 " + item.path)

      StatusPill(text: reviewState, color: reviewColor, emphasized: reviewState != "已验收")
        .animation(
          WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: reviewState)

      HStack(spacing: 2) {
        rowAction(symbol: "folder", label: "定位", tint: nil) {
          center.perform("定位", item, binding)
        }
        rowAction(symbol: "tray.and.arrow.down", label: "中转", tint: nil) {
          center.perform("中转", item, binding)
        }
        rowAction(
          symbol: accepted ? "checkmark.circle.fill" : "checkmark.circle",
          label: "已验收",
          tint: accepted ? emerald : nil
        ) {
          center.perform("已验收", item, binding)
        }
      }
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 3)
    .background(
      RoundedRectangle(cornerRadius: 7.5, style: .continuous)
        .fill(Color.primary.opacity(hovering ? (dark ? 0.085 : 0.06) : 0))
    )
    .animation(WumiMotion.micro, value: hovering)
    .onHover { hovering = $0 }
    .contextMenu {
      if let previous = center.previous(item) {
        Button("查看上一版") { center.perform("历史预览", previous, binding) }
      }
      Button("需修改") { center.perform("需修改", item, binding) }
    }
  }

  private func rowAction(symbol: String, label: String, tint: Color?, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11.5, weight: tint != nil ? .semibold : .regular))
        .foregroundStyle(tint ?? .secondary)
        .contentTransition(.symbolEffect(.replace))
        .frame(width: 22, height: 22)
    }
    .buttonStyle(
      WumiInteractiveButtonStyle(cornerRadius: 6, hoverOpacity: 0.11, pressOpacity: 0.18, pressScale: 0.92))
    .help(label)
    .accessibilityLabel(label)
  }
}

/// AgentBar-inspired task & delivery row with left-edge status rail and micro-interactions.
private struct AgentTasks: View {
  let group: AgentWorkPresentation.Group
  @ObservedObject var center: ActivityCenter
  @ObservedObject private var library = NamedWorkspaceLibrary.shared
  @State private var showHistory = false

  var body: some View {
    VStack(spacing: 5) {
      ForEach(group.active) { session in card(session) }
      if group.history.count > 1 {
        AgentHistoryDisclosure(count: group.history.count, expanded: $showHistory) {
          ForEach(group.history) { session in card(session) }
        }
      } else if let session = group.history.first { card(session) }
    }
  }

  private func card(_ session: AgentSessionViewModel) -> some View {
    let name = session.projectDirectory == nil
      ? library.workspaces.first { $0.id == session.binding?.project }?.name : nil
    return AgentSessionCard(session: session, title: name ?? session.title, center: center) {
      if let binding = session.binding {
        if session.deliveries.isEmpty {
          if center.ledger.history.contains(where: { $0.binding == binding.id }) {
            Text("当前交付不可用 · 可从右上菜单查看历史记录")
              .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.horizontal, 8)
          }
        } else {
          ForEach(session.deliveries) { item in
            DeliveryFileRow(item: item, binding: binding, center: center)
          }
        }
      }
    }
  }
}

private struct AgentSection: View {
  let report: UsageReport
  let group: AgentWorkPresentation.Group?
  let center: ActivityCenter
  @State private var hoveringCard = false
  @ObservedObject private var usage = UsageDashboard.shared
  @Environment(\.colorScheme) private var colorScheme

  private var displayBars: [QuotaBarItem] {
    if !report.quotaBars.isEmpty { return report.quotaBars }
    return report.windows.map { w in
      QuotaBarItem(
        id: w.id,
        groupTitle: nil,
        label: w.id,
        remaining: w.latest.left,
        reset: w.reset,
        allowance: w,
        groupKind: .standard
      )
    }
  }

  private struct BarGroup: Identifiable {
    let id: String
    let title: String?
    let kind: QuotaBarItem.GroupKind
    let bars: [QuotaBarItem]
  }

  private var groupedBars: [BarGroup] {
    let bars = displayBars
    let hasMultipleGroups = Set(bars.compactMap(\.groupTitle)).count > 1
    guard hasMultipleGroups else {
      return bars.isEmpty ? [] : [BarGroup(id: "all", title: nil, kind: bars[0].groupKind, bars: bars)]
    }
    var order: [String] = []
    var dict: [String: (QuotaBarItem.GroupKind, [QuotaBarItem])] = [:]
    for b in bars {
      let key = b.groupTitle ?? "默认"
      if dict[key] == nil {
        order.append(key)
        dict[key] = (b.groupKind, [b])
      } else {
        dict[key]?.1.append(b)
      }
    }
    return order.compactMap { key in
      guard let entry = dict[key] else { return nil }
      return BarGroup(id: key, title: key, kind: entry.0, bars: entry.1)
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    let groups = groupedBars

    VStack(alignment: .leading, spacing: 7.5) {
      // MARK: Provider Header (Borderless pixel logo + clean title + compact cost pill)
      HStack(spacing: 8) {
        AgentLiveMascot(provider: report.provider, dominantState: group?.dominant, height: 20)

        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text(report.provider.rawValue)
              .font(.system(size: 13.5, weight: .semibold))
              .foregroundStyle(.primary)

            if report.provider == .gravity {
              gravityStatusIndicator
            }
          }
          if let balance = report.balance {
            HStack(spacing: 4) {
              Text("账户余额")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
              Text(balance)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(emerald)
                .monospacedDigit()
            }
          }
        }

        Spacer(minLength: 4)

        if report.hasTotals || report.estimatedUSD != nil {
          HStack(spacing: 4.5) {
            if report.hasTotals {
              Text(compactUsage(report.totals.total))
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .help("今日 " + report.totals.total.formatted() + " tokens")
            }
            if report.hasTotals && report.estimatedUSD != nil {
              Text("·")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
            if let cost = report.estimatedUSD {
              Text("≈" + priceText(cost))
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .help("按 API 公开价估算，不代表实际账单")
            }
          }
          .padding(.horizontal, 7.5)
          .padding(.vertical, 3)
          .background(
            Capsule()
              .fill(Color.primary.opacity(dark ? 0.07 : 0.05))
          )
        }
      }

      if groups.isEmpty && report.balance == nil
        && !(report.provider == .gravity && usage.agy != nil)
      {
        HStack(spacing: 6) {
          Image(systemName: "waveform.path.ecg")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
          Text("无额度读数 · 检查登录或本地数据源")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
      }

      // MARK: Quota Bars (All pools directly visible, grouped cleanly for Antigravity Gemini vs Claude/GPT)
      if !groups.isEmpty {
        VStack(alignment: .leading, spacing: 5.5) {
          ForEach(groups) { group in
            VStack(alignment: .leading, spacing: 4) {
              if let title = group.title {
                HStack(spacing: 5) {
                  Circle()
                    .fill(group.kind == .claudeGPT ? claudeGPTInk : report.provider.ink)
                    .frame(width: 5, height: 5)
                  Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                }
                .padding(.top, group.id == groups.first?.id ? 0 : 1.5)
              }
              ForEach(group.bars) { bar in
                QuotaBarLine(
                  bar: bar,
                  providerTint: report.provider.ink,
                  providerGradient: report.provider.barGradient,
                  now: Date()
                )
              }
            }
          }
        }
      }

      // MARK: Active Agent Tasks & Deliveries
      if let group { AgentTasks(group: group, center: center) }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 9.5)
    .background(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(
          dark
            ? Color.white.opacity(hoveringCard ? 0.068 : 0.05)
            : Color.white.opacity(hoveringCard ? 0.68 : 0.54)
        )
    )
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(
          dark
            ? Color.white.opacity(hoveringCard ? 0.13 : 0.085)
            : Color.black.opacity(hoveringCard ? 0.10 : 0.065),
          lineWidth: 0.6
        )
    )
    .animation(WumiMotion.micro, value: hoveringCard)
    .onHover { hoveringCard = $0 }
  }

  @ViewBuilder
  private var gravityStatusIndicator: some View {
    let dark = colorScheme == .dark
    if usage.agyBusy {
      ProgressView()
        .controlSize(.mini)
        .scaleEffect(0.62)
        .help("正在同步 Antigravity 额度")
    } else if let issue = usage.agyIssue {
      Button {
        usage.refresh(force: true)
      } label: {
        HStack(spacing: 3) {
          Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 8.5))
          Text(issue).font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(amber)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(amber.opacity(dark ? 0.16 : 0.12)))
      }
      .buttonStyle(
        WumiInteractiveButtonStyle(cornerRadius: 9, hoverOpacity: 0.10, pressOpacity: 0.16, pressScale: 0.96))
      .help("点击重新同步 Antigravity 额度")
    }
  }
}

struct ActivityView: View {
  var maximumSize = CGSize(width: 1200, height: 900)
  var sizeChanged: (CGSize) -> Void = { _ in }
  @ObservedObject var center = ActivityCenter.shared
  @ObservedObject var usage = UsageDashboard.shared
  @State private var show3DChart = false
  @State private var hoveringHero = false
  @State private var refreshSpinTick = 0
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let dark = colorScheme == .dark
    let daily = usage.reports.filter {
      $0.hasTotals && ($0.provider == .codex || $0.provider == .gravity)
    }
    let tokens = daily.reduce(0) { $0 + $1.totals.total }
    let cost = daily.compactMap(\.estimatedUSD).reduce(0, +)
    let hasCost = daily.contains { $0.estimatedUSD != nil }
    let output = daily.reduce(0) { $0 + $1.totals.output }
    let cache = daily.reduce(0) { $0 + $1.totals.cached }
    let directInput = max(0, tokens - output - cache)
    let work = center.work.presentation
    let isRefreshing = usage.loading || usage.agyBusy

    ActivityPanelLayout(limit: maximumSize) {
      // MARK: Clean Top Header (No timestamp clutter)
      HStack(spacing: 8) {
        HStack(spacing: 7) {
          Text("Wumi")
            .font(.system(size: 15, weight: .bold, design: .rounded))
          AgentHeaderStatusChips(summary: work.summary)
        }

        Spacer(minLength: 4)

        HStack(spacing: 3) {
          Button {
            refreshSpinTick &+= 1
            usage.refresh(force: true)
            center.refresh()
          } label: {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(isRefreshing ? Color.accentColor : .secondary)
              .symbolEffect(.rotate, value: reduceMotion ? 0 : refreshSpinTick)
              .frame(width: 26, height: 26)
              .contentShape(Circle())
          }
          .buttonStyle(
            WumiInteractiveButtonStyle(cornerRadius: 13, hoverOpacity: 0.09, pressOpacity: 0.16, pressScale: 0.93))
          .help("刷新用量与任务状态")

          Button { center.projectLinks.showManager() } label: {
            CircleMenuIcon(symbol: "folder.badge.plus", size: 26, fontSize: 13)
          }
          .buttonStyle(.plain)
          .help("管理项目关联 · 添加项目或父目录")
          .accessibilityLabel("管理项目关联")
          .accessibilityIdentifier("AgentProjects.Manage")

          Menu {
            Button("管理项目关联…") { center.projectLinks.showManager() }
            Divider()
            Text("自动读取用量与额度")
            ForEach(LocalAgentMeters.additional, id: \.self) { p in
              Button((usage.active.contains(p) ? "✓  " : "    ") + p.rawValue) { usage.toggle(p) }
            }
            Divider()
            Button("关闭 Agent 活动") { center.toggle() }
          } label: {
            CircleMenuIcon(symbol: "slider.horizontal.3", size: 26, fontSize: 12)
          }
          .menuStyle(.button)
          .buttonStyle(.plain)
          .menuIndicator(.hidden)
          .fixedSize()
          .help("管理自动读取与任务来源")

          Button {
            StatusItemController.shared.hide()
          } label: {
            Image(systemName: "xmark")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(width: 26, height: 26)
              .contentShape(Circle())
          }
          .buttonStyle(
            WumiInteractiveButtonStyle(cornerRadius: 13, hoverOpacity: 0.09, pressOpacity: 0.16, pressScale: 0.93))
          .keyboardShortcut(.cancelAction)
          .help("收起")
        }
      }
      .padding(.horizontal, 15)
      .padding(.top, 11)
      .padding(.bottom, 7)

      VStack(alignment: .leading, spacing: 0) {
        // MARK: Hero Summary Card + Syrtis 3D Daily Token Bar Chart Dropdown
        VStack(alignment: .leading, spacing: 7) {
          Button {
            WumiMotion.withPreferredAnimation(WumiMotion.snappy, reduceMotion: reduceMotion) {
              show3DChart.toggle()
            }
          } label: {
            HStack(spacing: 12) {
              metric("今日 Tokens", daily.isEmpty ? "—" : tokens.formatted())
              Rectangle()
                .fill(Theme.hairline(dark: dark))
                .frame(width: 0.75, height: 30)
              metric("API 估值", hasCost ? priceText(cost) : "—")
              VStack(spacing: 2) {
                Image(systemName: "cube.fill")
                  .font(.system(size: 9.5, weight: .medium))
                  .foregroundStyle(
                    show3DChart || hoveringHero
                      ? Color.accentColor
                      : Color(nsColor: .tertiaryLabelColor)
                  )
                Image(systemName: "chevron.down")
                  .font(.system(size: 9, weight: .semibold))
                  .foregroundStyle(
                    show3DChart || hoveringHero
                      ? Color.accentColor
                      : Color(nsColor: .tertiaryLabelColor)
                  )
                  .rotationEffect(.degrees(show3DChart ? 180 : 0))
              }
              .frame(width: 24, height: 28)
              .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                  .fill(
                    show3DChart
                      ? Color.accentColor.opacity(dark ? 0.16 : 0.12)
                      : Color.primary.opacity(hoveringHero ? (dark ? 0.08 : 0.06) : 0)
                  )
              )
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("点击展开 Syrtis 风格每日 3D Token 统计图")

          tokenCompositionBar(
            direct: directInput,
            cached: cache,
            output: output,
            total: tokens,
            dark: dark
          )

          HStack(spacing: 0) {
            legendItem(
              "输入", color: Color(nsColor: .systemTeal),
              value: daily.isEmpty ? "—" : compactUsage(directInput))
            Spacer(minLength: 6)
            legendItem(
              "缓存", color: Color(red: 0.48, green: 0.47, blue: 0.95),
              value: daily.isEmpty ? "—" : compactUsage(cache))
            Spacer(minLength: 6)
            legendItem("输出", color: amber, value: daily.isEmpty ? "—" : compactUsage(output))
          }

          if show3DChart {
            TokenChart3DView(points: usage.dailyHistory)
              .padding(.top, 2)
              .transition(.opacity.combined(with: .move(edge: .top)))
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(
              dark
                ? Color.white.opacity(hoveringHero ? 0.075 : 0.055)
                : Color.white.opacity(hoveringHero ? 0.74 : 0.62)
            )
        )
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(
              dark
                ? Color.white.opacity(hoveringHero || show3DChart ? 0.15 : 0.09)
                : Color.black.opacity(hoveringHero || show3DChart ? 0.11 : 0.07),
              lineWidth: 0.6
            )
        )
        .animation(WumiMotion.micro, value: hoveringHero)
        .onHover { hoveringHero = $0 }
        .padding(.horizontal, 13)

        if let banner = center.work.banner {
          AgentTransitionToast(banner: banner, onJump: { center.openSession(banner.sessionID) },
            onDismiss: { center.work.banner = nil })
            .id(banner.id)
            .padding(.horizontal, 13)
            .padding(.top, 6)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
        }
        if !center.message.isEmpty {
          HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(amber)
            Text(center.message)
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(amber)
              .lineLimit(2)
            Spacer(minLength: 2)
            Button {
              WumiMotion.withPreferredAnimation(WumiMotion.quick, reduceMotion: reduceMotion) {
                center.message = ""
              }
            } label: {
              Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(amber.opacity(0.8))
                .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .fill(amber.opacity(dark ? 0.14 : 0.11))
          )
          .padding(.horizontal, 14)
          .padding(.top, 6)
          .transition(.opacity.combined(with: .move(edge: .top)))
        }
      }
      .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: center.work.banner?.id)

      if usage.reports.isEmpty {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("正在读取本机 Agent 记录…")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
      } else {
        ForEach(usage.reports, id: \.provider) { report in
          AgentSection(report: report, group: work.providers[report.provider], center: center)
            .padding(.horizontal, 13)
        }
      }
    }
    .modifier(ActivityPanelFit(limit: maximumSize, changed: sizeChanged))
    .font(.system(size: 12))
    .background {
      WumiGlassSurface(
        shape: RoundedRectangle(cornerRadius: 20, style: .continuous),
        fallbackMaterial: .hudWindow
      )
    }
    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .strokeBorder(
          LinearGradient(
            colors: dark
              ? [Color.white.opacity(0.22), Color.white.opacity(0.07), Color.white.opacity(0.04)]
              : [Color.white.opacity(0.80), Color.black.opacity(0.08), Color.black.opacity(0.06)],
            startPoint: .top,
            endPoint: .bottom
          ),
          lineWidth: 0.75
        )
        .allowsHitTesting(false)
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func metric(_ name: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 2.5) {
      Text(name)
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 21, weight: .semibold, design: .rounded))
        .foregroundStyle(.primary)
        .monospacedDigit()
        .contentTransition(.numericText())
        .lineLimit(1)
        .minimumScaleFactor(0.76)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func tokenCompositionBar(
    direct: Int, cached: Int, output: Int, total: Int, dark: Bool
  ) -> some View {
    GeometryReader { g in
      let w = g.size.width
      let sum = max(1, total)
      let dW = total > 0 ? max(direct > 0 ? 3 : 0, w * CGFloat(direct) / CGFloat(sum)) : 0
      let cW = total > 0 ? max(cached > 0 ? 3 : 0, w * CGFloat(cached) / CGFloat(sum)) : 0
      let oW = total > 0 ? max(output > 0 ? 3 : 0, w * CGFloat(output) / CGFloat(sum)) : 0
      let scale = (dW + cW + oW) > w ? w / max(1, dW + cW + oW) : 1
      ZStack(alignment: .leading) {
        Capsule()
          .fill(Color.primary.opacity(dark ? 0.09 : 0.075))
        if total > 0 {
          HStack(spacing: 1.5) {
            if direct > 0 {
              Capsule()
                .fill(Color(nsColor: .systemTeal))
                .frame(width: max(2, dW * scale - 1))
            }
            if cached > 0 {
              Capsule()
                .fill(Color(red: 0.48, green: 0.47, blue: 0.95))
                .frame(width: max(2, cW * scale - 1))
            }
            if output > 0 {
              Capsule()
                .fill(amber)
                .frame(width: max(2, oW * scale - 1))
            }
          }
          .animation(
            WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion), value: total)
        }
      }
    }
    .frame(height: 3.5)
  }

  private func legendItem(_ title: String, color: Color, value: String) -> some View {
    HStack(spacing: 4.5) {
      Circle()
        .fill(color.opacity(0.9))
        .frame(width: 5, height: 5)
      Text(title)
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 10.5, weight: .medium, design: .rounded))
        .foregroundStyle(.primary.opacity(0.82))
        .monospacedDigit()
        .contentTransition(.numericText())
    }
  }
}
