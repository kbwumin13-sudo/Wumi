import SwiftUI
import MijiCore

struct MijiRefinementMenu: View {
    @ObservedObject var model: MijiSearchModel
    var body: some View {
        Divider()
        Toggle("仅在线", isOn:$model.onlineOnly)
        Picker("修改日期", selection:$model.refinements.date) {
            ForEach(ModifiedRange.allCases,id:\.self) { Text($0.rawValue).tag($0) }
        }
        Picker("文件大小", selection:$model.refinements.size) {
            ForEach(FileSizeRange.allCases,id:\.self) { Text($0.rawValue).tag($0) }
        }
        Button("限定文件夹…") { model.chooseDirectory() }
        Toggle("折叠相同正文",isOn:$model.refinements.fold)
        Menu("常用搜索") {
            Button("保存当前搜索") { model.saveCurrent() }.disabled(model.query.isEmpty)
            if !model.savedSearches.isEmpty {
                Divider()
                ForEach(model.savedSearches) { item in
                    Button(title(item)) { model.restore(item) }
                }
                Menu("移除已保存的搜索") {
                    ForEach(model.savedSearches) { item in
                        Button(title(item)) { model.savedSearches.removeAll { $0.id == item.id } }
                    }
                }
            }
        }
    }
    private func title(_ item: SavedSearch) -> String {
        let root = model.roots.first { $0.id == item.root }
        return String(item.label.prefix(64)) + (root.map { " · " + $0.name } ?? "")
    }
}

@MainActor extension MijiSearchModel {
    func inspectResult(_ hit: SearchHit) {
        guard isCurrentResult(hit) else { return }
        let alert = NSAlert()
        alert.messageText = hit.file.name
        alert.informativeText = diagnosis(hit.file,root:hit.root)
        alert.addButton(withTitle:"完成")
        let lookup = canLookup && hit.root.enabled && hit.root.isOnline && hit.file.contentState == "skipped"
        let retry = !LightningSearchService.isReadOnly && hit.root.isOnline && hit.root.enabled && ["done","error"].contains(hit.file.contentState)
        if lookup || retry { alert.addButton(withTitle:lookup ? "仅查这一次" : "重新提取此文件") }
        if alert.runModal() == .alertSecondButtonReturn && isCurrentResult(hit) {
            if lookup { beginLookup(URL(fileURLWithPath:hit.path)) }
            else if retry { retryContent(hit.file) }
        }
    }

    func diagnosis(_ file: FileRecord, root: IndexedRoot) -> String {
        var messages = [file.coverageLabel]
        if !root.enabled { messages.append("此索引位置已停用") }
        if !root.isOnline { messages.append("请接回「\(root.name)」，原有索引仍保留") }
        if file.kind == .image ? (!preferences.images || root.isExternal && !preferences.externalImages) :
            (!preferences.documents || root.isExternal && !preferences.externalDocuments) {
            messages.append("当前已关闭此类提取")
        }
        if let rootID, rootID != root.id { messages.append("当前搜索限定了其他位置") }
        if let directory = refinements.directory, !file.relativePath.hasPrefix(directory+"/") { messages.append("不在当前文件夹筛选内") }
        if !refinements.bounds().accepts(size:file.size,modified:file.modified) { messages.append("不符合当前日期或大小条件") }
        if let selectedKind = mode == .files ? fileKind : kind, selectedKind != file.kind { messages.append("不符合当前类型筛选") }
        if scope == .name { messages.append("当前只搜索文件名") }
        return messages.joined(separator:"\n")
    }
}

struct CoverageSettings: View {
    @StateObject private var model = MijiSearchModel()
    @ObservedObject private var index = LightningSearchService.shared
    @State private var count: Int?
    @State private var note = ""
    @State private var inspected: FileRecord?
    @State private var target: URL?
    @State private var checkID = UUID()
    @State private var pendingRule: FolderRule?

    private struct FolderRule: Identifiable {
        let root: IndexedRoot
        let relative: String
        let id = UUID()
    }

    var body: some View {
        Section("正文覆盖范围") {
            HStack {
                Text("仅文件名的文档、代码和图片")
                Spacer()
                if let count { Text(count.formatted()).monospacedDigit() }
                Button("统计") { recount() }
            }
            Text("默认跳过系统与开发缓存、日志、超过 1 MiB 的代码与数据文件、超过 4 MiB 的 TXT。结果较少时会自动检查部分本地文本，不保存临时正文。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("检查文件…") {
                    let panel = NSOpenPanel()
                    if panel.runModal() == .OK, let url = panel.url { inspect(url) }
                }
                Text("也可将文件拖到这里").foregroundStyle(.secondary)
                Spacer()
                if let file = inspected, ["done","error"].contains(file.contentState) {
                    Button("重新提取此文件") { model.retryContent(file) { note = $0 }; inspected = nil }
                }
                if let target {
                    Button("仅查这一次") {
                        GlobalSearchController.shared.lookupFile(target, query:model.query)
                    }
                }
            }.contentShape(Rectangle()).dropDestination(for:URL.self) { urls,_ in
                guard let url = urls.first, url.isFileURL else { return false }
                inspect(url); return true
            }
            Button("重试在线位置的失败项") { model.retryContent(nil) { note = $0 } }
            if !note.isEmpty { Text(note).font(.caption).textSelection(.enabled) }
            ForEach(index.roots) { root in
                ForEach(index.indexingPreferences.contentFolders[root.id] ?? [],id:\.self) { path in
                    HStack {
                        Text(root.name + " / " + path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("移除规则") {
                            model.preferences.contentFolders[root.id]?.removeAll { $0 == path }

                        }
                    }
                }
            }
            Button("始终收录文件夹正文…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false; panel.canChooseDirectories = true
                guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
                guard let root = model.coveringRoot(url), root.enabled, root.isOnline,
                      let rel = root.relativeLocation(url), !rel.isEmpty else {
                    note = "请选择已启用索引位置中的子文件夹"; return
                }
                pendingRule = FolderRule(root:root,relative:rel)
            }.alert(item:$pendingRule) { rule in
                Alert(title:Text("始终收录此文件夹？"),message:Text("「\(rule.relative)」及其子文件夹会额外收录原本跳过的内容，可能增加索引体积。文本上限 8 MiB。移除规则后保留已存正文。"),
                      primaryButton:.default(Text("收录")) {
                    if model.preferences.contentFolders[rule.root.id]?.contains(rule.relative) != true {
                        model.preferences.contentFolders[rule.root.id,default:[]].append(rule.relative)

                    }
                },secondaryButton:.cancel(Text("取消")))
            }
        }
    }

    private func recount() {
        guard let url = model.searchDatabaseURL else { return }
        count = nil
        Task {
            count = await Task.detached(priority:.utility) { try? SearchDatabase(url:url,readOnly:true).nameOnlyCount() }.value
        }
    }
    private func inspect(_ url: URL) {
        inspected = nil; target = nil
        let id = UUID(); checkID = id
        let fileURL = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let root = model.coveringRoot(fileURL), let path = root.relativeLocation(fileURL), let dbURL = model.searchDatabaseURL else {
            note = "此文件不在索引范围"; return
        }
        note = "正在检查…"
        let query = GlobalSearchController.shared.currentQuery
        Task {
            do {
                let (file,detail) = try await Task.detached(priority:.utility) { () throws -> (FileRecord?,String) in
                    let db = try SearchDatabase(url:dbURL,readOnly:true)
                    guard let file = try db.inspectedFile(rootID:root.id,path:path) else { return (nil,"未收录，可能尚未扫描或已排除") }
                    let hit = SearchHit(file:file,root:root)
                    if root.isOnline && MijiPreviewResolver.localURL(for:hit) == nil { return (nil,"文件不可读、已移动或尚未下载") }
                    let content = try db.storedContent(fileID:file.id)
                    var detail = content?.warning ?? ""
                    let terms = MijiPreviewResolver.terms(in:query)
                    if let content, !terms.isEmpty {
                        detail += terms.allSatisfy { content.text.localizedCaseInsensitiveContains($0) } ? " 已存正文含当前关键词" : " 已存正文不含全部关键词"
                    }
                    return (file,detail)
                }.value
                guard checkID == id else { return }
                note = fileURL.lastPathComponent + " · " + (file.map { model.diagnosis($0,root:root) } ?? "") + " " + detail
                if root.isOnline && root.enabled { inspected = file; target = fileURL }
            } catch { if checkID == id { note = error.localizedDescription } }
        }
    }
}
