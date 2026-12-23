import AppKit
import DirDeskCore
import SwiftUI

/// The Staging tab of Floating Files: File Transit's shelf. An AppKit container hosts the SwiftUI content so the
/// whole area, cards included, accepts drops and keyboard commands.
struct FloatingStagingView: NSViewRepresentable {
    let controller: FloatingFilesController

    func makeNSView(context: Context) -> TransitShelfContainerView {
        let container = TransitShelfContainerView(store: .shared)
        let hosting = NSHostingView(rootView: TransitShelfContent())
        hosting.sizingOptions = []
        container.embed(hosting)
        return container
    }

    func updateNSView(_ nsView: TransitShelfContainerView, context: Context) {}
}

/// One row of the shelf list.
private enum TransitShelfRow: Identifiable {
    case item(FileTransitItem, nested: Bool)
    case stack(FileTransitStack, expanded: Bool)

    var id: String {
        switch self {
        case .item(let item, _): "item-\(item.id.uuidString)"
        case .stack(let stack, _): "stack-\(stack.id.uuidString)"
        }
    }
}

private struct BatchDrag: NSViewRepresentable {
    let ids:[UUID]
    func makeNSView(context:Context)->TransitTileView {
        let host=TransitTileView(frame:.zero)
        host.store = .shared
        host.batchIDs=ids
        host.toolTip=L("Drag to the destination. Press Esc to cancel.")
        return host
    }
    func updateNSView(_ host:TransitTileView,context:Context) { host.batchIDs=ids }
}

struct TransitShelfContent: View {
    @ObservedObject var store = FileTransitStore.shared
    @AppStorage("dirdesk-file-transit-thumbnail-scale-v1") private var scale = 0.67
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Card icon size, 14…32 pt (26 pt at the default slider position, as in the original).
    private var iconSize: CGFloat { (14 + 18 * scale).rounded() }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Group {
                    if store.visibleItems.isEmpty { emptyState } else { list }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if store.isDropTargeted {
                    dropHighlight
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
                }
                VStack(spacing: 6) {
                    if let notice = store.notice {
                        TransitNoticeBanner(notice: notice) { store.dismissNotice() }
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                    if let progress = store.exportProgress {
                        TransitExportBanner(progress: progress) { store.cancelExport() }
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.top, 8)
                .padding(.horizontal, 16)
                .animation(WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion), value: store.notice)
                .animation(WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion), value: store.exportProgress != nil)
            }
            .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: store.isDropTargeted)
            if !store.visibleItems.isEmpty { actionRow }
            statusRow
        }
        .onAppear { store.shelfDidAppear() }
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(spacing: 0) {
            ZStack {
                Image(systemName: "tray").font(.system(size: 59, weight: .ultraLight))
                Image(systemName: "doc.text").font(.system(size: 34, weight: .ultraLight)).rotationEffect(.degrees(-12)).offset(x: 4, y: -28)
            }
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
            Text(L("Drag files here")).font(.system(size: 19, weight: .semibold))
                .padding(.top, 14)
                .accessibilityIdentifier("FileTransit.EmptyTitle")
            Text(L("Park files here, then drag them wherever they are needed.")).font(.system(size: 13)).foregroundStyle(.secondary)
                .padding(.top, 12)
                .accessibilityIdentifier("FileTransit.EmptyDescription")
            Text(L("Originals are not moved.")).font(.system(size: 11)).foregroundStyle(.tertiary)
                .padding(.top, 12.5)
        }
        .padding(.top, 8)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dropHighlight: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.accentColor.opacity(0.08)))
            .overlay(alignment: .bottom) {
                Label(L("Drop to add to File Transit"), systemImage: "tray.and.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(.regularMaterial))
                    .padding(.bottom, 14)
            }
            .padding(8)
            .allowsHitTesting(false)
    }

    // MARK: List

    private var rows: [TransitShelfRow] {
        store.visibleStacks.flatMap { stack -> [TransitShelfRow] in
            guard stack.isGroup else { return stack.items.map { .item($0, nested: false) } }
            let expanded = store.expandedStacks.contains(stack.id)
            return [.stack(stack, expanded: expanded)] + (expanded ? stack.items.map { .item($0, nested: true) } : [])
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 9) {
                ForEach(rows) { row in
                    switch row {
                    case .item(let item, let nested):
                        TransitItemCard(item: item, iconSize: iconSize, store: store)
                            .padding(.leading, nested ? 26 : 0)
                            .overlay(alignment: .leading) {
                                if nested {
                                    Capsule().fill(Color.accentColor.opacity(0.45)).frame(width: 2).padding(.vertical, 4).padding(.leading, 11)
                                }
                            }
                    case .stack(let stack, let expanded):
                        TransitStackCard(stack: stack, expanded: expanded, iconSize: iconSize, store: store)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .animation(WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion), value: rows.map(\.id))
        }
        .accessibilityIdentifier("FileTransit.Content")
    }

    // MARK: Bottom rows

    @ObservedObject private var projects = ProjectLibrary.shared
    @ObservedObject private var workspaces = NamedWorkspaceLibrary.shared
    @State private var hoveringBatch = false
    @State private var hoveringFilter = false
    @Environment(\.colorScheme) private var colorScheme

    private var actionRow: some View {
        let ids = store.selectedRecordIDs
        let targets=ids.isEmpty ? store.visibleItems.map(\.id):ids
        return HStack(spacing: 6) {
            Button { if ids.isEmpty { store.copyAll() } else { store.copyToClipboard(ids) } } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 14)).frame(width: 30, height: 22)
            }
            .buttonStyle(TransitBarButtonStyle())
            .help(ids.isEmpty ? L("Copy All") : L("Copy Selection"))
            .accessibilityLabel(ids.isEmpty ? L("Copy All") : L("Copy Selection"))
            .accessibilityIdentifier("FileTransit.CopyAll")
            Button { CheckedExport.show(targets,project:store.collection) } label:{Image(systemName:"checklist").frame(width:26,height:22)}
            .buttonStyle(TransitBarButtonStyle()).help(L("Check and Export…")).accessibilityLabel(L("Check and Export…"))
            .disabled(targets.isEmpty)
            Button {store.chooseDestinationAndExport(targets,clearAfterwards:ids.isEmpty)} label:{
                ViewThatFits(in:.horizontal){
                    Label(ids.isEmpty ? L("Export & Clear") : L("Export Selection…"),systemImage:"square.and.arrow.up").fixedSize()
                    Image(systemName:"square.and.arrow.up").accessibilityLabel(ids.isEmpty ? L("Export & Clear") : L("Export Selection…"))
                }
                    .font(.system(size:13)).padding(.horizontal,6).frame(height:22)
            }
            .buttonStyle(TransitBarButtonStyle())
            .disabled(store.isReadOnly)
            .help(ids.isEmpty ? L("Clear only exported, unlocked items. Keep other project links.") : L("Export and Keep Items"))
            .accessibilityIdentifier("FileTransit.ExportAll")
            HStack(spacing: 5) {
                Image(systemName: "hand.draw")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(ids.isEmpty ? LF("Drag All (%lld)",targets.count) : LF("Drag Selection (%lld)",targets.count))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.accentColor.opacity(hoveringBatch ? 1.0 : 0.92),
                                Color.accentColor
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(hoveringBatch ? 0.32 : 0.20), lineWidth: 0.6)
            )
            .shadow(color: Color.accentColor.opacity(hoveringBatch ? 0.34 : 0.18), radius: hoveringBatch ? 6 : 3, y: 1.5)
            .overlay(BatchDrag(ids: targets))
            .animation(WumiMotion.micro, value: hoveringBatch)
            .onHover { hoveringBatch = $0 }
            .accessibilityIdentifier("FileTransit.DragBatch")
            if !ids.isEmpty {
                Button {
                    WumiMotion.withPreferredAnimation(WumiMotion.quick, reduceMotion: reduceMotion) {
                        store.selection = []
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.09, pressOpacity: 0.16, pressScale: 0.93))
                .help(L("Deselect"))
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
            Spacer(minLength: 8)
            if store.canRestore && !store.isReadOnly {
                Button { store.restoreRecentlyRemoved() } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 14)).frame(width: 30, height: 22)
                }
                .buttonStyle(TransitBarButtonStyle())
                .help(L("Restore Recently Removed"))
                .accessibilityLabel(L("Restore Recently Removed"))
                .accessibilityIdentifier("FileTransit.Restore")
            }
            Button { store.popUpShelfMenu() } label: {
                Image(systemName: "ellipsis").font(.system(size: 14)).frame(width: 30, height: 22)
            }
            .buttonStyle(TransitBarButtonStyle())
            .help(L("More Actions"))
            .accessibilityLabel(L("More Actions"))
            .accessibilityIdentifier("FileTransit.More")
            Button {
                if ids.isEmpty { store.clearUnlocked() } else { store.remove(Set(store.visibleItems.filter { ids.contains($0.id) && !$0.isLocked }.map(\.id))) }
            } label: {
                Image(systemName: "trash").font(.system(size: 14)).frame(width: 30, height: 22)
            }
            .buttonStyle(TransitBarButtonStyle())
            .disabled(store.isReadOnly)
            .help(ids.isEmpty ? L("Clear Unlocked Items") : L("Remove Unlocked Selection"))
            .accessibilityLabel(ids.isEmpty ? L("Clear Unlocked Items") : L("Remove Unlocked Selection"))
            .accessibilityIdentifier("FileTransit.Clear")
        }
        .padding(.horizontal, 18)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    /// Measured from the original: the count 18 pt in, the thumbnail-size slider, and on the right the restore
    /// button (always there, dimmed when there is nothing to restore) and "Add files or folders".
    private var statusRow: some View {
        HStack(spacing: 0) {
            Text(LF("%@ items", store.visibleItems.count.formatted())).font(.system(size: 10)).foregroundStyle(.secondary)
                .contentTransition(.numericText())
                .animation(WumiMotion.quick, value: store.visibleItems.count)
                .accessibilityIdentifier("FileTransit.Count")
            Image(systemName: "photo.on.rectangle").font(.system(size: 12)).foregroundStyle(.secondary)
                .padding(.leading, 14)
            Slider(value: $scale, in: 0...1).controlSize(.mini).frame(width: 112)
                .padding(.leading, 8)
                .accessibilityLabel(L("List Thumbnail Size"))
                .accessibilityIdentifier("FileFloating.ThumbnailSize")
            Spacer()
            if !workspaces.workspaces.isEmpty {
                let ids=store.selectedRecordIDs
            Menu {
                Button(L("Show All")) { store.collection=nil;store.selection = [] }
                ForEach(workspaces.workspaces) { workspace in
                    let members = projects.storage.projects[workspace.id]?.transit ?? []
                    let live = members.intersection(store.items.map(\.id))
                    Menu(workspace.name + " · " + String(live.count)) {
                        Button(L("Open Project Tray")) { store.collection=workspace.id;store.selection=[] }
                        Button(L("Add Selection to Project")) {
                            projects.change(workspace.id) { $0.transit = members.union(ids) }
                        }.disabled(ids.isEmpty)
                        Button(L("Unlink Selection from Project")) {
                            projects.change(workspace.id) { $0.transit = members.subtracting(ids) }; store.selection=[]
                        }.disabled(live.isDisjoint(with:ids))
                    }
                }
            } label: {
                let dark = colorScheme == .dark
                let active = store.collection != nil
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(active ? Color.accentColor : .secondary)
                    Text(workspaces.workspaces.first(where: { $0.id == store.collection })?.name ?? L("All"))
                        .font(.system(size: 11, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? Color.accentColor : .primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    Capsule()
                        .fill(
                            active
                                ? Color.accentColor.opacity(hoveringFilter ? (dark ? 0.24 : 0.17) : (dark ? 0.16 : 0.11))
                                : Color.primary.opacity(hoveringFilter ? (dark ? 0.13 : 0.095) : (dark ? 0.08 : 0.055))
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            active ? Color.accentColor.opacity(hoveringFilter ? 0.36 : 0.22) : Color.primary.opacity(hoveringFilter ? 0.10 : 0),
                            lineWidth: 0.5
                        )
                )
                .animation(WumiMotion.micro, value: hoveringFilter)
                .onHover { hoveringFilter = $0 }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(maxWidth: 124)
            .help(L("Project Tray"))
            .accessibilityLabel(L("Project"))
                Spacer(minLength:4)
            }
            if store.visibleItems.isEmpty {
                Button { store.restoreRecentlyRemoved() } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(!store.canRestore || store.isReadOnly)
                .help(L("Restore Recently Removed"))
                .accessibilityLabel(L("Restore Recently Removed"))
                .accessibilityIdentifier("FileTransit.Restore")
                .padding(.trailing, 13.5)
            }
            Button { store.presentAddPanel() } label: {
                HStack(spacing: 8.5) {
                    Image(systemName: "plus").font(.system(size: 12))
                    Text(L("Add files or folders")).font(.system(size: 12))
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .disabled(store.isReadOnly)
            .accessibilityIdentifier("FileTransit.Add")
        }
        .padding(.leading, 18)
        .padding(.trailing, 19)
        .frame(height: 40)
        .padding(.bottom, 5.5)
    }
}

/// Rounded, lightly filled buttons of the action row with smooth hover and pointer-down press feedback.
private struct TransitBarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TransitBarButtonBody(configuration: configuration)
    }
}

private struct TransitBarButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fillOpacity: Double {
        guard isEnabled else { return 0.05 }
        if configuration.isPressed { return 0.18 }
        if hovering { return 0.13 }
        return 0.08
    }

    var body: some View {
        let shape = Capsule()
        configuration.label
            .foregroundStyle(isEnabled ? Color.primary.opacity(0.88) : Color.secondary.opacity(0.5))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(shape.fill(Color.primary.opacity(fillOpacity)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
            .scaleEffect(configuration.isPressed && isEnabled && !reduceMotion ? 0.96 : 1.0)
            .contentShape(shape)
            .animation(WumiMotion.micro, value: hovering)
            .animation(WumiMotion.micro, value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

// MARK: Cards

/// Name as shown: text and link records drop their .txt / .webloc extension.
private func shownName(_ item: FileTransitItem) -> String {
    item.kind == .text || item.kind == .link ? (item.name as NSString).deletingPathExtension : item.name
}

/// When a record was added, e.g. "2026/10/20 4:15" (numeric date, short time), as on the original's cards.
private func addedText(_ date: Date) -> String {
    date.formatted(Date.FormatStyle(date: .numeric, time: .shortened).locale(Localizer.shared.locale))
}

private struct TransitItemCard: View {
    let item: FileTransitItem
    let iconSize: CGFloat
    @ObservedObject var store: FileTransitStore

    private var missing: Bool { store.fileInfo[item.id]?.exists == false && item.kind != .link }

    private var kindLabel: String {
        switch item.kind {
        case .text: L("Dropped Text")
        case .link: L("Web Link")
        case .directory: L("Folder")
        case .image: item.isManaged ? L("Dropped Image") : L("File")
        case .file: item.isManaged ? L("Dropped File") : L("File")
        }
    }

    private var sizeLabel: String? {
        if item.kind == .link { return item.linkURL?.host }
        if let bytes = store.fileInfo[item.id]?.byteCount ?? (item.isManaged ? item.managedByteCount : nil) {
            return FileSizeFormatter.string(bytes, unit: AppModel.shared.preferences.fileSizeUnit)
        }
        return nil
    }

    private var place: String { item.linkURL?.absoluteString ?? item.originalPath ?? item.name }

    var body: some View {
        let selected = store.selection.contains(item.id)
        let targets = selected ? store.selectedRecordIDs : [item.id]
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                TransitIcon(item: item, url: store.fileURL(item), size: iconSize, dimmed: missing)
                    .overlay(alignment: .bottomTrailing) {
                        if item.isLocked { TransitLockBadge().offset(x: 4, y: 3) }
                    }
                    .accessibilityElement()
                    .accessibilityAddTraits(.isImage)
                    .accessibilityLabel(L("Drag this item out"))
                    .accessibilityIdentifier("FileTransit.DragItem.\(item.id.uuidString)")
                VStack(alignment: .leading, spacing: 2) {
                    Text(shownName(item)).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 0) {
                        if missing {
                            Text(L("Missing")).foregroundStyle(.orange)
                        } else {
                            Text(kindLabel)
                            if let sizeLabel {
                                Text(" · ")
                                Text(sizeLabel).accessibilityIdentifier("FileTransit.Size.\(item.id.uuidString)")
                            }
                        }
                        Text(" · ")
                        Text(addedText(item.addedAt)).accessibilityIdentifier("FileTransit.Added.\(item.id.uuidString)")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .overlay(TransitTileHost(store: store, role: .item, targetID: item.id,
                                     toolTip: place + "\n" + L("Dragging out never moves the originals. A move drop takes unlocked items off the shelf; a copy drop keeps them.")))
            HStack(spacing: 2) {
                cardButton("doc.on.doc", L("Copy"), id: "CopyItem") { store.copyToClipboard(targets) }
                cardButton("square.and.arrow.up", L("Share…"), id: "ShareItem") { store.share(targets) }
                cardButton("arrow.up.doc", L("Export…"), id: "ExportItem") { store.chooseDestinationAndExport(targets, clearAfterwards:false) }
                cardButton("eye", L("Quick Look"), id: "PreviewItem") { store.toggleQuickLook([item.id]) }
                cardButton(item.isLocked ? "pin.fill" : "pin", item.isLocked ? L("Unlock item") : L("Lock item"), id: "LockItem",
                           tint: item.isLocked ? .orange : nil) { store.toggleLock(item.id) }
                    .disabled(store.isReadOnly)
                cardButton("xmark.circle.fill", L("Remove from File Transit"), id: "RemoveItem") { store.remove([item.id]) }
                    .disabled(store.isReadOnly)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: max(iconSize, 34) + 16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(selected ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.09), lineWidth: selected ? 1.25 : 0.6))
        .animation(WumiMotion.micro, value: selected)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(shownName(item))
        .accessibilityValue(item.isLocked ? L("Locked") : kindLabel)
        .accessibilityIdentifier("FileTransit.Item.\(item.id.uuidString)")
    }

    private func cardButton(_ symbol: String, _ title: String, id: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        TransitCardButton(symbol: symbol, title: title, tint: tint, action: action)
            .accessibilityIdentifier("FileTransit.\(id).\(item.id.uuidString)")
    }
}

private struct TransitStackCard: View {
    let stack: FileTransitStack
    let expanded: Bool
    let iconSize: CGFloat
    @ObservedObject var store: FileTransitStore

    private var ids: [UUID] { stack.items.map(\.id) }

    var body: some View {
        let selected = store.selection.contains(stack.id)
        HStack(spacing: 10) {
            Button { store.toggleExpanded(stack.id) } label: {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 16, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(expanded ? L("Hide Stack Items") : L("Show Stack Items"))
            .accessibilityLabel(expanded ? L("Hide Stack Items") : L("Show Stack Items"))
            .accessibilityIdentifier("FileTransit.StackPreview.\(stack.id.uuidString)")
            HStack(spacing: 10) {
                ZStack {
                    ForEach(Array(stack.items.prefix(3).enumerated()).reversed(), id: \.element.id) { index, item in
                        TransitIcon(item: item, url: store.fileURL(item), size: iconSize * 0.86, dimmed: false)
                            .offset(x: CGFloat(index) * 4 - 4, y: CGFloat(index) * -3 + 3)
                    }
                }
                .frame(width: iconSize + 6, height: iconSize)
                .overlay(alignment: .topTrailing) {
                    Text(stack.items.count.formatted())
                        .font(.system(size: 10, weight: .bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(Color.accentColor))
                        .offset(x: 7, y: -6)
                }
                .accessibilityElement()
                .accessibilityAddTraits(.isImage)
                .accessibilityLabel(L("Drag this stack out"))
                .accessibilityIdentifier("FileTransit.DragStack.\(stack.id.uuidString)")
                VStack(alignment: .leading, spacing: 2) {
                    Text(LF("%lld items", Int64(stack.items.count))).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 0) {
                        Text(stack.items.map(shownName).joined(separator: ", ")).truncationMode(.tail)
                            .accessibilityIdentifier("FileTransit.StackSummary.\(stack.id.uuidString)")
                        Text(" · ")
                        Text(addedText(stack.items.map(\.addedAt).min() ?? Date()))
                            .fixedSize()
                            .accessibilityIdentifier("FileTransit.Added.\(stack.id.uuidString)")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .overlay(TransitTileHost(store: store, role: .stack, targetID: stack.id,
                                     toolTip: L("Drag this stack out") + "\n" + stack.items.map(shownName).joined(separator: "\n")))
            HStack(spacing: 2) {
                cardButton("doc.on.doc", L("Copy"), id: "CopyStack") { store.copyToClipboard((selected ? store.selectedRecordIDs : ids)) }
                cardButton("square.and.arrow.up", L("Share…"), id: "ShareStack") { store.share((selected ? store.selectedRecordIDs : ids)) }
                cardButton("arrow.up.doc", L("Export…"), id: "ExportStack") { store.chooseDestinationAndExport((selected ? store.selectedRecordIDs : ids), clearAfterwards:false) }
                cardButton("eye", L("Quick Look"), id: "PreviewStack") { store.toggleQuickLook(ids) }
                cardButton("square.split.1x2", L("Separate items"), id: "FlattenStack") { store.separate(stack.id) }
                    .disabled(store.isReadOnly)
                cardButton("xmark.circle.fill", L("Remove stack from File Transit"), id: "RemoveStack") { store.removeStack(stack.id) }
                    .disabled(store.isReadOnly)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: max(iconSize, 34) + 16)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.09), lineWidth: selected ? 1.5 : 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(LF("%lld items", Int64(stack.items.count)))
        .accessibilityIdentifier("FileTransit.Stack.\(stack.id.uuidString)")
    }

    private func cardButton(_ symbol: String, _ title: String, id: String, action: @escaping () -> Void) -> some View {
        TransitCardButton(symbol: symbol, title: title, tint: nil, action: action)
            .accessibilityIdentifier("FileTransit.\(id).\(stack.id.uuidString)")
    }
}

private struct TransitCardButton: View {
    let symbol: String
    let title: String
    let tint: Color?
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(isEnabled ? Color.primary.opacity(0.72) : Color.secondary.opacity(0.4)))
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct TransitLockBadge: View {
    var body: some View {
        Image(systemName: "pin.fill")
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 13, height: 13)
            .background(Circle().fill(Color.orange))
            .accessibilityHidden(true)
    }
}

/// Icon of a record: links get a link glyph; images a Quick Look thumbnail; everything else its file icon.
private struct TransitIcon: View {
    let item: FileTransitItem
    let url: URL?
    let size: CGFloat
    let dimmed: Bool
    @State private var image: NSImage?

    var body: some View {
        Group {
            if item.kind == .link {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(LinearGradient(colors: [Color(nsColor: .systemTeal), Color(nsColor: .systemBlue)], startPoint: .top, endPoint: .bottom))
                    .overlay(Image(systemName: "link").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white))
                    .frame(width: size * 0.86, height: size * 0.86)
            } else {
                Image(nsImage: image ?? url.flatMap { TransitThumbnails.shared.cached($0, size: size) } ?? TransitThumbnails.placeholder(for: item))
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .opacity(dimmed ? 0.4 : 1)
        .task(id: "\(url?.path ?? "")|\(Int(size))") {
            guard item.kind != .link, let url else { return }
            image = await TransitThumbnails.shared.image(for: url, size: size, preferThumbnail: TransitThumbnails.prefersThumbnail(item))
        }
    }
}

// MARK: Banners

private struct TransitNoticeBanner: View {
    let notice: FileTransitStore.Notice
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(notice.isError ? Color.orange : Color.green)
            Text(notice.message).font(.system(size: 12)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            if !notice.isSticky {
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(L("Close"))
                    .accessibilityLabel(L("Close"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("FileTransit.Notice")
    }
}

private struct TransitExportBanner: View {
    let progress: FileTransitStore.ExportProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(L("Exporting…")).font(.system(size: 12))
            ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1))).frame(width: 140)
            Text("\(progress.completed)/\(progress.total)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            Button(L("Cancel"), action: cancel).controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("FileTransit.ExportProgress")
    }
}

// MARK: AppKit bridge

/// The AppKit layer over a card's icon and name: click, double-click, context menu and dragging out.
private struct TransitTileHost: NSViewRepresentable {
    let store: FileTransitStore
    let role: TransitTileView.Role
    let targetID: UUID
    let toolTip: String

    func makeNSView(context: Context) -> TransitTileView {
        let view = TransitTileView(frame: .zero)
        update(view)
        return view
    }

    func updateNSView(_ nsView: TransitTileView, context: Context) {
        update(nsView)
    }

    private func update(_ view: TransitTileView) {
        view.store = store
        view.role = role
        view.targetID = targetID
        if view.toolTip != toolTip { view.toolTip = toolTip }
    }
}
