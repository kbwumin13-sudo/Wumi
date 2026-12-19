# Wumi 1.4

[中文](README.md) · [Download for Apple Silicon](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-arm64.dmg) · [Watch the 25-second demo](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-demo.mp4) · [Release notes](docs/releases/v1.4.0.md)

Wumi is a native macOS file manager. Keep related folders in a project, preview documents side by side, and collect files from different locations before dragging them out as a batch.

[![Projects, file staging, agent delivery, usage history and benchmarks](docs/assets/wumi-1.4-motion.gif)](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-demo.mp4)

The silent demo uses sample files and simulated account data. Its final chart shows measurements from development builds. Some new controls are currently in Chinese.

## Work across folders

- **Projects** restore tabs, panes, selections and scroll positions. Save a fixed layout or let it follow your work. Launch a group of folders, files, apps and web pages, then retry individual failures.
- **File Transit** opens at the top of the current display. Collect files by project, filter and preview them, and drag the selection or the entire batch. Removing a project reference keeps the original.
- **Open and Save** can use a directory picker with **⇧⌥⌘G**. Drag a directory into a dialog or copy its path. Optional direct navigation requires Accessibility permission and leaves final confirmation to you.
- **Built-in Miji search** supports names, pinyin, text, OCR, path filters and advanced Boolean queries. Open it with **⌃⌥Space**. Existing indexes remain in place.

## Follow agent work

Enable Agent Activity from the workspace menu, then hover over the menu bar icon or press **⌥⌘J** in Wumi. Check Codex Desktop and Antigravity sessions, review files associated with a task, and rotate or zoom the ten-week usage chart. Wumi matches full folder paths and leaves ambiguous projects unassigned. Completion never approves a delivery automatically.

Agent Activity is off by default in the public build. When enabled, it reads local activity and usage records and checks quotas using existing sign-ins. Gemini CLI, Claude Code and DeepSeek Harness are optional. API cost estimates do not represent subscription bills. [Sources, limits and manifest format in Chinese](docs/Wumi-R2.md)

## Performance

| Synthetic workload | Before optimization | Release core |
| --- | ---: | ---: |
| Coalesce 9,000 clustered index changes | 465.9 ms | 20.0 ms |
| Restore one selection among 50,000 entries | 263.0 ms | 26.0 ms |
| Sort 50,000 entries by size | 20.9 ms | 11.8 ms |
| Read about 47 MiB of daily usage logs | 127.3 ms | 32.1 ms |
| Aggregate 60 days of usage, peak footprint | 134.8 MiB | 8.6 MiB |
| Verify a 64 MiB delivery, peak footprint | 66.0 MiB | 2.3 MiB |

Medians compare each operation with its own earlier implementation. The first row measures queue processing only. Footprints cover isolated measurement processes. In a later 5,000-entry native window comparison, elapsed time was nearly unchanged and CPU time rose 2.9%. [Method and comparisons](docs/benchmarks/v1.4.0.md) · [Samples](docs/benchmarks/v1.4.0.json)

## Install or build

Requires macOS 15 or later on Apple Silicon. Verify the downloaded image with `shasum -a 256 -c Wumi-1.4.0-arm64.dmg.sha256`, then drag Wumi to Applications. The public build is ad-hoc signed and has not been notarized by Apple.

To build locally, install Xcode with Swift 6.2 or later and `rustc`, then run `scripts/build-app.sh release` and open `build/Wumi.app`. Install Homebrew zstd before building for compressed DeepSeek logs.

[MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
