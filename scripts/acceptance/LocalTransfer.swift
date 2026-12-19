import AppKit
import CryptoKit
import WebKit

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let home = FileManager.default.temporaryDirectory.appendingPathComponent(
  "WumiTransfer-" + UUID().uuidString)
let window = NSWindow(
  contentRect: NSRect(x: 38, y: 160, width: 405, height: 510), styleMask: [.titled, .closable],
  backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
window.title = "Wumi 本地文件测试"
window.level = .floating
let main = NSMenu()
let entry = NSMenuItem()
let sub = NSMenu()
sub.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
entry.submenu = sub
main.addItem(entry)
app.mainMenu = main
let view = window.contentView!
var original = [String: String]()
func testDigest(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
final class Source: NSView, NSDraggingSource {
  var files = [URL]()
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func draw(_ dirtyRect: NSRect) {
    NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    let text =
      "拖动目录 " + (files.first?.deletingLastPathComponent().lastPathComponent ?? "") + " · 4 件"
    text.draw(
      at: NSPoint(x: 12, y: 12),
      withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
  }
  override func mouseDown(with event: NSEvent) {}
  override func mouseDragged(with event: NSEvent) {
    let handles = files.map { file in
      let item = NSDraggingItem(pasteboardWriter: file as NSURL)
      item.setDraggingFrame(
        NSRect(
          origin: convert(event.locationInWindow, from: nil), size: NSSize(width: 36, height: 36)),
        contents: NSWorkspace.shared.icon(forFile: file.path))
      return item
    }
    beginDraggingSession(with: handles, event: event, source: self)
  }
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { .copy }
}
for i in 0..<3 {
  let folder = home.appendingPathComponent(["A", "B", "C"][i])
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let source = Source(frame: NSRect(x: 15, y: 453 - i * 49, width: 375, height: 42))
  for j in 0..<4 {
    let n = i * 4 + j + 1
    let name = n == 12 ? "12.pdf" : String(format: "%02d.png", n)
    let url = folder.appendingPathComponent(name)
    let bytes: Data
    if n == 12 {
      let canvas = NSTextField(labelWithString: "Local transfer 12")
      canvas.frame = NSRect(x: 0, y: 0, width: 180, height: 44)
      bytes = canvas.dataWithPDF(inside: canvas.bounds)
    } else {
      let bmp = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
      )!
      for y in 0..<64 {
        for x in 0..<64 {
          let idx = y * bmp.bytesPerRow + x * 4
          let pixels = bmp.bitmapData!
          pixels[idx] = UInt8(20 + (n * 29) % 230)
          pixels[idx + 1] = UInt8(35 + x * 3)
          pixels[idx + 2] = UInt8(50 + y * 3)
          pixels[idx + 3] = 255
        }
      }
      bytes = bmp.representation(using: .png, properties: [:])!
    }
    original[name] = testDigest(bytes)
    try bytes.write(to: url)
    source.files.append(url)
  }
  view.addSubview(source)
}
final class Probe: NSObject, WKScriptMessageHandler {
  @objc func dialog(_ sender: NSButton) {
    let p: NSSavePanel = sender.tag == 0 ? NSOpenPanel() : NSSavePanel()
    p.nameFieldStringValue = "测试 文档 17.txt"
    p.directoryURL = home
    p.beginSheetModal(for: window) { response in
      window.title = "取消：" + String(response == .cancel) + " · " + p.nameFieldStringValue
    }
  }
  func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let files = message.body as? [[String: String]], files.count <= 12 else { return }
    var matches = Set<String>()
    for f in files {
      if let name = f["name"], let b = f["data"], b.count < 250000,
        let data = Data(base64Encoded: b), let expected = original[name],
        testDigest(data) == expected
      {
        matches.insert(name)
      }
    }
    let missing = Set(original.keys).subtracting(matches).sorted().joined(separator: " ")
    window.title = "收到 \(files.count) 件 · 哈希通过 \(matches.count) · 未收 \(missing)"
  }
}
let handler = Probe()
for i in 0...1 {
  let button = NSButton(
    title: i == 0 ? "原生打开" : "原生另存", target: handler, action: #selector(Probe.dialog(_:)))
  button.tag = i
  button.frame = NSRect(x: 14 + i * 190, y: 306, width: 184, height: 34)
  view.addSubview(button)
}
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
config.userContentController.add(handler, name: "receipt")
let web = WKWebView(frame: NSRect(x: 15, y: 15, width: 375, height: 278), configuration: config)
web.loadHTMLString(
  """
  <meta charset=utf-8><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; form-action 'none'">
  <style>body{font:17px system-ui;background:#f3f4fa;padding:18px;border:dashed 2px #7c8294;text-align:center;min-height:208px;color:#25304a}p{font-size:14px}</style>
  <h3>本地接收区</h3><input type=file multiple><p>只核验这 12 个测试文件，不发送</p>
  <script>
  async function receive(fs){
   let files=[...fs]; if(files.length>12||files.some(f=>!/^([0-9]{2}\\.png|12\\.pdf)$/.test(f.name)||f.size>150000))return;
   const rows=await Promise.all(files.map(async f=>{let data=new Uint8Array(await f.arrayBuffer());return {name:f.name,data:btoa(Array.from(data,b=>String.fromCharCode(b)).join(''))}}))
   webkit.messageHandlers.receipt.postMessage(rows);document.querySelector('p').textContent=rows.map(x=>x.name).join(' ')}
  document.ondragover=e=>{e.preventDefault();e.dataTransfer.dropEffect='copy'}
  document.ondrop=e=>{e.preventDefault();receive(e.dataTransfer.files)}
  document.querySelector('input').onchange=e=>receive(e.target.files)
  </script>
  """, baseURL: nil)
view.addSubview(web)
let closeObserver = NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:window,queue:.main){_ in DispatchQueue.main.async {NSApp.terminate(nil)}}
window.orderFrontRegardless()
app.run()
