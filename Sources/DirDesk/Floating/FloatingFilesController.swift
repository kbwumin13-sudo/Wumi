import AppKit
import Combine
import DirDeskCore
import SwiftUI

/// Floating panel that stays above other apps and can become key for keyboard navigation.
final class FloatingFilesPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Borderless windows are otherwise left out of the app's accessibility window list.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .window }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .floatingWindow }
    override func accessibilityTitle() -> String? { title }
}

/// Floating Files: a mini browser plus the staging shelf (File Transit), opened by the global
/// shortcut, the menu bar item, the sidebar entry or a screen-edge hot zone.
@MainActor
final class FloatingFilesController: NSObject, NSWindowDelegate, BrowserActionHandler, ObservableObject {
    static let shared = FloatingFilesController()

    private var panel: FloatingFilesPanel?
    private var springAnimator: WumiWindowSpringAnimator?
    let pane: PaneRuntime
    weak var appDelegate: AppDelegate?
    private var cancellables: Set<AnyCancellable> = []
    private var visibilityGeneration = 0
    private var menuTracking=false
    /// "Keep Open": when off, the window hides as soon as another window or app takes focus.
    @Published var keepsOpen = false

    private override init() {
        let store = FileFloatingStore.shared
        let start = store.configuration.lastDirectory.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var configuration = ViewConfiguration()
        configuration.mode = store.configuration.viewMode
        configuration.visibleListColumns = [.name, .modificationDate, .size]
        pane = PaneRuntime(directory: start, configuration: configuration)
        super.init()
        pane.onStateChange = { [weak self] in self?.persistLocation() }
        NotificationCenter.default.publisher(for:NSMenu.didBeginTrackingNotification).sink { [weak self] _ in
            self?.menuTracking=true
        }.store(in:&cancellables)
        NotificationCenter.default.publisher(for:NSMenu.didEndTrackingNotification).sink { [weak self] _ in
            self?.menuTracking=false
        }.store(in:&cancellables)
    }

    var isVisible: Bool { panel?.isVisible ?? false }
    @Published private(set) var sizeObservationEnabled = false
    private var browserVisible = false

    func setBrowserVisible(_ visible: Bool) {
        browserVisible = visible
        updateSizeObservation()
    }

    private func updateSizeObservation() {
        let enabled = isVisible && browserVisible
        if sizeObservationEnabled != enabled { sizeObservationEnabled = enabled }
        pane.setSizeObservationActive(enabled)
    }

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        dropAccepted(); collecting=false
        if panel == nil { buildPanel() }
        guard let panel else { return }
        let origin = restingOrigin(for: panel)
        presentPanel(panel, at: origin, slideOffset: edgeSlideOffset())
    }

    @Published var dropGeneration = 0
    private(set) var collecting=false
    @Published private(set) var mediumSize=true
    private var previousLargeSize:NSSize?
    func toggleSize() {
        guard let panel else { return }
        let current = panel.frame
        if !mediumSize { previousLargeSize = current.size }
        let next = mediumSize ? (previousLargeSize ?? TransitPlacement.large) : TransitPlacement.standard
        let bounds = panel.screen?.visibleFrame ?? current
        let target = NSRect(origin: Self.topOrigin(in: bounds, size: next), size: next)
        mediumSize = next.width < 680
        let animator = springAnimator ?? {
            let created = WumiWindowSpringAnimator(window: panel)
            springAnimator = created
            return created
        }()
        animator.animate(
            to: target,
            alpha: resolvedOpacity(),
            response: 0.28,
            dampingRatio: 0.86
        ) { [weak self] in
            self?.persistPanelSize()
        }
    }
    private var dragWatch:Timer?
    func dropAccepted() {
        dragWatch?.invalidate()
        dragWatch=nil
    }
    func showCollection(at point:NSPoint?=nil,dragging:Bool=false) {
        if panel==nil {buildPanel()}
        guard let panel else {return}
        let point=point ?? NSEvent.mouseLocation
        let original=panel.isVisible && !panel.ignoresMouseEvents && panel.screen?.frame.contains(point)==true
        dropGeneration += 1
        dropAccepted()
        collecting=true
        if original && dragging {return}
        guard let frame=(NSScreen.screens.first{$0.frame.contains(point)} ?? NSScreen.main)?.visibleFrame else {return}
        let origin=Self.topOrigin(in:frame,size:panel.frame.size)
        presentPanel(panel,at:origin,slideOffset:.zero,passive:dragging)
        if dragging && !original {
            let timer=Timer(timeInterval:0.08,repeats:true){ [weak self] t in
                MainActor.assumeIsolated {
                    guard let self else {t.invalidate();return}
                    guard NSEvent.pressedMouseButtons & 1 == 0 else {return}
                    t.invalidate()
                    let generation=self.visibilityGeneration
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.16){[weak self] in
                        guard let self,self.visibilityGeneration==generation,self.dragWatch != nil else {return}
                        self.dropAccepted()
                        self.hide()
                    }
                }
            }
            dragWatch=timer
            RunLoop.main.add(timer,forMode:.common)
        }
    }
    func showStaging(passive:Bool=false) {
        dropAccepted(); collecting=false
        if panel == nil { buildPanel() }
        dropGeneration += 1
        if passive,let panel { presentPanel(panel,at:restingOrigin(for:panel),slideOffset:.zero,passive:true) }
        else {show()}
    }
    func receiveDrag(at point:NSPoint?=nil) {
        if dragWatch == nil {showCollection(at:point,dragging:true)}
    }
    func didTransfer(_ operation:NSDragOperation) {
        guard collecting,!keepsOpen,!operation.isEmpty else {return}
        hide()
    }
    private func presentPanel(_ panel: FloatingFilesPanel, at targetOrigin: NSPoint, slideOffset: NSPoint, passive:Bool = false) {
        visibilityGeneration &+= 1
        if !collecting && pane.loadState == .idle { pane.load() }
        let targetAlpha = resolvedOpacity()
        let targetFrame = NSRect(origin: targetOrigin, size: panel.frame.size)
        let wasVisible = panel.isVisible && panel.alphaValue > 0.05
        let animator = springAnimator ?? {
            let created = WumiWindowSpringAnimator(window: panel)
            springAnimator = created
            return created
        }()
        if !wasVisible {
            animator.stop()
            let startOrigin = WumiMotion.systemReduceMotion
                ? targetOrigin
                : NSPoint(x: targetOrigin.x + slideOffset.x, y: targetOrigin.y + slideOffset.y)
            panel.setFrame(NSRect(origin: startOrigin, size: targetFrame.size), display: true)
        }
        // Order a visible panel first. Ordering a fully transparent panel can
        // leave it outside the compositor on its first presentation.
        panel.alphaValue = targetAlpha
        panel.ignoresMouseEvents = false
        if passive { panel.orderFrontRegardless() }
        else { NSApp.unhideWithoutActivation(); panel.makeKeyAndOrderFront(nil) }
        animator.animate(to: targetFrame, alpha: targetAlpha, response: 0.27, dampingRatio: 0.84)
        updateSizeObservation()
        if !passive { activateApp() }
        appDelegate?.watcherHub.refresh()
        // The Staging tab rechecks its files (they may have moved while the window was hidden).
        if FileTransitStore.shared.shelfView?.window != nil { FileTransitStore.shared.shelfDidAppear() }
    }

    func hide() {
        dropAccepted()
        guard let panel, panel.isVisible, !panel.ignoresMouseEvents else {
            updateSizeObservation()
            return
        }
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        let offset = edgeSlideOffset()
        let endOrigin = WumiMotion.systemReduceMotion
            ? panel.frame.origin
            : NSPoint(x: panel.frame.origin.x + offset.x, y: panel.frame.origin.y + offset.y)
        let endFrame = NSRect(origin: endOrigin, size: panel.frame.size)
        let animator = springAnimator ?? {
            let created = WumiWindowSpringAnimator(window: panel)
            springAnimator = created
            return created
        }()
        panel.ignoresMouseEvents = true
        animator.animate(
            to: endFrame,
            alpha: 0,
            alphaDuration: 0.10,
            response: 0.17,
            dampingRatio: 1.0
        ) { [weak self, weak panel] in
            guard let self, let panel, self.visibilityGeneration == generation else { return }
            panel.ignoresMouseEvents = false
            panel.orderOut(nil)
            self.updateSizeObservation()
        }
    }

    private func edgeSlideOffset() -> NSPoint { NSPoint(x:0,y:16) }

    private func resolvedOpacity() -> CGFloat {
        let opacity = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : AppModel.shared.preferences.fileTransitPanelOpacity
        return CGFloat(max(0.4, opacity))
    }

    /// Borderless dark rounded window (the original has no title bar: its own tabs and Close button sit on top).
    private func buildPanel() {
        let configuration = FileFloatingStore.shared.configuration
        let panel = FloatingFilesPanel(contentRect: NSRect(x: 0, y: 0, width: configuration.panelWidth, height: configuration.panelHeight),
                                       styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        panel.title = L("Floating Files")
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.isMovable=false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 560, height: 280)
        mediumSize=configuration.panelWidth<680
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.identifier = NSUserInterfaceItemIdentifier("DirDesk.FloatingFiles")
        panel.setAccessibilityTitle(L("Floating Files"))
        panel.contentView = NSHostingView(rootView: FloatingFilesView(pane: pane, controller: self))
        applyOpacity()
        AppModel.shared.$configuration.sink { [weak self] _ in self?.applyOpacity() }.store(in: &cancellables)
        FileFloatingStore.shared.$configuration.sink { [weak self] configuration in
            guard let self, let panel = self.panel, !panel.inLiveResize, !(self.springAnimator?.isAnimating ?? false) else { return }
            self.mediumSize = configuration.panelWidth < 680
            let size = NSSize(width: max(560, configuration.panelWidth), height: configuration.panelHeight)
            if panel.frame.size != size {
                panel.setFrame(NSRect(x: (panel.screen?.visibleFrame.midX ?? panel.frame.midX) - size.width / 2, y: (panel.screen?.visibleFrame.maxY ?? panel.frame.maxY) - size.height, width: size.width, height: size.height), display: true)
            }
        }.store(in: &cancellables)
        self.panel = panel
    }

    /// Window opacity follows the File Transit setting (Reduce Transparency keeps it opaque).
    private func applyOpacity() {
        guard let panel, panel.isVisible else { return }
        panel.alphaValue = resolvedOpacity()
    }

    func windowDidResignKey(_ notification: Notification) {
        // Sheets (settings) and open panels keep it visible; otherwise an unpinned window steps aside.
        guard !collecting,!keepsOpen, !menuTracking, let panel, panel.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        let generation = visibilityGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.visibilityGeneration == generation, !self.keepsOpen, !self.menuTracking,
                  let panel = self.panel, !panel.isKeyWindow, panel.attachedSheet == nil, NSApp.modalWindow == nil else { return }
            if NSApp.keyWindow?.identifier?.rawValue == "SuperPreview.Window" { return }
            // Quick Look opened from this window (Staging or the folder browser) keeps it open.
            if NSApp.keyWindow is QLPreviewPanel { return }
            self.hide()
        }
    }

    // MARK: Helpers for the view

    var panelFrame: NSRect { panel?.frame ?? .zero }

    /// The grip resizes around the center of the display’s upper edge.
    func resizePanel(from start: NSRect, by translation: CGSize) {
        guard let panel else { return }
        let width = max(panel.minSize.width, start.width - translation.width)
        let height = max(panel.minSize.height, start.height + translation.height)
        let visible=panel.screen?.visibleFrame ?? start
        let size=NSSize(width:min(width,visible.width),height:min(height,visible.height))
        panel.setFrame(NSRect(origin:Self.topOrigin(in:visible,size:size),size:size),display:true)
    }

    func persistPanelSize() {

        guard let frame = panel?.frame else { return }
        var config=FileFloatingStore.shared.configuration
        config.panelWidth=frame.width
        config.panelHeight=frame.height
        FileFloatingStore.shared.configuration=config
    }

    @ViewBuilder
    func browserView() -> some View {
        switch pane.viewConfiguration.mode {
        case .icons, .images: FloatingGridHost(pane: pane, controller: self)
        case .columns: FloatingColumnHost(pane: pane, controller: self)
        case .list: FloatingListHost(pane: pane, controller: self)
        }
    }

    func superPreview(_ items: [FileItem]) {
        guard let item = items.first, let controller = appDelegate?.activeController ?? appDelegate?.controllers.first else { return }
        SuperPreviewController.shared.show(item, controller: controller)
    }

    func share(_ items: [FileItem]) {
        guard let view = panel?.contentView, !items.isEmpty else { return }
        NSSharingServicePicker(items: items.map(\.url)).show(relativeTo: NSRect(x: view.bounds.maxX - 200, y: 8, width: 1, height: 1), of: view, preferredEdge: .minY)
    }

    /// "Show in DirDesk": the selection (or the current folder) in the main window.
    func showInMainWindow(_ items: [FileItem]) {
        let targets = items.isEmpty ? [pane.currentDirectory].compactMap { $0 } : items.map(\.url)
        guard !targets.isEmpty else { return }
        if !keepsOpen { hide() }
        if let controller = appDelegate?.activeController ?? appDelegate?.controllers.first, let first = targets.first {
            let folder = items.isEmpty ? first : first.deletingLastPathComponent()
            controller.navigateActivePane(to: folder)
            if !items.isEmpty { controller.activePane.select(urls: targets) }
            controller.window?.makeKeyAndOrderFront(nil)
            activateApp()
        } else {
            appDelegate?.openExternally(targets)
        }
    }

    /// Opens a folder (`select` false) or shows an item in its folder (`select` true) in the frontmost DirDesk window.
    func showInMainWindow(url: URL, select: Bool) {
        if !keepsOpen { hide() }
        let folder = select ? url.deletingLastPathComponent() : url
        if let controller = appDelegate?.activeController ?? appDelegate?.controllers.first {
            controller.navigateActivePane(to: folder)
            if select { controller.activePane.select(urls: [url]) }
            controller.window?.makeKeyAndOrderFront(nil)
        } else if let delegate = appDelegate {
            let controller = delegate.newWindow(directory: folder)
            if select { controller.activePane.select(urls: [url]) }
        }
        activateApp()
    }

    /// Opens below the menu bar near the top center of the screen under the pointer.
    private func restingOrigin(for panel: NSWindow) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        return Self.topOrigin(in:screen.visibleFrame,size:panel.frame.size)
    }

    static func topOrigin(in frame:NSRect,size:NSSize)->NSPoint {
        TransitPlacement.top(in:frame,size:size)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let panel,let frame=panel.screen?.visibleFrame {
            panel.setFrameOrigin(Self.topOrigin(in:frame,size:panel.frame.size))
        }
        persistPanelSize()
    }

    private func persistLocation() {
        if let directory = pane.currentDirectory, FileFloatingStore.shared.configuration.lastDirectory != directory {
            FileFloatingStore.shared.configuration.lastDirectory = directory
        }
        if FileFloatingStore.shared.configuration.viewMode != pane.viewConfiguration.mode {
            FileFloatingStore.shared.configuration.viewMode = pane.viewConfiguration.mode
        }
        appDelegate?.watcherHub.refresh()
    }

    // MARK: BrowserActionHandler

    func activate(pane: PaneRuntime) {}

    func open(_ items: [FileItem], in pane: PaneRuntime, newTab: Bool) {
        if let folder = items.first(where: \.isBrowsableFolder) {
            pane.open(folder.url)
        }
        for file in items where !file.isBrowsableFolder { NSWorkspace.shared.open(file.url, configuration: .init(), completionHandler: nil) }
    }

    func contextMenu(for items: [FileItem], in pane: PaneRuntime) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(L("Open"), symbol: "arrow.up.forward.square") { [weak self] in self?.open(items, in: pane, newTab: false) })
        menu.addItem(ClosureMenuItem(L("Add to File Transit"), symbol: "shippingbox") { FileTransitStore.shared.add(items.map(\.url)) })
        menu.addItem(ClosureMenuItem(L("Copy"), symbol: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(items.map { $0.url as NSURL })
        })
        menu.addItem(ClosureMenuItem(L("Reveal in Finder"), symbol: "macwindow") { NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url)) })
        menu.addItem(ClosureMenuItem(L("Quick Look"), symbol: "eye") { [weak self] in self?.quickLook() })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Open in Wumi"), symbol: "macwindow.badge.plus") { [weak self] in
            self?.appDelegate?.openExternally(items.map(\.url))
        })
        return menu
    }

    func backgroundMenu(in pane: PaneRuntime) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(L("Refresh"), symbol: "arrow.clockwise") { pane.reload() })
        if let directory = pane.currentDirectory {
            menu.addItem(ClosureMenuItem(L("Open in Wumi"), symbol: "macwindow.badge.plus") { [weak self] in
                self?.appDelegate?.openExternally([directory])
            })
        }
        return menu
    }

    func commitRename(_ item: FileItem, to name: String, in pane: PaneRuntime) {
        if let renamed = try? FileOperations.rename(item.url, to: name, undoManager: panel?.undoManager) {
            pane.reload()
            pane.select(urls: [renamed])
        }
    }

    func perform(_ command: ShortcutCommand) {
        switch command {
        case .navigateUp: pane.goUp()
        case .navigateBack: pane.goBack()
        case .navigateForward: pane.goForward()
        case .quickLook: quickLook()
        default: break
        }
    }

    func previewWithSpace(_ items: [FileItem], in pane: PaneRuntime) -> Bool { false }

    func acceptDrop(_ urls: [URL], into directory: URL, operation: NSDragOperation, in pane: PaneRuntime) -> Bool {
        appDelegate?.operations.start(.init(kind: operation == .move ? .move : .copy, sources: urls, destination: directory),
                                      undoManager: panel?.undoManager) { _ in pane.reload() }
        return true
    }

    private func quickLook() {
        guard let panel = QLPreviewPanelBridge.panel else { return }
        panel.isVisible ? panel.orderOut(nil) : panel.makeKeyAndOrderFront(nil)
    }
}

import Quartz

enum QLPreviewPanelBridge {
    static var panel: QLPreviewPanel? { QLPreviewPanel.shared() }
}

private struct FloatingListHost: NSViewControllerRepresentable {
    let pane: PaneRuntime
    @ObservedObject var controller: FloatingFilesController
    func makeNSViewController(context: Context) -> FileListController {
        let browser = FileListController(pane: pane, handler: controller)
        browser.setSizeRequestsEnabled(controller.sizeObservationEnabled)
        return browser
    }
    func updateNSViewController(_ browser: FileListController, context: Context) { browser.setSizeRequestsEnabled(controller.sizeObservationEnabled) }
    static func dismantleNSViewController(_ browser: FileListController, coordinator: ()) { browser.stopSizeRequests() }
}

private struct FloatingGridHost: NSViewControllerRepresentable {
    let pane: PaneRuntime
    @ObservedObject var controller: FloatingFilesController
    func makeNSViewController(context: Context) -> FileGridController {
        let browser = FileGridController(pane: pane, handler: controller, gallery: false)
        browser.setSizeRequestsEnabled(controller.sizeObservationEnabled)
        return browser
    }
    func updateNSViewController(_ browser: FileGridController, context: Context) { browser.setSizeRequestsEnabled(controller.sizeObservationEnabled) }
    static func dismantleNSViewController(_ browser: FileGridController, coordinator: ()) { browser.stopSizeRequests() }
}

private struct FloatingColumnHost: NSViewControllerRepresentable {
    let pane: PaneRuntime
    let controller: FloatingFilesController
    func makeNSViewController(context: Context) -> ColumnBrowserController { ColumnBrowserController(pane: pane, handler: controller) }
    func updateNSViewController(_ nsViewController: ColumnBrowserController, context: Context) {}
}
