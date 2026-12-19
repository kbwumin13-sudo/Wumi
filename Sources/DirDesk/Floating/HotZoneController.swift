import AppKit
import Combine
import DirDeskCore

/// Transparent windows on a screen edge that open Floating Files on hover (after the hover delay)
/// or immediately when files are dragged into them.
@MainActor
final class HotZoneController {
    static let shared = HotZoneController()
    private var windows: [HotZoneWindow] = []
    private var cancellables: Set<AnyCancellable> = []
    private var observer: NSObjectProtocol?

    func install() {
        rebuild()
        AppModel.shared.$configuration.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.rebuild() }
        }.store(in: &cancellables)
        FileFloatingStore.shared.$configuration.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.rebuild() }
        }.store(in: &cancellables)
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    func rebuild() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        let preferences = AppModel.shared.preferences
        guard preferences.enablesFileTransitIsland, !ProjectTrial.enabled || UserDefaults.standard.bool(forKey:"WumiTrialHotZone") else { return }
        let edge = FileTransitDockEdge.top
        let floating = FileFloatingStore.shared.configuration
        for screen in NSScreen.screens {
            let zone = floating.hotZone(for: screen, edge: edge)
            guard zone.enabled else { continue }
            let frame = Self.frame(for: screen, edge: edge, zone: zone, automatic: preferences.fileTransitDockUsesAutomaticPlacement && !zone.custom)
            let window = HotZoneWindow(frame: frame, hoverDelay: floating.hoverDelay, hoverEnabled: zone.hoverEnabled)
            window.orderFrontRegardless()
            windows.append(window)
        }
    }

    /// "Preview Hot Zone": smoothly fades in and out a rounded blue indicator on every active trigger zone.
    func previewZones() {
        for window in windows {
            let rect = window.frame.insetBy(dx: 0, dy: -2)
            let marker = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            marker.isOpaque = false
            marker.backgroundColor = .clear
            marker.level = .statusBar
            marker.ignoresMouseEvents = true
            let badge = NSView(frame: NSRect(origin: .zero, size: rect.size))
            badge.wantsLayer = true
            badge.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
            badge.layer?.cornerRadius = min(rect.width, rect.height) / 2
            badge.layer?.cornerCurve = .continuous
            marker.contentView = badge
            marker.alphaValue = 0
            marker.orderFrontRegardless()
            WumiMotion.runAppKit(duration: 0.18, timingFunction: WumiMotion.easeOutCurve) {
                marker.animator().alphaValue = 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.35) {
                WumiMotion.runAppKit(duration: 0.28, timingFunction: WumiMotion.easeOutCurve) {
                    marker.animator().alphaValue = 0
                } completion: {
                    Task { @MainActor in marker.orderOut(nil) }
                }
            }
        }
    }

    /// Zone rectangle in screen coordinates. Automatic top placement uses the notch when present.
    static func frame(for screen: NSScreen, edge: FileTransitDockEdge, zone: FileFloatingConfiguration.HotZone, automatic: Bool) -> NSRect {
        let full = screen.frame
        let depth = max(zone.depth, 2)
        switch edge {
        case .top:
            if automatic, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, right.minX > left.maxX {
                // The original covers the whole notch (about 179 × 32 pt on a MacBook Air), not a thin strip.
                let height = max(screen.safeAreaInsets.top, depth)
                return NSRect(x: left.maxX, y: full.maxY - height, width: right.minX - left.maxX, height: height)
            }
            let length = automatic ? 240 : zone.length
            let center = full.minX + full.width * zone.center
            return NSRect(x: center - length / 2, y: full.maxY - depth, width: length, height: depth)
        case .left:
            let length = automatic ? 240 : zone.length
            let center = full.minY + full.height * zone.center
            return NSRect(x: full.minX, y: center - length / 2, width: depth, height: length)
        case .right:
            let length = automatic ? 240 : zone.length
            let center = full.minY + full.height * zone.center
            return NSRect(x: full.maxX - depth, y: center - length / 2, width: depth, height: length)
        }
    }
}

final class HotZoneWindow: NSPanel {
    init(frame: NSRect, hoverDelay: Double, hoverEnabled: Bool) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = HotZoneView(frame: NSRect(origin: .zero, size: frame.size))
        view.hoverDelay = hoverDelay
        view.hoverEnabled = hoverEnabled
        contentView = view
    }

    override var canBecomeKey: Bool { false }
}

final class HotZoneView: NSView {
    var hoverDelay: Double = 0.15
    var hoverEnabled = true
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:)))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        guard hoverEnabled,NSEvent.pressedMouseButtons==0 else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: hoverDelay, repeats: false) { _ in
            MainActor.assumeIsolated { if NSEvent.pressedMouseButtons==0 { FloatingFilesController.shared.show() } }
        }
    }

    override func mouseExited(with event: NSEvent) {
        timer?.invalidate()
    }

    override func performDragOperation(_ sender:NSDraggingInfo)->Bool {
        guard !TransitPasteboard.dropOperation(for:sender).isEmpty else {return false}
        let accepted=FileTransitStore.shared.importPasteboard(sender.draggingPasteboard)
        if accepted {FloatingFilesController.shared.dropAccepted()}
        return accepted
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        timer?.invalidate()
        let operation = TransitPasteboard.dropOperation(for:sender)
        if !operation.isEmpty {
            let point=window?.convertPoint(toScreen:sender.draggingLocation)
            MainActor.assumeIsolated { FloatingFilesController.shared.receiveDrag(at:point) }
        }
        return operation
    }
}
