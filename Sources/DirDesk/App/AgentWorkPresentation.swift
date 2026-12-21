import AppKit
import DirDeskCore
import SwiftUI

enum AgentWorkState: String, Sendable, CaseIterable {
  case failed = "失败"
  case waiting = "等我处理"
  case running = "进行中"
  case completed = "刚刚完成"
  case stale = "响应停滞"
  case cancelled = "已中断"
  case ended = "已结束"
  case idle = "空闲"
  case unknown = "状态未知"

  var sortRank: Int {
    switch self {
    case .failed: 0
    case .waiting: 1
    case .running: 2
    case .completed: 3
    case .stale: 4
    case .cancelled: 5
    case .ended: 6
    case .idle: 7
    case .unknown: 8
    }
  }
  var isPrimaryAttention: Bool { sortRank <= 4 || self == .unknown }
}

enum AgentStateConfidence { case verified, inferred }

struct AgentSessionViewModel: Identifiable, Equatable {
  struct ID: Hashable, Codable, Sendable {
    let source: AgentBinding.Source
    let session: UUID
  }
  let id: ID
  let binding: AgentBinding?
  let projectDirectory: URL?
  let title: String
  let sessionName: String?
  var discriminator: String?
  let state: AgentWorkState
  let confidence: AgentStateConfidence
  let detailText: String?
  let startedAt: Date?
  let updatedAt: Date?
  let turn: String?
  let deliveries: [Delivery]
  let pendingReviewCount: Int

  var sessionLabel: String {
    (sessionName ?? "未命名会话") + (discriminator.map { " · #" + $0 } ?? "")
  }
  var fullTitle: String { title + " · " + sessionLabel }
  var provider: UsageProvider { id.source == .codex ? .codex : .gravity }
  var hasPendingDeliveries: Bool { pendingReviewCount > 0 }
  var staysExpanded: Bool { state.isPrimaryAttention || hasPendingDeliveries }
  var canDeepLink: Bool { id.source == .codex }
  var durationSeconds: TimeInterval? {
    guard let startedAt, let updatedAt, updatedAt >= startedAt else { return nil }
    return updatedAt.timeIntervalSince(startedAt)
  }
}

struct AgentWorkSummary: Equatable {
  var failedCount = 0, waitingCount = 0, runningCount = 0, justCompletedCount = 0,
    pendingReviewCount = 0
  func badge(burst: Bool, compact: Bool) -> MenuBarActivityVisual.BadgeKind {
    if failedCount > 0 { return .failed }
    if waitingCount > 0 { return .waiting }
    if burst { return .justCompleted }
    return pendingReviewCount > 0 && !compact ? .pendingReview : .none
  }
  var attentionCount: Int { failedCount + waitingCount + pendingReviewCount }
  mutating func add(_ session: AgentSessionViewModel) {
    switch session.state {
    case .failed: failedCount += 1
    case .waiting: waitingCount += 1
    case .running: runningCount += 1
    case .completed: justCompletedCount += 1
    default: break
    }
    pendingReviewCount += session.pendingReviewCount
  }
  var description: String {
    [
      (failedCount, "项失败"), (waitingCount, "项等我处理"), (runningCount, "项进行中"),
      (justCompletedCount, "项刚完成"), (pendingReviewCount, "个待验收交付"),
    ]
    .compactMap { $0 > 0 ? "\($0) \($1)" : nil }.joined(separator: "，")
  }
}

struct AgentTransitionBanner: Identifiable, Equatable {
  enum Kind { case completed, failed, waiting }
  let id = UUID()
  let sessionID: AgentSessionViewModel.ID
  let kind: Kind
  var title: String
  let detail: String?
}

struct AgentWorkPresentation {
  typealias Session = AgentSessionViewModel
  struct Group {
    var active = [Session]()
    var history = [Session]()
    var dominant: AgentWorkState? { active.first?.state ?? history.first?.state }
  }
  struct Project: Equatable {
    var sessions = [Session]()
    var pending = false
    var tooltip = ""
  }
  var sessions = [Session]()
  var summary = AgentWorkSummary()
  var providers = [UsageProvider: Group]()
  var projects = [UUID: Project]()
  var files = [URL: [(Session, Delivery)]]()
  var byID = [Session.ID: Session]()
  var bindings = [AgentBinding]()

  init(_ input: [Session] = []) {
    sessions = input.sorted { lhs, rhs in
      if lhs.state != rhs.state { return lhs.state.sortRank < rhs.state.sortRank }
      return (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
    }
    // Resolve duplicate names once per snapshot, never on an animation tick.
    var occurrences = [String: Int]()
    for session in sessions {
      if let name = session.sessionName { occurrences[name, default: 0] += 1 }
    }
    for index in sessions.indices {
      let session = sessions[index]
      if session.sessionName.map({ occurrences[$0] == 1 }) != true {
        sessions[index].discriminator = String(session.id.session.uuidString.suffix(8))
      }
    }
    for session in sessions {
      byID[session.id] = session
      summary.add(session)
      if session.staysExpanded {
        providers[session.provider, default: Group()].active.append(session)
      } else {
        providers[session.provider, default: Group()].history.append(session)
      }
      guard let binding = session.binding else { continue }
      bindings.append(binding)
      if let id = binding.project {
        projects[id, default: Project()].sessions.append(session)
        if session.hasPendingDeliveries { projects[id]?.pending = true }
        let label = session.projectDirectory.map { $0.lastPathComponent + " · " } ?? ""
        projects[id]?.tooltip += "\n\(label)\(session.provider.rawValue) · \(session.sessionLabel) · \(session.state.rawValue)"
        if session.hasPendingDeliveries {
          projects[id]?.tooltip += " · \(session.pendingReviewCount) 待验收"
        }
      }
      for item in session.deliveries {
        files[item.url(root: binding.root).standardizedFileURL, default: []].append((session, item))
      }
    }
  }
}

/// One lifecycle per provider and native session, independent of binding or project changes.
struct AgentWorkTimeline {
  typealias Session = AgentSessionViewModel
  private struct Event: Equatable {
    let phase: AgentSnapshot.Phase
    let turn: String?
    let stamp: Date?
  }
  private var acknowledged = [Session.ID: Event]()
  private var completed = [Session.ID: Date]()
  private var previous = [Session.ID: AgentSnapshot]()
  private var observedStart = [Session.ID: Date]()
  private(set) var deadline: Date?
  private(set) var arrivals = Set<Session.ID>()
  private var initialized = false

  mutating func acknowledge(_ session: Session) {
    guard let raw = previous[session.id], raw.timestamp == session.updatedAt,
      raw.turn == session.turn, session.state == .failed || session.state == .completed
    else { return }
    acknowledged[session.id] = Event(phase: raw.phase, turn: raw.turn, stamp: raw.timestamp)
  }

  mutating func project(
    _ readings: [AgentReading], reviews: [String: String],
    lastConfirmed: [UUID: Date], now: Date = Date()
  ) -> [Session] {
    deadline = nil
    arrivals.removeAll(keepingCapacity: true)
    let keys = Set(readings.map(\.id))
    completed = completed.filter { keys.contains($0.key) }
    previous = previous.filter { keys.contains($0.key) }
    observedStart = observedStart.filter { keys.contains($0.key) }
    acknowledged = acknowledged.filter { keys.contains($0.key) }
    defer { initialized = true }
    return readings.compactMap { reading in
      let id = reading.id
      let raw = reading.status
      let binding = reading.binding
      let old = previous.updateValue(raw, forKey: id)
      if raw.phase == .unknown && binding == nil { return nil }
      let event = Event(phase: raw.phase, turn: raw.turn, stamp: raw.timestamp)
      let read = acknowledged[id] == event
      let changed = old?.phase != raw.phase || old?.turn != raw.turn
      let recent = raw.timestamp.map { (-30..<300).contains(now.timeIntervalSince($0)) } ?? false
      var state: AgentWorkState
      var inferred = raw.inferred
      var detail = raw.detail
      var start = raw.startedAt
      if raw.phase == .running && id.source == .gravity {
        if changed { observedStart[id] = raw.timestamp ?? now }
        start = observedStart[id]
        inferred = true
      }
      if changed && raw.phase != .unknown { completed[id] = nil }
      switch raw.phase {
      case .running:
        if let active = raw.heartbeat ?? raw.timestamp, active <= now.addingTimeInterval(30) {
          let expiry = active.addingTimeInterval(300)
          if expiry > now {
            state = .running
            deadline = min(expiry, deadline ?? expiry)
            detail = raw.heartbeat == nil ? "正在执行任务" : "正在处理本轮任务"
          } else {
            state = .stale
            inferred = true
            detail = "超过 5 分钟没有进度更新，可回到应用确认"
          }
        } else {
          state = .unknown
        }
      case .waiting: state = .waiting
      case .failed:
        state = read ? .ended : .failed
        if read { detail = "失败告警已忽略" }
      case .cancelled: state = .cancelled
      case .unknown: state = .unknown
      case .ended, .idle:
        let gravity = raw.phase == .idle
        if gravity, old?.phase == .running, recent, let stamp = raw.timestamp,
          stamp >= (old?.timestamp ?? .distantPast)
        {
          completed[id] = stamp
        }
        let finish = gravity ? completed[id] : raw.timestamp
        if !read, let finish, recent, finish.addingTimeInterval(300) > now {
          state = .completed
          inferred = gravity
          if gravity { start = observedStart[id] }
          let expiry = finish.addingTimeInterval(300)
          deadline = min(expiry, deadline ?? expiry)
          detail =
            reading.deliveries.isEmpty
            ? (gravity ? "会话已转为空闲" : "本轮任务已结束")
            : "\(reading.deliveries.count) 个交付文件"
        } else {
          state = gravity ? .idle : .ended
        }
      }
      if initialized && changed && old?.phase != .unknown && (old != nil || recent)
        && (state == .failed || state == .waiting || (state == .completed && recent))
      {
        arrivals.insert(id)
      }
      let pending = reading.deliveries.count { (reviews[$0.id] ?? "待验收") == "待验收" }
      let name =
        reading.projectDirectory?.lastPathComponent ?? binding?.alias ?? binding?.root.lastPathComponent ?? reading.location
        ?? String(id.session.uuidString.suffix(8))
      return Session(
        id: id, binding: binding, projectDirectory: reading.projectDirectory, title: name, sessionName: reading.sessionName,
        state: state, confidence: inferred ? .inferred : .verified, detailText: detail,
        startedAt: start, updatedAt: raw.timestamp ?? binding.flatMap { lastConfirmed[$0.id] },
        turn: raw.turn, deliveries: reading.deliveries, pendingReviewCount: pending)
    }
  }
}

struct MenuBarActivityVisual: Equatable, Sendable {
  enum BadgeKind: Equatable, Sendable {
    case none
    case pendingReview
    case justCompleted
    case waiting
    case failed
  }

  let tightestRemaining: Double?
  let working: Bool
  let badge: BadgeKind
  /// 0...23 orbital & pulse phase driven by `StatusItemController`'s timer.
  let phase: Int
  /// 0.0...1.0 transient progress for the 6-second completion burst (nil when inactive).
  let completionBurstProgress: Double?
}

// MARK: - Semantic Visual Palette Helper

enum AgentStateVisuals {
  static let crimson = Color(nsColor: .systemRed)
  static let amber = Color(nsColor: .systemOrange)
  static let emerald = Color(nsColor: .systemGreen)
  static let mint = Color(red: 0.14, green: 0.78, blue: 0.50)
  static let infoBlue = Color(nsColor: .systemBlue)

  // Keep saturated highlights for glyphs and rails, with stronger text contrast on glass.
  static func ink(_ state: AgentWorkState, dark: Bool) -> Color {
    switch state {
    case .failed:
      return dark
        ? Color(red: 1, green: 0.51, blue: 0.48) : Color(red: 0.72, green: 0.12, blue: 0.12)
    case .waiting, .stale:
      return dark
        ? Color(red: 1, green: 0.74, blue: 0.32) : Color(red: 0.58, green: 0.30, blue: 0.02)
    case .running:
      return dark
        ? Color(red: 0.4, green: 0.89, blue: 0.51) : Color(red: 0.04, green: 0.45, blue: 0.17)
    case .completed:
      return dark
        ? Color(red: 0.34, green: 0.89, blue: 0.65) : Color(red: 0.02, green: 0.42, blue: 0.31)
    default: return color(for: state)
    }
  }

  static func color(for state: AgentWorkState) -> Color {
    switch state {
    case .failed: return crimson
    case .waiting: return amber
    case .running: return emerald
    case .completed: return mint
    case .stale: return amber.opacity(0.82)
    case .cancelled, .ended, .unknown: return .secondary
    case .idle: return Color(nsColor: .tertiaryLabelColor)
    }
  }

  static func symbolName(for state: AgentWorkState) -> String? {
    switch state {
    case .failed: return "exclamationmark.circle.fill"
    case .waiting: return "hand.raised.fill"
    case .running: return nil  // Uses animated AgentPulseDot
    case .completed: return "checkmark.circle.fill"
    case .stale: return "clock.badge.exclamationmark"
    case .cancelled: return "stop.circle"
    case .ended: return "checkmark"
    case .unknown: return "questionmark.circle"
    case .idle: return nil
    }
  }

  static func formatElapsed(_ seconds: TimeInterval) -> String {
    let total = Int(min(1e12, max(0, seconds)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 { return String(format: "%dh %02dm", h, m) }
    return String(format: "%02d:%02d", m, s)
  }

  static func formatRelativeTime(_ date: Date, now: Date = Date()) -> String {
    let delta = max(0, now.timeIntervalSince(date))
    if delta < 60 { return "刚刚" }
    if delta < 3600 { return "\(Int(delta / 60))分钟前" }
    return date.formatted(
      date: Calendar.current.isDateInToday(date) ? .omitted : .numeric, time: .shortened)
  }
}
