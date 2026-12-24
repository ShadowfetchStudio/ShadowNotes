import XCTest
import AVFoundation
@testable import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesMedia

/// Files copied into the notebook are stored under their content hash, without a name or extension.
final class CopiedMediaTests: StoreTestCase {
    private func wav(seconds: Double) -> Data {
        let rate = 8_000, count = Int(seconds * Double(rate))
        var data = Data()
        func le<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); le(UInt32(36 + count * 2)); data.append(Data("WAVEfmt ".utf8))
        le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(rate)); le(UInt32(rate * 2)); le(UInt16(2)); le(UInt16(16))
        data.append(Data("data".utf8)); le(UInt32(count * 2))
        for index in 0..<count { le(Int16(sin(Double(index) * 0.3) * 4_000)) }
        return data
    }

    private func clip(at url: URL) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 96])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 96])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<12 {
            while !input.isReadyForMoreMediaData { usleep(1_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        input.markAsFinished()
        let done = expectation(description: "video written")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(writer.status, .completed)
    }

    func testCopiedAudioCanBePlayedAndHasADuration() async throws {
        let attachment = try store.importFile(at: try tempFile("memo.wav", wav(seconds: 2)))
        let url = try XCTUnwrap(store.resolve(attachment).url)
        XCTAssertTrue(url.pathExtension.isEmpty, "copied files have no extension, which is why the type has to be passed along")
        let info = await MediaInspector.inspect(attachment, at: url)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.duration ?? 0, 2, accuracy: 0.05)
    }

    func testCopiedVideoCanBePlayedAndGetsAThumbnail() async throws {
        let source = root.appendingPathComponent("clip.mov")
        try clip(at: source)
        let attachment = try store.importFile(at: source)
        let url = try XCTUnwrap(store.resolve(attachment).url)
        let info = await MediaInspector.inspect(attachment, at: url)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.pixelWidth, 128); XCTAssertEqual(info.pixelHeight, 96)
        let thumbnail = await ThumbnailService(store: store).thumbnail(for: attachment, maxPixel: 64)
        XCTAssertNotNil(thumbnail)
    }

    @MainActor
    func testCopiedVideoPlayPauseAndSeek() async throws {
        let source = root.appendingPathComponent("transport.mov")
        try clip(at: source)
        let attachment = try store.importFile(at: source)
        let url = try XCTUnwrap(store.resolve(attachment).url)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: MediaAsset.make(for: attachment, at: url)))
        player.play()
        for _ in 0..<150 {
            if player.currentTime().seconds > 0.05 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        player.pause()
        XCTAssertGreaterThan(player.currentTime().seconds, 0.05)
        XCTAssertEqual(player.rate, 0)
        let sought = await player.seek(to: CMTime(value: 4, timescale: 10), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(sought)
        XCTAssertEqual(player.currentTime().seconds, 0.4, accuracy: 0.05)
    }

    func testFileThatIsNotReallyMediaIsReportedAsUnplayable() async throws {
        let attachment = try store.importFile(at: try tempFile("broken.mov", Data("this is not a movie".utf8)))
        let url = try XCTUnwrap(store.resolve(attachment).url)
        let info = await MediaInspector.inspect(url: url, category: .video, contentType: "com.apple.quicktime-movie", filename: "broken.mov")
        XCTAssertFalse(info.isPlayable)
    }

    func testTextFilesAreReadBeforeImages() throws {
        let image = try store.importFile(at: try tempFile("first.png", StoreTestCase.pngData))
        let text = try store.importFile(at: try tempFile("second.txt", Data("tide times".utf8)))
        _ = try store.createNote(in: nil, title: "files", blocks: [ContentBlock(kind: .image, attachmentID: image.id), ContentBlock(kind: .file, attachmentID: text.id)])
        XCTAssertEqual(store.attachmentsNeedingText().map(\.id), [text.id, image.id])
    }
}
