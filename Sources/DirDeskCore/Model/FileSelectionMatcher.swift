import Foundation

/// Match stable identities first, then paths with only their parents resolved.
/// A nil result means the caller needs a background retry or was cancelled.
public enum FileSelectionMatcher {
    public static func match<Items: Sequence>(_ requested: Set<FileIdentity>, candidates: Items,
                                             parents: inout [String: String], resolveMissing: Bool) -> Set<FileIdentity>?
        where Items.Element == FileItem {
        guard !requested.isEmpty else { return [] }
        func comparable(_ url: URL) -> String? {
            let normalized = url.standardizedFileURL
            let parent = normalized.deletingLastPathComponent().path
            if parents[parent] == nil {
                guard resolveMissing else { return nil }
                parents[parent] = URL(fileURLWithPath: parent, isDirectory: true).resolvingSymlinksInPath().path
            }
            return ((parents[parent] ?? parent) as NSString).appendingPathComponent(normalized.lastPathComponent)
        }
        var paths = Set<String>()
        var names = Set<String>()
        for id in requested {
            if Task.isCancelled { return nil }
            let url = URL(fileURLWithPath: id.fallbackPath, isDirectory: false)
            guard let path = comparable(url) else { return nil }
            paths.insert(path)
            names.insert(url.standardizedFileURL.lastPathComponent)
        }
        var result = Set<FileIdentity>()
        for (index, item) in candidates.enumerated() {
            if index % 256 == 0 && Task.isCancelled { return nil }
            if requested.contains(item.id) {
                result.insert(item.id)
                continue
            }
            // Resolving the parent cannot change the leaf. Display names may
            // be aliases, so check the actual URL, including the slow path for dot components.
            let name = item.url.lastPathComponent
            guard names.contains(name) || name == "." || name == ".." || name.isEmpty else { continue }
            guard let path = comparable(item.url) else { return nil }
            if paths.contains(path) { result.insert(item.id) }
        }
        return result
    }
}
