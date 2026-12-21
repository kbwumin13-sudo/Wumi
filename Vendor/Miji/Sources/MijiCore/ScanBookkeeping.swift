import Foundation

/// File IDs written or confirmed by one scan, as a bitset over SQLite's
/// AUTOINCREMENT ids. Pruning compares a scope against this set, so a scan never
/// has to rewrite unchanged rows to mark them as seen.
public final class FileIDSet {
    private var words: [UInt64] = []
    public private(set) var count = 0
    /// `largestID`, when known, sizes the set for every existing row at once.
    public init(largestID: Int64 = 0) {
        if largestID > 0 { words = [UInt64](repeating: 0, count: Int(largestID >> 6) + 1) }
    }

    public func insert(_ id: Int64) {
        guard id >= 0 else { return }
        let word = Int(id >> 6), bit = UInt64(1) << UInt64(id & 63)
        if word >= words.count {
            // New rows take the next IDs: grow by a quarter, not by doubling.
            words.append(contentsOf: repeatElement(0, count: max(word + 1 - words.count, words.count / 4)))
        }
        if words[word] & bit == 0 { words[word] |= bit; count += 1 }
    }

    public func contains(_ id: Int64) -> Bool {
        guard id >= 0 else { return false }
        let word = Int(id >> 6)
        return word < words.count && words[word] & (UInt64(1) << UInt64(id & 63)) != 0
    }

    var bitmap: Data { words.withUnsafeBytes { Data($0) } }

    func restore(bitmap: Data, expectedCount: Int) -> Bool {
        guard bitmap.count.isMultiple(of: MemoryLayout<UInt64>.stride) else { return false }
        var restored = [UInt64](repeating: 0, count: bitmap.count / MemoryLayout<UInt64>.stride)
        _ = restored.withUnsafeMutableBytes { bitmap.copyBytes(to: $0) }
        guard restored.reduce(0, { $0 + $1.nonzeroBitCount }) == expectedCount else { return false }
        words = restored
        count = expectedCount
        return true
    }
}

/// Exact paths and whole subtrees that a scan must leave to another pass.
struct ScanPathProtection {
    private var paths: Set<Substring> = []
    var isEmpty: Bool { paths.isEmpty }
    var protectsRoot: Bool { paths.contains("") }
    var savedPaths: [String] { paths.map(String.init) }

    mutating func insert(_ path: String) {
        paths.insert(path[...])
    }

    func contains(_ path: String) -> Bool {
        guard !paths.isEmpty else { return false }
        var candidate = path[...]
        while true {
            if paths.contains(candidate) { return true }
            guard let slash = candidate.lastIndex(of: "/") else { return false }
            candidate = candidate[..<slash]
        }
    }
}

struct ScanPrunePage {
    var after: String?
    var finished = false
    var removed = 0
}

/// What a scan batch actually wrote. Unchanged rows cost a lookup, not a write.
public struct ScanWriteStatistics: Equatable, Sendable {
    public var inserted = 0
    public var updated = 0
    public var unchanged = 0
    public var metadataWrites = 0
    /// Existing indexed bodies detached by a changed file signature in a committed batch.
    public var contentInvalidations = 0
    public init() {}

    public static func += (lhs: inout ScanWriteStatistics, rhs: ScanWriteStatistics) {
        lhs.inserted += rhs.inserted; lhs.updated += rhs.updated
        lhs.unchanged += rhs.unchanged; lhs.metadataWrites += rhs.metadataWrites
        lhs.contentInvalidations += rhs.contentInvalidations
    }
}
