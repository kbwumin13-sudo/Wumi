import AppKit
import DirDeskCore
import SwiftUI

/// One row of direct actions for the current workspace. Harmonized with Wumi's capsule & Liquid Glass chrome.
struct ProjectStrip: View {
  @ObservedObject var model: WorkspaceModel
  let controller: WorkspaceController
  @ObservedObject private var workspaces = NamedWorkspaceLibrary.shared
  @ObservedObject private var projects = ProjectLibrary.shared
  private let activity = ActivityCenter.shared
  @ObservedObject private var store = FileTransitStore.shared
  @ObservedObject private var bridge = FolderBridge.shared
  @State private var resourcesVisible = false
  @State private var directoriesVisible = false
  @State private var transitDropTargeted = false
  @State private var resourceDropTargeted = false
  @Namespace private var projectNamespace
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var id: UUID? { model.activeTab.namedWorkspaceID }
  private var transitCount: Int {
    guard let id else { return store.items.count }
    return (projects.storage.projects[id]?.transit ?? []).intersection(store.items.map(\.id)).count
  }
  private var resources: [ProjectLibrary.Resource] {
    id.flatMap { projects.storage.projects[$0]?.resources } ?? []
  }

  var body: some View {
    let dark = colorScheme == .dark
    HStack(spacing: 8) {
      Image(systemName: "square.stack.3d.up")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 18)
        .help(L("Project"))

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 4) {
          ForEach(workspaces.workspaces) { w in
            let current = id == w.id
            let projectWork = activity.work.projects[w.id]
            Button {
              WumiMotion.withPreferredAnimation(WumiMotion.snappy, reduceMotion: reduceMotion) {
                controller.openNamedWorkspace(w.id)
              }
            } label: {
              HStack(spacing: 5) {
                if current {
                  Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                }
                Text(w.name)
                  .font(.system(size: 12, weight: current ? .semibold : .medium))
                  .lineLimit(1)
                if let projectWork {
                  ProjectPillAgentIndicator(dominantState: projectWork.sessions.first?.state,
                    hasPendingReview: projectWork.pending)
                }
              }
              .padding(.horizontal, 10)
              .frame(height: 24)
              .foregroundStyle(current ? (dark ? .white : Color.accentColor) : Color.primary.opacity(0.84))
              .background {
                if current {
                  Capsule()
                    .fill(Theme.chipFill(dark: dark, hovered: false, selected: true))
                    .overlay(
                      Capsule()
                        .strokeBorder(
                          dark ? Color.white.opacity(0.20) : Color.accentColor.opacity(0.22),
                          lineWidth: 0.6
                        )
                    )
                    .matchedGeometryEffect(id: "projectStrip.active", in: projectNamespace)
                }
              }
              .contentShape(Capsule())
            }
            .buttonStyle(
              WumiInteractiveButtonStyle(
                cornerRadius: 12,
                hoverOpacity: current ? 0 : 0.075,
                pressOpacity: 0.14,
                pressScale: 0.965
              )
            )
            .contextMenu {
              ProjectFileMenu(project: w.id)
              Button(L("Launch Resources")) { projects.start(w.id, controller: controller) }
                .disabled(projects.storage.projects[w.id]?.resources.isEmpty != false)
              Button(L("Close and Save Project")) {
                if !model.closeProject(w.id) { controller.presentError(L("Finish renaming before saving the workspace.")) }
              }.disabled(!model.tabs.contains(where: { $0.namedWorkspaceID == w.id }))
              Button(L("Duplicate Project")) { workspaces.duplicate(w.id) }
              ForEach(projectWork?.sessions ?? []) { row in
                if let binding = row.binding {
                  ForEach(row.deliveries) { item in
                    Button(L("Preview")+" " + (item.path as NSString).lastPathComponent) {
                      activity.perform("预览", item, binding)
                    }
                  }
                }
              }
              if current { Button(L("Save Workspace")) { controller.saveBoundWorkspace() } }
            }
            .help(L("Switch Project")+" · " + w.name + (projectWork?.tooltip ?? ""))
            .accessibilityIdentifier("Project.Open." + w.id.uuidString)
          }

          Button {
            controller.saveTabAsWorkspace()
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "plus")
                .font(.system(size: 10.5, weight: .semibold))
              Text(L("Save Project"))
                .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8.5)
            .frame(height: 24)
            .contentShape(Capsule())
          }
          .buttonStyle(
            WumiInteractiveButtonStyle(
              cornerRadius: 12,
              hoverOpacity: 0.075,
              pressOpacity: 0.14,
              pressScale: 0.965
            )
          )
          .help(L("Save Project"))
        }
        .padding(.vertical, 2)
        .padding(.trailing, 8)
      }
      .mask(
        HStack(spacing: 0) {
          Color.black
          LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: 14)
        }
      )

      if let id {
        let enabledCount = resources.filter {
          projects.storage.projects[id]?.disabled?.contains($0) != true
        }.count
        let failedCount = resources.filter { projects.results[$0] == "失败" }.count

        HStack(spacing: 4) {
          Button {
            if resources.isEmpty {
              resourcesVisible = true
            } else {
              projects.start(id, controller: controller)
              resourcesVisible = true
            }
          } label: {
            HStack(spacing: 5) {
              Image(systemName: resources.isEmpty ? "plus.square" : "play.fill")
                .font(.system(size: resources.isEmpty ? 11.5 : 10, weight: .semibold))
              Text(resources.isEmpty ? L("Add Resources") : L("Run")+" "+String(enabledCount))
                .font(.system(size: 11.5, weight: .semibold))
                .contentTransition(.numericText())
              if failedCount > 0 {
                Circle()
                  .fill(Color(nsColor: .systemOrange))
                  .frame(width: 5.5, height: 5.5)
              }
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 9.5)
            .frame(height: 24)
            .background(
              Capsule()
                .fill(Color.accentColor.opacity(dark ? 0.16 : 0.11))
            )
            .overlay(
              Capsule()
                .strokeBorder(Color.accentColor.opacity(dark ? 0.28 : 0.18), lineWidth: 0.5)
            )
            .contentShape(Capsule())
          }
          .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.08, pressOpacity: 0.15, pressScale: 0.965))
          .popover(isPresented: $resourcesVisible, arrowEdge: .bottom) { resourceList(id) }

          Button {
            ProjectChanges.show(id)
          } label: {
            Image(systemName: "clock.arrow.circlepath")
              .font(.system(size: 12, weight: .medium))
              .frame(width: 24, height: 24).contentShape(Circle())
          }
          .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.08, pressOpacity: 0.15, pressScale: 0.94))
          .help(L("Recent Changes")).accessibilityLabel(L("Recent Changes"))

          Button {
            resourcesVisible.toggle()
          } label: {
            Image(systemName: "slider.horizontal.3")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 24, height: 24)
              .contentShape(Circle())
          }
          .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.08, pressOpacity: 0.15, pressScale: 0.94))
          .help(L("Project Resources"))
        }
      }

      Rectangle()
        .fill(Theme.hairline(dark: dark))
        .frame(width: 0.75, height: 14)

      Button {
        directoriesVisible.toggle()
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "folder")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
          ViewThatFits(in:.horizontal){ Text(L("Folders")).fixedSize(); EmptyView() }
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 8.5)
        .frame(height: 24)
        .contentShape(Capsule())
      }
      .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.08, pressOpacity: 0.14, pressScale: 0.965))
      .help(L("Choose Folder…"))
      .onDrag {
        model.activePane.currentDirectory.map { NSItemProvider(object: $0 as NSURL) }
          ?? NSItemProvider()
      }
      .popover(isPresented: $directoriesVisible, arrowEdge: .bottom) { directoriesPopover }

      Button {
        let urls = model.activePane.selectedItems.map(\.url)
        store.collection = id
        if !urls.isEmpty { store.add(urls, project: id) }
        FloatingFilesController.shared.showCollection()
      } label: {
        let selectedCount = model.activePane.selectedIDs.count
        HStack(spacing: 5) {
          Image(systemName: "tray.and.arrow.down")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(transitDropTargeted || selectedCount > 0 ? Color.accentColor : .secondary)
          ViewThatFits(in:.horizontal){
            Text(selectedCount == 0 ? L("Tray")+" "+String(transitCount) : L("Stage Items")+" "+String(selectedCount)).fixedSize()
            Text(String(selectedCount == 0 ? transitCount:selectedCount))
          }
            .font(.system(size: 11.5, weight: selectedCount > 0 ? .semibold : .medium))
            .foregroundStyle(transitDropTargeted || selectedCount > 0 ? Color.accentColor : .primary)
            .monospacedDigit()
            .contentTransition(.numericText())
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(
          Capsule()
            .fill(
              transitDropTargeted
                ? Color.accentColor.opacity(dark ? 0.24 : 0.16)
                : (selectedCount > 0 ? Color.accentColor.opacity(dark ? 0.12 : 0.08) : .clear)
            )
        )
        .overlay(
          Capsule()
            .strokeBorder(
              transitDropTargeted ? Color.accentColor.opacity(0.65) : .clear,
              lineWidth: 1
            )
        )
        .scaleEffect(transitDropTargeted && !reduceMotion ? 1.03 : 1.0)
        .contentShape(Capsule())
      }
      .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 12, hoverOpacity: 0.08, pressOpacity: 0.14, pressScale: 0.965))
      .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: transitDropTargeted)
      .help(L("Add to File Transit"))
      .onDrop(of: [.fileURL], isTargeted: $transitDropTargeted) { providers in
        let target = id
        store.collection = target
        controller.loadURLs(from: providers) { urls in
          store.add(urls, project: target)
          FloatingFilesController.shared.showStaging(passive: true)
        }
        return true
      }
    }
    .padding(.leading, 16)
    .padding(.trailing, 10)
    .frame(height: 34)
    .background(Theme.chrome)
  }

  // MARK: - Directories Popover

  private var directoriesPopover: some View {
    let dark = colorScheme == .dark
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("快速目录")
            .font(.system(size: 13.5, weight: .semibold))
          Text("拖到打开或保存面板，或复制后按 ⇧⌘G 粘贴")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        Spacer()
      }

      ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(bridge.groups()) { group in
            VStack(alignment: .leading, spacing: 3) {
              Text(group.id)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 6)
              ForEach(group.urls, id: \.self) { url in
                DirectoryPopoverRow(url: url) {
                  FolderBridge.copy(url)
                  directoriesVisible = false
                }
              }
            }
          }
        }
        .padding(.vertical, 2)
        .padding(.trailing, 8)
      }
      .mask(
        HStack(spacing: 0) {
          Color.black
          LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: 14)
        }
      )
      .frame(
        height: min(
          276,
          max(64, CGFloat(bridge.folders().count) * 32 + CGFloat(bridge.groups().count) * 26)
        )
      )

      Rectangle()
        .fill(Theme.hairline(dark: dark))
        .frame(height: 0.5)

      VStack(alignment: .leading, spacing: 7) {
        Toggle(
          "全局目录菜单 ⇧⌥⌘G",
          isOn: Binding(
            get: { FolderBridge.shared.enabled },
            set: { value in
              FolderBridge.shared.enabled = value
              UserDefaults.standard.set(value, forKey: "WumiFolderShortcut")
              FolderBridge.shared.install()
            }
          )
        )
        .font(.system(size: 12))
        Toggle("验证原生面板后直接前往", isOn: $bridge.automatic)
          .disabled(!bridge.enabled)
          .font(.system(size: 12))
        if bridge.automatic && bridge.enabled && !bridge.trusted {
          Text("尚无辅助功能权限，仍可拖放或主动复制。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        if bridge.conflict {
          Text("全局快捷键冲突")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(nsColor: .systemOrange))
        }
      }
    }
    .frame(width: 344)
    .padding(14)
  }

  // MARK: - Project Resources Popover

  private func resourceList(_ id: UUID) -> some View {
    let dark = colorScheme == .dark
    let hasFailures = resources.contains(where: { projects.results[$0] == "失败" })
    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Text(L("Project Resources"))
          .font(.system(size: 14, weight: .semibold))
        if !resources.isEmpty {
          Text("\(resources.count)")
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.primary.opacity(dark ? 0.09 : 0.065)))
            .monospacedDigit()
            .contentTransition(.numericText())
        }
        Spacer()

        Menu {
          Button("加入当前目录与所选文件") {
            projects.add(
              model.activeTab.panes.compactMap {
                $0.currentDirectory.map(ProjectLibrary.Resource.folder)
              }
                + model.activePane.selectedItems.map {
                  $0.isBrowsableFolder ? .folder($0.url) : .document($0.url)
                }, to: id)
          }
          Divider()
          Button("添加文件或目录…") { projects.pick(id) }
          Button("添加应用…") { projects.pick(id, application: true) }
          Button("添加 HTTPS 网页…") { promptAddPage(to: id) }
        } label: {
          HoverAddResourceChip()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()

        Menu {
          ProjectMenu(model: model, controller: controller, id: id)
        } label: {
          HoverCircleDotsChip()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("管理项目现场与资源")
      }

      if hasFailures {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(Color(nsColor: .systemOrange))
          Text("部分资源未能打开，可点击“修复…”重新定位")
            .font(.system(size: 11))
            .foregroundStyle(Color(nsColor: .systemOrange))
          Spacer(minLength: 4)
          Button("重试失败项") {
            projects.start(id, controller: controller, failedOnly: true)
          }
          .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 7, horizontalPadding: 8, verticalPadding: 3, restingFill: Color(nsColor: .systemOrange).opacity(dark ? 0.22 : 0.16), hoverOpacity: 0.28, pressOpacity: 0.34, pressScale: 0.96))
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color(nsColor: .systemOrange))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
          RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color(nsColor: .systemOrange).opacity(dark ? 0.12 : 0.09))
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
      }

      if resources.isEmpty {
        VStack(spacing: 6) {
          Image(systemName: "tray.and.arrow.down")
            .font(.system(size: 20, weight: .light))
            .foregroundStyle(.tertiary)
          Text("将文件、目录或应用拖到这里")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
          Text("启动项目时会按顺序一次打开勾选的资源")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(
          RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(
              resourceDropTargeted ? Color.accentColor : Color.primary.opacity(dark ? 0.12 : 0.09),
              style: StrokeStyle(lineWidth: resourceDropTargeted ? 1.5 : 1, dash: [5, 4])
            )
            .background(
              RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(resourceDropTargeted ? Color.accentColor.opacity(0.08) : .clear)
            )
        )
      } else {
        ScrollView(.vertical, showsIndicators: false) {
          VStack(spacing: 4) {
            ForEach(resources, id: \.self) { r in
              ProjectResourceRow(
                resource: r,
                projectID: id,
                isFirst: resources.first == r,
                included: projects.storage.projects[id]?.disabled?.contains(r) != true,
                status: projects.results[r],
                onToggle: { include in
                  projects.change(id) { p in
                    var skipped = p.disabled ?? []
                    if include { skipped.remove(r) } else { skipped.insert(r) }
                    p.disabled = skipped
                  }
                },
                onMoveUp: {
                  WumiMotion.withPreferredAnimation(WumiMotion.snappy, reduceMotion: reduceMotion) {
                    projects.change(id) { project in
                      if let i = project.resources.firstIndex(of: r), i > 0 {
                        project.resources.swapAt(i - 1, i)
                      }
                    }
                  }
                },
                onRepair: { projects.repair(r, in: id) },
                onLaunch: { projects.launch(r, controller: controller, explicit: true) },
                onRemove: {
                  WumiMotion.withPreferredAnimation(WumiMotion.snappy, reduceMotion: reduceMotion) {
                    projects.remove(r, from: id)
                  }
                }
              )
            }
          }
          .padding(.vertical, 2)
        }
        .frame(height: min(310, CGFloat(resources.count) * 38))
      }

      if !projects.warning.isEmpty {
        Text(projects.warning)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(Color(nsColor: .systemOrange))
      }
    }
    .frame(width: 420)
    .padding(14)
    .overlay {
      if resourceDropTargeted && !resources.isEmpty {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(Color.accentColor, lineWidth: 1.5)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color.accentColor.opacity(0.06))
          )
          .padding(4)
          .allowsHitTesting(false)
      }
    }
    .animation(WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: resourceDropTargeted)
    .animation(WumiMotion.resolve(WumiMotion.snappy, reduceMotion: reduceMotion), value: hasFailures)
    .onDrop(of: [.fileURL], isTargeted: $resourceDropTargeted) { providers in
      controller.loadURLs(from: providers) { urls in projects.addFiles(urls, to: id) }
      return true
    }
  }

  private func promptAddPage(to id: UUID) {
    let a = NSAlert()
    a.messageText = "输入可信网页地址"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 25))
    field.placeholderString = "https://…"
    a.accessoryView = field
    a.addButton(withTitle: "添加")
    a.addButton(withTitle: "取消")
    guard a.runModal() == .alertFirstButtonReturn, let u = URL(string: field.stringValue),
      u.scheme == "https", u.host != nil
    else { return }
    projects.add([.page(u)], to: id)
  }
}

private struct HoverAddResourceChip: View {
  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let dark = colorScheme == .dark
    HStack(spacing: 4) {
      Image(systemName: "plus")
        .font(.system(size: 10.5, weight: .semibold))
      Text("添加")
        .font(.system(size: 11.5, weight: .medium))
    }
    .foregroundStyle(Color.accentColor)
    .padding(.horizontal, 9)
    .frame(height: 24)
    .background(
      Capsule()
        .fill(Color.accentColor.opacity(hovering ? (dark ? 0.24 : 0.17) : (dark ? 0.16 : 0.11)))
    )
    .overlay(
      Capsule()
        .strokeBorder(Color.accentColor.opacity(hovering ? 0.34 : 0.18), lineWidth: 0.5)
    )
    .animation(WumiMotion.micro, value: hovering)
    .onHover { hovering = $0 }
  }
}

private struct HoverCircleDotsChip: View {
  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let dark = colorScheme == .dark
    Image(systemName: "ellipsis")
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(hovering ? .primary : .secondary)
      .frame(width: 24, height: 24)
      .background(
        Circle()
          .fill(Color.primary.opacity(hovering ? (dark ? 0.14 : 0.10) : (dark ? 0.08 : 0.055)))
      )
      .animation(WumiMotion.micro, value: hovering)
      .onHover { hovering = $0 }
  }
}

private struct DirectoryPopoverRow: View {
  let url: URL
  let onCopy: () -> Void
  @State private var hovering = false
  @State private var copied = false
  @Environment(\.colorScheme) private var colorScheme

  private func triggerCopy() {
    guard !copied else { return }
    copied = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
      onCopy()
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    let parent = url.deletingLastPathComponent().lastPathComponent
    HStack(spacing: 7) {
      Image(systemName: "folder.fill")
        .font(.system(size: 12.5))
        .foregroundStyle(Color.accentColor)
      Text(url.path == "/" ? "/" : url.lastPathComponent)
        .font(.system(size: 12, weight: .medium))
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
      Image(systemName: copied ? "checkmark" : "doc.on.doc")
        .font(.system(size: 11, weight: copied ? .semibold : .regular))
        .foregroundStyle(copied ? Color(nsColor: .systemGreen) : .secondary)
        .contentTransition(.symbolEffect(.replace))
        .frame(width: 22, height: 22)
    }
    .padding(.horizontal, 7)
    .frame(height: 30)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(
          copied
            ? Color(nsColor: .systemGreen).opacity(dark ? 0.14 : 0.10)
            : Color.primary.opacity(hovering ? (dark ? 0.08 : 0.055) : 0)
        )
    )
    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    .onTapGesture { triggerCopy() }
    .animation(WumiMotion.micro, value: hovering)
    .animation(WumiMotion.quick, value: copied)
    .onHover { hovering = $0 }
    .help("点按复制路径，或拖入打开/保存面板 · " + url.path)
    .onDrag { NSItemProvider(object: url as NSURL) }
  }
}

private struct ProjectResourceRow: View {
  let resource: ProjectLibrary.Resource
  let projectID: UUID
  let isFirst: Bool
  let included: Bool
  let status: String?
  let onToggle: (Bool) -> Void
  let onMoveUp: () -> Void
  let onRepair: () -> Void
  let onLaunch: () -> Void
  let onRemove: () -> Void

  @State private var hovering = false
  @Environment(\.colorScheme) private var colorScheme

  private var iconTint: Color {
    switch resource {
    case .folder: return Color.accentColor
    case .document: return .secondary
    case .application: return .purple
    case .page: return .teal
    }
  }

  private var statusTint: Color {
    switch status {
    case "已定位", "已运行": return Color(nsColor: .systemGreen)
    case "系统已受理", "正在载入", "正在请求": return Color.accentColor
    case "失败": return Color(nsColor: .systemOrange)
    default: return .secondary
    }
  }

  var body: some View {
    let dark = colorScheme == .dark
    HStack(spacing: 8) {
      Toggle(
        "",
        isOn: Binding(get: { included }, set: onToggle)
      )
      .labelsHidden()
      .toggleStyle(.checkbox)
      .controlSize(.small)
      .help("随项目启动")

      Image(systemName: resource.icon)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(included ? iconTint : Color(nsColor: .tertiaryLabelColor))
        .frame(width: 16)

      Text(resource.title)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(included ? .primary : .secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(resource.detail)

      Spacer(minLength: 4)

      if status == "失败" {
        Button("修复…", action: onRepair)
          .buttonStyle(
            WumiInteractiveButtonStyle(
              cornerRadius: 7,
              horizontalPadding: 7,
              verticalPadding: 2.5,
              restingFill: Color(nsColor: .systemOrange).opacity(dark ? 0.18 : 0.14),
              hoverOpacity: 0.25,
              pressOpacity: 0.32,
              pressScale: 0.95
            )
          )
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(Color(nsColor: .systemOrange))
      } else {
        Text(status ?? "尚未启动")
          .font(.system(size: 10.5, weight: status != nil ? .medium : .regular))
          .foregroundStyle(status != nil ? statusTint : Color(nsColor: .tertiaryLabelColor))
          .padding(.horizontal, 6.5)
          .padding(.vertical, 2)
          .background(
            Capsule()
              .fill(statusTint.opacity(status != nil ? (dark ? 0.14 : 0.10) : (dark ? 0.06 : 0.04)))
          )
          .lineLimit(1)
      }

      HStack(spacing: 2) {
        rowIcon("chevron.up", help: "向前移动", disabled: isFirst, action: onMoveUp)
        rowIcon("arrow.clockwise", help: "单独打开或重试", disabled: false, action: onLaunch)
        rowIcon("minus.circle", help: "从资源组移除", disabled: false, action: onRemove)
      }
      .opacity(hovering ? 1 : 0.62)
    }
    .padding(.horizontal, 8)
    .frame(height: 34)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(Color.primary.opacity(hovering ? (dark ? 0.075 : 0.055) : (dark ? 0.035 : 0.025)))
    )
    .animation(WumiMotion.micro, value: hovering)
    .onHover { hovering = $0 }
  }

  private func rowIcon(_ symbol: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(disabled ? Color(nsColor: .quaternaryLabelColor) : Color.secondary)
        .frame(width: 22, height: 22)
    }
    .buttonStyle(WumiInteractiveButtonStyle(cornerRadius: 6, hoverOpacity: 0.11, pressOpacity: 0.18, pressScale: 0.92))
    .disabled(disabled)
    .help(help)
  }
}
