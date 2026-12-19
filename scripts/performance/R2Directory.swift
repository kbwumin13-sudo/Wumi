// Compile with -D USE_CURRENT_MATCHER for the current selection algorithm. Without it, use the earlier full-path scan. Sorting always uses the linked core.
import Foundation
import DirDeskCore
let count = Int(CommandLine.arguments[1])!
let mode = CommandLine.arguments[2]
let base = "/tmp/wumi-test/"
let values: [FileItem] = (0..<count).map { index in
    let i = (index * 65537) % count
    let name = "文件-\(i).txt"
    let path = base + name
    let id = FileIdentity(volumeIdentifier: Data([1]), resourceIdentifier: withUnsafeBytes(of: i) { Data($0) }, fallbackPath:path)
    return FileItem(id:id, url:URL(fileURLWithPath:path,isDirectory:false), name:name, isDirectory:false,
                    size:Int64(i), modificationDate:Date(timeIntervalSince1970:Double(i)))
}
let request = Set([FileIdentity(fallbackPath: values[count/2].url.path)])
let originalParents = ["/tmp/wumi-test":"/private/tmp/wumi-test"]
func oldMatch() -> Set<FileIdentity> {
    let urls = values.map(\.url) + request.map { URL(fileURLWithPath: $0.fallbackPath) }
    var parents = originalParents
    for url in urls {
        let parent = url.standardizedFileURL.deletingLastPathComponent().path
        if parents[parent] == nil { parents[parent] = URL(fileURLWithPath:parent, isDirectory:true).resolvingSymlinksInPath().path }
    }
    func path(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        let parent = standardized.deletingLastPathComponent().path
        return ((parents[parent] ?? parent) as NSString).appendingPathComponent(standardized.lastPathComponent)
    }
    let paths = Set(request.map { path(URL(fileURLWithPath: $0.fallbackPath)) })
    return Set(values.filter { request.contains($0.id) || paths.contains(path($0.url)) }.map(\.id))
}
for _ in 0..<3 {
    autoreleasepool {
        let start = DispatchTime.now().uptimeNanoseconds
        let result: [FileItem]
        var checksum: Int64 = 0
        if mode == "restore" {
            #if USE_CURRENT_MATCHER
            var parents = originalParents
            let ids = FileSelectionMatcher.match(request, candidates: values, parents: &parents, resolveMissing: true)!
            #else
            let ids = oldMatch()
            #endif
            precondition(ids.count == 1 && ids.first!.fallbackPath == values[count/2].url.path)
            result = []
        } else {
            result = FileSorter.sort(values, options: FileSortOptions(key: FileSortKey(rawValue:mode)!))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start)/1e6
        for item in result { checksum = checksum &* 31 &+ (item.size ?? 0) }
        print(mode,ms,checksum,result.count)
    }
}
