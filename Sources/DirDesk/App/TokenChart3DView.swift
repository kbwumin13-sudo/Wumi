import AppKit
import DirDeskCore
import SceneKit
import SwiftUI
import simd

// SceneKit 3D daily token bar chart inspired by Syrtis's ContributionGraph3D.
// Renders an interactive isometric grid of 3D bars with PBR top/side shading,
// orbit/pan/zoom camera rig, hover emission glow, and floating dark-glass tooltip.

private let cellSize: CGFloat = 1.0
private let cellGap: CGFloat = 0.22
private let cellStep: CGFloat = cellSize + cellGap
private let baseHeight: CGFloat = 0.08
private let maxBarHeight: CGFloat = 4.6

private struct BarRGB {
  var r: CGFloat
  var g: CGFloat
  var b: CGFloat

  init(hex: UInt32) {
    r = CGFloat((hex >> 16) & 0xFF) / 255
    g = CGFloat((hex >> 8) & 0xFF) / 255
    b = CGFloat(hex & 0xFF) / 255
  }

  init(r: CGFloat, g: CGFloat, b: CGFloat) {
    self.r = r
    self.g = g
    self.b = b
  }

  func lerp(_ other: BarRGB, _ t: CGFloat) -> BarRGB {
    BarRGB(
      r: r + (other.r - r) * t,
      g: g + (other.g - g) * t,
      b: b + (other.b - b) * t
    )
  }

  func scaled(_ factor: CGFloat) -> BarRGB {
    BarRGB(r: r * factor, g: g * factor, b: b * factor)
  }

  var nsColor: NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
  }
}

private func barMaterial(_ rgb: BarRGB, roughness: CGFloat, emission: NSColor? = nil, emissionIntensity: CGFloat = 0) -> SCNMaterial {
  let mat = SCNMaterial()
  mat.lightingModel = .physicallyBased
  mat.diffuse.contents = rgb.nsColor
  mat.roughness.contents = NSNumber(value: Double(roughness))
  mat.metalness.contents = NSNumber(value: 0.06)
  if let emission, emissionIntensity > 0 {
    mat.emission.contents = emission
    mat.emission.intensity = emissionIntensity
  }
  return mat
}

@MainActor
private final class ChartOrbitRig {
  static let defaultAzimuth: Double = 0.72
  static let defaultElevation: Double = 0.50

  let cameraNode = SCNNode()
  let camera = SCNCamera()
  var target = simd_double3(0, 0.7, 0)
  var azimuth = ChartOrbitRig.defaultAzimuth
  var elevation = ChartOrbitRig.defaultElevation
  var scale: Double = 7.4
  private let distance: Double = 120
  private let minScale: Double = 2.0
  private let maxScale: Double = 32.0
  private let maxElevation: Double = 85.0 * .pi / 180.0

  init() {
    camera.usesOrthographicProjection = true
    camera.zNear = -500
    camera.zFar = 500
    cameraNode.camera = camera
    apply()
  }

  func apply() {
    elevation = min(max(elevation, 0.14), maxElevation)
    scale = min(max(scale, minScale), maxScale)
    let cosE = cos(elevation)
    let pos = target + distance * simd_double3(cosE * sin(azimuth), sin(elevation), cosE * cos(azimuth))
    cameraNode.position = SCNVector3(pos.x, pos.y, pos.z)
    cameraNode.look(
      at: SCNVector3(target.x, target.y, target.z),
      up: SCNVector3(0, 1, 0),
      localFront: SCNVector3(0, 0, -1)
    )
    camera.orthographicScale = scale
  }

  func orbit(dx: CGFloat, dy: CGFloat) {
    azimuth -= Double(dx) * 0.008
    elevation += Double(dy) * 0.008
    apply()
  }

  func pan(dx: CGFloat, dy: CGFloat, viewHeightPx: CGFloat) {
    let worldPerPx = (2 * scale) / Double(max(viewHeightPx, 1))
    let t = cameraNode.simdWorldTransform
    let right = simd_double3(Double(t.columns.0.x), Double(t.columns.0.y), Double(t.columns.0.z))
    let up = simd_double3(Double(t.columns.1.x), Double(t.columns.1.y), Double(t.columns.1.z))
    target -= right * Double(dx) * worldPerPx
    target += up * Double(dy) * worldPerPx
    apply()
  }

  func zoom(deltaY: CGFloat) {
    let factor = exp(Double(deltaY) * 0.008)
    scale *= factor
    apply()
  }

  func resetAngle() {
    azimuth = Self.defaultAzimuth
    elevation = Self.defaultElevation
  }

  func fit(corners: [simd_double3], viewSize: CGSize) {
    guard !corners.isEmpty, viewSize.width > 0, viewSize.height > 0 else { return }
    target = .zero
    apply()
    let inv = cameraNode.simdWorldTransform.inverse
    var minX = Double.infinity, maxX = -Double.infinity
    var minY = Double.infinity, maxY = -Double.infinity
    for c in corners {
      let v = inv * simd_float4(Float(c.x), Float(c.y), Float(c.z), 1)
      minX = min(minX, Double(v.x))
      maxX = max(maxX, Double(v.x))
      minY = min(minY, Double(v.y))
      maxY = max(maxY, Double(v.y))
    }
    let aspect = Double(viewSize.width / max(viewSize.height, 1))
    let padding = 0.72
    scale = max((maxY - minY) / 2, (maxX - minX) / 2 / aspect) / padding
    let centerX = (minX + maxX) / 2
    let centerY = (minY + maxY) / 2 + (maxY - minY) * 0.08
    let t = cameraNode.simdWorldTransform
    let right = simd_double3(Double(t.columns.0.x), Double(t.columns.0.y), Double(t.columns.0.z))
    let up = simd_double3(Double(t.columns.1.x), Double(t.columns.1.y), Double(t.columns.1.z))
    target += right * centerX + up * centerY
    apply()
  }
}

@MainActor
private final class TokenBar3DSCNView: SCNView {
  var rig: ChartOrbitRig!
  var pointByNodeName: [String: DailyUsagePoint] = [:]
  var baseEmissions: [String: (NSColor, CGFloat)] = [:]
  var fitCorners: [simd_double3] = []
  var needsInitialFit = true
  var onInteract: (() -> Void)?

  private var tooltip: NSTextField!
  private var hoveredNode: SCNNode?

  override func layout() {
    super.layout()
    if needsInitialFit, bounds.width > 10, bounds.height > 10 {
      needsInitialFit = false
      fitToContent()
    }
  }

  func setupTooltip() {
    let field = NSTextField(wrappingLabelWithString: "")
    field.isEditable = false
    field.isSelectable = false
    field.drawsBackground = false
    field.wantsLayer = true
    field.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.90).cgColor
    field.layer?.cornerRadius = 7
    field.layer?.borderWidth = 0.5
    field.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
    field.textColor = .white
    field.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
    field.isHidden = true
    addSubview(field)
    tooltip = field
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: bounds,
        options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
        owner: self,
        userInfo: nil
      )
    )
  }

  override func mouseDragged(with event: NSEvent) {
    if event.modifierFlags.contains(.option) {
      rig.pan(dx: event.deltaX, dy: event.deltaY, viewHeightPx: bounds.height)
    } else {
      rig.orbit(dx: event.deltaX, dy: event.deltaY)
    }
    onInteract?()
  }

  override func rightMouseDragged(with event: NSEvent) {
    rig.pan(dx: event.deltaX, dy: event.deltaY, viewHeightPx: bounds.height)
    onInteract?()
  }

  override func scrollWheel(with event: NSEvent) {
    guard event.modifierFlags.contains(.command) else {
      clearHover()
      nextResponder?.scrollWheel(with: event)
      return
    }
    guard event.scrollingDeltaY != 0 else { return }
    rig.zoom(deltaY: event.scrollingDeltaY)
    onInteract?()
  }

  override func magnify(with event: NSEvent) {
    guard event.magnification != 0 else { return }
    rig.zoom(deltaY: -event.magnification * 55)
    onInteract?()
  }

  func fitToContent() {
    rig.fit(corners: fitCorners, viewSize: bounds.size)
  }

  override func mouseMoved(with event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    handleHover(at: pt)
  }

  override func mouseExited(with event: NSEvent) {
    clearHover()
  }

  private func handleHover(at p: CGPoint) {
    let hits = hitTest(
      p,
      options: [
        .searchMode: NSNumber(value: SCNHitTestSearchMode.closest.rawValue),
        .ignoreHiddenNodes: true,
      ]
    )
    guard let hit = hits.first, let name = hit.node.name,
      let entry = pointByNodeName[name], entry.active
    else {
      clearHover()
      return
    }
    if hoveredNode !== hit.node {
      clearHover()
      hoveredNode = hit.node
      for m in hit.node.geometry?.materials ?? [] {
        m.emission.contents = NSColor(srgbRed: 0.28, green: 0.56, blue: 1.0, alpha: 1)
        m.emission.intensity = 0.45
      }
    }
    let cal = Calendar.current
    let month = cal.component(.month, from: entry.date)
    let day = cal.component(.day, from: entry.date)
    let tokenStr = Self.compactTokens(entry.tokens)
    let costStr = entry.costUSD > 0 ? String(format: " · ≈$%.2f", entry.costUSD) : ""
    tooltip.stringValue = "\(month)月\(day)日\n\(tokenStr) tokens\(costStr)"
    tooltip.sizeToFit()
    tooltip.frame = tooltip.frame.insetBy(dx: -8, dy: -5)
    var origin = CGPoint(x: p.x + 12, y: p.y + 8)
    if origin.x + tooltip.frame.width > bounds.width - 4 {
      origin.x = max(4, p.x - tooltip.frame.width - 12)
    }
    if origin.y + tooltip.frame.height > bounds.height - 4 {
      origin.y = max(4, p.y - tooltip.frame.height - 10)
    }
    tooltip.setFrameOrigin(origin)
    tooltip.isHidden = false
  }

  private func clearHover() {
    if let n = hoveredNode, let name = n.name {
      let base = baseEmissions[name]
      for m in n.geometry?.materials ?? [] {
        m.emission.contents = base?.0 ?? NSColor.black
        m.emission.intensity = base?.1 ?? 0
      }
    }
    hoveredNode = nil
    tooltip?.isHidden = true
  }

  private static func compactTokens(_ n: Int) -> String {
    switch n {
    case 1_000_000_000...: return String(format: "%.2fB", Double(n) / 1_000_000_000)
    case 1_000_000...: return String(format: "%.2fM", Double(n) / 1_000_000)
    case 1_000...: return String(format: "%.1fK", Double(n) / 1_000)
    default: return "\(n)"
    }
  }
}

@MainActor
private func buildDailyBarGrid(
  points: [DailyUsagePoint],
  dark: Bool,
  animateRise: Bool
) -> (node: SCNNode, mapping: [String: DailyUsagePoint], emissions: [String: (NSColor, CGFloat)], corners: [simd_double3]) {
  let maxCols = (points.map(\.col).max() ?? 0) + 1
  let maxRows = 7
  let totalW = CGFloat(maxCols) * cellStep
  let totalD = CGFloat(maxRows) * cellStep
  let offsetX = -totalW / 2
  let offsetZ = -totalD / 2
  let maxTokens = CGFloat(max(points.map(\.tokens).max() ?? 1, 1))
  let todayId = points.last?.id

  let floorTop = dark ? BarRGB(hex: 0x2F3542) : BarRGB(hex: 0xE6EBF3)
  let floorSide = dark ? BarRGB(hex: 0x222731) : BarRGB(hex: 0xCFD8E6)
  let lowColor = dark ? BarRGB(hex: 0x38BDF8) : BarRGB(hex: 0x60A5FA)
  let midColor = dark ? BarRGB(hex: 0x6366F1) : BarRGB(hex: 0x3B82F6)
  let highColor = dark ? BarRGB(hex: 0xA78BFA) : BarRGB(hex: 0x4338CA)
  let todayTop = dark ? BarRGB(hex: 0x2DD4BF) : BarRGB(hex: 0x0EA5E9)

  let gridNode = SCNNode()
  gridNode.name = "daily-grid"
  var mapping: [String: DailyUsagePoint] = [:]
  var emissions: [String: (NSColor, CGFloat)] = [:]
  var allCorners: [simd_double3] = []

  for entry in points {
    let x = offsetX + CGFloat(entry.col) * cellStep + cellStep / 2
    let z = offsetZ + CGFloat(entry.row) * cellStep + cellStep / 2
    var h = baseHeight
    var top = floorTop
    var side = floorSide
    var baseEm: (NSColor, CGFloat)?

    if entry.active {
      let frac = CGFloat(entry.tokens) / maxTokens
      h = baseHeight + pow(frac, 0.58) * maxBarHeight
      let t = min(1, max(0, pow(frac, 0.55)))
      if entry.id == todayId {
        top = todayTop.lerp(highColor, t * 0.35)
        side = top.scaled(0.76)
        baseEm = (NSColor(srgbRed: 0.16, green: 0.78, blue: 0.72, alpha: 1), dark ? 0.18 : 0.08)
      } else {
        top = t < 0.5 ? lowColor.lerp(midColor, t * 2) : midColor.lerp(highColor, (t - 0.5) * 2)
        side = top.scaled(dark ? 0.72 : 0.78)
        if dark {
          baseEm = (top.nsColor, 0.07)
        }
      }
    }

    let box = SCNBox(width: cellSize, height: h, length: cellSize, chamferRadius: entry.active ? 0.07 : 0.03)
    let topMat = barMaterial(top, roughness: 0.42, emission: baseEm?.0, emissionIntensity: baseEm?.1 ?? 0)
    let sideMat = barMaterial(side, roughness: 0.56, emission: baseEm?.0, emissionIntensity: (baseEm?.1 ?? 0) * 0.7)
    box.materials = [sideMat, sideMat, sideMat, sideMat, topMat, sideMat]

    let node = SCNNode(geometry: box)
    node.position = SCNVector3(x, h / 2, z)
    // Pivot at the bottom face so Y-scale rises cleanly from the floor.
    if animateRise && entry.active {
      node.pivot = SCNMatrix4MakeTranslation(0, -h / 2, 0)
      node.position = SCNVector3(x, 0, z)
      node.scale = SCNVector3(1, 0.02, 1)
      let delay = TimeInterval(entry.col) * 0.016 + TimeInterval(entry.row) * 0.005
      let rise = SCNAction.customAction(duration: 0.34) { n, elapsed in
        let p = min(1.0, max(0.0, Double(elapsed) / 0.34))
        // Smooth cubic ease-out
        let eased = 1.0 - pow(1.0 - p, 3.0)
        n.scale = SCNVector3(1, CGFloat(0.02 + 0.98 * eased), 1)
      }
      node.runAction(.sequence([.wait(duration: delay), rise]))
    }
    let name = "d\(entry.col)_\(entry.row)"
    node.name = name
    mapping[name] = entry
    if let baseEm { emissions[name] = baseEm }
    gridNode.addChildNode(node)

    let half = Double(cellSize / 2)
    for dx in [-half, half] {
      for dz in [-half, half] {
        allCorners.append(simd_double3(Double(x) + dx, 0, Double(z) + dz))
        allCorners.append(simd_double3(Double(x) + dx, Double(h), Double(z) + dz))
      }
    }
  }

  return (gridNode, mapping, emissions, allCorners)
}

@MainActor
private final class ChartViewHolder {
  weak var view: TokenBar3DSCNView?
}

private struct TokenChart3DRepresentable: NSViewRepresentable {
  let points: [DailyUsagePoint]
  let dark: Bool
  let reduceMotion: Bool
  let holder: ChartViewHolder
  let onInteract: () -> Void

  func makeNSView(context: Context) -> TokenBar3DSCNView {
    let view = TokenBar3DSCNView(frame: .zero)
    let scene = SCNScene()
    let rig = ChartOrbitRig()
    scene.rootNode.addChildNode(rig.cameraNode)

    func addLight(_ type: SCNLight.LightType, intensity: CGFloat, from pos: SCNVector3?) {
      let light = SCNLight()
      light.type = type
      light.intensity = intensity * 1000
      let node = SCNNode()
      node.light = light
      if let pos {
        node.position = pos
        node.look(at: SCNVector3(0, 0, 0), up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
      }
      scene.rootNode.addChildNode(node)
    }
    addLight(.ambient, intensity: dark ? 0.65 : 0.78, from: nil)
    addLight(.directional, intensity: 0.85, from: SCNVector3(20, 32, 16))
    addLight(.directional, intensity: 0.30, from: SCNVector3(-16, 20, -12))

    view.scene = scene
    view.pointOfView = rig.cameraNode
    view.rig = rig
    view.backgroundColor = .clear
    view.antialiasingMode = .multisampling4X
    view.rendersContinuously = false
    view.setupTooltip()
    view.onInteract = onInteract
    holder.view = view

    install(into: view, context: context, animateRise: !reduceMotion)
    view.needsInitialFit = true
    return view
  }

  func updateNSView(_ view: TokenBar3DSCNView, context: Context) {
    view.onInteract = onInteract
    let sig = signature
    if context.coordinator.signature != sig {
      install(into: view, context: context, animateRise: false)
      view.needsDisplay = true
    }
  }

  private var signature: String {
    let total = points.reduce(0) { $0 + $1.tokens }
    let active = points.filter(\.active).count
    return "\(points.count)|\(active)|\(total)|\(dark)"
  }

  private func install(into view: TokenBar3DSCNView, context: Context, animateRise: Bool) {
    view.scene?.rootNode.childNode(withName: "daily-grid", recursively: false)?.removeFromParentNode()
    let built = buildDailyBarGrid(points: points, dark: dark, animateRise: animateRise)
    view.scene?.rootNode.addChildNode(built.node)
    view.pointByNodeName = built.mapping
    view.baseEmissions = built.emissions
    view.fitCorners = built.corners
    context.coordinator.signature = signature
    if view.bounds.width > 10, view.bounds.height > 10 {
      view.fitToContent()
    }
  }

  final class Coordinator {
    var signature = ""
  }

  func makeCoordinator() -> Coordinator { Coordinator() }
}

struct TokenChart3DView: View {
  let points: [DailyUsagePoint]
  @State private var holder = ChartViewHolder()
  @State private var showHint = true
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var activeDays: Int { points.filter(\.active).count }
  private var peakTokens: Int { points.map(\.tokens).max() ?? 0 }
  private var totalTokens: Int { points.reduce(0) { $0 + $1.tokens } }

  var body: some View {
    let dark = colorScheme == .dark
    VStack(alignment: .leading, spacing: 6) {
      ZStack {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(dark ? Color.black.opacity(0.22) : Color.black.opacity(0.035))
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(Color.primary.opacity(dark ? 0.08 : 0.06), lineWidth: 0.5)
          )

        if points.isEmpty {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在汇总每日 Token…")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
          }
        } else {
          TokenChart3DRepresentable(
            points: points, dark: dark, reduceMotion: reduceMotion, holder: holder
          ) {
            if showHint {
              withAnimation(.easeOut(duration: 0.2)) { showHint = false }
            }
          }
          .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
      }
      .frame(height: 152)
      .overlay(alignment: .top) {
        HStack(spacing: 4) {
          if showHint {
            Text("拖拽旋转 · 悬停看明细")
              .font(.system(size: 9.5, weight: .medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2.5)
              .background(
                Capsule()
                  .fill(dark ? Color.black.opacity(0.45) : Color.white.opacity(0.75))
              )
              .allowsHitTesting(false)
              .transition(.opacity)
          }
          Spacer()
          chartChip("适配") { holder.view?.fitToContent() }
          chartChip("重置") {
            holder.view?.rig.resetAngle()
            holder.view?.fitToContent()
          }
        }
        .padding(6)
      }

      HStack(spacing: 0) {
        statItem("活跃", "\(activeDays) 天")
        Spacer(minLength: 6)
        statItem("单日峰值", compact(peakTokens))
        Spacer(minLength: 6)
        statItem("近 10 周累计", compact(totalTokens))
      }
      .padding(.horizontal, 2)
    }
  }

  private func chartChip(_ title: String, action: @escaping () -> Void) -> some View {
    let dark = colorScheme == .dark
    return Button(action: action) {
      Text(title)
        .font(.system(size: 9.5, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2.5)
        .background(
          Capsule()
            .fill(dark ? Color.black.opacity(0.45) : Color.white.opacity(0.78))
            .overlay(
              Capsule().strokeBorder(Color.primary.opacity(dark ? 0.12 : 0.08), lineWidth: 0.5)
            )
        )
    }
    .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 9, hoverOpacity: 0.12, pressOpacity: 0.18, pressScale: 0.94))
  }

  private func statItem(_ label: String, _ value: String) -> some View {
    HStack(spacing: 3.5) {
      Text(label)
        .font(.system(size: 10))
        .foregroundStyle(.tertiary)
      Text(value)
        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }
  }

  private func compact(_ n: Int) -> String {
    switch n {
    case 1_000_000_000...: return String(format: "%.2fB", Double(n) / 1_000_000_000)
    case 1_000_000...: return String(format: "%.2fM", Double(n) / 1_000_000)
    case 1_000...: return String(format: "%.1fK", Double(n) / 1_000)
    default: return "\(n)"
    }
  }
}
