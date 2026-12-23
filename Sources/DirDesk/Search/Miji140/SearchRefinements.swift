import AppKit
import MijiCore

enum ModifiedRange: String, Codable, CaseIterable {
    case any = "不限日期", today = "今天", week = "近 7 天", month = "近 30 天", lastWeek = "上周"
}
enum FileSizeRange: String, Codable, CaseIterable {
    case any = "不限大小", small = "小于 1 MiB", medium = "1 至 10 MiB", large = "10 至 100 MiB", huge = "100 MiB 及以上"
}
struct Refinements: Codable, Equatable {
    var date = ModifiedRange.any
    var size = FileSizeRange.any
    var directory: String?
    var fold = false
    func bounds(now: Date = Date(), calendar: Calendar = .current) -> SearchConstraints {
        var value = SearchConstraints(directory:directory)
        if date == .lastWeek, let start = calendar.dateInterval(of:.weekOfYear,for:now)?.start {
            value.before = start.timeIntervalSince1970
            value.since = calendar.date(byAdding:.day,value:-7,to:start)?.timeIntervalSince1970
        } else if date != .any {
            let offset = date == .today ? 0 : date == .week ? -6 : -29
            let today = calendar.startOfDay(for:now)
            value.since = calendar.date(byAdding:.day,value:offset,to:today)?.timeIntervalSince1970
            value.before = calendar.date(byAdding:.day,value:1,to:today)?.timeIntervalSince1970
        }
        let mb: Int64 = 1 << 20
        switch size {
        case .any: break
        case .small: value.maxBytes = mb
        case .medium: value.minBytes = mb; value.maxBytes = 10*mb
        case .large: value.minBytes = 10*mb; value.maxBytes = 100*mb
        case .huge: value.minBytes = 100*mb
        }
        return value
    }
}
struct SavedSearch: Codable, Equatable, Identifiable {
    var id = UUID()
    let query: String
    let files: Bool
    let kind: FileKind?
    let root: String?
    let scope: String
    let sort: String
    let filters: Refinements
    let onlineOnly: Bool
    var folder: URL? = nil
    var label: String {
        [query,kind?.title,filters.directory,filters.date == .any ? nil : filters.date.rawValue,
         filters.size == .any ? nil : filters.size.rawValue,scope == "all" ? nil : scope == "name" ? "文件名" : "正文",
         filters.fold ? "折叠" : nil].compactMap{$0}.joined(separator:" · ")
    }
    static func load() -> [SavedSearch] {
        guard let data = UserDefaults.standard.data(forKey:"Wumi.Miji.SavedSearches.v1") else { return [] }
        return (try? JSONDecoder().decode([SavedSearch].self,from:data)) ?? []
    }
}

@MainActor extension MijiSearchModel {
    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "限定目录"
        panel.message = "选择已索引位置中的文件夹"
        if let root = roots.first(where:{ $0.id == rootID || roots.count == 1 }), root.isOnline, root.path != "/" {
            panel.directoryURL = URL(fileURLWithPath:root.path)
        }
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        guard let root = coveringRoot(url), let path = root.relativeLocation(url) else {
            message = "该目录不在索引范围，可在设置中添加。"; return
        }
        restrictDirectory(root:root, path:path)
    }
    func coveringRoot(_ url: URL) -> IndexedRoot? {
        roots.filter { $0.relativeLocation(url) != nil }.max { $0.path.count < $1.path.count }
    }
    func restrictDirectory(root: IndexedRoot, path: String) {
        rootID = root.id
        refinements.directory = path.isEmpty ? nil : path
    }
    func saveCurrent() {
        let item = SavedSearch(query:query,files:mode == .files,kind:mode == .files ? fileKind : kind,
            root:rootID,scope:scope.rawValue,sort:sort.rawValue,filters:refinements,onlineOnly:onlineOnly,folder:currentFolderOnly ? context : nil)
        if savedSearches.contains(where: { old in var copy = old; copy.id = item.id; return copy == item }) { return }
        savedSearches.insert(item,at:0)
    }
    func restore(_ item: SavedSearch) {
        if let id = item.root, !roots.contains(where: { $0.id == id }) { message = "原索引位置已移除"; return }
        if let folder=item.folder { context=folder }
        currentFolderOnly=item.folder != nil
        selectMode(item.files ? .files : .all)
        if item.files { fileKind = item.kind } else { kind = item.kind }
        rootID = item.root
        refinements = item.filters
        scope = SearchScope(rawValue:item.scope) ?? .all
        sort = SearchSort(rawValue:item.sort) ?? .relevance
        onlineOverride = item.onlineOnly
        query = item.query
    }
}
