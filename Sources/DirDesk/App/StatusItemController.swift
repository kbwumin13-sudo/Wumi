import AppKit
import DirDeskCore
import SwiftUI

/// Menu bar item for Floating Files / File Transit (shown when the preference is on).
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
  static let shared = StatusItemController()
  private var item: NSStatusItem?
  private weak var delegate: AppDelegate?

  private var panel: NSPanel?
  private var springAnimator: WumiWindowSpringAnimator?
  private var panelGeneration = 0
  private var pending: DispatchWorkItem?
  private var outsideClickMonitor: Any?
  private var keyDownMonitor: Any?
  private var animationTimer: Timer?
  private var animationStep = 0
  private var pinned = false
  private var dragging = false
  private let center = ActivityCenter.shared
  private var contentGeneration = 0
  private var desiredSize = CGSize.zero
  private var panelAnchor = CGRect.zero
  private var panelArea = CGRect.zero
  private var panelLimit = CGSize.zero

  private var burstUntil: Date?
  private var burstEnd: Task<Void, Never>?
  private var visual: MenuBarActivityVisual?
  private var frames = [Int: NSImage]()

  override init() {
    super.init()
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(motionChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  @objc private func motionChanged() { updateIcon() }

  func updateIcon(completion: Bool = false) {
    guard center.enabled, let item, let button = item.button else {
      stopAnimation()
      burstEnd?.cancel()
      burstUntil = nil
      visual = nil
      frames.removeAll()
      if let item, let button = item.button {
        button.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: L("Floating Files"))
        button.setAccessibilityLabel(L("Floating Files"))
        button.title = ""
        item.length = NSStatusItem.squareLength
        button.toolTip = L("Floating Files")
      }
      return
    }
    let summary = center.work.presentation.summary
    if completion {
      burstUntil = Date().addingTimeInterval(6)
      burstEnd?.cancel()
      burstEnd = Task { [weak self] in
        try? await Task.sleep(for: .seconds(6))
        guard !Task.isCancelled else { return }
        self?.burstUntil = nil
        self?.updateIcon()
      }
    } else if summary.justCompletedCount == 0 {
      burstEnd?.cancel()
      burstUntil = nil
    }
    let badge = summary.badge(burst: burstUntil != nil, compact: center.compact)
    let motion = !WumiMotion.systemReduceMotion
    let next = MenuBarActivityVisual(tightestRemaining: UsageDashboard.shared.tightestRemaining,
      working: summary.runningCount > 0, badge: badge, phase: 0,
      completionBurstProgress: motion && badge == .justCompleted ? 0 : nil)
    if next != visual { frames.removeAll(keepingCapacity: true); visual = next }
    if motion && (next.working || badge == .waiting || badge == .justCompleted) {
      startAnimationIfNeeded()
    } else { stopAnimation() }
    drawFrame()
    let description = summary.description
    button.setAccessibilityLabel(description.isEmpty ? "Wumi" : "Wumi，" + description)
    button.title = center.compact && summary.attentionCount > 0 ? " \(summary.attentionCount)" : ""
    button.toolTip = nil
    item.length = NSStatusItem.variableLength
  }

  // The 12 Hz path only replaces a cached image. No quota, session or accessibility work.
  private func drawFrame() {
    guard let visual, let button = item?.button else { return }
    let step = animationStep % 24
    if let image = frames[step] { button.image = image; return }
    let burst = visual.completionBurstProgress.flatMap { _ in burstUntil.map { min(1, max(0, 1 - $0.timeIntervalSinceNow / 6)) } }
    let image = AgentBarRenderer.unifiedMenuIcon(visual: .init(
      tightestRemaining: visual.tightestRemaining, working: visual.working, badge: visual.badge,
      phase: step, completionBurstProgress: burst))
    if burst == nil { frames[step] = image }
    button.image = image
  }

  private func startAnimationIfNeeded() {
    guard animationTimer == nil else { return }
    let timer = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.animationStep &+= 1
        self.drawFrame()
      }
    }
    timer.tolerance = 0.015
    RunLoop.main.add(timer, forMode: .common)
    animationTimer = timer
  }

  private func stopAnimation() {
    animationTimer?.invalidate()
    animationTimer = nil
    animationStep = 0
  }

  func details(_ pin: Bool = true) {
    pending?.cancel()
    guard center.enabled, !dragging, let button = item?.button, let window = button.window,
      let screen = window.screen
    else { return }
    if panel == nil {
      let p = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: ActivityPanelLayout.columnWidth, height: 1),
        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
      p.level = .popUpMenu
      p.hidesOnDeactivate = false
      p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      p.isReleasedWhenClosed = false
      p.isOpaque = false
      p.backgroundColor = .clear
      p.hasShadow = true
      p.identifier = NSUserInterfaceItemIdentifier("Wumi.ActivityPanel")
      panel = p
      springAnimator = WumiWindowSpringAnimator(window: p)
    }
    guard let panel else { return }
    let visibleNow = panel.isVisible && !panel.ignoresMouseEvents && panel.alphaValue > 0.05
    if pin && pinned && visibleNow {
      hide()
      return
    }
    pinned = pin
    panelGeneration &+= 1
    panelAnchor = window.convertToScreen(button.convert(button.bounds, to: nil))
    panelArea = screen.visibleFrame.insetBy(dx: 8, dy: 8)
    let limit = CGSize(width: floor(panelArea.width),
      height: floor(min(panelAnchor.minY - 6, panelArea.maxY) - panelArea.minY))
    if !panel.isVisible || panel.ignoresMouseEvents || limit != panelLimit {
      contentGeneration &+= 1
      let generation = contentGeneration
      panelLimit = limit
      let view = ActivityView(maximumSize: limit, sizeChanged: { [weak self] size in
        DispatchQueue.main.async {
          guard let self, self.contentGeneration == generation else { return }
          self.resizePanel(to: size)
        }
      }).onHover { [weak self] in self?.hover($0) }
      let (host, initialSize) = ActivityPanelLayout.host(view)
      desiredSize = fittedSize(initialSize)
      panel.contentView = host
    }
    let targetFrame = panelFrame(for: desiredSize)
    let startFrame = visibleNow
      ? nil
      : targetFrame.offsetBy(dx: 0, dy: 8)

    panel.ignoresMouseEvents = false
    if !visibleNow {
      panel.alphaValue = 0
      panel.setFrame(startFrame ?? targetFrame, display: false)
    }
    panel.orderFrontRegardless()
    if pin {
      installOutsideClickMonitor()
    } else {
      removeOutsideClickMonitor()
    }
    installKeyDownMonitor()
    springAnimator?.animate(
      from: startFrame,
      to: targetFrame,
      alpha: 1,
      alphaDuration: 0.14,
      response: 0.24,
      dampingRatio: 0.88
    )
    center.refresh(verifyDeliveries: false)
    UsageDashboard.shared.appear()
  }

  private func fittedSize(_ natural: CGSize) -> CGSize {
    let scale = min(1, panelLimit.width / max(1, natural.width), panelLimit.height / max(1, natural.height))
    return CGSize(width: min(panelLimit.width, ceil(natural.width * scale)),
      height: min(panelLimit.height, ceil(natural.height * scale)))
  }

  private func panelFrame(for size: CGSize) -> CGRect {
    let x = max(panelArea.minX, min(panelAnchor.midX - size.width / 2, panelArea.maxX - size.width))
    return CGRect(x: x, y: min(panelAnchor.minY - 6, panelArea.maxY) - size.height,
      width: size.width, height: size.height)
  }

  private func resizePanel(to natural: CGSize) {
    guard let panel, panel.isVisible, !panel.ignoresMouseEvents else { return }
    let size = fittedSize(natural)
    guard size != desiredSize else { return }
    desiredSize = size
    springAnimator?.animate(to: panelFrame(for: size), alpha: 1, alphaDuration: 0.12,
      response: 0.22, dampingRatio: 1)
  }

  func hide() {
    pending?.cancel()
    pinned = false
    removeOutsideClickMonitor()
    removeKeyDownMonitor()
    UsageDashboard.shared.disappear()
    contentGeneration &+= 1
    guard let panel, panel.isVisible, !panel.ignoresMouseEvents else { return }
    panelGeneration &+= 1
    let generation = panelGeneration
    panel.ignoresMouseEvents = true
    let current = panel.frame
    let exitFrame = NSRect(x: current.minX, y: current.minY + 6, width: current.width, height: current.height)
    springAnimator?.animate(
      to: exitFrame,
      alpha: 0,
      alphaDuration: 0.12,
      response: 0.20,
      dampingRatio: 1.0
    ) { [weak self, weak panel] in
      guard let self, let panel, self.panelGeneration == generation else { return }
      panel.orderOut(nil)
      panel.contentView = nil
      panel.ignoresMouseEvents = false
      panel.alphaValue = 1
    }
  }

  func hover(_ inside: Bool) {
    pending?.cancel()
    guard !pinned, !dragging, center.enabled else { return }
    let item = DispatchWorkItem { [weak self] in
      if inside { self?.details(false) } else { self?.hide() }
    }
    pending = item
    DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? 0.15 : 0.28), execute: item)
  }

  private func installOutsideClickMonitor() {
    guard outsideClickMonitor == nil else { return }
    outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] _ in
      Task { @MainActor in
        guard let self, self.pinned, let panel = self.panel else { return }
        let loc = NSEvent.mouseLocation
        if panel.frame.contains(loc) { return }
        if let button = self.item?.button, let btnWin = button.window {
          let btnRect = btnWin.convertToScreen(button.convert(button.bounds, to: nil))
          if btnRect.contains(loc) { return }
        }
        self.hide()
      }
    }
  }

  private func removeOutsideClickMonitor() {
    if let monitor = outsideClickMonitor {
      NSEvent.removeMonitor(monitor)
      outsideClickMonitor = nil
    }
  }

  private func installKeyDownMonitor() {
    guard keyDownMonitor == nil else { return }
    keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      if event.keyCode == 53 { // Escape
        Task { @MainActor in self?.hide() }
        return nil
      }
      return event
    }
  }

  private func removeKeyDownMonitor() {
    if let monitor = keyDownMonitor {
      NSEvent.removeMonitor(monitor)
      keyDownMonitor = nil
    }
  }

  func install(delegate: AppDelegate?) {
    self.delegate = delegate
    guard !UserDefaults.standard.bool(forKey: "DirDeskSnapshotHidden") else { return }
    let wanted =
      AppModel.shared.preferences.showsFileTransitMenuBarItem
      || GlobalSearchController.shared.configuration.enabled
      || DesktopCoordinator.shared.isEnabled || center.enabled
    if wanted, item == nil {
      let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      statusItem.button?.image = NSImage(
        systemSymbolName: "shippingbox", accessibilityDescription: L("Floating Files"))
      statusItem.button?.toolTip = L("Floating Files")
      // A click opens the Floating Files window directly (as the original); the menu is on right-click.
      // The overlay also accepts files dropped on the icon and stages them.
      if let button = statusItem.button {
        let overlay = StatusItemDropView(frame: button.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.hover = { [weak self] in self?.hover($0) }
        overlay.drag = { [weak self] value in
          self?.dragging = value
          self?.hide()
          self?.item?.button?.highlight(value)
        }
        overlay.onClick = { [weak self] in self?.toggleFloatingFiles() }
        overlay.onRightClick = { [weak self] in self?.showMenu() }
        overlay.onDrop = { pasteboard in
          guard FileTransitStore.shared.importPasteboard(pasteboard) else { return false }
          FloatingFilesController.shared.showStaging(passive:true)
          return true
        }
        button.addSubview(overlay)
      }
      item = statusItem
    } else if !wanted, let item {
      NSStatusBar.system.removeStatusItem(item)
      self.item = nil
    }
    if !center.enabled || !wanted { hide() }
    updateIcon()
  }

  private func toggleFloatingFiles() {
    if center.enabled && !AppModel.shared.preferences.showsFileTransitMenuBarItem
      && !GlobalSearchController.shared.configuration.enabled
    {
      details()
      return
    }
    hide()
    if !AppModel.shared.preferences.showsFileTransitMenuBarItem {
      GlobalSearchController.shared.toggle()
      return
    }
    let controller = FloatingFilesController.shared
    if controller.isVisible {
      controller.hide()
    } else {
      controller.show()
    }
  }

  private func showMenu() {
    guard let item, let button = item.button else { return }
    let menu = NSMenu()
    menuNeedsUpdate(menu)
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    if center.enabled {
      menu.addItem(ClosureMenuItem("活动详情 / 收起") { [weak self] in self?.details() })
      menu.addItem(
        ClosureMenuItem(center.compact ? "使用窄图标" : "显示待处理任务数") { [weak self] in
          ActivityCenter.shared.compact.toggle()
          UserDefaults.standard.set(ActivityCenter.shared.compact, forKey: "WumiActivityCompact")
          self?.updateIcon()
        })
    }
    menu.addItem(
      ClosureMenuItem(center.enabled ? "关闭 Agent 活动" : "启用 Agent 活动") {
        ActivityCenter.shared.toggle()
      })
    menu.addItem(.separator())
    if ProjectTrial.enabled {
      let zone = UserDefaults.standard.bool(forKey: "WumiTrialHotZone")
      menu.addItem(
        ClosureMenuItem(zone ? "关闭试用版边缘热区" : "启用试用版边缘热区") {
          UserDefaults.standard.set(!zone, forKey: "WumiTrialHotZone")
          HotZoneController.shared.rebuild()
        })
    }
    let store = FileTransitStore.shared
    let search = ClosureMenuItem(
      L("Miji Search") + "    " + GlobalSearchController.shared.configuration.label
    ) {
      GlobalSearchController.shared.show()
    }
    menu.addItem(search)
    let desktop = ClosureMenuItem(
      DesktopCoordinator.shared.isEnabled
        ? L("Show System Desktop") : L("Manage Desktop Files with Wumi")
    ) {
      DesktopCoordinator.shared.setEnabled(!DesktopCoordinator.shared.isEnabled)
    }
    if !ProjectTrial.enabled { menu.addItem(desktop) }
    menu.addItem(.separator())
    menu.addItem(
      ClosureMenuItem(L("Show Floating Files")) { FloatingFilesController.shared.show() })
    menu.addItem(ClosureMenuItem(L("Add Files or Folders…")) { store.presentAddPanel() })
    if !store.visibleItems.isEmpty {
      menu.addItem(.separator())
      for record in store.visibleItems.prefix(12) {
        // Originals are shown in Finder; imported text, images and links open.
        let entry = ClosureMenuItem(record.name) {
          record.originalPath != nil ? store.revealInFinder([record.id]) : store.open(record.id)
        }
        let icon = TransitThumbnails.placeholder(for: record).copy() as? NSImage
        icon?.size = NSSize(width: 16, height: 16)
        entry.image = icon
        menu.addItem(entry)
      }
      menu.addItem(.separator())
      menu.addItem(ClosureMenuItem(L("Copy All")) { store.copyAll() })
      if !store.isReadOnly {
        menu.addItem(ClosureMenuItem(L("Clear Unlocked Items")) { store.clearUnlocked() })
      }
    }
    if store.canRestore && !store.isReadOnly {
      menu.addItem(
        ClosureMenuItem(L("Restore Recently Removed")) { store.restoreRecentlyRemoved() })
    }
    menu.addItem(.separator())
    menu.addItem(
      ClosureMenuItem(L("New Window")) { [weak self] in
        self?.delegate?.newWindow(directory: nil)
        activateApp()
      })
  }
}

/// Transparent view over the status item button: click, right-click and drops (files, promised files, text,
/// images and links all go to File Transit).
final class StatusItemDropView: NSView {
  var hover: ((Bool) -> Void)?
  var drag: ((Bool) -> Void)?
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: bounds, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
    )
  }
  override func mouseEntered(with event: NSEvent) { hover?(true) }
  override func mouseExited(with event: NSEvent) { hover?(false) }
  override func draggingExited(_ sender: NSDraggingInfo?) { drag?(false) }
  override func draggingEnded(_ sender: NSDraggingInfo) { drag?(false) }
  var onClick: (() -> Void)?
  var onRightClick: (() -> Void)?
  var onDrop: ((NSPasteboard) -> Bool)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    registerForDraggedTypes(TransitPasteboard.acceptedTypes)
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func mouseDown(with event: NSEvent) { onClick?() }
  override func rightMouseDown(with event: NSEvent) { onRightClick?() }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    drag?(true)
    return TransitPasteboard.dropOperation(for: sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    defer { drag?(false) }
    return onDrop?(sender.draggingPasteboard) ?? false
  }
}
