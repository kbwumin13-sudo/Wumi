import Foundation

/// Decouples full-disk filename indexing from expensive body/OCR extraction and
/// 1/2/3-gram FTS indexing. Files skipped here remain searchable by filename and
/// path, while system trees, dependency caches, hidden tool directories, AI
/// session logs, and oversized machine-generated data files no longer bloat
/// `content_blobs` and `content_fts`.
public enum ContentIndexPolicy {
    /// Directory segments whose descendants are never useful for full-text or OCR indexing.
    public static let skippedDirectorySegments: Set<String> = [
        "node_modules", "site-packages", "dist-packages",
        ".venv", "venv", "__pycache__",
        "Pods", "Carthage",
        ".git", ".svn", ".hg",
        ".build", "DerivedData",
        ".next", ".nuxt", ".cache", ".turbo", ".parcel-cache",
        ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".runtime",
        ".Trash", ".Trashes", ".Spotlight-V100", ".fseventsd",
        "openviking", "tool-results",
    ]

    /// Top-level system/global trees under `/` that should stay name-indexed without body/OCR extraction.
    private static let skippedBootPrefixes: [String] = [
        "System/", "usr/", "Library/", "opt/", "private/", "bin/", "sbin/", "dev/", "Applications/",
    ]

    /// Subpaths under `~/Library/` that contain real user documents (iCloud Drive, CloudStorage) and stay allowed.
    private static let allowedUserLibraryChildren: Set<String> = [
        "Mobile Documents", "CloudStorage",
    ]

    /// Cross-root machine-cache and AI-agent session/runtime subpath patterns.
    private static let skippedSubpaths: [String] = [
        "/go/pkg/mod/",
        "/.cargo/",
        "/.npm/",
        "/.pnpm-store/",
        "/.pub-cache/",
        "/.gradle/",
        "/codex/sessions/",
        "/codex/archived_sessions/",
        "/codex/.tmp/",
        "/codex/worktrees/",
        "/codex/tools/",
        "/codex/shell_snapshots/",
        "/codex/turn-diff-snapshots/",
        "/claude/projects/",
        "/claude/sessions/",
        "/claude/session-env/",
        "/claude/file-history/",
        "/claude/paste-cache/",
        "/claude/cache/",
    ]

    /// High-entropy machine-log/map extensions excluded from 3-gram full-text indexing.
    private static let skippedExtensions: Set<String> = [
        "jsonl", "log", "map",
    ]

    /// Dependency lockfiles excluded from full-text indexing.
    private static let skippedFilenames: Set<String> = [
        "package-lock.json", "yarn.lock", "pnpm-lock.yaml",
        "cargo.lock", "podfile.lock", "composer.lock",
    ]

    /// Minified/bundled web assets excluded from 3-gram full-text indexing.
    private static let skippedFilenameSuffixes: [String] = [
        ".min.js", ".min.css", ".bundle.js", ".chunk.js",
    ]

    /// Structured data extensions subject to the code/data byte limit.
    private static let dataExtensions: Set<String> = [
        "json", "csv", "tsv", "xml", "sql",
    ]

    /// Maximum file size for `.code` and structured data files (1 MiB).
    public static let maxCodeAndDataBytes: Int64 = 1 * 1024 * 1024

    /// Maximum file size for plain `.txt` files (4 MiB). Rich documents (PDF, Office, iWork, Markdown, EPUB, etc.)
    /// and user images keep their full extraction limits.
    public static let maxPlainTextBytes: Int64 = 4 * 1024 * 1024

    /// Returns whether a scanned file should be queued for content/OCR extraction.
    public static func shouldExtractContent(rootPath: String, relativePath: String, name: String,
                                            fileExtension: String, kind: FileKind, size: Int64,
                                            smartFiltering: Bool = true, includedFolders: [String]? = nil) -> Bool {
        guard kind == .image || kind == .document || kind == .code else { return false }
        guard smartFiltering else { return true }

        // Explicit directory rules never relax extraction hard limits.
        if let includedFolders, includedFolders.contains(where: { relativePath.hasPrefix($0 + "/") }) {
            return size <= ExtractionLimits.textBytes || kind == .image || (kind == .document && !dataExtensions.contains(fileExtension.lowercased()) && !["txt","log"].contains(fileExtension.lowercased()))
        }
        let parts = relativePath.split(separator: "/")
        for part in parts {
            if skippedDirectorySegments.contains(String(part)) { return false }
        }

        if rootPath == "/" {
            for prefix in skippedBootPrefixes {
                if relativePath.hasPrefix(prefix) { return false }
            }
            if parts.count >= 3, parts[0] == "Users" {
                let homeChild = String(parts[2])
                if homeChild == "Library" {
                    let libChild = parts.count >= 4 ? String(parts[3]) : ""
                    if !allowedUserLibraryChildren.contains(libChild) { return false }
                } else if homeChild.hasPrefix(".") {
                    return false
                }
            }
        }

        let wrapped = "/" + relativePath + "/"
        for subpath in skippedSubpaths {
            if wrapped.contains(subpath) { return false }
        }

        let ext = fileExtension.lowercased()
        let lowerName = name.lowercased()
        if skippedExtensions.contains(ext) || skippedFilenames.contains(lowerName) {
            return false
        }
        for suffix in skippedFilenameSuffixes {
            if lowerName.hasSuffix(suffix) { return false }
        }

        if kind == .code || dataExtensions.contains(ext) {
            if size > maxCodeAndDataBytes { return false }
        } else if ext == "txt" {
            if size > maxPlainTextBytes { return false }
        }
        return true
    }
}
