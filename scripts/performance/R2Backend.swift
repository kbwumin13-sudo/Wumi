import Foundation
import DirDeskCore

// Run each workload in a fresh process under /usr/bin/time -l.
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let mode = CommandLine.arguments[2]
let repeats = Int(CommandLine.arguments[3])!
let now = Date(timeIntervalSince1970: 1_797_681_600)
let files = (0..<2).map { root.appendingPathComponent("rollout-2026-12-19-\($0).jsonl") }
let binding = AgentBinding(source: .codex, session: UUID(), project: nil, root: root,
                           metadata: root, manifest: "manifest.json", alias: "benchmark")
for _ in 0..<repeats {
  let start = DispatchTime.now().uptimeNanoseconds
  let result: String
  switch mode {
  case "delivery":
    result = try Delivery.discover(binding).map(\.digest).joined()
  case "usage":
    let r = UsageReport.codex(files: files, now: now)
    result = "\(r.totals.input)/\(r.totals.cached)/\(r.totals.output)/\(r.windows.map { $0.points.count })/\(r.partial)"
  case "history":
    let points = UsageReport.dailyHistory(now: now, codexHome: root)
    result = "\(points.count)/\(points.reduce(0) { $0 + $1.tokens })"
  default: fatalError("Unknown fixture")
  }
  print(mode, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, result)
}
