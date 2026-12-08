import AppKit
import XCTest
@testable import Tessera
@testable import TesseraCore

/// Evidence for the Looks section (docs/10, roadmap TESS-2 #4): the app's Edit panel over a real
/// RAW, the preset picker, a look applied as one history group, and its Amount fader at 200 %.
/// Captures go to `TESSERA_FIRST_RUN_EVIDENCE` (the CI artifact); the assertions hold whenever the
/// suite runs, so a missing panel or a fader that does not reach 200 % fails the build.
@MainActor
final class PresetsEvidenceTests: XCTestCase {
    func testLooksPickerAppliesALookAndItsAmountReachesTwoHundredPercent() async throws {
        LayoutProbeHarness.prepare()
        let scratch = ShellHarness.repoRoot.appendingPathComponent("apps/mac/build/presets-evidence-\(UUID().uuidString)")
        let folder = scratch.appendingPathComponent("raw")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let fixture = ShellHarness.repoRoot.appendingPathComponent("fixtures/raw/sony-arw.ARW")
        try FileManager.default.copyItem(at: fixture, to: folder.appendingPathComponent(fixture.lastPathComponent))

        // The production controllers: their shared model must match the root view's.
        let model = AppModel.shared
        let tools = DevelopTools.shared
        model.install(try EngineLibrary.scan(folder: folder, appSupport: scratch.appendingPathComponent("support")))
        // Leave no develop session or window behind: later suites (the close guard, the main-thread
        // watchdog) assert on a quiet process.
        defer {
            model.leavePhotoEditForLibraryChange()
            model.loadStubItems(count: 0)
        }
        model.enterPhotoEdit()
        model.photoInspectorTab = .develop

        let size = CGSize(width: 1280, height: 900)
        let (window, host) = ShellHarness.window(model, size: size, dark: true)
        defer { LayoutProbeHarness.dispose(window) }
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, model.developStatus != .ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.developStatus, .ready, model.photoEditAvailabilityHint)
        tools.refreshHistory()
        ShellHarness.settle(window, size: size)
        XCTAssertTrue(ShellLayoutAudit.containmentViolations(in: host, columnContent: true).isEmpty,
                      "the Looks section stays inside the panel")

        let path = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TESSERA_FIRST_RUN_EVIDENCE"] ?? "",
                       isDirectory: true)
        if !path.path.isEmpty { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        try capture(window, path: path, name: "03-looks-picker.png")

        let look = try XCTUnwrap(BuiltInPresets.all.first { $0.id == "builtin/cine-teal-orange" })
        tools.applyBuiltIn(look)
        try await waitFor("Preset: \(look.name)", in: tools)
        ShellHarness.settle(window, size: size)
        try capture(window, path: path, name: "04-look-applied.png")

        let group = try XCTUnwrap(tools.latestPresetGroup, "the applied look is a preset group")
        XCTAssertEqual(group.name, "Preset: \(look.name)")
        XCTAssertTrue(tools.isPresetGroup(group))
        XCTAssertEqual(group.amount, 1.0, accuracy: 1e-9)

        tools.setGroupAmount(group, AgentFade.maxAmount, final: true)
        try await waitForAmount(AgentFade.maxAmount, in: tools)
        ShellHarness.settle(window, size: size)
        try capture(window, path: path, name: "05-look-amount-200.png")

        let updated = try XCTUnwrap(tools.latestPresetGroup)
        XCTAssertEqual(updated.amount, 2.0, accuracy: 1e-9)
        XCTAssertEqual(AgentFade.percent(updated.amount), "200 %")
        let sliders = ShellHarness.actionables(host, in: host).compactMap { $0.view as? ValueSlider }
        XCTAssertTrue(sliders.contains { $0.maxValue == 200 && $0.isEnabled },
                      "the Amount fader is on screen and runs to 200 %")

        // The close guard blocks a window close while a develop session is unresolved, and it reads
        // the shared model: leaving an edit open here would fail the close-guard suite that runs next.
        model.leavePhotoEditForLibraryChange()
        let quiet = Date().addingTimeInterval(60)
        while Date() < quiet, model.develop != nil || model.developRecovery.hasUnresolvedSessions {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(model.develop, "no develop session is left open")
        XCTAssertFalse(model.developRecovery.hasUnresolvedSessions, "no unresolved recovery is left")
    }

    private func capture(_ window: NSWindow, path: URL, name: String) throws {
        guard !path.path.isEmpty else { return }
        try ShellHarness.capture(window, to: path.appendingPathComponent(name))
    }

    private func waitFor(_ name: String, in tools: DevelopTools) async throws {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            tools.refreshHistory()
            if tools.historyGroups.contains(where: { $0.name == name }) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("history group \(name) never appeared")
    }

    private func waitForAmount(_ amount: Double, in tools: DevelopTools) async throws {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            tools.refreshHistory()
            if let group = tools.latestPresetGroup, abs(group.amount - amount) < 1e-9 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("the preset's amount never reached \(amount)")
    }
}
