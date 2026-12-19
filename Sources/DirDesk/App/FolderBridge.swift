import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DirDeskCore
import SwiftUI

@MainActor
final class FolderBridge: ObservableObject {
  static let shared = FolderBridge()
  @Published var enabled = UserDefaults.standard.bool(forKey: "WumiFolderShortcut")
  @Published var conflict = false
  @Published var automatic = UserDefaults.standard.bool(forKey: "WumiVerifiedPanelJump") {
    didSet {
      UserDefaults.standard.set(automatic, forKey: "WumiVerifiedPanelJump")
      if !automatic {
        stopFollowing()
        jumpTask?.cancel()
        dismiss()
      }
    }
  }
  private var observer: AXObserver?
  private var watched: NSRunningApplication?
  private var pendingSheet: Task<Void, Never>?
  private var jumping = false
  private var showingPaths = false
  private var preparing: Task<Void, Never>?
  private func stopFollowing() {
    preparing?.cancel()
    preparing = nil
    pendingSheet?.cancel()
    pendingSheet = nil
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
    observer = nil
    watched = nil
  }
  // Observe only an application explicitly targeted via the Wumi shortcut.
  // Never install a keyboard monitor or inspect unrelated applications.
  private func follow(_ app: NSRunningApplication) {
    guard watched != app || observer == nil else { return }
    stopFollowing()
    let pid = app.processIdentifier
    var listener: AXObserver?
    guard
      AXObserverCreate(
        pid,
        { _, _, _, _ in
          Task { @MainActor in FolderBridge.shared.sheetChanged() }
        }, &listener) == .success, let listener
    else { return }
    let root = AXUIElementCreateApplication(pid)
    for event in [
      kAXSheetCreatedNotification, kAXFocusedWindowChangedNotification,
      kAXWindowCreatedNotification,
    ] {
      AXObserverAddNotification(listener, root, event as CFString, nil)
    }
    observer = listener
    watched = app
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(listener), .commonModes)
  }
  private func sheetChanged() {
    guard automatic, enabled, preparing == nil, !jumping, trusted, let watched,
      !watched.isTerminated,
      NSWorkspace.shared.frontmostApplication == watched
    else { return }
    pendingSheet?.cancel()
    pendingSheet = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 140_000_000)
      guard !Task.isCancelled, let self, !jumping, self.watched == watched,
        self.preparing == nil, NSWorkspace.shared.frontmostApplication == watched
      else { return }
      if let target = NativeFolderJump(), target.hasPathField {
        if !self.showingPaths { self.present(target) }
      } else if self.showingPaths {
        self.dismiss()
      }
    }
  }
  func install() {
    stopFollowing()
    dismiss()
    jumpTask?.cancel()
    GlobalHotKey.shared.unregister(.projectFolders)
    conflict = false
    guard enabled else { return }
    conflict =
      GlobalHotKey.shared.register(
        .projectFolders, keyCode: UInt32(kVK_ANSI_G),
        modifiers: UInt32(cmdKey | optionKey | shiftKey)
      ) { [weak self] in self?.show() } != noErr
  }
  struct Group: Identifiable {
    let id: String
    let urls: [URL]
  }
  var trusted: Bool { AXIsProcessTrusted() }
  func groups() -> [Group] {
    guard let model = (NSApp.delegate as? AppDelegate)?.activeController?.model else { return [] }
    var open =
      [model.activePane.currentDirectory].compactMap { $0 }
      + model.activeTab.panes.compactMap(\.currentDirectory)
    var saved = [URL]()
    if let id = model.activeTab.namedWorkspaceID {
      open += model.tabs.filter { $0.namedWorkspaceID == id }.flatMap {
        $0.panes.compactMap(\.currentDirectory)
      }
      for r in ProjectLibrary.shared.storage.projects[id]?.resources ?? [] {
        if case .folder(let u) = r { saved.append(u) }
      }
    }
    let recent = LibraryModel.shared.recent.map(\.url).filter(\.hasDirectoryPath)
    var seen = Set<String>()
    return [("已打开的目录", open), ("项目常用", saved), ("最近访问", recent)].compactMap { title, entries in
      var group = [URL]()
      for u in entries where u.isFileURL && seen.count < 12 {
        if seen.insert(u.standardizedFileURL.path).inserted { group.append(u) }
      }
      return group.isEmpty ? nil : Group(id: title, urls: group)
    }
  }
  func folders() -> [URL] { groups().flatMap(\.urls) }
  func title(_ u: URL) -> String {
    let parent = u.deletingLastPathComponent().lastPathComponent
    return parent.isEmpty || u.path == "/" ? u.path : u.lastPathComponent + "    ·    " + parent
  }
  private var palette: NSPanel?
  private var paletteAnimator: WumiWindowSpringAnimator?
  private var paletteGeneration = 0
  private var dismissTimer: Timer?
  private var ownerObserver: NSObjectProtocol?
  private var clickObserver: Any?
  private var keyObserver: Any?
  private var jumpTask: Task<Void, Never>?
  func dismiss(animated: Bool = true) {
    showingPaths = false
    if let clickObserver { NSEvent.removeMonitor(clickObserver) }
    if let keyObserver { NSEvent.removeMonitor(keyObserver) }
    if let ownerObserver { NSWorkspace.shared.notificationCenter.removeObserver(ownerObserver) }
    ownerObserver = nil
    clickObserver = nil
    keyObserver = nil
    dismissTimer?.invalidate()
    dismissTimer = nil
    guard let existing = palette else { return }
    paletteGeneration &+= 1
    let gen = paletteGeneration
    let animator = paletteAnimator
    palette = nil
    paletteAnimator = nil
    if animated && existing.isVisible && !WumiMotion.systemReduceMotion {
      existing.ignoresMouseEvents = true
      let current = existing.frame
      let exitFrame = NSRect(x: current.minX, y: current.minY + 5, width: current.width, height: current.height)
      animator?.animate(
        to: exitFrame,
        alpha: 0,
        alphaDuration: 0.11,
        response: 0.18,
        dampingRatio: 1.0
      ) { [weak self, weak existing] in
        guard let existing, (self?.paletteGeneration ?? gen) == gen || self?.palette !== existing else { return }
        existing.orderOut(nil)
        existing.contentView = nil
      }
    } else {
      existing.orderOut(nil)
      existing.contentView = nil
    }
  }
  func show() {
    jumpTask?.cancel()
    pendingSheet?.cancel()
    if let preparing {
      preparing.cancel()
      self.preparing = nil
      return
    }
    if palette != nil {
      dismiss()
      return
    }
    guard automatic, let target = NativeFolderJump(),
      let app = NSWorkspace.shared.frontmostApplication
    else {
      present(nil)
      return
    }
    follow(app)
    preparing = Task { @MainActor [weak self] in
      let ready = await target.prepare()
      guard !Task.isCancelled, let self else { return }
      self.preparing = nil
      guard self.enabled, self.automatic, target.activeTarget else { return }
      self.present(ready ? target : nil)
    }
  }
  private func present(_ target: NativeFolderJump?) {
    dismiss(animated: false)
    showingPaths = target?.hasPathField == true
    let sections = groups()
    let location = NSEvent.mouseLocation
    guard
      let frame = (NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main)?
        .visibleFrame
    else { return }
    let count = sections.reduce(0) { $0 + $1.urls.count }
    let size = NSSize(
      width: 342,
      height: min(frame.height - 20, CGFloat(max(count, 1) * 34 + sections.count * 24 + 82)))
    let x = location.x < frame.midX ? location.x + 16 : location.x - size.width - 16
    let origin = NSPoint(
      x: max(frame.minX + 6, min(frame.maxX - size.width - 6, x)),
      y: max(frame.minY + 6, min(frame.maxY - size.height - 6, location.y - size.height + 48)))
    let targetFrame = NSRect(origin: origin, size: size)
    let startFrame = NSRect(x: origin.x, y: origin.y + 6, width: size.width, height: size.height)
    let window = NSPanel(
      contentRect: startFrame,
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.title = "Wumi 目录"
    window.level = .popUpMenu
    window.hidesOnDeactivate = false
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.contentView = NSHostingView(
      rootView: DirectoryPalette(sections: sections, target: target, bridge: self))
    let animator = WumiWindowSpringAnimator(window: window)
    palette = window
    paletteAnimator = animator
    paletteGeneration &+= 1
    window.alphaValue = 0
    window.orderFrontRegardless()
    animator.animate(
      from: startFrame,
      to: targetFrame,
      alpha: 1,
      alphaDuration: 0.14,
      response: 0.22,
      dampingRatio: 0.88
    )
    clickObserver = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] _ in
      Task { @MainActor in self?.dismiss() }
    }
    keyObserver = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      if event.keyCode == 53 {
        Task { @MainActor in self?.dismiss() }
        return nil
      }
      return event
    }
    ownerObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.dismiss() }
    }
    dismissTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.dismiss() }
    }
  }
  func choose(_ folder: URL, for target: NativeFolderJump) {
    pendingSheet?.cancel()
    dismiss()
    jumpTask?.cancel()
    jumpTask = Task { @MainActor [weak self] in
      guard let self, !Task.isCancelled, self.enabled, self.automatic else { return }
      self.jumping = true
      defer { self.jumping = false }
      let ok = await target.jump(folder)
      if !ok, !target.confirmationSent, !Task.isCancelled, target.activeTarget { self.present(nil) }
    }
  }
  static func copy(_ url: URL) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.path, forType: .string)
  }
}

struct FolderBridgeMenu: View {
  @ObservedObject var bridge = FolderBridge.shared
  var body: some View {
    Menu("打开与保存 · 目录") {
      Text("复制目录，在文件面板按 ⇧⌘G 粘贴")
      ForEach(bridge.folders(), id: \.self) { u in
        Button("复制 " + u.path) { FolderBridge.copy(u) }
      }
      Divider()
      Button(bridge.enabled ? "关闭全局目录菜单" : "启用全局目录菜单 ⇧⌥⌘G") {
        bridge.enabled.toggle()
        UserDefaults.standard.set(bridge.enabled, forKey: "WumiFolderShortcut")
        bridge.install()
      }
      Toggle("验证原生面板后直接前往", isOn: $bridge.automatic).disabled(!bridge.enabled)
      if bridge.conflict { Text("快捷键已被占用") }
    }
  }
}

private struct DirectoryPalette: View {
  let sections: [FolderBridge.Group]
  let target: NativeFolderJump?
  let bridge: FolderBridge
  @State private var hover: URL?
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let dark = colorScheme == .dark
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .center, spacing: 8) {
        Text("Wumi 目录")
          .font(.system(size: 14, weight: .bold, design: .rounded))
        Spacer()
        Button {
          bridge.dismiss()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
        }
        .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.09, pressOpacity: 0.16, pressScale: 0.93))
        .help("收起")
      }
      Text(
        target != nil
          ? "点按前往，也可拖入文件面板"
          : bridge.automatic ? NativeFolderJump.diagnostic + " · 可直接拖入面板" : "把目录拖到打开或保存面板，原文件名不变"
      )
      .font(.system(size: 11))
      .foregroundStyle(.secondary)
      .padding(.bottom, 2)

      if sections.isEmpty {
        Text("请先在 Wumi 打开目录")
          .font(.system(size: 12))
          .foregroundStyle(.tertiary)
          .padding(.vertical, 12)
      }
      ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 2) {
          ForEach(sections) { section in
            Text(section.id)
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(.tertiary)
              .padding(.horizontal, 6)
              .padding(.top, section.id == sections.first?.id ? 2 : 8)
              .padding(.bottom, 2)
            ForEach(section.urls, id: \.self) { url in
              let isHovered = hover == url
              let parent = url.deletingLastPathComponent().lastPathComponent
              HStack(spacing: 7) {
                Image(systemName: "folder.fill")
                  .font(.system(size: 12.5))
                  .foregroundStyle(Color.accentColor)
                Text(url.path == "/" ? "/" : url.lastPathComponent)
                  .font(.system(size: 12.5, weight: .medium))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                  .truncationMode(.middle)
                if !parent.isEmpty && url.path != "/" {
                  Text(parent)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Image(systemName: target == nil ? "hand.draw" : "arrow.turn.down.right")
                  .font(.system(size: 11))
                  .foregroundStyle(isHovered ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                  .padding(.trailing, 28)
              }
              .frame(height: 32)
              .padding(.horizontal, 8)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(
                    isHovered
                      ? Color.accentColor.opacity(dark ? 0.16 : 0.12)
                      : .clear
                  )
              )
              .overlay(DirectoryDrag(url: url, target: target, bridge: bridge))
              .animation(WumiMotion.micro, value: isHovered)
              .onHover { if $0 { hover = url } else if hover == url { hover = nil } }
              .overlay(alignment: .trailing) {
                Button {
                  FolderBridge.copy(url)
                  bridge.dismiss()
                } label: {
                  Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                }
                .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 6, hoverOpacity: 0.12, pressOpacity: 0.18, pressScale: 0.92))
                .help("复制路径")
                .padding(.trailing, 4)
              }
            }
          }
        }
      }
    }
    .font(.system(size: 12.5))
    .padding(14)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      WumiGlassSurface(
        shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
        fallbackMaterial: .hudWindow
      )
    }
    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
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
  }
}
private struct DirectoryDrag: NSViewRepresentable {
  let url: URL
  let target: NativeFolderJump?
  let bridge: FolderBridge
  func makeNSView(context: Context) -> DirectoryHandle { DirectoryHandle() }
  func updateNSView(_ view: DirectoryHandle, context: Context) {
    view.url = url
    view.target = target
    view.bridge = bridge
    view.toolTip = url.path
    view.setAccessibilityElement(true)
    view.setAccessibilityRole(.button)
    view.setAccessibilityLabel("目录 " + url.lastPathComponent)
  }
}
private final class DirectoryHandle: NSView, NSDraggingSource {
  var url: URL?
  var target: NativeFolderJump?
  weak var bridge: FolderBridge?
  var down: NSPoint?
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) { down = event.locationInWindow }
  override func mouseUp(with event: NSEvent) {
    defer { down = nil }
    if down != nil { _ = accessibilityPerformPress() }
  }
  override func accessibilityPerformPress() -> Bool {
    guard let url, let target, let bridge else { return false }
    bridge.choose(url, for: target)
    return true
  }
  override func mouseDragged(with event: NSEvent) {
    guard let down, let url,
      hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) > 3
    else { return }
    self.down = nil
    let drag = NSDraggingItem(pasteboardWriter: url as NSURL)
    drag.setDraggingFrame(
      NSRect(
        origin: convert(event.locationInWindow, from: nil), size: NSSize(width: 32, height: 32)),
      contents: NSWorkspace.shared.icon(for: .folder))
    beginDraggingSession(with: [drag], event: event, source: self)
  }
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { [.copy, .link, .generic] }
  func draggingSession(
    _ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation
  ) {
    if !operation.isEmpty { bridge?.dismiss() }
  }
}
