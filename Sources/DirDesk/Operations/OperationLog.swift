import AppKit
import DirDeskCore
import SwiftUI

@MainActor final class OperationLog: ObservableObject {
  static let shared = OperationLog()
  struct Entry: Identifiable {
    let id: UUID, title: String, source: String, destination: URL
    var status = "In Progress", detail = ""
    var stop: (() -> Void)?
    var retry: (() -> Void)?
    var results: [URL] = []
    var errors: [String] = []
  }
  @Published private(set) var entries: [Entry] = []
  private weak var window: NSWindow?
  func show() {
    if let window {
      window.makeKeyAndOrderFront(nil)
      return
    }
    window = FilePanels.show(L("File Operations"), OperationList(log: self))
  }
  @discardableResult func begin(
    _ title: String, _ sources: [URL], _ target: URL, id: UUID = UUID(), stop: @escaping () -> Void
  ) -> UUID {
    let from =
      (sources.first?.path ?? "")
      + (sources.count > 1 ? " · " + LF("%lld items", sources.count) : "")
    entries.insert(
      Entry(id: id, title: title, source: from, destination: target, stop: stop), at: 0)
    return id
  }
  func progress(_ id: UUID, _ text: String, waiting: Bool = false) {
    guard let i = entries.firstIndex(where: { $0.id == id && $0.stop != nil }),
      entries[i].status != "Cancelling…"
    else { return }
    entries[i].detail = text
    entries[i].status = waiting ? "Waiting" : "In Progress"
  }
  func cancel(_ id: UUID) {
    guard let i = entries.firstIndex(where: { $0.id == id }), let stop = entries[i].stop else {
      return
    }
    entries[i].status = "Cancelling…"
    stop()
  }
  func finish(
    _ id: UUID, outputs: [URL] = [], errors: [String] = [], cancelled: Bool = false,
    success: String = "Done", retry: (() -> Void)? = nil
  ) {
    guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
    var row = entries[i]
    row.stop = nil
    row.results = Array(outputs.prefix(20))
    row.errors = errors
    row.status =
      cancelled
      ? "Cancelled" : errors.isEmpty ? success : outputs.isEmpty ? "Failed" : "Partially Failed"
    row.detail = ""
    row.retry = errors.isEmpty ? nil : retry
    entries[i] = row
    var count = 0
    entries.removeAll {
      if $0.stop != nil { return false }
      count += 1
      return count > 50
    }
  }
  func archive(_ id: UUID, _ result: Result<[URL], Error>, retry: @escaping () -> Void) {
    switch result {
    case .success(let urls): finish(id, outputs: urls)
    case .failure(ArchiveError.cancelled): finish(id, cancelled: true)
    case .failure(let error):
      finish(id, errors: [WorkspaceController.archiveMessage(error)], retry: retry)
    }
  }
  func sync(
    _ id: UUID, _ result: Result<FolderSyncRunSummary, Error>, target: URL,
    retry: @escaping () -> Void
  ) {
    switch result {
    case .success(let report):
      finish(
        id, outputs: report.copiedToLeftCount + report.copiedToRightCount > 0 ? [target] : [],
        errors: report.failures.map { $0.relativePath + " · " + $0.message },
        cancelled: report.outcome == .cancelled, retry: retry)
    case .failure(let error):
      finish(
        id,
        errors: [FolderSyncMessages.message(error, unit: AppModel.shared.preferences.fileSizeUnit)],
        cancelled: error is CancellationError, retry: retry)
    }
  }
  func retry(_ id: UUID) {
    guard let i = entries.firstIndex(where: { $0.id == id }), let action = entries[i].retry else {
      return
    }
    let alert = NSAlert()
    alert.messageText = L("Retry failed items?")
    alert.informativeText =
      entries[i].errors.prefix(6).joined(separator: "\n") + "\n→ " + entries[i].destination.path
    alert.addButton(withTitle: L("Continue"))
    alert.addButton(withTitle: L("Cancel"))
    guard alert.runModal() == .alertFirstButtonReturn,
      let j = entries.firstIndex(where: { $0.id == id })
    else { return }
    entries[j].retry = nil
    action()
  }
  func clear() { entries.removeAll { $0.stop == nil } }
}

struct OperationList: View {
  @ObservedObject var log: OperationLog
  @State private var expanded = Set<UUID>()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.locale) private var locale
  var body: some View {
    VStack(spacing: 10) {
      HStack {
        Label(L("This Session"), systemImage: "clock.arrow.circlepath").font(.headline)
        Text("\(log.entries.count)").monospacedDigit().foregroundStyle(.secondary)
        Spacer()
        Button(L("Clear Finished")) { log.clear() }.buttonStyle(WumiCapsuleChipStyle()).disabled(
          !log.entries.contains { $0.stop == nil })
      }.fileToolbar()
      List(log.entries) { row in
        VStack(alignment: .leading, spacing: 7) {
          HStack(spacing: 6) {
            Text(L(row.title)).font(.headline).fixedSize(horizontal: false, vertical: true)
            FileStatus(
              text: L(row.status),
              icon: row.stop != nil
                ? "clock"
                : row.errors.isEmpty
                  ? (row.status == "Cancelled" ? "stop.circle" : "checkmark.circle")
                  : "exclamationmark.triangle", color: row.errors.isEmpty ? .accentColor : .primary)
            Spacer(minLength: 0)
            if row.stop != nil {
              ProgressView().controlSize(.small)
              FileActionIcon(L("Cancel"), "xmark.circle") { log.cancel(row.id) }.disabled(
                row.status == "Cancelling…")
            }
            if row.retry != nil {
              Button(L("Retry") + "…") { log.retry(row.id) }.buttonStyle(
                WumiCapsuleChipStyle(selected: true)
              ).fixedSize()
            }
            FileActionIcon(L("Show in Wumi"), "folder") {
              FileOpenRouter.reveal(row.results.first ?? row.destination)
            }
          }
          route(row.source, "doc")
          route(row.destination.path, "arrow.turn.down.right")
          if !row.detail.isEmpty {
            Text(row.detail).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(
              row.detail)
          }
          if !row.errors.isEmpty {
            let open = expanded.contains(row.id)
            Button {
              WumiMotion.withPreferredAnimation(WumiMotion.quick, reduceMotion: reduceMotion) {
                if open { expanded.remove(row.id) } else { expanded.insert(row.id) }
              }
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(
                  .degrees(open ? 90 : 0))
                Text(LF("Failures: %lld", row.errors.count))
              }.font(.callout).padding(.horizontal, 6).padding(.vertical, 4).contentShape(
                Rectangle())
            }.buttonStyle(WumiInteractiveButtonStyle())
            if open {
              Text(row.errors.joined(separator: "\n")).font(.callout).textSelection(.enabled).frame(
                maxWidth: .infinity, alignment: .leading
              ).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8).transition(.opacity)
            }
          }
        }.projectFileRow()
      }.projectFileList().overlay {
        if log.entries.isEmpty {
          ContentUnavailableView(L("No file operations"), systemImage: "tray")
        }
      }.animation(
        WumiMotion.resolve(WumiMotion.quick, reduceMotion: reduceMotion), value: log.entries.count)
    }.padding(12)
  }
  func route(_ text: String, _ icon: String) -> some View {
    Label(text, systemImage: icon).font(.callout).foregroundStyle(.secondary).lineLimit(1)
      .truncationMode(.middle).help(text).textSelection(.enabled)
  }
}

extension AppDelegate {
  @objc func showOperationLog(_ sender: Any?) { OperationLog.shared.show() }
}
