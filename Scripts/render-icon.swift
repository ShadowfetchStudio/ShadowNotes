#!/usr/bin/env swift
// Renders the ShadowNotes "Classic Notebook" app icon, menu bar symbol and preview montage.
// Usage (from the repository root):  swift Scripts/render-icon.swift
// Geometry mirrors Design/icon-classic-notebook.svg (100 × 100 design units).
import AppKit
import CoreGraphics
import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let catalog = root.appendingPathComponent("App/Assets.xcassets")
let iconset = catalog.appendingPathComponent("AppIcon.appiconset")
let menuset = catalog.appendingPathComponent("MenuBarIcon.imageset")
let accentset = catalog.appendingPathComponent("AccentColor.colorset")
let design = root.appendingPathComponent("Design")
for dir in [iconset, menuset, accentset, design] { try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func makeContext(_ px: Int) -> CGContext {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    return ctx
}

func writePNG(_ image: CGImage, to url: URL) {
    let rep = NSBitmapImageRep(cgImage: image)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

// MARK: - App icon

/// Draws the icon into a `px` × `px` context. Body: 824/1024 of the canvas, centred, transparent outside.
/// 16 px rendition, drawn on the pixel grid: 14 px body, 1 px strokes on pixel centres.
func drawTinyIcon(_ ctx: CGContext) {
    ctx.saveGState()
    ctx.translateBy(x: 0, y: 16); ctx.scaleBy(x: 1, y: -1)
    let gold = rgb(0xE5BD76)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 1, y: 1, width: 14, height: 14), cornerWidth: 3.3, cornerHeight: 3.3, transform: nil))
    ctx.setFillColor(rgb(0x1E2026)); ctx.fillPath()
    ctx.setStrokeColor(gold); ctx.setLineWidth(1); ctx.setLineJoin(.round); ctx.setLineCap(.butt)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 5.5, y: 2.5, width: 6, height: 10), cornerWidth: 1, cornerHeight: 1, transform: nil)); ctx.strokePath()
    for y in [4.5, 7.5, 10.5] as [CGFloat] { ctx.move(to: CGPoint(x: 3, y: y)); ctx.addLine(to: CGPoint(x: 5.5, y: y)) }
    ctx.move(to: CGPoint(x: 7, y: 5.5)); ctx.addLine(to: CGPoint(x: 10, y: 5.5))
    ctx.strokePath()
    ctx.setLineCap(.round)
    ctx.setStrokeColor(rgb(0x1E2026)); ctx.setLineWidth(3.6)
    ctx.move(to: CGPoint(x: 9.3, y: 11.7)); ctx.addLine(to: CGPoint(x: 12.4, y: 8.6)); ctx.strokePath()
    ctx.setStrokeColor(rgb(0xF0CC88)); ctx.setLineWidth(1.9)
    ctx.move(to: CGPoint(x: 9.2, y: 11.8)); ctx.addLine(to: CGPoint(x: 12.4, y: 8.6)); ctx.strokePath()
    ctx.restoreGState()
}

func drawIcon(_ ctx: CGContext, px: Int) {
    if px <= 16 { drawTinyIcon(ctx); return }
    let p = CGFloat(px)
    // Design space: y down, body occupies x,y 5…95.
    ctx.saveGState()
    ctx.translateBy(x: 0, y: p)
    ctx.scaleBy(x: 1, y: -1)
    let scale = p * 824 / 1024 / 90
    ctx.translateBy(x: p * 100 / 1024, y: p * 100 / 1024)
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -5, y: -5)

    let tiny = px <= 16, small = px <= 32
    let gold = rgb(0xE5BD76), border = rgb(0x605136)

    // Body
    let bodyRect = CGRect(x: 5, y: 5, width: 90, height: 90)
    let radius: CGFloat = 20.2
    let body = CGPath(roundedRect: bodyRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(body); ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [rgb(0x24272E), rgb(0x1E2026), rgb(0x181A1F)] as CFArray, locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 50, y: 5), end: CGPoint(x: 50, y: 95), options: [])
    if !small {
        // Restrained top sheen.
        let sheen = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.05), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(sheen, start: CGPoint(x: 50, y: 5), end: CGPoint(x: 50, y: 40), options: [])
    }
    ctx.restoreGState()
    // Inner border (kept inside the body so the silhouette edge stays crisp).
    let bw: CGFloat = tiny ? 0 : (small ? 1.6 : 1)
    if bw > 0 {
        let inset = bodyRect.insetBy(dx: bw / 2, dy: bw / 2)
        ctx.addPath(CGPath(roundedRect: inset, cornerWidth: radius - bw / 2, cornerHeight: radius - bw / 2, transform: nil))
        ctx.setStrokeColor(border); ctx.setLineWidth(bw); ctx.strokePath()
    }

    ctx.setStrokeColor(gold); ctx.setFillColor(gold)
    ctx.setLineCap(.round); ctx.setLineJoin(.round)

    func line(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ w: CGFloat, _ color: CGColor? = nil) {
        ctx.setStrokeColor(color ?? gold); ctx.setLineWidth(w)
        ctx.move(to: CGPoint(x: x1, y: y1)); ctx.addLine(to: CGPoint(x: x2, y: y2)); ctx.strokePath()
    }

    if tiny {
        // handled by drawTinyIcon
    } else {
        let w: CGFloat = small ? 5.2 : 3
        // Notebook
        ctx.setLineWidth(w)
        ctx.addPath(CGPath(roundedRect: CGRect(x: 30, y: 22, width: 46, height: 56), cornerWidth: 6, cornerHeight: 6, transform: nil)); ctx.strokePath()
        // Bindings
        for y in [36, 50, 64] as [CGFloat] { line(small ? 22 : 24, y, small ? 33 : 35, y, w) }
        // Handwritten marks
        if small {
            line(43, 39, 64, 39, w); line(43, 52, 57, 52, w)
        } else {
            line(41, 38, 65, 38, w); line(41, 50, 58, 50, w); line(41, 62, 55, 62, w)
        }
        // Pencil: graphite knock-out, then gold body with a lighter wood tip and dark lead.
        let tip = CGPoint(x: 60.5, y: 75.5), end = CGPoint(x: 81, y: 55)
        let bodyW: CGFloat = small ? 9 : 7
        func along(_ t: CGFloat) -> CGPoint { CGPoint(x: tip.x + (end.x - tip.x) * t, y: tip.y + (end.y - tip.y) * t) }
        let n = CGPoint(x: 0.7071, y: 0.7071)   // unit normal to the pencil axis
        let shoulder = along(small ? 0.36 : 0.32)
        let h0 = bodyW / 2
        // knock-out: a graphite halo that follows the pencil silhouette
        ctx.setStrokeColor(rgb(0x1E2026)); ctx.setLineWidth(small ? 5 : 3.6)
        let endIn = along(1 - h0 / 29)
        ctx.move(to: tip)
        ctx.addLine(to: CGPoint(x: shoulder.x + n.x * h0, y: shoulder.y + n.y * h0))
        ctx.addLine(to: CGPoint(x: endIn.x + n.x * h0, y: endIn.y + n.y * h0))
        ctx.addArc(center: endIn, radius: h0, startAngle: .pi / 4, endAngle: -.pi * 3 / 4, clockwise: true)
        ctx.addLine(to: CGPoint(x: shoulder.x - n.x * h0, y: shoulder.y - n.y * h0))
        ctx.closePath(); ctx.strokePath()
        // body
        line(shoulder.x, shoulder.y, end.x, end.y, bodyW)
        // tip (wood)
        let h = bodyW / 2
        ctx.setFillColor(small ? gold : rgb(0xF3DDB0))
        ctx.move(to: tip)
        ctx.addLine(to: CGPoint(x: shoulder.x + n.x * h, y: shoulder.y + n.y * h))
        ctx.addLine(to: CGPoint(x: shoulder.x - n.x * h, y: shoulder.y - n.y * h))
        ctx.closePath(); ctx.fillPath()
        if !small {
            // cover the round cap bulge at the shoulder with a butt-ended body segment over the wood
            ctx.setLineCap(.butt)
            let s2 = along(0.36)
            line(shoulder.x, shoulder.y, s2.x, s2.y, bodyW)
            // lead point
            let lead = along(0.11)
            ctx.setFillColor(rgb(0x8A6A34))
            ctx.move(to: tip)
            ctx.addLine(to: CGPoint(x: lead.x + n.x * h * 0.36, y: lead.y + n.y * h * 0.36))
            ctx.addLine(to: CGPoint(x: lead.x - n.x * h * 0.36, y: lead.y - n.y * h * 0.36))
            ctx.closePath(); ctx.fillPath()
            // ferrule
            let f1 = along(0.80), f2 = along(0.85)
            line(f1.x, f1.y, f2.x, f2.y, bodyW, rgb(0xB8914F))
            ctx.setLineCap(.round)
        }
    }
    ctx.restoreGState()
}

func renderIcon(_ px: Int) -> CGImage {
    let ctx = makeContext(px)
    drawIcon(ctx, px: px)
    return ctx.makeImage()!
}

let iconFiles: [(size: Int, scale: Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
var iconImages: [Int: CGImage] = [:]
var entries: [String] = []
for (size, scale) in iconFiles {
    let px = size * scale
    if iconImages[px] == nil { iconImages[px] = renderIcon(px) }
    let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
    writePNG(iconImages[px]!, to: iconset.appendingPathComponent(name))
    entries.append("    { \"filename\" : \"\(name)\", \"idiom\" : \"mac\", \"scale\" : \"\(scale)x\", \"size\" : \"\(size)x\(size)\" }")
}
try! ("{\n  \"images\" : [\n" + entries.joined(separator: ",\n") + "\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n")
    .write(to: iconset.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
writePNG(iconImages[1024]!, to: design.appendingPathComponent("icon-master-1024.png"))

// MARK: - Menu bar template symbol (18 pt)

func renderMenuBar(scale: Int) -> CGImage {
    let px = 18 * scale
    let ctx = makeContext(px)
    ctx.translateBy(x: 0, y: CGFloat(px)); ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 1)); ctx.setLineCap(.round); ctx.setLineJoin(.round); ctx.setLineWidth(1.3)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 5.15, y: 2.65, width: 10.2, height: 12.7), cornerWidth: 1.9, cornerHeight: 1.9, transform: nil)); ctx.strokePath()
    for y in [5.9, 9.0, 12.1] as [CGFloat] { ctx.move(to: CGPoint(x: 3.0, y: y)); ctx.addLine(to: CGPoint(x: 5.6, y: y)) }
    ctx.move(to: CGPoint(x: 8.3, y: 6.6)); ctx.addLine(to: CGPoint(x: 12.6, y: 6.6))
    ctx.move(to: CGPoint(x: 8.3, y: 9.6)); ctx.addLine(to: CGPoint(x: 11.2, y: 9.6))
    ctx.strokePath()
    return ctx.makeImage()!
}
var menuImages: [Int: CGImage] = [:]
for scale in 1...3 {
    menuImages[scale] = renderMenuBar(scale: scale)
    writePNG(menuImages[scale]!, to: menuset.appendingPathComponent("menubar\(scale == 1 ? "" : "@\(scale)x").png"))
}
try! """
{
  "images" : [
    { "filename" : "menubar.png", "idiom" : "universal", "scale" : "1x" },
    { "filename" : "menubar@2x.png", "idiom" : "universal", "scale" : "2x" },
    { "filename" : "menubar@3x.png", "idiom" : "universal", "scale" : "3x" }
  ],
  "info" : { "author" : "xcode", "version" : 1 },
  "properties" : { "template-rendering-intent" : "template" }
}

""".write(to: menuset.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

// MARK: - Accent colour and catalog root

func luminance(_ hex: UInt32) -> Double {
    func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    return 0.2126 * lin(Double((hex >> 16) & 0xFF) / 255) + 0.7152 * lin(Double((hex >> 8) & 0xFF) / 255) + 0.0722 * lin(Double(hex & 0xFF) / 255)
}
func contrast(_ a: UInt32, _ b: UInt32) -> Double {
    let la = luminance(a), lb = luminance(b)
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}
let lightAccent: UInt32 = 0x8A6420, darkAccent: UInt32 = 0xE5BD76, highContrastLight: UInt32 = 0x6B4C12
func components(_ hex: UInt32) -> String {
    String(format: "\"red\" : \"0x%02X\", \"green\" : \"0x%02X\", \"blue\" : \"0x%02X\", \"alpha\" : \"1.000\"", (hex >> 16) & 0xFF, (hex >> 8) & 0xFF, hex & 0xFF)
}
func colorEntry(_ hex: UInt32, appearances: [(String, String)]) -> String {
    let app = appearances.isEmpty ? "" : "\"appearances\" : [" + appearances.map { "{ \"appearance\" : \"\($0.0)\", \"value\" : \"\($0.1)\" }" }.joined(separator: ", ") + "], "
    return "    { \(app)\"color\" : { \"color-space\" : \"srgb\", \"components\" : { \(components(hex)) } }, \"idiom\" : \"universal\" }"
}
try! ("{\n  \"colors\" : [\n" + [
    colorEntry(lightAccent, appearances: []),
    colorEntry(darkAccent, appearances: [("luminosity", "dark")]),
    colorEntry(highContrastLight, appearances: [("contrast", "high")]),
    colorEntry(0xF2CF8E, appearances: [("luminosity", "dark"), ("contrast", "high")]),
].joined(separator: ",\n") + "\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n")
    .write(to: accentset.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
try! "{\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n".write(to: catalog.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

// MARK: - Preview montage (light and dark backgrounds)

do {
    let W = 1500, H = 1180
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let half = H / 2
    for (row, bg) in [(1, rgb(0xFBF8F1)), (0, rgb(0x101115))] {
        let y0 = row * half
        ctx.setFillColor(bg); ctx.fill(CGRect(x: 0, y: y0, width: W, height: half))
        var x = 30
        ctx.interpolationQuality = .none
        for px in [512, 256, 128, 64, 32, 16] {
            ctx.draw(iconImages[px]!, in: CGRect(x: x, y: y0 + 40, width: px, height: px))   // actual pixels
            x += px + 24
        }
        // Magnified tiny sizes (nearest neighbour) for inspection.
        ctx.draw(iconImages[32]!, in: CGRect(x: 1130, y: y0 + 300, width: 256, height: 256))
        ctx.draw(iconImages[16]!, in: CGRect(x: 1130, y: y0 + 40, width: 256, height: 256))
        // Menu bar symbol, tinted as the system would (black on light, white on dark), at 1x/2x/3x and magnified.
        let tint = row == 1 ? CGColor(gray: 0, alpha: 0.85) : CGColor(gray: 1, alpha: 0.9)
        var mx = 600
        for (scale, w) in [(1, 18), (2, 36), (3, 54), (3, 216)] {
            let r = CGRect(x: mx, y: y0 + 320, width: w, height: w)
            ctx.saveGState(); ctx.clip(to: r, mask: menuImages[scale]!); ctx.setFillColor(tint); ctx.fill(r); ctx.restoreGState()
            mx += w + 20
        }
    }
    writePNG(ctx.makeImage()!, to: design.appendingPathComponent("icon-preview.png"))
}

// MARK: - Self-checks

func alpha(_ image: CGImage, _ x: Int, _ y: Int) -> UInt8 {
    let ctx = makeContext(image.width)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
    return data[(y * ctx.bytesPerRow) + x * 4 + 3]
}
var ok = true
for (px, image) in iconImages.sorted(by: { $0.key < $1.key }) {
    let corners = [(0, 0), (px - 1, 0), (0, px - 1), (px - 1, px - 1)].map { alpha(image, $0.0, $0.1) }
    let centre = alpha(image, px / 2, px / 2)
    let good = corners.allSatisfy { $0 == 0 } && centre == 255
    ok = ok && good
    print("icon \(px)px: corner alpha \(corners), centre alpha \(centre) \(good ? "OK" : "FAIL")")
}
print(String(format: "accent light #%06X on ivory #FBF8F1: %.2f:1", lightAccent, contrast(lightAccent, 0xFBF8F1)))
print(String(format: "accent light (high contrast) #%06X on ivory: %.2f:1", highContrastLight, contrast(highContrastLight, 0xFBF8F1)))
print(String(format: "accent dark #%06X on background #101115: %.2f:1", darkAccent, contrast(darkAccent, 0x101115)))
print(String(format: "brand gold #E5BD76 on ivory (NOT for text): %.2f:1", contrast(0xE5BD76, 0xFBF8F1)))
exit(ok ? 0 : 1)
