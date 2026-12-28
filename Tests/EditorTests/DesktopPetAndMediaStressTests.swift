import XCTest
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesMedia
@testable import ShadowNotesUI

final class DesktopPetAndMediaStressTests: XCTestCase {
    @MainActor
    func testReducedMotionIsStationaryAndKeepsTheTargetUnderThePointer() {
        let controller = DesktopPetController(config: .init(enabled: false))
        let screen = CGRect(x: -1920, y: 30, width: 1920, height: 1050)
        controller.stepMovement(dt: 1.0 / 30, bounds: screen, reduceMotion: true)
        let anchor = controller.xPosition, frame = controller.frameIndex
        for _ in 0..<65 {
            controller.stepMovement(dt: 1.0 / 30, bounds: screen, reduceMotion: true)
            XCTAssertEqual(controller.frameIndex, frame)
        }
        XCTAssertEqual(controller.xPosition, anchor)
        XCTAssertEqual(controller.frameIndex, frame)
        controller.stepMovement(dt: 1.0 / 30, bounds: CGRect(x: 0, y: 20, width: 1280, height: 700), reduceMotion: true)
        XCTAssertGreaterThanOrEqual(controller.xPosition, 0)
        XCTAssertEqual(controller.yPosition, 22)
        controller.setHovered(true)
        let hoverX = controller.xPosition
        for _ in 0..<180 { controller.stepMovement(dt: 1.0 / 30, bounds: CGRect(x: 0, y: 20, width: 1280, height: 700), reduceMotion: false) }
        XCTAssertEqual(controller.xPosition, hoverX)
    }

    // MARK: - Broad Picture Format Sniffing

    func testBroadPictureFormatSniffing() {
        let cases: [(String, [UInt8])] = [
            ("photo.png", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            ("photo.jpg", [0xFF, 0xD8, 0xFF, 0xE0]),
            ("anim.gif", Array("GIF89a".utf8)),
            ("bitmap.bmp", Array("BM\u{00}\u{00}".utf8)),
            ("scan.tiff", [0x49, 0x49, 0x2A, 0x00]),
            ("raw.dng", [0x49, 0x49, 0x2A, 0x00]),
            ("raw.cr2", [0x49, 0x49, 0x2A, 0x00]),
            ("raw.nef", [0x4D, 0x4D, 0x00, 0x2A]),
            ("raw.arw", [0x49, 0x49, 0x2A, 0x00]),
            ("raw.cr3", [0x00, 0x00, 0x00, 0x18] + Array("ftypcrx ".utf8)),
            ("raw.raf", Array("FUJIFILMCCD-RAW ".utf8)),
            ("raw.orf", Array("IIRO\u{08}\u{00}".utf8)),
            ("raw.rw2", [0x49, 0x49, 0x55, 0x00]),
            ("design.psd", Array("8BPS\u{00}\u{01}".utf8)),
            ("nextgen.jxl", [0xFF, 0x0A, 0x00, 0x00]),
            ("archive.jp2", [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20]),
            ("stream.j2k", [0xFF, 0x4F, 0xFF, 0x51]),
            ("render.exr", [0x76, 0x2F, 0x31, 0x01]),
            ("icon.icns", Array("icns\u{00}\u{00}".utf8)),
            ("lighting.hdr", Array("#?RADIANCE\n".utf8)),
            ("favicon.ico", [0x00, 0x00, 0x01, 0x00]),
            ("web.webp", Array("RIFF\u{00}\u{00}\u{00}\u{00}WEBP".utf8)),
            ("iphone.heic", [0x00, 0x00, 0x00, 0x18] + Array("ftypheic".utf8)),
            ("modern.avif", [0x00, 0x00, 0x00, 0x18] + Array("ftypavif".utf8)),
            ("netpbm.ppm", Array("P6\n2 2\n255\n".utf8)),
            ("netpbm.pgm", Array("P5 2 2 255\n".utf8)),
            ("texture.tga", [0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 4, 0, 24, 0]),
            ("vector.svg", Array("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\"></svg>".utf8)),
            ("print.eps", Array("%!PS-Adobe-3.0 EPSF-3.0\n".utf8))
        ]

        for (filename, bytes) in cases {
            let result = ContentSniffer.sniff(header: Data(bytes), filename: filename)
            XCTAssertEqual(result.category, .image, "Expected .image for \(filename), got \(result.category)")
        }

        // Security invariant: Mach-O binary renamed to .png or .cr3 must NEVER be classified as .image.
        let macho = Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01])
        XCTAssertEqual(ContentSniffer.sniff(header: macho, filename: "evil.png").category, .other)
        XCTAssertEqual(ContentSniffer.sniff(header: macho, filename: "evil.cr3").category, .other)
    }

    // MARK: - Multi-Format Picture Import & Thumbnail Storm

    private func makeEncodedImage(utType: UTType, width: Int = 32, height: Int = 32) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cg = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, utType.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    func testMultiFormatPictureImportAndThumbnailStress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sn-media-stress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try Store(paths: WorkspacePaths(root: dir))
        defer { store.close() }
        let thumbs = ThumbnailService(store: store)

        let formats: [(String, UTType)] = [
            ("png", .png), ("jpg", .jpeg), ("gif", .gif), ("tiff", .tiff), ("bmp", .bmp)
        ]

        var validAttachments: [Attachment] = []
        for i in 0..<20 {
            for (ext, ut) in formats {
                guard let data = makeEncodedImage(utType: ut, width: 24 + (i % 8), height: 24 + (i % 8)) else {
                    XCTFail("Failed to synthesize \(ext)")
                    continue
                }
                let a = try store.importData(data, filename: "img-\(i).\(ext)")
                XCTAssertEqual(a.category, .image)
                validAttachments.append(a)
            }
        }

        // Also import 20 malformed / truncated image files to ensure zero crashes.
        var corruptAttachments: [Attachment] = []
        for i in 0..<20 {
            let badPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, UInt8(i), 0xFF, 0x00])
            let a = try store.importData(badPNG, filename: "corrupt-\(i).png")
            corruptAttachments.append(a)
        }

        // Concurrent inspection + thumbnail generation storm (120 attachments simultaneously).
        let validCopy = validAttachments
        let corruptCopy = corruptAttachments
        await withTaskGroup(of: Bool.self) { group in
            for a in validCopy {
                group.addTask {
                    let img = await thumbs.thumbnail(for: a, maxPixel: 128)
                    return img != nil
                }
            }
            var rendered = 0
            for await ok in group {
                if ok { rendered += 1 }
            }
            XCTAssertEqual(rendered, validCopy.count, "All valid multi-format images should render thumbnails")
        }

        await withTaskGroup(of: Void.self) { group in
            for a in corruptCopy {
                group.addTask {
                    _ = await thumbs.thumbnail(for: a, maxPixel: 128)
                }
            }
        }
    }

    // MARK: - Desktop Sprite Pet Rendering & Stress

    func testSpriteRendererAllSpeciesPalettesStates() {
        var renderedCount = 0
        for species in PetSpecies.allCases {
            for palette in PetPalette.allCases {
                for state in PetState.allCases {
                    for frame in 0..<4 {
                        for facingRight in [true, false] {
                            let cg = PetSpriteRenderer.renderCGImage(
                                species: species,
                                palette: palette,
                                state: state,
                                frame: frame,
                                facingRight: facingRight
                            )
                            XCTAssertNotNil(cg, "Sprite failed for \(species) \(palette) \(state) f\(frame)")
                            XCTAssertEqual(cg?.width, PetSpriteRenderer.gridSize)
                            XCTAssertEqual(cg?.height, PetSpriteRenderer.gridSize)
                            renderedCount += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(renderedCount, 5 * 6 * 4 * 4 * 2)
    }

    @MainActor
    func testDesktopPetMovementAndScreenBoundsStress() {
        let controller = DesktopPetController(config: PetConfig(enabled: false, species: .dragon, palette: .ember, size: .large, speed: .playful, name: "Spark"))
        let screens: [CGRect] = [
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            CGRect(x: 0, y: 25, width: 320, height: 600)
        ]

        for bounds in screens {
            for _ in 0..<700 {
                controller.stepMovement(dt: 1.0 / 30.0, bounds: bounds, reduceMotion: false)
                XCTAssertGreaterThanOrEqual(controller.xPosition, bounds.minX)
                XCTAssertLessThanOrEqual(controller.xPosition, bounds.maxX)
                XCTAssertEqual(controller.yPosition, bounds.minY + 2)
            }
        }

        // Reduce Motion mode must not walk continuously.
        let beforeX = controller.xPosition
        for _ in 0..<100 {
            controller.stepMovement(dt: 1.0 / 30.0, bounds: screens[0], reduceMotion: true)
        }
        XCTAssertEqual(controller.xPosition, beforeX)
        XCTAssertNotEqual(controller.state, .walk)
    }

    @MainActor
    func testDesktopPetRapidClickAndConfigStress() {
        let controller = DesktopPetController(config: PetConfig(enabled: false))
        var activations = 0
        controller.onActivateApp = { activations += 1 }

        for i in 0..<100 {
            controller.handleClick()
            XCTAssertEqual(controller.state, .hop)
            if i % 2 == 0 {
                let species = PetSpecies.allCases[i % PetSpecies.allCases.count]
                let palette = PetPalette.allCases[i % PetPalette.allCases.count]
                let size = PetSize.allCases[i % PetSize.allCases.count]
                let speed = PetSpeed.allCases[i % PetSpeed.allCases.count]
                controller.apply(config: PetConfig(enabled: false, species: species, palette: palette, size: size, speed: speed, name: "Pet-\(i)"))
                XCTAssertEqual(controller.config.species, species)
                XCTAssertEqual(controller.config.palette, palette)
            }
        }
        XCTAssertEqual(activations, 100)
        controller.stop()
        XCTAssertFalse(controller.isRunning)
    }
}
