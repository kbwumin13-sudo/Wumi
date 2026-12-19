<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.svg">
  <img src="docs/assets/hero-light.svg" alt="Wumi 1.4 · 项目工作区、文件中转站与 Agent 活动" width="100%">
</picture>

<p align="center">
  <a href="https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-arm64.dmg"><strong>下载 Wumi 1.4.0</strong></a>　·　
  <a href="https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-demo.mp4">观看 25 秒演示</a>　·　
  <a href="docs/releases/v1.4.0.md">完整更新</a>　·　
  <a href="docs/benchmarks/v1.4.0.md">性能实测</a>　·　
  <a href="README.en.md">English</a>
</p>

Wumi 是一款原生 macOS 文件管理器。假设你在做一本画册，原片、文稿和排版文件分散在几个目录里。把这些目录存成一个项目，下一次打开就可以继续选片、核对文稿，把要发给印厂的文件放进中转站，最后一次拖出。

[![Wumi 1.4 动态演示，依次展示项目切换、暂存浮窗、Agent 交付、三维用量图和后台性能](docs/assets/wumi-1.4-motion.gif)](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-demo.mp4)

<sub>点击动图下载 1080p 无声演示。界面使用示例文件和模拟用量，末尾展示 1.4 开发期间的分项实测。</sub>

## 从项目开始，到文件交付

**把一组目录留在项目栏。** 选择「保存项目」，可以让工作区跟随每次操作自动更新，也可以固定一套常用布局。切换项目会恢复标签、窗格和选区。需要一起打开的文档、应用和网页可以排好顺序，单独重试启动失败的项目。

**把文件分几次收齐。** 选中文件后点「暂存」，或把文件拖到屏幕顶部。浮窗可以按项目筛选、展开分组、搜索和预览。拖动蓝色把手，带走选中的文件或整批文件。从项目中移除只解除引用，原文件留在原处。

**在其他应用里用上这些目录。** 在项目栏「目录」中启用 **⇧⌥⌘G**，在打开或保存对话框里呼出当前窗格、项目常用和最近访问的目录。可直接拖入或复制路径。可选的原生直达需要辅助功能权限，默认关闭，保存和覆盖由你确认。

<img align="right" src="docs/assets/agent-1.4.png" width="310" alt="示例任务完成后，菜单栏面板列出待验收的春季画册和两端额度">

## 在菜单栏看进度

从「工作区」菜单启用 **Agent 活动**，悬停在菜单栏的 W 上，或在 Wumi 内按 **⌥⌘J**。绿珠表示任务在运行，琥珀色表示等你处理，红色表示失败。任务完成时会亮起绿勾，蓝点提醒你还有文件待验收。

- 自动识别 Codex Desktop 和 Antigravity 的本地任务目录。项目路径不唯一时不猜测归属。
- 会话匹配的交付清单出现后，点文件可预览、定位、送进中转站或验收。状态和验收结果分别记录。
- 展开今日用量，可旋转、缩放近十周的三维图表。Token、缓存、额度和重置时间分开显示。API 等价估值不代表实际账单。

公开版默认关闭 Agent 活动。启用后会读取本地会话元数据和用量，并使用已有登录查询额度。Gemini CLI、Claude Code 和 DeepSeek Harness 可分别开启。[数据来源、权限与交付清单格式](docs/Wumi-R2.md)

<br clear="right">

## 这次还改了哪些后台工作

文件集中写入时，内置觅迹先合并重复的索引路径。普通文件变化不再逐次重新探测挂载根。Wumi 在大目录里先缩小选区匹配范围，调整列宽时不再重排全部文件。日志和交付文件按块读取，内存里只保留这一步需要的内容。

| 同一台 Mac 上的独立任务 | 优化前 | 1.4.0 复测 |
| --- | ---: | ---: |
| 合并 9,000 条集中索引变更 | 465.9 ms | **20.0 ms** |
| 在 5 万项中恢复单项选区 | 263.0 ms | **26.0 ms** |
| 5 万项按大小排序 | 20.9 ms | **11.8 ms** |
| 统计约 47 MiB 日志的今日用量 | 127.3 ms | **32.1 ms** |
| 汇总 60 天、480 份用量日志的内存峰值 | 134.8 MiB | **8.6 MiB** |
| 校验 64 MiB 交付文件的内存峰值 | 66.0 MiB | **2.3 MiB** |

各行取对应优化前实现和正式版核心代码运行合成数据的中位数。索引合并只计变更队列处理，内存只计独立测量进程。开发后期 5,000 项整窗复测中，总耗时基本持平，CPU 时间增加 2.9%。[查看分轮对照、适用范围和原始样本](docs/benchmarks/v1.4.0.md)

## 日常文件管理

- 按 **⌃⌥Space** 打开内置觅迹。用文件名、拼音、正文或图片中的文字查找，支持 `path:` 和高级布尔条件。升级沿用已有索引。
- **⌘1 / ⌘2 / ⌘3** 切换应用、最近文件和剪贴板，**⌘0** 回到全部。剪贴板记录由用户开启。
- 支持多窗格、四种浏览视图、Quick Look、超级预览、批量重命名、压缩解压、校验和、PDF 工具和文件夹同步。

## 安装与构建

适用于 **Apple Silicon，macOS 15 或更新版本**。[下载 DMG](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.4.0/Wumi-1.4.0-arm64.dmg) 后把 Wumi 拖入「应用程序」。公开包使用 ad-hoc 签名，未经 Apple 公证。首次启动和校验步骤见[安装说明](docs/构建与运行.md)。

从源码构建需要 Xcode、Swift 6.2+ 和 `rustc`。读取 DeepSeek 的压缩日志还需要构建机安装 Homebrew zstd。

```sh
git clone https://github.com/kbwumin13-sudo/Wumi.git
cd Wumi
scripts/build-app.sh release
open build/Wumi.app
```

[MIT 许可](LICENSE) · [第三方许可与来源](THIRD_PARTY_NOTICES.md) · [内置觅迹](Vendor/Miji/UPSTREAM.md) · [反馈问题](https://github.com/kbwumin13-sudo/Wumi/issues)
