import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DirDeskCore

/// Only a verified native directory sheet may receive navigation confirmation.
/// No pasteboard, dialog button or document action is used.
@MainActor
final class NativeFolderJump {
  private let application: NSRunningApplication
  private let app, window, panel, initial: AXUIElement
  private let pid: pid_t
  private var pathSheet: AXUIElement?
  private var originalName: (AXUIElement, String)?
  private static func id(_ e: AXUIElement) -> String? {
    attribute(e, kAXIdentifierAttribute) as? String
  }
  private static func children(_ e: AXUIElement) -> [AXUIElement]? {
    attribute(e, kAXChildrenAttribute) as? [AXUIElement]
  }
  private static func controls(_ e: AXUIElement, depth: Int = 3) -> [AXUIElement] {
    guard depth > 0, let items = children(e) else { return [] }
    return items.prefix(48).flatMap { child -> [AXUIElement] in
      let role = attribute(child, kAXRoleAttribute) as? String
      return role == "AXGroup" || role == "AXSplitGroup"
        ? controls(child, depth: depth - 1) : [child]
    }
  }

  private static func attribute(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
    var object: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, key as CFString, &object) == .success else { return nil }
    return object
  }
  private static func element(_ e: AXUIElement, _ key: String) -> AXUIElement? {
    guard let o = attribute(e, key), CFGetTypeID(o) == AXUIElementGetTypeID() else { return nil }
    return (o as! AXUIElement)
  }
  private static func path(_ field: AXUIElement) -> [AXUIElement] {
    var result = [field]
    for _ in 0..<18 {
      guard let last = result.last, let parent = element(last, kAXParentAttribute),
        !result.contains(where: { CFEqual($0, parent) })
      else { break }
      result.append(parent)
      if attribute(parent, kAXRoleAttribute) as? String == "AXApplication" { break }
    }
    return result
  }
  private static func native(_ e: AXUIElement) -> Bool {
    PanelJumpPolicy.native(
      role: attribute(e, kAXRoleAttribute) as? String,
      identifier: attribute(e, kAXIdentifierAttribute) as? String)
  }
  static var diagnostic = "未识别到系统面板"
  private static func sheets(_ element: AXUIElement) -> [AXUIElement] {
    let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return children.filter { attribute($0, kAXRoleAttribute) as? String == "AXSheet" }
  }
  private var originalField: AXUIElement?
  private var originalPath: String?
  var hasPathField: Bool { originalField != nil }
  var activeTarget: Bool {
    !Task.isCancelled && AXIsProcessTrusted() && !application.isTerminated
      && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
  }

  private static func userInput() -> [UInt32] {
    [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].map {
      CGEventSource.counterForEventType(.hidSystemState, eventType: $0)
    }
  }
  private func dispatch(_ key: Int, flags: CGEventFlags, check: () -> Bool) -> Bool {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: false)
    else { return false }
    down.flags = flags
    up.flags = []
    guard check(), activeTarget else { return false }
    down.post(tap: .cgSessionEventTap)
    up.post(tap: .cgSessionEventTap)
    return true
  }
  init?() {
    Self.diagnostic = "尚未获得辅助功能权限"
    guard AXIsProcessTrusted() else { return nil }
    Self.diagnostic = "没有可用的前台应用"
    guard AXIsProcessTrusted(), let target = NSWorkspace.shared.frontmostApplication,
      target.processIdentifier != ProcessInfo.processInfo.processIdentifier
    else { return nil }
    if ProjectTrial.enabled && UserDefaults.standard.bool(forKey: "WumiPanelQA") {
      guard let id = target.bundleIdentifier,
        [
          "com.apple.Preview", "com.apple.TextEdit", "com.microsoft.Word",
          "com.kbwumin13.wumi.transferqa",
        ].contains(id)
      else { return nil }
    }
    application = target
    pid = target.processIdentifier
    app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.2)
    Self.diagnostic = "无法核对当前窗口"
    guard let win = Self.element(app, kAXFocusedWindowAttribute) else { return nil }
    Self.diagnostic = "不是受支持的原生面板"
    let host =
      Self.id(win) == "GoToWindow" ? Self.path(win).dropFirst().first(where: Self.native) : win
    guard let win = host else { return nil }
    let direct = Self.sheets(win)
    let candidates = Self.native(win) ? [win] : direct.filter(Self.native)
    guard candidates.count == 1, let dialog = candidates.first else { return nil }
    Self.diagnostic = "当前面板另有弹窗"
    let nested = Self.sheets(dialog)
    guard Self.children(dialog) != nil,
      nested.isEmpty || (nested.count == 1 && Self.id(nested[0]) == "GoToWindow")
    else { return nil }
    // Remote AppKit panels can have a focused window and no keyboard field
    // until Go to Folder opens. In that case, require the panel itself to be
    // the focused window and its existing child sheet list to be readable.
    Self.diagnostic = "无法核对输入焦点"
    let focus = Self.element(app, kAXFocusedUIElementAttribute) ?? win
    if CFEqual(focus, win) {
      guard CFEqual(win, dialog) || (direct.count == 1 && CFEqual(direct[0], dialog)) else {
        return nil
      }
    }
    let chain = Self.path(focus)
    Self.diagnostic = "焦点不在文件面板"
    guard
      !nested.isEmpty || CFEqual(focus, win) || chain.contains(where: { CFEqual($0, dialog) })
        || (CFEqual(win, dialog)
          && Self.element(focus, kAXWindowAttribute).map { CFEqual($0, win) } == true)
    else { return nil }
    window = win
    initial = focus
    panel = dialog

    if Self.id(dialog) == "save-panel" {
      Self.diagnostic = "无法核对保存文件名"
      let names = Self.controls(dialog).filter { Self.id($0) == "saveAsNameTextField" }
      guard names.count == 1, let name = names.first,
        let value = Self.attribute(name, kAXValueAttribute) as? String
      else { return nil }
      originalName = (name, value)
    }
    if let sheet = nested.first {
      pathSheet = sheet
      Self.diagnostic = "无法核对路径字段"
      guard let field = destination(),
        let value = Self.attribute(field, kAXValueAttribute) as? String
      else { return nil }
      originalField = field
      originalPath = value
    }
  }
  private var current: Bool {
    guard activeTarget,
      let win = Self.element(app, kAXFocusedWindowAttribute), Self.native(panel),
      Self.children(panel) != nil
    else { return false }
    if !CFEqual(window, panel) {
      let attached = Self.sheets(window)
      guard attached.count == 1, CFEqual(attached[0], panel) else { return false }
    }
    if let (name, value) = originalName,
      Self.attribute(name, kAXValueAttribute) as? String != value
    {
      return false
    }
    if CFEqual(win, window) || CFEqual(win, panel) { return true }
    let nested = Self.sheets(panel)
    return nested.count == 1 && CFEqual(nested[0], win) && Self.id(win) == "GoToWindow"
  }
  private func destination() -> AXUIElement? {
    guard current else { return nil }
    let fresh = Self.sheets(panel)
    guard fresh.count == 1, let sheet = fresh.first, Self.id(sheet) == "GoToWindow",
      pathSheet.map({ CFEqual($0, sheet) }) ?? true
    else { return nil }
    pathSheet = sheet
    // Require the exact direct child of the new GoToWindow in every case.
    let direct = Self.children(sheet) ?? []
    let fields = direct.filter { Self.id($0) == "PathTextField" }
    guard fields.count == 1, let field = fields.first,
      PanelJumpPolicy.accepts(
        role: Self.attribute(field, kAXRoleAttribute) as? String,
        subrole: Self.attribute(field, kAXSubroleAttribute) as? String,
        identifier: Self.id(field), sheetID: Self.id(sheet), newSheet: true,
        changedField: !CFEqual(initial, field) || Self.id(initial) == "PathTextField",
        stillFront: current)
    else { return nil }
    guard let key = Self.element(app, kAXFocusedUIElementAttribute), CFEqual(key, field),
      let front = Self.element(app, kAXFocusedWindowAttribute), CFEqual(front, sheet)
    else { return nil }
    return field
  }
  // Ask AppKit for the path sheet before offering any clickable destination.
  // A selection then always follows the same path as a user-opened sheet.
  func prepare() async -> Bool {
    if hasPathField { return current }
    let started = ProcessInfo.processInfo.systemUptime
    Self.diagnostic = "请在文件面板按 ⇧⌘G"
    for _ in 0..<12 {
      if NSEvent.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty {
        break
      }
      try? await Task.sleep(nanoseconds: 25_000_000)
    }
    guard NSEvent.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
      dispatch(
        kVK_ANSI_G, flags: [.maskCommand, .maskShift],
        check: {
          current && Self.sheets(panel).isEmpty
            && Self.element(app, kAXFocusedUIElementAttribute).map { CFEqual(initial, $0) } == true
        })
    else { return false }
    for _ in 0..<24 {
      try? await Task.sleep(nanoseconds: 50_000_000)
      guard activeTarget, ProcessInfo.processInfo.systemUptime - started < 1.6 else { return false }
      if let field = destination(), let value = Self.attribute(field, kAXValueAttribute) as? String
      {
        originalField = field
        originalPath = value
        return true
      }
    }
    return false
  }

  private(set) var confirmationSent = false
  func jump(_ url: URL) async -> Bool {
    let input = Self.userInput()
    let deadline = ProcessInfo.processInfo.systemUptime + 1.5
    Self.diagnostic = "目录失效或焦点已改变"
    var isDir: ObjCBool = false
    guard url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
      isDir.boolValue, current
    else { return false }
    let value = url.path.hasSuffix("/") ? url.path : url.path + "/"
    guard !value.contains(where: { $0.isNewline || $0 == "\t" }) else { return false }
    guard let originalField, let field = destination(), CFEqual(field, originalField),
      Self.attribute(field, kAXValueAttribute) as? String == originalPath
    else { return false }
    guard activeTarget, !confirmationSent else { return false }
    Self.diagnostic = "目录字段不接受写入"
    guard let same = destination(), CFEqual(same, field),
      ProcessInfo.processInfo.systemUptime < deadline,
      Self.userInput() == input, activeTarget,
      AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString)
        == .success,
      let verified = destination(), CFEqual(field, verified),
      Self.attribute(field, kAXValueAttribute) as? String == value
    else { return false }
    Self.diagnostic = "请手动确认目录"
    try? await Task.sleep(nanoseconds: 220_000_000)
    // Exactly one confirmation. Never retry it or send it to a parent dialog.
    guard
      dispatch(
        kVK_Return, flags: [],
        check: {
          guard let sheet = self.pathSheet,
            let last = self.destination(), CFEqual(last, field),
            Self.attribute(last, kAXValueAttribute) as? String == value,
            let front = Self.element(self.app, kAXFocusedWindowAttribute), CFEqual(front, sheet),
            let key = Self.element(self.app, kAXFocusedUIElementAttribute), CFEqual(key, field)
          else { return false }
          return PanelJumpPolicy.canConfirm(
            before: input, after: Self.userInput(),
            expired: ProcessInfo.processInfo.systemUptime >= deadline,
            modified: !NSEvent.modifierFlags.intersection([.shift, .option, .command, .control])
              .isEmpty,
            stillFront: self.activeTarget)
        })
    else { return false }
    confirmationSent = true
    Self.diagnostic = "请核对面板位置"
    for _ in 0..<15 {
      try? await Task.sleep(nanoseconds: 50_000_000)
      guard current else { return false }
      if Self.sheets(panel).isEmpty {
        let locations = Self.controls(panel, depth: 5).filter { Self.id($0) == "where popup" }
        if locations.count == 1, let location = locations.first,
          let title = Self.attribute(location, kAXValueAttribute) as? String,
          title == url.lastPathComponent
            || title == FileManager.default.displayName(atPath: url.path)
        {
          return true
        }
      }
    }
    return false
  }
}
