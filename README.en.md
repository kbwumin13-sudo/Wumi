# Wumi 1.6.0

[中文](README.md) · [Download for Apple Silicon](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.6.0/Wumi-1.6.0-arm64.dmg) · [Watch the 1.5 session demo](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.5.0/Wumi-1.5.0-demo.mp4) · [Release notes](docs/releases/v1.6.0.md)

Wumi is a native macOS file manager. Keep related folders in a project, preview documents side by side, and collect files from different locations before dragging them out as a batch.

## Find, review and export

Embedded [Miji 1.5.0](https://github.com/kbwumin13-sudo/miji/releases/tag/v1.5.0) adds date, size and folder filters, saved searches, grouping by indexed content and a bounded fallback for local text. Temporary matches are labeled and never persisted. Wumi keeps its index host and advanced Boolean search.

Save a Smart Folder from Advanced Search, check Recent Changes from the project bar, or press **⇧⌘P** to find a command. Link two panes or compare folders and sync selected changes. Check names, missing files and reviewed versions before exporting a folder or ZIP. File Operations lists failures and retry actions. The six new workflows support ten languages. Miji retains its Chinese search interface.

[![Session names, an expanding menu bar panel and automatic folder matching](docs/assets/wumi-1.5-motion.gif)](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.5.0/Wumi-1.5.0-demo.mp4)

The silent 1080p film uses native views rendered with sample projects, session names and simulated usage. Transitions are edited. The last two scenes show development measurements and a replay of file events. Some controls are in Chinese.

## Several sessions, one project

Enable Agent Activity in the workspace menu. Hover over **W** in the menu bar or press **⌥⌘J** in Wumi. Each Codex Desktop and Antigravity session shows its own name and status. Short IDs distinguish duplicate or missing names. Wumi never substitutes the first Codex prompt for a name.

The panel grows vertically as you expand history. When space runs short, the two clients can sit side by side without scrolling or paging. Open the usage chart to explore ten weeks of history.

1. Open **管理项目关联** in the panel and choose **添加父目录…**. If you choose `Projects`, sessions in `Projects/Atlas/Layout` appear under Atlas. Future top-level project folders work automatically.
2. Choose **添加单个项目…** for a folder elsewhere. The most specific matching directory wins.
3. To override one session, use **… → 关联项目…**. Choose **恢复自动识别** to undo the override.

These links control labels and navigation. They leave saved workspaces, resource groups and delivery locations intact. Preview a delivered file, reveal it in its folder or move its reference into File Transit. Approval remains a separate step.

Agent Activity is off by default. When enabled, it reads local activity and usage records and checks quotas using existing sign-ins. Gemini CLI, Claude Code and DeepSeek Harness are optional. API estimates may differ from actual bills. [Data sources and manifest format in Chinese](docs/Wumi-R2.md)

## Work across folders

- **Projects** restore tabs, panes, selections and scroll positions. Save a fixed layout or let it follow your work. Launch a group of folders, files, apps and web pages, then retry individual failures.
- **File Transit** opens at the top of the current display. Collect files by project, filter and preview them, and drag the selection or the entire batch. Removing a project reference keeps the original.
- **Open and Save** can use a directory picker with **⇧⌥⌘G**. Drag a directory into a dialog or copy its path. Optional direct navigation requires Accessibility permission and leaves final confirmation to you.
- **Built-in Miji search** supports names, pinyin, text, OCR, path filters and advanced Boolean queries. Open it with **⌃⌥Space**. Existing indexes remain in place.

## Previews and indexing

Long Markdown previews and tables render visible content first. PDF thumbnails load on demand. Folder trees load a level at a time. Wumi builds archive trees in the background and opens files and links from File Transit asynchronously.

Miji now watches the system volume in seven regions backed by the same index. It can recover local event gaps, resume long scans after restarting and slow low-priority work on battery or under thermal pressure. Filename indexing is also decoupled from content/OCR extraction: full-disk filenames, personal documents and image OCR remain intact while system trees, dependency caches, hidden tool folders and high-entropy machine logs skip body extraction, backed by `auto_vacuum=INCREMENTAL`, idle FTS5 merges and mounted `.dmg` filtering. On a real 2.84M-file catalog, this reduced `index.sqlite` from **24.44 GiB** to **2.92 GiB** (**-88.1%**).

| Development comparison | Earlier | Updated |
| --- | ---: | ---: |
| 3,500 Markdown paragraphs, maximum main-thread heartbeat gap | 3,637 ms | **36 ms** |
| 3,500 table rows, maximum main-thread heartbeat gap | 1,730 ms | **63 ms** |
| Median checkpoint time for 12 new batches with 10,788 paths pending | 306.3 ms | **60.7 ms** |

The first two measurements describe stalls in isolated AppKit previews. The last measures queue persistence only. During a historical replay, 3,237 events inside one app bundle arrived in 103 batches and left one pending bundle while consumption was paused. [Methods and release checks](docs/benchmarks/v1.5.0.md) · [Samples](docs/benchmarks/v1.5.0.json) · [Earlier benchmarks](docs/benchmarks/v1.4.0.md)

## Install or build

Requires macOS 15 or later on Apple Silicon. Verify the downloaded image with `shasum -a 256 -c Wumi-1.6.0-arm64.dmg.sha256`, then drag Wumi to Applications. The public build is ad-hoc signed and has not been notarized by Apple.

To build locally, install Xcode with Swift 6.2 or later and `rustc`, then run `scripts/build-app.sh release` and open `build/Wumi.app`. Install Homebrew zstd before building for compressed DeepSeek logs.

[MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
