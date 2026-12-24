import AppKit
import XCTest
import ShadowNotesMedia

final class OCRTests: XCTestCase {
    func testExtensionlessImage() throws {
        let image = NSImage(size: .init(width: 900, height: 200))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        ("ShadowNotes Orchard" as NSString).draw(at: .init(x: 40, y: 65),
            withAttributes: [.font: NSFont.systemFont(ofSize: 60), .foregroundColor: NSColor.black])
        image.unlockFocus()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = TextExtractor.extract(url: url, category: .image)
        XCTAssertEqual(result.status, .done)
        XCTAssertTrue(result.text?.localizedCaseInsensitiveContains("Orchard") == true)
    }
}
