import AppKit
import SwiftUI
import XCTest
@testable import Tessera

@MainActor
final class FirstRunEvidenceTests: XCTestCase {
    func testCaptureFirstRunAndAnalysisProgress() throws {
        guard let output = ProcessInfo.processInfo.environment["TESSERA_FIRST_RUN_EVIDENCE"] else {
            throw XCTSkip("Set TESSERA_FIRST_RUN_EVIDENCE to capture these views")
        }
        let path = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        LayoutProbeHarness.prepare()

        let model = AppModel()
        let (window, _) = ShellHarness.window(model, size: CGSize(width: 1280, height: 800), dark: true)
        defer { LayoutProbeHarness.dispose(window) }
        model.documents.columnVisibility = .detailOnly
        let view = try XCTUnwrap(window.contentView)
        LayoutProbeHarness.settle(view)
        try write(view, to: path.appendingPathComponent("01-first-run.png"))

        let progress = AnalysisProgressStrip(
            progress: (done: 42, total: 120, current: "IMG_0043.JPG", title: "Measuring sharpness and exposure for culling")
        ) {}
        let strip = LayoutProbeHarness.window(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 48),
                                               styleMask: .borderless, backing: .buffered, defer: false)
        defer { LayoutProbeHarness.dispose(strip) }
        strip.appearance = NSAppearance(named: .darkAqua)
        strip.contentViewController = NSHostingController(rootView: LayoutProbeHarness.root(
            progress.frame(width: 1050, height: 48).background(Theme.canvas)
        ))
        let stripView = try XCTUnwrap(strip.contentView)
        LayoutProbeHarness.settle(stripView)
        try write(stripView, to: path.appendingPathComponent("02-analysis-progress.png"))
    }

    private func write(_ view: NSView, to url: URL) throws {
        let bitmap = try LayoutProbeHarness.bitmap(view)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}
