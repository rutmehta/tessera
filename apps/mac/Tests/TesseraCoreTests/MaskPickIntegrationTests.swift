import AppKit
import XCTest
@testable import Tessera
@testable import TesseraCore

/// FOLLOWUPS 47 through the real engine: a click inside a mask's thumbnail picks that mask.
@MainActor
final class MaskPickIntegrationTests: XCTestCase {
    func testClickInsideALinearMaskPicksIt() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("mask-pick-\(UUID().uuidString)")
        let folder = scratch.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        try ShellHarness.writeJPEG(folder.appendingPathComponent("photo.jpg"), shade: 100)
        let model = AppModel()
        defer { model.closeDevelop() }
        model.install(try EngineLibrary.scan(folder: folder, appSupport: scratch.appendingPathComponent("support")))
        model.enterPhotoEdit()
        model.openDevelop(for: try XCTUnwrap(model.focusedItem))
        let deadline = Date().addingTimeInterval(30)
        while model.developStatus == .loading, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.developStatus, .ready)
        let controller = try XCTUnwrap(model.develop)
        addTeardownBlock { await controller.close() }
        let masks = MaskTools(model: model)
        model.photoInspectorTab = .masks
        XCTAssertFalse(masks.active)
        XCTAssertTrue(masks.listShowing)
        // The engine records a mask's raster when it renders: give it a surface, as the loupe does.
        _ = try controller.attachSurfaces(viewWidth: 320, viewHeight: 240)
        _ = try await nextFrame(controller, after: 0)
        // A linear mask is full behind its start and fades to nothing at its end: one over the
        // left edge, one over the right, nothing in the middle. The dial's Masks tool shows the
        // list without masking mode; the pick works there too.
        let left = try XCTUnwrap(controller.addMask(LinearGradientShape(start: (0.1, 0.5), end: (0.3, 0.5)).json))
        let right = try XCTUnwrap(controller.addMask(LinearGradientShape(start: (0.9, 0.5), end: (0.7, 0.5)).json))
        let generation = controller.lastFrame?.generation ?? 0
        masks.refresh()
        masks.select(right)
        _ = try await nextFrame(controller, after: generation)
        let t = try XCTUnwrap(controller.maskThumbnail(left, maxPixels: 160))
        let r = try XCTUnwrap(MaskRaster(width: Int(t.width), height: Int(t.height), alpha: [UInt8](t.alpha)))
        XCTAssertTrue(r.contains(x: 0.05, y: 0.5), "left mask thumbnail covers its left edge (alpha \(r.alpha(atX: 0.05, y: 0.5)), coverage \(r.coverage()))")
        XCTAssertFalse(r.contains(x: 0.6, y: 0.5))
        XCTAssertEqual(masks.pick(at: (0.05, 0.5)), left)
        XCTAssertEqual(masks.list.selectedID, left)
        XCTAssertEqual(masks.pick(at: (0.95, 0.5)), right)
        XCTAssertEqual(masks.list.selectedID, right)
        XCTAssertNil(masks.pick(at: (0.5, 0.5)), "no mask in the middle: the dial takes the click")
    }

    private func nextFrame(_ c: DevelopController, after generation: UInt64) async throws -> DevelopFrame {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let f = c.lastFrame, f.isFinal, f.generation > generation { return f }
            try await Task.sleep(for: .milliseconds(10))
        }
        struct Timeout: Error {}
        XCTFail("no frame within 60 s")
        throw Timeout()
    }
}
