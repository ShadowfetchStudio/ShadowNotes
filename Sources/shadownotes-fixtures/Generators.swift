import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import AVFoundation

/// Makes small, clearly synthetic media files for demo and benchmark workspaces. Nothing here touches the network.
enum Generate {
    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static func color(hue: CGFloat, saturation: CGFloat, brightness: CGFloat, alpha: CGFloat = 1) -> CGColor {
        let h = (hue - floor(hue)) * 6, c = brightness * saturation
        let x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)), m = brightness - c
        let rgb: (CGFloat, CGFloat, CGFloat)
        switch Int(h) {
        case 0: rgb = (c, x, 0)
        case 1: rgb = (x, c, 0)
        case 2: rgb = (0, c, x)
        case 3: rgb = (0, x, c)
        case 4: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        return CGColor(colorSpace: sRGB, components: [rgb.0 + m, rgb.1 + m, rgb.2 + m, alpha])!
    }

    private static func bitmap(width: Int, height: Int) throws -> CGContext {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure("could not create a bitmap") }
        return context
    }

    private static func write(_ context: CGContext, to url: URL) throws {
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw Failure("could not encode \(url.lastPathComponent)") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure("could not write \(url.lastPathComponent)") }
    }

    private static func draw(_ text: String, in context: CGContext, at point: CGPoint, size: CGFloat, color: CGColor, bold: Bool = false) {
        let font = CTFontCreateWithName((bold ? "HelveticaNeue-Medium" : "HelveticaNeue") as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = point
        CTLineDraw(line, context)
    }

    /// An abstract landscape: gradient sky, a sun and layered hills, with a caption that says it is an example.
    static func illustration(to url: URL, width: Int = 1600, height: Int = 1000, hue: CGFloat, label: String) throws {
        let context = try bitmap(width: width, height: height)
        let w = CGFloat(width), h = CGFloat(height)
        let sky = CGGradient(colorsSpace: sRGB, colors: [color(hue: hue, saturation: 0.35, brightness: 0.98), color(hue: hue + 0.08, saturation: 0.18, brightness: 1)] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: 0), options: [])
        context.setFillColor(color(hue: hue + 0.1, saturation: 0.28, brightness: 1))
        context.fillEllipse(in: CGRect(x: w * 0.68, y: h * 0.58, width: h * 0.24, height: h * 0.24))
        for layer in 0..<4 {
            let depth = CGFloat(layer)
            context.setFillColor(color(hue: hue + 0.5 + depth * 0.02, saturation: 0.22 + depth * 0.08, brightness: 0.78 - depth * 0.13))
            let path = CGMutablePath()
            let base = h * (0.46 - depth * 0.1)
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: 0, y: base))
            var x: CGFloat = 0
            while x <= w {
                let y = base + sin((x / w) * .pi * (2.2 + depth) + depth * 1.7) * h * 0.06 + cos((x / w) * .pi * (5 + depth * 2)) * h * 0.018
                path.addLine(to: CGPoint(x: x, y: y))
                x += 8
            }
            path.addLine(to: CGPoint(x: w, y: 0))
            path.closeSubpath()
            context.addPath(path)
            context.fillPath()
        }
        draw(label, in: context, at: CGPoint(x: w * 0.04, y: h * 0.05), size: h * 0.034, color: CGColor(colorSpace: sRGB, components: [1, 1, 1, 0.92])!, bold: true)
        try write(context, to: url)
    }

    /// A small image whose pixels depend on `seed`, so a thousand of them are a thousand different files.
    static func tile(to url: URL, seed: UInt64, side: Int = 96) throws {
        let context = try bitmap(width: side, height: side)
        var state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0xD1B5_4A32_D192_ED03
        func next() -> CGFloat {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return CGFloat(state % 10_000) / 10_000
        }
        let cells = 6, cell = CGFloat(side) / CGFloat(cells)
        let hue = next()
        for row in 0..<cells {
            for column in 0..<cells {
                context.setFillColor(color(hue: hue + next() * 0.18, saturation: 0.25 + next() * 0.4, brightness: 0.6 + next() * 0.4))
                context.fill(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
            }
        }
        draw("#\(seed)", in: context, at: CGPoint(x: 6, y: 8), size: 13, color: CGColor(colorSpace: sRGB, components: [0, 0, 0, 0.75])!, bold: true)
        try write(context, to: url)
    }

    /// A text PDF with real, selectable text on every page.
    static func pdf(to url: URL, title: String, paragraphs: [String], pages: Int) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { throw Failure("could not create \(url.lastPathComponent)") }
        let ink = CGColor(colorSpace: sRGB, components: [0.12, 0.12, 0.14, 1])!
        for page in 1...max(1, pages) {
            context.beginPDFPage(nil)
            let text = NSMutableAttributedString()
            let heading = CTFontCreateWithName("Georgia-Bold" as CFString, 22, nil), body = CTFontCreateWithName("Georgia" as CFString, 12.5, nil)
            func add(_ string: String, _ font: CTFont) {
                text.append(NSAttributedString(string: string, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink,
                ]))
            }
            add("\(title)\n", heading)
            add("Page \(page) of \(max(1, pages)) — fictional example document\n\n", body)
            for paragraph in paragraphs { add(paragraph + "\n\n", body) }
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), CFRange(location: 0, length: 0),
                                                 CGPath(rect: box.insetBy(dx: 72, dy: 72), transform: nil), nil)
            CTFrameDraw(frame, context)
            context.endPDFPage()
        }
        context.closePDF()
    }

    /// A short, quiet sine tone as 16-bit mono WAV.
    static func wav(to url: URL, seconds: Double, frequency: Double) throws {
        let rate = 22_050, count = Int(seconds * Double(rate))
        var data = Data()
        func le<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); le(UInt32(36 + count * 2)); data.append(Data("WAVEfmt ".utf8))
        le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(rate)); le(UInt32(rate * 2)); le(UInt16(2)); le(UInt16(16))
        data.append(Data("data".utf8)); le(UInt32(count * 2))
        for index in 0..<count {
            let time = Double(index) / Double(rate)
            let envelope = min(1, time * 6) * min(1, (seconds - time) * 6)
            le(Int16(sin(2 * .pi * frequency * time) * 7_000 * envelope))
        }
        try data.write(to: url)
    }

    /// A few seconds of H.264 video: a dot crossing a plain background.
    static func video(to url: URL, seconds: Double, width: Int = 640, height: Int = 360, fps: Int32 = 12) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure("the video writer would not start") }
        writer.startSession(atSourceTime: .zero)
        let frames = Int(seconds * Double(fps))
        for index in 0..<frames {
            var waited = 0
            while !input.isReadyForMoreMediaData, waited < 5_000 { usleep(2_000); waited += 2 }
            guard let pool = adaptor.pixelBufferPool else { throw Failure("no pixel buffer pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let pixels = buffer else { continue }
            CVPixelBufferLockBaseAddress(pixels, [])
            if let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                let progress = CGFloat(index) / CGFloat(max(1, frames - 1))
                context.setFillColor(CGColor(red: 0.12, green: 0.125, blue: 0.15, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(CGColor(red: 0.9, green: 0.74, blue: 0.46, alpha: 1))
                let radius: CGFloat = 26
                context.fillEllipse(in: CGRect(x: 40 + progress * CGFloat(width - 80) - radius, y: CGFloat(height) / 2 - radius + sin(progress * .pi * 4) * 60,
                                               width: radius * 2, height: radius * 2))
                draw("Example clip — synthetic", in: context, at: CGPoint(x: 24, y: 22), size: 20, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? Failure("the video could not be finished") }
    }
}
