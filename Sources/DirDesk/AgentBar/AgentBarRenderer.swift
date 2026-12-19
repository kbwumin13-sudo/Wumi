// AgentBar IconRenderer.swift (MIT, Michal Strnadel). Selected drawing primitives.
import AppKit
enum AgentBarRenderer {
    static func decode(_ base64: String) -> NSImage? {
        guard let data = Data(base64Encoded: base64), let img = NSImage(data: data) else { return nil }
        return img
    }

    /// Crop transparent margins so differently-padded source canvases all behave the same.
    static func trim(_ src: NSImage) -> NSImage {
        guard let bmp = bitmap(src) else { return src }
        let pw = bmp.pixelsWide, ph = bmp.pixelsHigh
        var minX = pw, minY = ph, maxX = -1, maxY = -1
        for y in 0..<ph {
            for x in 0..<pw where (bmp.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return src }
        let rect = NSRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        guard let cg = bmp.cgImage?.cropping(to: rect) else { return src }
        return NSImage(cgImage: cg, size: NSSize(width: rect.width / 2, height: rect.height / 2))
    }
    /// Scale to a menu-bar-friendly point height, preserving aspect.
    static func fit(_ src: NSImage, height: CGFloat) -> NSImage {
        guard src.size.height > 0 else { return src }
        let scale = height / src.size.height
        let size = NSSize(width: (src.size.width * scale).rounded(), height: height)
        let out = NSImage(size: size)
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        src.draw(in: NSRect(origin: .zero, size: size))
        out.unlockFocus()
        return out
    }

    /// Recolor every opaque pixel with one color (for monochrome brand marks).
    static func tint(_ src: NSImage, with color: NSColor) -> NSImage {
        let out = NSImage(size: src.size)
        out.lockFocus()
        src.draw(in: NSRect(origin: .zero, size: src.size))
        color.set()
        NSRect(origin: .zero, size: src.size).fill(using: .sourceAtop)
        out.unlockFocus()
        return out
    }

    /// A plain template: alpha kept, ink black, drawn by macOS in the bar's color.
    static func solidTemplate(_ src: NSImage) -> NSImage {
        let out = tint(src, with: .black)
        out.isTemplate = true
        return out
    }
    /// Amber badge for "awaiting permission", composited onto any frame.
    static let amberDot = NSColor(srgbRed: 0.95, green: 0.73, blue: 0.18, alpha: 1)
    static let questionDot = NSColor(srgbRed: 0.30, green: 0.56, blue: 0.95, alpha: 1)

    static func withPermissionDot(_ src: NSImage, color: NSColor = AgentBarRenderer.amberDot) -> NSImage {
        let dot: CGFloat = 7
        let size = NSSize(width: src.size.width + dot / 2, height: max(src.size.height, 18))
        let wasTemplate = src.isTemplate
        // Drawing handler runs at render time, so labelColor resolves against the
        // menu bar's current appearance — a plain rasterized template would bake in
        // black and stay black on dark bars.
        let out = NSImage(size: size, flipped: false) { _ in
            let imgRect = NSRect(x: 0, y: (size.height - src.size.height) / 2,
                                 width: src.size.width, height: src.size.height)
            src.draw(in: imgRect)
            if wasTemplate {
                NSColor.labelColor.setFill()
                imgRect.fill(using: .sourceAtop) // tint glyph pixels only
            }
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: size.width - dot, y: size.height - dot,
                                        width: dot, height: dot)).fill()
            return true
        }
        out.isTemplate = false // the dot must keep its color even in System mode
        return out
    }
    static func compose(_ parts: [NSImage], gap: CGFloat = 7) -> NSImage {
        guard !parts.isEmpty else { return NSImage() }
        let h = parts.map(\.size.height).max() ?? 18
        let w = parts.reduce(0) { $0 + $1.size.width } + gap * CGFloat(parts.count - 1)
        let templates = parts.map(\.isTemplate)
        let out = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
            var x: CGFloat = 0
            for (i, p) in parts.enumerated() {
                let r = NSRect(x: x, y: (h - p.size.height) / 2,
                               width: p.size.width, height: p.size.height)
                p.draw(in: r)
                if templates[i] {
                    NSColor.labelColor.setFill()
                    r.fill(using: .sourceAtop) // tints only this part's pixels
                }
                x += p.size.width + gap
            }
            return true
        }
        out.isTemplate = false
        return out
    }

    private static func bitmap(_ src: NSImage) -> NSBitmapImageRep? {
        guard let tiff = src.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)
    }
}
