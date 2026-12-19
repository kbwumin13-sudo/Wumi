// Compile after IndexRelativePath. Benchmark the same queue shapes as ScanSchedulingTests.
let deep = (0..<3000).flatMap { i in (0..<3).map { "Users/me/Library/c\(i)/f\($0)" } }
let scattered = (0..<9000).map { "Users/me/Library/c\($0)/f" }
let mixed = (0..<4096).map { "项目/测试/目录\($0 % 100)/子目录/报告\($0).md" }
  + (0..<25).map { "项目/测试/目录\($0)" }
for _ in 0..<7 {
  for paths in [deep, scattered, mixed] {
    let start = DispatchTime.now().uptimeNanoseconds
    let result = IndexRelativePath.compacting(paths)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    let checksum = result.joined(separator: "\n").utf8.reduce(UInt64(0)) { ($0 &* 31) &+ UInt64($1) }
    print(paths.count, elapsed, result.count, checksum)
  }
}
