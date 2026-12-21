import SwiftUI

/// The header spans the panel. Below it the summary and each provider stay intact.
/// Use one column whenever possible. Only a display limit can introduce another column.
struct ActivityPanelLayout: Layout {
  /// AppKit only supplies the intrinsic fitting size while automatic sizing is enabled.
  /// Once measured, the status controller owns the frame so its top edge stays anchored.
  @MainActor static func host<V: View>(_ root: V) -> (NSHostingView<V>, CGSize) {
    let host = NSHostingView(rootView: root)
    let size = host.fittingSize
    host.sizingOptions = []
    return (host, size)
  }

  static let columnWidth: CGFloat = 396
  static let headerHeight: CGFloat = 44
  static let bottom: CGFloat = 12
  static let gap: CGFloat = 8
  let limit: CGSize

  struct Plan {
    var positions: [CGPoint]
    var size: CGSize

    func scale(in limit: CGSize) -> CGFloat {
      min(1, limit.width / max(1, size.width), limit.height / max(1, size.height))
    }
  }

  static func plan(heights: [CGFloat], limit: CGSize) -> Plan {
    // Preserve provider order. Place the summary above the first provider when it fits,
    // otherwise use the shortest column so it never occupies a column unnecessarily.
    func arrange(_ count: Int) -> Plan {
      var columns = Array(repeating: [Int](), count: count)
      var used = Array(repeating: headerHeight + bottom, count: count)
      func shortest() -> Int { used.indices.min { used[$0] < used[$1] } ?? 0 }
      for i in heights.indices.dropFirst() {
        let col = shortest()
        used[col] += heights[i] + (columns[col].isEmpty ? 0 : gap)
        columns[col].append(i)
      }
      if let summary = heights.first {
        let col = used[0] + gap + summary <= limit.height ? 0 : shortest()
        used[col] += summary + (columns[col].isEmpty ? 0 : gap)
        columns[col].insert(0, at: 0)
      }
      var positions = Array(repeating: CGPoint.zero, count: heights.count)
      for (col, blocks) in columns.enumerated() {
        var y = headerHeight
        for i in blocks {
          positions[i] = CGPoint(x: CGFloat(col) * (columnWidth - 13), y: y)
          y += heights[i] + gap
        }
      }
      let width = columnWidth + CGFloat(count - 1) * (columnWidth - 13)
      return Plan(positions: positions, size: CGSize(width: width, height: ceil(used.max() ?? 0)))
    }

    var best = arrange(1)
    for count in heights.indices.dropFirst() {
      if best.scale(in: limit) == 1 { break }
      let next = arrange(count + 1)
      if next.scale(in: limit) > best.scale(in: limit) { best = next }
    }
    return best
  }

  func makeCache(subviews: Subviews) -> Plan {
    let proposal = ProposedViewSize(width: Self.columnWidth, height: nil)
    return Self.plan(
      heights: subviews.dropFirst().map { ceil($0.sizeThatFits(proposal).height) }, limit: limit)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Plan) -> CGSize {
    // Disclosure and quota changes can change intrinsic height without changing view count.
    cache = makeCache(subviews: subviews)
    return cache.size
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Plan
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: cache.size.width, height: Self.headerHeight))
    for (view, point) in zip(subviews.dropFirst(), cache.positions) {
      view.place(
        at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
        anchor: .topLeading, proposal: ProposedViewSize(width: Self.columnWidth, height: nil))
    }
  }
}

/// Measure the unconstrained content, independent of the animating NSPanel's current frame.
struct ActivityPanelFit: ViewModifier {
  let limit: CGSize
  let changed: (CGSize) -> Void
  @State private var natural: CGSize = .zero

  func body(content: Content) -> some View {
    let scale = min(1, limit.width / max(1, natural.width), limit.height / max(1, natural.height))
    let fitted = CGSize(width: ceil(natural.width * scale), height: ceil(natural.height * scale))
    return
      content
      .fixedSize()
      .onGeometryChange(for: CGSize.self) {
        $0.size
      } action: { size in
        guard size.width > 0, size.height > 0 else { return }
        natural = size
      }
      .scaleEffect(scale, anchor: .topLeading)
      .frame(
        width: natural == .zero ? nil : fitted.width,
        height: natural == .zero ? nil : fitted.height, alignment: .topLeading
      )
      .onChange(of: fitted) { _, size in
        if size.width > 0 && size.height > 0 { changed(size) }
      }
  }
}
