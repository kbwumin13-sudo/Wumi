import AppKit
import SwiftUI

/// The shell owns layout and appearance only. Changing language or contrast keeps live tasks intact.
struct ProjectFileSurface<Content: View>: View {
  @ObservedObject private var app = AppModel.shared
  let content: Content

  var body: some View {
    content
      .environment(
        \.locale, Locale(identifier: AppLanguage.localeIdentifier(for: app.language.resolvedCode))
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Theme.chrome)
      .tint(.accentColor)
  }
}

struct FileActionIcon: View {
  let title: String
  let symbol: String
  let perform: () -> Void
  init(_ title: String, _ symbol: String, action: @escaping () -> Void) {
    self.title = title
    self.symbol = symbol
    self.perform = action
  }
  var body: some View {
    Button(action: perform) {
      Image(systemName: symbol).font(.system(size: 13, weight: .medium))
        .frame(width: 28, height: 27).contentShape(Rectangle())
    }
    .buttonStyle(
      WumiInteractiveButtonStyle(
        cornerRadius: 8, hoverOpacity: 0.09, pressOpacity: 0.15, pressScale: 0.94)
    )
    .accessibilityLabel(title).help(title)
  }
}

struct FileStatus: View {
  let text: String
  var icon: String
  var color: Color = .accentColor
  var body: some View {
    Label {
      Text(text).foregroundStyle(.primary)
    } icon: {
      Image(systemName: icon).foregroundStyle(color)
    }.font(.system(size: 11, weight: .medium))
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct ProjectFileLabel: View {
  let name: String
  let path: String
  var symbol = "doc"
  var body: some View {
    HStack(spacing: 9) {
      Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 21)
      VStack(alignment: .leading, spacing: 3) {
        Text(name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
        Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).help(name + "\n" + path)
  }
}

private struct ProjectFileRow: ViewModifier {
  @State private var hovering = false
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  func body(content: Content) -> some View {
    content.padding(.horizontal, 8).padding(.vertical, 7)
      .background(
        hovering ? Theme.hoverFill : Color.clear,
        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
      )
      .contentShape(Rectangle()).onHover { hovering = $0 }
      .animation(WumiMotion.resolve(WumiMotion.micro, reduceMotion: reduceMotion), value: hovering)
      .listRowInsets(EdgeInsets(top: 2, leading: 5, bottom: 2, trailing: 5))
      .listRowSeparator(.hidden)
  }
}
extension View {
  func projectFileRow() -> some View { modifier(ProjectFileRow()) }
  func projectFileList() -> some View {
    listStyle(.plain).scrollContentBackground(.hidden)
      .background(Theme.content, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
      .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(
          Theme.separator.opacity(0.54), lineWidth: 0.5))
  }
  func fileToolbar() -> some View {
    padding(.horizontal, 12).padding(.vertical, 8)
      .background(WumiGlassSurface(shape: RoundedRectangle(cornerRadius: 15, style: .continuous)))
  }
}
