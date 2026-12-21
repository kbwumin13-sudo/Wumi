import AppKit
import DirDeskCore
import SwiftUI

// MARK: - 1. Breathing Pulse Dot

struct AgentPulseDot: View {
  let color: Color
  var size: CGFloat = 6.5
  var animated: Bool = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      if animated && !reduceMotion {
        AgentPulseHalo(color: color, diameter: size)
          .frame(width: size * 2.25, height: size * 2.25)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      Circle()
        .fill(color)
        .frame(width: size, height: size)
    }
    .frame(width: size, height: size)
  }
}

/// Animate the halo in the compositor without re-laying out the workspace
/// hosting view on every frame of a long-running session.
private struct AgentPulseHalo: NSViewRepresentable {
  let color: Color
  let diameter: CGFloat

  final class HaloView: NSView {
    let halo = CALayer()
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  func makeNSView(context: Context) -> HaloView {
    let view = HaloView(frame: .zero)
    view.wantsLayer = true
    view.layer?.addSublayer(view.halo)
    let scale = CABasicAnimation(keyPath: "transform.scale")
    scale.fromValue = 1.0
    scale.toValue = 2.25
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0.48
    fade.toValue = 0
    let pulse = CAAnimationGroup()
    pulse.duration = 1.55
    scale.duration = pulse.duration
    fade.duration = pulse.duration
    pulse.animations = [scale, fade]
    pulse.repeatCount = .infinity
    pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
    view.halo.add(pulse, forKey: "pulse")
    return view
  }

  func updateNSView(_ view: HaloView, context: Context) {
    let center = diameter * 2.25 / 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    view.halo.position = CGPoint(x: center, y: center)
    view.halo.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
    view.halo.cornerRadius = diameter / 2
    view.halo.backgroundColor = NSColor(color).cgColor
    CATransaction.commit()
  }
}

// MARK: - 2. Left-Edge Semantic Status Rail (with subtle active shimmer)

struct AgentStateRail: View {
  let state: AgentWorkState
  let hasPendingReview: Bool
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var baseColor: Color {
    let dark = colorScheme == .dark
    switch state {
    case .failed: return AgentStateVisuals.crimson
    case .waiting: return AgentStateVisuals.amber
    case .running: return AgentStateVisuals.emerald
    case .completed: return AgentStateVisuals.mint
    case .stale: return AgentStateVisuals.amber.opacity(0.68)
    case .cancelled, .ended, .idle, .unknown:
      return hasPendingReview
        ? AgentStateVisuals.infoBlue
        : Color.primary.opacity(dark ? 0.16 : 0.12)
    }
  }

  var body: some View {
    Group {
      if state == .running && !reduceMotion {
        AgentScanningRail(color: baseColor)
      } else if state == .stale {
        GeometryReader { geo in
          Path { line in
            line.move(to: CGPoint(x: 1.25, y: 0))
            line.addLine(to: CGPoint(x: 1.25, y: geo.size.height))
          }.stroke(baseColor, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 4]))
        }
      } else {
        Capsule().fill(baseColor)
      }
    }
    .frame(width: 2.5)
  }
}

private struct AgentScanningRail: View {
  let color: Color
  @State private var down = false
  var body: some View {
    Capsule().fill(color.opacity(0.48))
      .overlay {
        GeometryReader { geo in
          Capsule().fill(color).frame(height: geo.size.height * 0.42)
            .offset(y: down ? geo.size.height * 0.58 : 0)
            .animation(.easeInOut(duration: 1.3).repeatForever(), value: down)
        }
      }
      .onAppear { down = true }
  }
}

// MARK: - 3. Unified Semantic State Badge

struct AgentStateBadge: View {
  let state: AgentWorkState
  var confidence: AgentStateConfidence = .verified
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let dark = colorScheme == .dark
    let tint = AgentStateVisuals.color(for: state)
    let emphasized =
      state == .failed || state == .waiting || state == .running || state == .completed

    HStack(spacing: 3.5) {
      if let symbol = AgentStateVisuals.symbolName(for: state) {
        Image(systemName: symbol)
          .font(.system(size: 8.5, weight: .semibold))
          .symbolEffect(
            .bounce, options: .nonRepeating,
            value: reduceMotion ? nil : (state == .completed ? state : nil))
      }
      Text(state.rawValue)
        .font(.system(size: 10, weight: emphasized ? .semibold : .medium))
      if confidence == .inferred && state.isPrimaryAttention {
        Circle()
          .strokeBorder(tint.opacity(0.8), lineWidth: 1)
          .frame(width: 4, height: 4)
      }
    }
    .foregroundStyle(AgentStateVisuals.ink(state, dark: dark))
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(
      Capsule()
        .fill(tint.opacity(emphasized ? (dark ? 0.18 : 0.13) : (dark ? 0.11 : 0.08)))
    )
    .fixedSize()
    .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: state)
    .help(
      confidence == .inferred
        ? "\(state.rawValue) · 根据本地状态变化推断"
        : "\(state.rawValue) · 来自客户端状态记录"
    )
  }
}

// MARK: - 4. Panel Header Dynamic Status Chips

struct AgentHeaderStatusChips: View {
  let summary: AgentWorkSummary
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private enum Layout { case full, labels, symbols }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      chips(.full)
      chips(.labels)
      chips(.symbols)
    }
    .lineLimit(1)
    .help(summary.description)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(summary.description)
    .animation(WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion), value: summary)
  }

  private func chips(_ layout: Layout) -> some View {
    HStack(spacing: 3) {
      if summary.failedCount > 0 {
        chip(summary.failedCount, "失败", .failed, "exclamationmark.triangle.fill", layout)
      }
      if summary.waitingCount > 0 {
        chip(summary.waitingCount, "待处理", .waiting, "hand.raised.fill", layout)
      } else if summary.pendingReviewCount > 0 {
        chip(summary.pendingReviewCount, "待验收", nil, "tray.full.fill", layout)
      }
      if summary.runningCount > 0 {
        chip(summary.runningCount, "运行中", .running, "play.fill", layout)
      }
      if summary.justCompletedCount > 0 {
        chip(summary.justCompletedCount, "刚完成", .completed, "checkmark.circle.fill", layout)
      }
    }
  }

  private func chip(
    _ count: Int, _ label: String, _ state: AgentWorkState?, _ symbol: String,
    _ layout: Layout
  ) -> some View {
    let dark = colorScheme == .dark
    let color = state.map { AgentStateVisuals.ink($0, dark: dark) } ?? Color.accentColor
    return HStack(spacing: 3) {
      if layout == .full && (state == .running || state == .waiting) {
        AgentPulseDot(color: color, size: 5.5)
      } else if layout != .labels {
        Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold))
      }
      Text(layout == .symbols ? String(count) : "\(count) \(label)")
        .font(.system(size: 10.5, weight: .semibold))
        .monospacedDigit()
        .contentTransition(.numericText())
    }
    .foregroundStyle(color)
    .padding(.horizontal, 4)
    .padding(.vertical, 2.5)
    .background(Capsule().fill(color.opacity(dark ? 0.18 : 0.13)))
    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92)))
  }
}

// MARK: - 5. Transient State-Change Toast Banner

struct AgentTransitionToast: View {
  let banner: AgentTransitionBanner
  var onJump: () -> Void
  var onDismiss: () -> Void
  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme

  private var tint: Color {
    let state: AgentWorkState =
      banner.kind == .failed ? .failed : banner.kind == .waiting ? .waiting : .completed
    return AgentStateVisuals.ink(state, dark: colorScheme == .dark)
  }

  private var symbol: String {
    switch banner.kind {
    case .failed: return "xmark.octagon.fill"
    case .waiting: return "hand.raised.fill"
    case .completed: return "checkmark.seal.fill"
    }
  }

  private var headlinePrefix: String {
    switch banner.kind {
    case .failed: return "任务失败"
    case .waiting: return "等待处理"
    case .completed: return "任务已完成"
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    HStack(alignment: .center, spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(tint)

      Button(action: onJump) {
        VStack(alignment: .leading, spacing: 1.5) {
          HStack(spacing: 4) {
            Text(headlinePrefix)
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(tint)
            Text("·")
              .font(.system(size: 10))
              .foregroundStyle(.tertiary)
            Text(verbatim: banner.title)
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help(banner.title)
          }
          if let detail = banner.detail, !detail.isEmpty {
            Text(detail)
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Button(action: onDismiss) {
        Image(systemName: "xmark")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 20, height: 20)
          .background(Circle().fill(Color.primary.opacity(hovering ? 0.08 : 0)))
      }
      .buttonStyle(.plain)
      .accessibilityLabel("收起通知")
      .help("收起通知")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 11, style: .continuous)
        .fill(tint.opacity(dark ? 0.14 : 0.10))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 11, style: .continuous)
        .strokeBorder(tint.opacity(dark ? 0.28 : 0.22), lineWidth: 0.6)
    )
    .onHover { hovering = $0 }
    .animation(WumiMotion.micro, value: hovering)
  }
}

// MARK: - 6. Borderless Live Mascot with Corner Alert Micro-Badge

struct AgentLiveMascot: View {
  let provider: UsageProvider
  let dominantState: AgentWorkState?
  var height: CGFloat = 20
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var isRunning: Bool { dominantState == .running }

  var body: some View {
    let dark = colorScheme == .dark
    ZStack(alignment: .bottomTrailing) {
      if isRunning && !reduceMotion && (provider == .codex || provider == .gravity) {
        TimelineView(.periodic(from: .now, by: 0.135)) { context in
          let step = Int(context.date.timeIntervalSinceReferenceDate / 0.135)
          Image(
            nsImage: AgentBarRenderer.mark(provider, working: true, frame: step, height: height)
          )
          // Working frames include a horizontal trail. Reserve its full width beside the title.
          .interpolation(.high)
          .fixedSize()
          .frame(height: height + 2)
        }
      } else {
        Image(nsImage: AgentBarRenderer.mark(provider, working: false, frame: 0, height: height))
          .interpolation(.high)
          .frame(width: height + 2, height: height + 2)
      }

      if let badge = cornerMicroBadge {
        ZStack {
          Circle()
            .fill(dark ? Color(white: 0.13) : Color.white)
            .frame(width: 9, height: 9)
          Image(systemName: badge.symbol)
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(badge.color)
        }
        .offset(x: 2.5, y: 2.5)
        .transition(.scale(scale: 0.5).combined(with: .opacity))
      }
    }
    .animation(
      WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: dominantState)
  }

  private var cornerMicroBadge: (symbol: String, color: Color)? {
    switch dominantState {
    case .failed: return ("exclamationmark.circle.fill", AgentStateVisuals.crimson)
    case .waiting: return ("hand.raised.circle.fill", AgentStateVisuals.amber)
    case .completed: return ("checkmark.circle.fill", AgentStateVisuals.mint)
    default: return nil
    }
  }
}

// MARK: - 7. Full-Lifecycle Agent Session Card (Replaces TaskFile)

struct AgentSessionCard<DeliveryContent: View>: View {
  let session: AgentSessionViewModel
  let title: String
  let center: ActivityCenter
  @ViewBuilder let deliveryRows: () -> DeliveryContent

  @State private var hovering = false
  @State private var hoveringJump = false
  @State private var copiedError = false
  @State private var arrivalFlash = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let dark = colorScheme == .dark
    let state = session.state
    let tint = AgentStateVisuals.color(for: state)

    HStack(spacing: 0) {
      AgentStateRail(state: state, hasPendingReview: session.hasPendingDeliveries)
        .padding(.vertical, 6)
        .padding(.leading, 4)

      VStack(alignment: .leading, spacing: 4) {
        // Row 1: Identity + State Pill + Live Timer / Relative Time + Actions
        HStack(spacing: 5.5) {
          Button {
            center.openSession(session.id)
          } label: {
            HStack(spacing: 5) {
              leadingIndicator(for: state, tint: tint)

              Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

              Image(systemName: "arrow.up.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(hoveringJump ? Color.accentColor : .secondary)
                .offset(x: hoveringJump ? 1.2 : 0, y: hoveringJump ? -1.2 : 0)
            }
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(hoveringJump ? (dark ? 0.09 : 0.065) : 0))
            )
          }
          .buttonStyle(.plain)
          .onHover { hoveringJump = $0 }
          .animation(WumiMotion.micro, value: hoveringJump)
          .help(
            title + " · " + session.sessionLabel + " · "
              + (session.canDeepLink ? "回到 Codex 会话" : "打开 Antigravity"))

          AgentStateBadge(state: state, confidence: session.confidence)

          Spacer(minLength: 4)

          // Live ticking elapsed timer while running; crisp relative time otherwise
          timingLabel

          if state == .completed {
            Button {
              center.acknowledge(session)
            } label: {
              Image(systemName: "checkmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(AgentStateVisuals.ink(.completed, dark: dark))
                .frame(width: 20, height: 20)
                .background(
                  Circle().fill(AgentStateVisuals.mint.opacity(dark ? 0.18 : 0.13))
                )
            }
            .buttonStyle(
              WumiInteractiveButtonStyle(
                cornerRadius: 10, hoverOpacity: 0.12, pressOpacity: 0.20, pressScale: 0.92)
            )
            .accessibilityLabel("标记已读")
            .help("标记已读")
          }

          sessionMenu
        }
        .padding(.horizontal, 2)

        Button {
          center.openSession(session.id)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "bubble.left")
              .font(.system(size: 9.5)).foregroundStyle(.tertiary)
            Text(verbatim: session.sessionName ?? "未命名会话")
              .font(.system(size: 11.5, weight: .medium))
              .lineLimit(1).truncationMode(.middle)
            if let code = session.discriminator {
              Text(verbatim: "#" + code)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary).fixedSize()
            }
          }
          .foregroundStyle(.secondary)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .accessibilityLabel(session.sessionLabel)
        .help(session.fullTitle + " · " + String(session.id.session.uuidString.suffix(8)))

        contextDetailBlock(dark: dark)

        // Row 3: Deliveries (only for bound sessions or when deliveries exist)
        if session.binding != nil {
          deliveryRows()
        }
      }
      .padding(.leading, 4)
      .padding(.trailing, 6)
      .padding(.vertical, 5.5)
    }
    .background(cardBackground(dark: dark, state: state))
    .overlay(cardBorder(dark: dark, state: state))
    .animation(WumiMotion.micro, value: hovering)
    .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: state)
    .onHover { hovering = $0 }
    .task(id: center.work.banner?.id) {
      guard center.work.banner?.sessionID == session.id, !reduceMotion,
        state == .failed || state == .completed
      else {
        arrivalFlash = false
        return
      }
      arrivalFlash = true
      try? await Task.sleep(for: .milliseconds(900))
      if !Task.isCancelled { withAnimation(WumiMotion.gentle) { arrivalFlash = false } }
    }
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  // MARK: Sub-pieces

  @ViewBuilder
  private func leadingIndicator(for state: AgentWorkState, tint: Color) -> some View {
    switch state {
    case .running, .waiting:
      AgentPulseDot(color: tint, size: 5.5, animated: true)
    case .failed:
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(tint)
    case .completed:
      Image(systemName: "checkmark.circle.fill")
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(tint)
    case .stale:
      Image(systemName: "pause.circle.fill")
        .font(.system(size: 9.5))
        .foregroundStyle(tint)
    default:
      Circle()
        .fill(tint.opacity(0.65))
        .frame(width: 5.5, height: 5.5)
    }
  }

  @ViewBuilder
  private var timingLabel: some View {
    if session.state == .running, let start = session.startedAt {
      TimelineView(.periodic(from: .now, by: 1.0)) { context in
        Text(AgentStateVisuals.formatElapsed(context.date.timeIntervalSince(start)))
          .font(.system(size: 10, weight: .medium, design: .rounded))
          .foregroundStyle(AgentStateVisuals.ink(.running, dark: colorScheme == .dark))
          .monospacedDigit()
          .contentTransition(.numericText())
      }
    } else if let stamp = session.updatedAt {
      Text(AgentStateVisuals.formatRelativeTime(stamp))
        .font(.system(size: 10))
        .foregroundStyle(.tertiary)
        .monospacedDigit()
    }
  }

  @ViewBuilder
  private func contextDetailBlock(dark: Bool) -> some View {
    switch session.state {
    case .failed:
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .top, spacing: 6) {
          Text(session.detailText ?? "任务执行异常终止，请打开会话查看详细错误。")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(
              dark
                ? Color(red: 1.0, green: 0.72, blue: 0.72)
                : Color(red: 0.68, green: 0.14, blue: 0.14)
            )
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)

          if let detail = session.detailText, !detail.isEmpty {
            Button {
              copy(detail)
              copiedError = true
              DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copiedError = false }
            } label: {
              Image(systemName: copiedError ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(copiedError ? AgentStateVisuals.emerald : .secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 20, height: 20)
            }
            .buttonStyle(
              WumiInteractiveButtonStyle(cornerRadius: 5, hoverOpacity: 0.10, pressOpacity: 0.18)
            )
            .accessibilityLabel("复制错误信息")
            .help("复制错误信息")
          }
        }

        HStack(spacing: 6) {
          Button {
            center.openSession(session.id)
          } label: {
            Label("查看错误现场", systemImage: "arrow.up.right.square")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(AgentStateVisuals.ink(.failed, dark: dark))
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(
                Capsule().fill(AgentStateVisuals.crimson.opacity(dark ? 0.18 : 0.12))
              )
          }
          .buttonStyle(
            WumiInteractiveButtonStyle(
              cornerRadius: 9, hoverOpacity: 0.10, pressOpacity: 0.18, pressScale: 0.96))

          Button {
            center.acknowledge(session)
          } label: {
            Text("忽略告警")
              .font(.system(size: 10.5, weight: .medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2.5)
          }
          .buttonStyle(
            WumiInteractiveButtonStyle(cornerRadius: 8, hoverOpacity: 0.08, pressOpacity: 0.15))

          Spacer(minLength: 0)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
          .fill(AgentStateVisuals.crimson.opacity(dark ? 0.10 : 0.065))
      )
      .padding(.horizontal, 2)

    case .waiting:
      if let detail = session.detailText, !detail.isEmpty {
        HStack(spacing: 6) {
          Text(detail)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(
              dark
                ? Color(red: 1.0, green: 0.84, blue: 0.56)
                : Color(red: 0.62, green: 0.36, blue: 0.04)
            )
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

          Button {
            center.openSession(session.id)
          } label: {
            Text("去处理 ↗")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(AgentStateVisuals.ink(.waiting, dark: dark))
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2)
              .background(Capsule().fill(AgentStateVisuals.amber.opacity(dark ? 0.18 : 0.13)))
          }
          .buttonStyle(
            WumiInteractiveButtonStyle(
              cornerRadius: 9, hoverOpacity: 0.10, pressOpacity: 0.18, pressScale: 0.96))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4.5)
        .background(
          RoundedRectangle(cornerRadius: 7.5, style: .continuous)
            .fill(AgentStateVisuals.amber.opacity(dark ? 0.09 : 0.065))
        )
        .padding(.horizontal, 2)
      }

    case .running:
      // The session name occupies the former generic running-detail row.
      EmptyView()

    case .completed:
      HStack(spacing: 6) {
        if let duration = session.durationSeconds {
          Text("耗时 \(AgentStateVisuals.formatElapsed(duration))")
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .foregroundStyle(AgentStateVisuals.ink(.completed, dark: dark))
            .monospacedDigit()
        }
        if let detail = session.detailText, !detail.isEmpty {
          if session.durationSeconds != nil {
            Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
          }
          Text(detail)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      .padding(.horizontal, 8)

    case .stale:
      if let detail = session.detailText, !detail.isEmpty {
        Text(detail)
          .font(.system(size: 10.5))
          .foregroundStyle(AgentStateVisuals.ink(.stale, dark: dark))
          .lineLimit(1)
          .padding(.horizontal, 8)
      }

    case .cancelled, .ended, .idle, .unknown:
      if let detail = session.detailText {
        Text(detail).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
      }
    }
  }

  @ViewBuilder
  private var sessionMenu: some View {
    Menu {
      Button("打开 \(session.provider.rawValue)") { center.open(session.id.source) }
      Button("复制会话编号") { copy(session.id.session.uuidString.lowercased()) }
      if let folder = session.projectDirectory {
        Button("打开项目目录 · " + folder.lastPathComponent) { center.revealProject(session) }
      } else if let b = session.binding {
        Button(b.project == nil ? "打开任务目录" : "回到 Wumi 项目") { center.revealTask(b) }
      }
      if center.ledger.excluded?.contains(session.id) != true {
        Divider()
        let pinned = center.projectLinks.rules.sessions[session.id]
        Button(pinned == nil ? "关联项目…" : "更改关联项目…") {
          center.projectLinks.choose(.session(session.id), start: session.projectDirectory ?? session.binding?.root)
        }
        if pinned != nil {
          Button("恢复自动识别") { center.projectLinks.set(.session(session.id), directory: nil) }
        }
      }
      if let b = session.binding {
        if center.ledger.bindings.contains(where: { $0.id == b.id }) {
          Menu("归属项目") {
            Button("未归类") { center.assign(b, project: nil) }
            ForEach(NamedWorkspaceLibrary.shared.workspaces) { workspace in
              Button(workspace.name) { center.assign(b, project: workspace.id) }
            }
          }
        }
        ForEach(
          center.ledger.history.filter { $0.binding == b.id && !session.deliveries.contains($0) }
            .reversed()
        ) { old in
          Button(
            (old.path as NSString).lastPathComponent + " · " + String(old.digest.prefix(8))
              + " · " + center.review(old)
              + (center.archiveRecord(old) == nil ? " · 核对原件" : " · 暂存副本")
          ) {
            center.perform("历史预览", old, b)
          }
        }
        Divider()
        Button("停止关联此会话") { center.setAssociation(session.id, enabled: false) }
      } else if center.ledger.excluded?.contains(session.id) == true {
        Button("恢复自动关联") { center.setAssociation(session.id, enabled: true) }
      }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(hovering ? .primary : .secondary)
        .frame(width: 22, height: 22)
        .background(Circle().fill(Color.primary.opacity(hovering ? 0.08 : 0)))
        .contentShape(Circle())
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .accessibilityLabel("会话操作")
    .menuIndicator(.hidden)
    .fixedSize()
  }

  private func cardBackground(dark: Bool, state: AgentWorkState) -> some View {
    let base: Color
    switch state {
    case .failed:
      base = AgentStateVisuals.crimson.opacity(
        dark ? (hovering ? 0.11 : 0.08) : (hovering ? 0.075 : 0.05))
    case .waiting:
      base = AgentStateVisuals.amber.opacity(
        dark ? (hovering ? 0.095 : 0.065) : (hovering ? 0.07 : 0.045))
    case .completed:
      base = AgentStateVisuals.mint.opacity(
        arrivalFlash
          ? (dark ? 0.15 : 0.11)
          : (dark ? (hovering ? 0.085 : 0.055) : (hovering ? 0.065 : 0.04))
      )
    default:
      base =
        dark
        ? Color.white.opacity(hovering ? 0.065 : 0.04)
        : Color.black.opacity(hovering ? 0.05 : 0.03)
    }
    return RoundedRectangle(cornerRadius: 10, style: .continuous).fill(base)
  }

  private func cardBorder(dark: Bool, state: AgentWorkState) -> some View {
    let border: Color
    switch state {
    case .failed:
      border = AgentStateVisuals.crimson.opacity(arrivalFlash ? 0.55 : (dark ? 0.28 : 0.22))
    case .waiting:
      border = AgentStateVisuals.amber.opacity(dark ? 0.24 : 0.18)
    case .completed:
      border = AgentStateVisuals.mint.opacity(arrivalFlash ? 0.45 : (dark ? 0.20 : 0.15))
    default:
      border = Color.primary.opacity(dark ? 0.065 : 0.05)
    }
    return RoundedRectangle(cornerRadius: 10, style: .continuous)
      .strokeBorder(border, lineWidth: state == .failed || arrivalFlash ? 0.75 : 0.5)
  }
}

// MARK: - 8. Quiet History Disclosure

struct AgentHistoryDisclosure<Content: View>: View {
  let count: Int
  @Binding var expanded: Bool
  @ViewBuilder let content: () -> Content
  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let dark = colorScheme == .dark
    VStack(alignment: .leading, spacing: 4) {
      Button {
        WumiMotion.withPreferredAnimation(WumiMotion.snappy, reduceMotion: reduceMotion) {
          expanded.toggle()
        }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "clock.arrow.circlepath")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
          Text("最近已结束 · \(count) 个会话")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
          Spacer(minLength: 4)
          Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(hovering ? (dark ? 0.06 : 0.045) : 0))
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
      .animation(WumiMotion.micro, value: hovering)

      if expanded {
        VStack(spacing: 4.5) {
          content()
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
      }
    }
  }
}

// MARK: - 9. Main Window ProjectStrip Status Micro-Indicator

struct ProjectPillAgentIndicator: View {
  let dominantState: AgentWorkState?
  let hasPendingReview: Bool

  var body: some View {
    switch dominantState {
    case .failed:
      Circle()
        .fill(AgentStateVisuals.crimson)
        .frame(width: 6, height: 6)
    case .waiting:
      AgentPulseDot(color: AgentStateVisuals.amber, size: 6, animated: true)
    case .running:
      AgentPulseDot(color: AgentStateVisuals.emerald, size: 6, animated: true)
    case .completed:
      Image(systemName: "checkmark.circle.fill")
        .font(.system(size: 8.5, weight: .bold))
        .foregroundStyle(AgentStateVisuals.mint)
    default:
      if hasPendingReview {
        Circle()
          .fill(AgentStateVisuals.infoBlue)
          .frame(width: 6, height: 6)
      }
    }
  }
}
