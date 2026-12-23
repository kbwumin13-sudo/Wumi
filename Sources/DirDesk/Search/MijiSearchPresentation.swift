import Foundation
import MijiCore

/// Query conditions and a monotonic input epoch; background executions share this identity.
struct MijiSearchSnapshot: Equatable {
    var refinements = Refinements()
    let generation: UInt64
    let mode: SearchMode
    let query: String
    let kind: FileKind?
    let rootID: String?
    let scope: SearchScope
    let sort: SearchSort
    let onlineOnly: Bool
    let limit: Int
    let contextPath: String?
    let currentFolderOnly: Bool
    let rootPaths: [String: String]
}

enum MijiSearchPhase: Equatable { case idle, searching, supplementing, complete, failed }
enum MijiSearchTiming: Equatable { case firstBatch, complete }
struct MijiSearchStatus {
    let phase: MijiSearchPhase
    let count: Int
    let milliseconds: Double?
    let timing: MijiSearchTiming?
    let error: String?
    let isLimited: Bool
}
enum MijiSearchFilterID: String { case kind, root, scope, sort, onlineOnly, currentFolder, date, size, directory, fold }
struct MijiSearchFilter: Identifiable {
    let id: MijiSearchFilterID
    let label: String
}
struct MijiResultLocation {
    let short: String
    let fullPath: String
}
enum MijiResultAvailabilityState { case available, diskOffline, fileUnavailable, indexedOnly, partial, extractionFailed }
struct MijiResultAvailability {
    let state: MijiResultAvailabilityState
    let message: String?
    let volumeName: String
    let contentMessage: String?
}
enum MijiFileAction {
    case open, reveal, revealInFinder, copyFile, copyPath, quickLook, preview, openAtLine
    case copyReference, cutReference, copyTo, sendTo, stageFile

    /// Cmd-C/preview copy keeps its existing local-data rule. Wumi's context menu
    /// passes URLs to the original clipboard/chooser/transit implementations.
    var requiresLocalContent: Bool {
        switch self {
        case .copyFile, .quickLook, .preview: return true
        case .open, .reveal, .revealInFinder, .copyPath, .openAtLine,
             .copyReference, .cutReference, .copyTo, .sendTo, .stageFile: return false
        }
    }
}

