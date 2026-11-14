import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Tessera
@testable import TesseraCore

/// UX-18 dogfood: after a Try card renders, the live settings are exactly what they were.
@MainActor
final class TryLookRenderRestoreTests: XCTestCase {
    func testRenderLooksLeavesTheLiveSettingsAsTheyWere() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("try-restore-\(UUID().uuidString)")
        let support = root.appendingPathComponent("support")
        let folder = root.appendingPathComponent("photos")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: ShellHarness.repoRoot.appendingPathComponent("fixtures/raw/sample.dng"),
                                        to: folder.appendingPathComponent("sample.dng"))
        let library = try EngineLibrary.scan(folder: folder, appSupport: support)
        let item = try XCTUnwrap(library.items.first)
        let ref = try XCTUnwrap(item.engineImage)
        let d = try DevelopController(session: try ref.engine.openDevelopSession(imageId: ref.imageID), itemID: item.id, imageID: ref.imageID)
        addTeardownBlock { _ = await d.close() }
        let base = d.freshSettings()
        let film = try XCTUnwrap(TryLook.film.patch(over: base, group: nil))
        let bw = try XCTUnwrap(TryLook.bw.patch(over: base, group: nil))
        let images = await d.renderLooks([film], maxPixels: 306, minLevel: 5)
        XCTAssertNotNil(images.first ?? nil, "the card should get a frame")
        var after = d.freshSettings()
        XCTAssertEqual(DevelopController.encode(after["tone"] as! [String: Any]), DevelopController.encode(base["tone"] as! [String: Any]))
        XCTAssertEqual(DevelopController.encode(after["color"] as! [String: Any]), DevelopController.encode(base["color"] as! [String: Any]))
        _ = await d.renderLooks([bw], maxPixels: 160, minLevel: 5)
        after = d.freshSettings()
        XCTAssertEqual(DevelopController.encode(after["tone"] as! [String: Any]), DevelopController.encode(base["tone"] as! [String: Any]))
        XCTAssertEqual(DevelopController.encode(after["color"] as! [String: Any]), DevelopController.encode(base["color"] as! [String: Any]))
        XCTAssertEqual(DevelopController.encode(after["effects"] as! [String: Any]), DevelopController.encode(base["effects"] as! [String: Any]))

        // The card toggled on (one history step) and off again (undo): nothing left behind.
        d.apply(patch: film, interactive: false)
        XCTAssertTrue(d.commit(label: "Try · Film look"))
        XCTAssertEqual((d.freshSettings()["tone"] as? [String: Any])?["blacks"] as? Double, 25)
        XCTAssertTrue(try d.undo())
        after = d.freshSettings()
        XCTAssertEqual(DevelopController.encode(after["tone"] as! [String: Any]), DevelopController.encode(base["tone"] as! [String: Any]))
        XCTAssertEqual(DevelopController.encode(after["color"] as! [String: Any]), DevelopController.encode(base["color"] as! [String: Any]))
        XCTAssertEqual(DevelopController.encode(after["effects"] as! [String: Any]), DevelopController.encode(base["effects"] as! [String: Any]))
    }

    private static func writePhoto(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let width = 64, height = 48
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let value = UInt8(48 + ((x / 8 + y / 8) % 2) * 120)
                pixels[offset] = value; pixels[offset + 1] = value; pixels[offset + 2] = value
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            folder.appendingPathComponent("photo.jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
