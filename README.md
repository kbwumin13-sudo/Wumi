<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/banner-1.5-dark.png">
  <img src="docs/assets/banner-1.5-light.png" alt="Wumi 1.5 · 同一项目的多个会话在菜单栏并排显示" width="100%">
</picture>

<p align="center">
  <a href="https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.5.0/Wumi-1.5.0-arm64.dmg"><strong>下载 Wumi 1.5.0</strong></a>　·　
  <a href="https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.5.0/Wumi-1.5.0-demo.mp4">下载 23 秒演示</a>　·　
  <a href="docs/releases/v1.5.0.md">完整更新</a>　·　
  <a href="docs/benchmarks/v1.5.0.md">性能实测</a>　·　
  <a href="README.en.md">English</a>
</p>

Wumi 是一款原生 macOS 文件管理器。把分散的目录存成项目，跨文件夹收集要交付的文件，还能在菜单栏跟进 Codex 和 Antigravity 的工作。

[![Wumi 1.5 动画预览，展开会话、并排查看两个客户端、添加项目目录](docs/assets/wumi-1.5-motion.gif)](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.5.0/Wumi-1.5.0-demo.mp4)

<sub>点击动图下载 1080p 无声短片。画面由原生界面使用示例项目、会话和模拟用量渲染，转场经剪辑。片尾展示开发期间的预览测试与文件事件回放。</sub>

## 同一个项目，分清每个会话

假设你正在做「星野画册」。Codex 在校对目录，另一个会话在生成印刷版 PDF，Antigravity 还在整理原片。展开菜单栏里的 **W**，项目名下会列出各自的会话名、状态和用时。重名或没有标题时，用短编号区分。

面板会先随内容向下展开。高度不够时，Codex 和 Antigravity 可以左右并排。展开历史或用量图后，整个面板会重新调整大小，无需滚动或翻页。绿珠表示进行中，琥珀色提醒你处理，蓝点表示还有文件待验收。

<img align="right" src="docs/assets/agent-links-1.5.png" width="340" alt="Agent 项目关联窗口，可添加父目录或单个项目">

### 让新项目自动出现

1. 在「工作区」菜单中选择「启用 Agent 活动」。悬停在菜单栏的 **W** 上，或在 Wumi 里按 **⌥⌘J**。
2. 点面板右上角的「管理项目关联」，选择「添加父目录…」。例如选中 `Projects`，以后在 `Projects/星野画册/排版` 工作的会话就会显示为「星野画册」。新建的一级项目目录也会自动生效。
3. 散落在别处的目录用「添加单个项目…」。只想更改一条会话时，在该行「…」中选择「关联项目…」。随时可选「恢复自动识别」。

关联只影响菜单栏显示和项目跳转。原有工作区、资源组与交付清单位置保持不变。Codex 只取会话名称，不用第一条消息代替标题。

<br clear="right">

### 从任务回到文件

从会话菜单回到项目目录，已有标签可以复用。识别到交付清单后，直接预览文件、定位原件或送进中转站。任务完成后仍由你确认验收。展开今日用量，可旋转和缩放近十周的图表。API 估值仅供参考。

公开版默认关闭 Agent 活动。启用后会读取本机会话元数据和用量，并利用已有登录查询额度。Gemini CLI、Claude Code 和 DeepSeek Harness 可分别开启。[数据来源、权限与交付清单格式](docs/Wumi-R2.md)

## 从项目开始，到文件交付

**把一组目录留在项目栏。** 选择「保存项目」，可以让工作区跟随每次操作自动更新，也可以固定一套常用布局。切换项目会恢复标签、窗格和选区。需要一起打开的文档、应用和网页可以排好顺序，单独重试启动失败的项目。

**把文件分几次收齐。** 选中文件后点「暂存」，或把文件拖到屏幕顶部。浮窗可以按项目筛选、展开分组、搜索和预览。拖动蓝色把手，带走选中的文件或整批文件。从项目中移除只解除引用，原文件留在原处。

**在其他应用里用上这些目录。** 在项目栏「目录」中启用 **⇧⌥⌘G**，在打开或保存对话框里呼出当前窗格、项目常用和最近访问的目录。可直接拖入或复制路径。可选的原生直达需要辅助功能权限，默认关闭，保存和覆盖由你确认。

## 大文件预览和后台索引

长 Markdown 和表格优先渲染可见内容。扫描版 PDF 的缩略图在后台按需生成，文件夹按展开层级读取，压缩包目录树移到后台构建。从中转站打开文件和链接时，Wumi 异步发起系统打开请求。

内置觅迹把系统盘分成七路监听，仍共用原来的索引。遇到可定位的事件缺口，先补查受影响区域。长扫描会保存目录进度，重启后可接着扫描。电池供电、低电量或高温时会放慢没有优先任务的整盘核对。同时，文件名索引与正文/OCR 提取已解耦：保留全盘文件名搜索、个人文档正文与图片 OCR，自动跳过系统目录、开发缓存、隐藏工具目录和高熵机器日志的正文提取，启用增量自动回收与空闲期 FTS5 段合并，并过滤一次性 `.dmg` 安装镜像；在 283.6 万文件的真实全盘库实测中，索引体积由 **24.44 GiB** 降至 **2.92 GiB**（**-88.1%**）。

| 开发阶段的独立对照 | 优化前 | 优化后 |
| --- | ---: | ---: |
| 3,500 段 Markdown，主线程最大心跳间隔 | 3,637 ms | **36 ms** |
| 3,500 行表格，主线程最大心跳间隔 | 1,730 ms | **63 ms** |
| 已有 10,788 条待处理路径，追加 12 批事件的检查点耗时中位数 | 306.3 ms | **60.7 ms** |

前两行反映预览时主线程最长多久没有响应探针。最后一行只测索引队列写入检查点的开销。另一次应用更新回放中，3,237 条包内事件经 103 批合并，暂停消费时队列只留下一个待处理应用包。[方法、数据和正式版复测](docs/benchmarks/v1.5.0.md) · [1.4 的用量、交付与大目录实验](docs/benchmarks/v1.4.0.md)

## 日常文件管理

- 按 **⌃⌥Space** 打开内置觅迹。用文件名、拼音、正文或图片中的文字查找，支持 `path:` 和高级布尔条件。升级沿用已有索引。
- **⌘1 / ⌘2 / ⌘3** 切换应用、最近文件和剪贴板，**⌘0** 回到全部。剪贴板记录由用户开启。
- 支持多窗格、四种浏览视图、Quick Look、超级预览、批量重命名、压缩解压、校验和、PDF 工具和文件夹同步。

## 安装与构建

适用于 **Apple Silicon，macOS 15 或更新版本**。[下载 DMG](https://github.com/kbwumin13-sudo/Wumi/releases/download/v1.5.0/Wumi-1.5.0-arm64.dmg) 后把 Wumi 拖入「应用程序」。公开包使用 ad-hoc 签名，未经 Apple 公证。首次启动和校验步骤见[安装说明](docs/构建与运行.md)。

从源码构建需要 Xcode、Swift 6.2+ 和 `rustc`。读取 DeepSeek 的压缩日志还需要构建机安装 Homebrew zstd。

```sh
git clone https://github.com/kbwumin13-sudo/Wumi.git
cd Wumi
scripts/build-app.sh release
open build/Wumi.app
```

[MIT 许可](LICENSE) · [第三方许可与来源](THIRD_PARTY_NOTICES.md) · [内置觅迹](Vendor/Miji/UPSTREAM.md) · [反馈问题](https://github.com/kbwumin13-sudo/Wumi/issues)
