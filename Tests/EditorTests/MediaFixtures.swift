import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// No camera, microphone, Photos library or network input. These are also
/// compiled into the UI test runner so the open panel sees real local files.
enum MediaFixtures {
    enum Failure: Error { case image, writer, stalled, pixelBuffer, frame, finalization }

    /// An uncompressed 12-bit RGGB sensor gradient in a little-endian DNG.
    /// The IFD, mosaic and calibration matrix do not depend on app code.
    static func raw(in directory: URL) throws -> URL {
        let width = 640, height = 480
        func short(_ n: Int) -> [UInt8] {
            [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8)]
        }
        func long(_ n: Int) -> [UInt8] { short(n) + short(n >> 16) }
        var entries: [(tag: Int, type: Int, count: Int, bytes: [UInt8])] = []
        func tag(_ key: Int, _ format: Int, _ count: Int, _ bytes: [UInt8]) { entries.append((key, format, count, bytes)) }
        func ascii(_ key: Int, _ value: String) { tag(key, 2, value.utf8.count + 1, Array(value.utf8) + [0]) }
        tag(254, 4, 1, long(0))
        tag(256, 4, 1, long(width))
        tag(257, 4, 1, long(height))
        tag(258, 3, 1, short(16))
        tag(259, 3, 1, short(1))
        tag(262, 3, 1, short(32803))
        ascii(271, "Synthetic")
        ascii(272, "Sensor")
        tag(273, 4, 1, long(0))
        tag(274, 3, 1, short(1))
        tag(277, 3, 1, short(1))
        tag(278, 4, 1, long(height))
        tag(279, 4, 1, long(width * height * 2))
        tag(284, 3, 1, short(1))
        tag(33421, 3, 2, short(2) + short(2))
        tag(33422, 1, 4, [0, 1, 1, 2])
        tag(50706, 1, 4, [1, 4, 0, 0])
        tag(50707, 1, 4, [1, 1, 0, 0])
        ascii(50708, "Synthetic Sensor")
        tag(50710, 1, 3, [0, 1, 2])
        tag(50711, 3, 1, short(1))
        tag(50714, 3, 1, short(0))
        tag(50717, 4, 1, long(4095))
        let matrix = [32405, -15371, -4985, -9693, 18760, 415, 556, -2040, 10572]
        tag(50721, 10, 9, matrix.flatMap { long($0) + long(10_000) })
        tag(50728, 5, 3, [1, 1, 1].flatMap { long($0) + long(1) })
        tag(50778, 3, 1, short(21))
        let ifdEnd = 8 + 2 + entries.count * 12 + 4
        let extra = entries.filter { $0.bytes.count > 4 }.reduce(0) { $0 + $1.bytes.count + $1.bytes.count % 2 }
        var data = Data([73, 73, 42, 0] + long(8) + short(entries.count)), trailing = Data()
        for entry in entries {
            data += short(entry.tag) + short(entry.type) + long(entry.count)
            if entry.tag == 273 { data += long(ifdEnd + extra) }
            else if entry.bytes.count <= 4 { data += entry.bytes + Array(repeating: 0, count: 4 - entry.bytes.count) }
            else {
                data += long(ifdEnd + trailing.count)
                trailing += entry.bytes
                if !trailing.count.isMultiple(of: 2) { trailing.append(0) }
            }
        }
        data += long(0)
        data += trailing
        guard data.count == ifdEnd + extra else { throw Failure.image }
        var pixels = [UInt16]()
        pixels.reserveCapacity(width * height)
        for row in 0..<height {
            for column in 0..<width {
                let level = (column + row) * 3 + 300
                pixels.append(UInt16(level).littleEndian)
            }
        }
        pixels.withUnsafeBytes { data.append(contentsOf: $0) }
        let url = directory.appendingPathComponent("Sensor.dng")
        try data.write(to: url, options: .withoutOverwriting)
        return url
    }

    static func still(in directory: URL, type: UTType = .png, name: String = "Alpine") throws -> URL {
        let file = directory.appendingPathComponent(name).appendingPathExtension(type.preferredFilenameExtension ?? "png")
        guard let context = CGContext(data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let writer = CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil) else { throw Failure.image }
        draw(context, progress: 0.25)
        guard let image = context.makeImage() else { throw Failure.image }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Failure.image }
        return file
    }

    private static func draw(_ ctx: CGContext, progress: Double) {
        let sky = CGColor(red: 0.06 + progress * 0.58, green: 0.24 + progress * 0.4, blue: 0.48, alpha: 1)
        ctx.setFillColor(sky)
        ctx.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
        ctx.setFillColor(CGColor(red: 1, green: 0.77, blue: 0.37, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 85 + progress * 648, y: 263 + 85 * sin(progress * .pi), width: 136, height: 136))
        for (index, color) in [CGColor(red: 0.18, green: 0.56, blue: 0.59, alpha: 1),
                               CGColor(red: 0.07, green: 0.29, blue: 0.34, alpha: 1),
                               CGColor(red: 0.04, green: 0.16, blue: 0.25, alpha: 1)].enumerated() {
            ctx.setFillColor(color)
            ctx.beginPath()
            ctx.move(to: .zero)
            for step in 0...12 {
                let altitude = 178 + 62 * sin(Double(step + index * 3) * 1.2) - Double(index) * 57
                ctx.addLine(to: CGPoint(x: Double(step) * 80, y: altitude))
            }
            ctx.addLine(to: CGPoint(x: 960, y: 0))
            ctx.closePath()
            ctx.fillPath()
        }
    }

    static func movie(in directory: URL, type: AVFileType, seconds: Int = 4) async throws -> URL {
        precondition((1...30).contains(seconds))
        let file = directory.appendingPathComponent(type == .mov ? "Sunrise.mov" : "Sunrise.mp4")
        let writer = try AVAssetWriter(outputURL: file, fileType: type)
        let width = 3840, height = 2160
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000, AVVideoMaxKeyFrameIntervalKey: 6]
        ])
        let output = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true, kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw Failure.writer }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.writer }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = output.pixelBufferPool else { throw Failure.pixelBuffer }
        let frameCount = 12 * seconds
        for i in 0..<frameCount {
            let limit = ContinuousClock.now + .seconds(30)
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < limit else { throw writer.error ?? Failure.stalled }
                try await Task.sleep(for: .milliseconds(5))
            }
            try autoreleasepool {
                var next: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &next) == kCVReturnSuccess, let buffer = next else { throw Failure.pixelBuffer }
                try drawFrame(buffer, progress: Double(i) / Double(frameCount - 1))
                guard output.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 12)) else { throw writer.error ?? Failure.frame }
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(seconds), timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.finalization }
        return file
    }

    private static func drawFrame(_ buffer: CVPixelBuffer, progress: Double) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure.pixelBuffer }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: 3840, height: 2160, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw Failure.frame }
        context.scaleBy(x: 4, y: 4)
        draw(context, progress: progress)
    }
}
