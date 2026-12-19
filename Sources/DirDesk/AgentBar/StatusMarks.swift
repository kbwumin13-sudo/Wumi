import AppKit
import DirDeskCore

extension AgentBarRenderer {
  @MainActor private static var marks: [String: NSImage] = [:]
  @MainActor private static var workingBounds: [UsageProvider: NSRect] = [:]

  /// Number of animated working frames (excluding resting frame 0).
  static func workingFrameCount(for provider: UsageProvider) -> Int {
    switch provider {
    case .codex: return max(1, codexMascotFramePNGs.count - 1)
    case .gravity: return max(1, antigravityMascotFramePNGs.count - 1)
    default: return 1
    }
  }

  /// Renders a crisp, jitter-free mascot mark for the menu bar or dashboard card.
  /// When `working` is true, cycles through the full AgentBar working loop (frames 1...N)
  /// cropped against a unified bounding box so the mascot never shifts between frames.
  @MainActor static func mark(
    _ provider: UsageProvider, working: Bool = false, frame: Int = 0, height: CGFloat = 16
  ) -> NSImage {
    let resolvedFrame: Int
    if working && (provider == .codex || provider == .gravity) {
      let count = workingFrameCount(for: provider)
      resolvedFrame = 1 + ((frame % count) + count) % count
    } else {
      resolvedFrame = 0
    }
    let key = "\(provider.rawValue)-\(resolvedFrame)-\(height)"
    if let mark = marks[key] { return mark }

    let decoded: NSImage?
    switch provider {
    case .codex:
      decoded = decode(codexMascotFramePNGs[min(resolvedFrame, codexMascotFramePNGs.count - 1)])
    case .gravity:
      decoded = decode(antigravityMascotFramePNGs[min(resolvedFrame, antigravityMascotFramePNGs.count - 1)])
    default:
      let name = provider == .deepseek ? "dsh.png" : provider.rawValue.lowercased() + ".svg"
      decoded = Bundle.main.resourceURL.flatMap {
        NSImage(contentsOf: $0.appendingPathComponent("ServiceIcons/" + name))
      }
    }
    guard let decoded else {
      return NSImage(systemSymbolName: "circle", accessibilityDescription: provider.rawValue)
        ?? NSImage()
    }

    let cropped: NSImage
    if resolvedFrame > 0, let unified = unifiedWorkingRect(for: provider),
       let croppedFrame = crop(decoded, to: unified) {
      cropped = croppedFrame
    } else {
      cropped = trim(decoded)
    }

    let glyph = fit(cropped, height: height)
    let result = provider == .codex ? solidTemplate(glyph) : glyph
    result.accessibilityDescription = provider.rawValue
    marks[key] = result
    return result
  }

  @MainActor private static func unifiedWorkingRect(for provider: UsageProvider) -> NSRect? {
    if let cached = workingBounds[provider] { return cached }
    let frames: [String]
    switch provider {
    case .codex: frames = Array(codexMascotFramePNGs.dropFirst())
    case .gravity: frames = Array(antigravityMascotFramePNGs.dropFirst())
    default: return nil
    }
    var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
    for encoded in frames {
      guard let image = decode(encoded),
            let tiff = image.tiffRepresentation,
            let bmp = NSBitmapImageRep(data: tiff) else { continue }
      let pw = bmp.pixelsWide, ph = bmp.pixelsHigh
      for y in 0..<ph {
        for x in 0..<pw where (bmp.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
          minX = min(minX, x); maxX = max(maxX, x)
          minY = min(minY, y); maxY = max(maxY, y)
        }
      }
    }
    guard maxX >= minX, maxY >= minY else { return nil }
    let rect = NSRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    workingBounds[provider] = rect
    return rect
  }

  private static func crop(_ src: NSImage, to pixelRect: NSRect) -> NSImage? {
    guard let tiff = src.tiffRepresentation,
          let bmp = NSBitmapImageRep(data: tiff),
          let cg = bmp.cgImage?.cropping(to: pixelRect) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: pixelRect.width / 2, height: pixelRect.height / 2))
  }

  static let crimsonDot = NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
  static let emeraldDot = NSColor(srgbRed: 0.16, green: 0.80, blue: 0.44, alpha: 1)

  // Preserve the legacy entry point for callers with a raw badge color.
  @MainActor static func unifiedMenuIcon(
    remaining: Double?,
    working: Bool,
    badgeColor: NSColor?,
    phase: Int
  ) -> NSImage {
    let badge: MenuBarActivityVisual.BadgeKind
    if badgeColor == Self.crimsonDot {
      badge = .failed
    } else if badgeColor == Self.amberDot {
      badge = .waiting
    } else if badgeColor == Self.emeraldDot {
      badge = .justCompleted
    } else if badgeColor != nil {
      badge = .pendingReview
    } else {
      badge = .none
    }
    return unifiedMenuIcon(
      visual: MenuBarActivityVisual(
        tightestRemaining: remaining,
        working: working,
        badge: badge,
        phase: phase,
        completionBurstProgress: nil
      )
    )
  }

  /// Unified Wumi menu bar icon reflecting quota + full Agent lifecycle:
  /// - Quota ring + geometric "W" monogram
  /// - Running: clockwise emerald orbital bead tracing the ring
  /// - Just completed (6s burst): soft emerald completion ring sweep + crisp green check-dot
  /// - Failed (highest priority): crimson knocked-out corner dot with crisp white "!" mark
  /// - Waiting: breathing amber knocked-out corner dot
  /// - Pending delivery review: calm blue knocked-out corner dot
  @MainActor static func unifiedMenuIcon(visual: MenuBarActivityVisual) -> NSImage {
    let hasBadge = visual.badge != .none
    let size = NSSize(width: 21, height: 21)
    let image = NSImage(size: size, flipped: false) { _ in
      let center = NSPoint(x: size.width / 2, y: size.height / 2)
      // The bead extends 2 pt beyond the ring. Leave a half-point at the edge.
      let radius: CGFloat = 8
      let ink = NSColor.labelColor

      // 1. Ring color: transient completion green flash > quota low warning > adaptive ink
      let ringColor: NSColor
      if let burst = visual.completionBurstProgress, visual.badge != .failed {
        let strength = CGFloat(sin(min(1, max(0, burst)) * .pi))
        ringColor = ink.blended(withFraction: strength * 0.88, of: Self.emeraldDot) ?? Self.emeraldDot
      } else if let remaining = visual.tightestRemaining {
        if remaining <= 10 {
          ringColor = Self.crimsonDot
        } else if remaining <= 25 {
          ringColor = NSColor(srgbRed: 0.96, green: 0.62, blue: 0.04, alpha: 1)
        } else {
          ringColor = ink
        }
      } else {
        ringColor = ink.withAlphaComponent(0.72)
      }

      // 2. Subtle ring track
      let track = NSBezierPath()
      track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
      track.lineWidth = 2
      ink.withAlphaComponent(0.24).setStroke()
      track.stroke()

      // 3. Remaining quota arc (clockwise from 12 o'clock)
      let level = visual.tightestRemaining.map { max(0, min(100, $0)) } ?? 100
      let sweep = 360.0 * level / 100.0
      if sweep > 1.5 {
        let arc = NSBezierPath()
        arc.appendArc(
          withCenter: center,
          radius: radius,
          startAngle: 90,
          endAngle: 90 - CGFloat(sweep),
          clockwise: true
        )
        arc.lineWidth = 2.1
        arc.lineCapStyle = .round
        ringColor.setStroke()
        arc.stroke()
      }

      // 4. Geometric "W" monogram optically centered inside the ring
      let wPath = NSBezierPath()
      wPath.move(to: NSPoint(x: 6.5, y: 13.2))
      wPath.line(to: NSPoint(x: 8.25, y: 7.8))
      wPath.line(to: NSPoint(x: 10.5, y: 11.65))
      wPath.line(to: NSPoint(x: 12.75, y: 7.8))
      wPath.line(to: NSPoint(x: 14.5, y: 13.2))
      wPath.lineWidth = 1.75
      wPath.lineCapStyle = .round
      wPath.lineJoinStyle = .round
      ink.setStroke()
      wPath.stroke()

      // 5. Orbital live-activity emerald bead when any Agent is actively running
      if visual.working {
        let step = Double(((visual.phase % 24) + 24) % 24)
        let angle = (.pi / 2.0) - (step / 24.0) * (.pi * 2.0)
        let bx = center.x + CGFloat(cos(angle)) * radius
        let by = center.y + CGFloat(sin(angle)) * radius
        let dotR: CGFloat = 2
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSColor.black.setFill()
        NSBezierPath(
          ovalIn: NSRect(
            x: bx - dotR - 0.85, y: by - dotR - 0.85,
            width: (dotR + 0.85) * 2, height: (dotR + 0.85) * 2
          )
        ).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        Self.emeraldDot.setFill()
        NSBezierPath(
          ovalIn: NSRect(x: bx - dotR, y: by - dotR, width: dotR * 2, height: dotR * 2)
        ).fill()
      }

      // 6. Knocked-out corner status badge (Priority: failed > waiting > justCompleted > pendingReview)
      if hasBadge {
        let pulsePhase = Double(((visual.phase % 24) + 24) % 24) / 24.0
        let pulseWave = 0.5 + 0.5 * sin(pulsePhase * .pi * 2.0)

        let dotSize: CGFloat = visual.badge == .failed ? 6.2 : 5.5
        let dx: CGFloat = size.width - dotSize - 0.5
        let dy: CGFloat = size.height - dotSize - 0.5

        // Crisp knockout halo so the dot separates cleanly from the ring
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSColor.black.setFill()
        NSBezierPath(
          ovalIn: NSRect(
            x: dx - 1.15, y: dy - 1.15,
            width: dotSize + 2.3, height: dotSize + 2.3
          )
        ).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver

        let fillColor: NSColor
        switch visual.badge {
        case .failed:
          fillColor = Self.crimsonDot
        case .waiting:
          let alpha = CGFloat(0.74 + 0.26 * pulseWave)
          fillColor = Self.amberDot.withAlphaComponent(alpha)
        case .justCompleted:
          fillColor = Self.emeraldDot
        case .pendingReview:
          fillColor = Self.questionDot
        case .none:
          fillColor = .clear
        }

        fillColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: dx, y: dy, width: dotSize, height: dotSize)).fill()

        // Micro glyph inside high-priority badges for color-blind & glance clarity
        if visual.badge == .failed {
          let cx = dx + dotSize / 2
          NSColor.white.setFill()
          // Exclamation stem
          NSBezierPath(
            roundedRect: NSRect(x: cx - 0.55, y: dy + 2.45, width: 1.1, height: 2.35),
            xRadius: 0.45, yRadius: 0.45
          ).fill()
          // Exclamation dot
          NSBezierPath(
            ovalIn: NSRect(x: cx - 0.55, y: dy + 1.05, width: 1.1, height: 1.1)
          ).fill()
        } else if visual.badge == .justCompleted {
          let check = NSBezierPath()
          check.move(to: NSPoint(x: dx + 1.45, y: dy + 2.75))
          check.line(to: NSPoint(x: dx + 2.45, y: dy + 1.75))
          check.line(to: NSPoint(x: dx + 4.15, y: dy + 3.75))
          check.lineWidth = 1.05
          check.lineCapStyle = .round
          check.lineJoinStyle = .round
          NSColor.white.setStroke()
          check.stroke()
        }
      }

      return true
    }
    image.isTemplate = false
    image.accessibilityDescription = "Wumi"
    return image
  }
}
