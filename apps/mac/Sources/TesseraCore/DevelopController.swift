import CoreGraphics
import Foundation
import IOSurface
import TesseraFFI

@MainActor
private final class DevelopCloseAttemptContext: @unchecked Sendable {
    weak var controller: DevelopController?
    var result: Result<Void, Error>?
    init(controller: DevelopController) { self.controller = controller }
}

private enum DevelopCloseCallbackContext {
    @TaskLocal static var attempt: DevelopCloseAttemptContext?
}

private enum DevelopCloseAdmissionError: LocalizedError {
    case closing, closed
    var errorDescription: String? {
        switch self {
        case .closing: "Develop is closing; wait for the save result before editing."
        case .closed: "Develop is closed."
        }
    }
}

private struct DevelopSettingsEncodingError: LocalizedError {
    var errorDescription: String? { "Pending Develop settings could not be encoded as JSON." }
}

/// One finished level of an engine render, written into an attached IOSurface.
public struct DevelopFrame: Sendable, Equatable {
    public let surfaceID: UInt32
    public let level: Int
    /// Valid region, anchored top-left in the surface (sensor orientation).
    public let width: Int
    public let height: Int
    public let firstLevel: Int
    public let isFinal: Bool
    public let renderMs: Double
    public let generation: UInt64
    public let dirtyStage: String?
    /// The whole picture at the screen level (cropped extent): what the loupe aspect-fits.
    public let displayWidth: Int
    public let displayHeight: Int
    /// A diagnostic overlay (the sharpening mask), not the developed image.
    public let isOverlay: Bool

    init(_ f: FrameInfo) {
        surfaceID = f.surfaceId; level = Int(f.level); width = Int(f.width); height = Int(f.height)
        firstLevel = Int(f.firstLevel); isFinal = f.isFinal; renderMs = f.renderMs
        generation = f.generation; dirtyStage = f.dirtyStage
        displayWidth = Int(f.displayWidth); displayHeight = Int(f.displayHeight); isOverlay = f.isOverlay
    }

    /// Engine sink time, not app input-to-display latency.
    public var readout: String {
        let levels = firstLevel == level ? "L\(level)" : "L\(firstLevel) → L\(level)"
        return String(format: "engine sink: %@, %.1f ms (not input-to-display)", levels, renderMs)
    }
}

/// A develop setting addressed by its member of the engine's `DevelopSettings` JSON.
public struct DevelopParameter: Hashable, Sendable {
    public let section: String
    public let field: String
    public init(_ section: String, _ field: String) { self.section = section; self.field = field }

    public static let temperature = DevelopParameter("white_balance", "temperature")
    public static let tint = DevelopParameter("white_balance", "tint")
    public static let exposure = DevelopParameter("tone", "exposure")
    public static let contrast = DevelopParameter("tone", "contrast")
    public static let highlights = DevelopParameter("tone", "highlights")
    public static let shadows = DevelopParameter("tone", "shadows")
    public static let whites = DevelopParameter("tone", "whites")
    public static let blacks = DevelopParameter("tone", "blacks")

    public var isWhiteBalance: Bool { section == "white_balance" }
    public var path: [String] { [section, field] }
}

/// Drives one Rust `DevelopSession` for the image on screen (docs/11 §1.2).
///
/// - Slider values are coalesced: `set(_:_:interactive:)` records a JSON merge patch and asks the
///   host for a display-link tick (`onNeedsFlush`); `flushPending()` sends at most one
///   `set_settings` per frame. Final values (mouse-up) are sent at once and committed as one undo step.
/// - The controller allocates the IOSurface ring at the size the session plans for the viewport
///   and attaches it; the engine writes pixels, `onFrame` names the surface to present. The ring is
///   RGBA8 display-encoded sRGB, or RGBA16F display-linear (EDR) while `presentation` says so:
///   an EDR-capable screen (`updateDisplay`) with the recipe's HDR toggle on (M2-22).
/// - Engine callbacks arrive on worker threads and are forwarded to the main actor.
@MainActor
public final class DevelopController {
    /// The library item it develops; follows in-place library updates (`relink`).
    public private(set) var itemID: Int
    public let imageID: String
    public let sourceRoute: DevelopSourceRoute
    public let session: DevelopSession
    public let info: DevelopInfo
    public private(set) var history: HistoryState
    public private(set) var lastFrame: DevelopFrame?
    /// Counts delivered frames (the look pass waits for a frame newer than its request).
    private var frameSerial = 0
    public private(set) var histogram: Histogram?
    public private(set) var plan: SurfacePlan?
    /// Settings not drawn by this pipeline version (kept in the recipe), as JSON pointers
    /// (`/geometry/upright/mode`). Refreshed on open, history moves and each recorded commit.
    public private(set) var ignoredSettings: [String] = []
    /// Proxy settings rendered without a dependency (user-facing sentences). Cached:
    /// refreshed on open, history moves, commits, non-interactive settings flushes and
    /// mask edits, never per frame, so frame delivery does not take the session lock.
    public private(set) var renderNotices: [String] = []

    /// Re-reads `renderNotices` from the session (one locked FFI call).
    public func refreshRenderNotices() {
        guard !closed else { return }
        renderNotices = (try? session.renderNotices()) ?? []
    }

    /// Whether the loupe skips any setting under `prefix` (e.g. `/geometry/transform`).
    public func ignores(_ prefix: String) -> Bool { ignoredSettings.contains { $0.hasPrefix(prefix) } }

    public var onFrame: ((DevelopFrame) -> Void)?
    public var onSaved: ((String) -> Void)?
    /// A recorded step, history move or snapshot is waiting for the engine's writer thread
    /// (ST-2: the recipe and XMP are written there, never on the main actor); cleared by `saved`.
    public private(set) var isSaving = false
    /// Called on the main actor when `isSaving` changes.
    public var onSaveStateChange: (() -> Void)?
    public var onFailure: ((String) -> Void)?
    /// Called when a coalesced change is waiting; the host calls `flushPending()` on its next
    /// display-link tick. Without a handler changes are sent immediately.
    public var onNeedsFlush: (() -> Void)?
    /// Every JSON merge patch sent to the engine (tests, diagnostics).
    public var onPatchSent: ((String) -> Void)?
    /// Settings changed outside a local slider drag (undo, preset, snapshot, history).
    public var onSettingsReloaded: (() -> Void)?

    private var settings: [String: Any] = [:]
    private var pending: [String: Any] = [:]
    private var pendingInteractive = false
    /// A slider is being dragged: the last patch was interactive and no final value followed
    /// (ST-2: background work such as the Try cards waits for the drag to end).
    public private(set) var isInteracting = false
    private var settingsFlushInFlight = false
    private var settingsFlushRequested = false
    private var deferredSettingsFlushID = UUID()
    private(set) var deferredSettingsFlush: Task<Void, Never>?
    private var surfaces: [UInt32: IOSurfaceRef] = [:]
    /// The attached ring is RGBA16F (EDR).
    public private(set) var surfacesAreFloat = false
    /// Screen EDR capability and ring format (M2-22); SDR until `updateDisplay`.
    public private(set) var presentation: EDRPresentation = .sdr
    /// Called on the main actor when `presentation` changes.
    public var onPresentationChange: ((EDRPresentation) -> Void)?
    private var screen: EDRScreenValues?
    private var lastView: (width: Int, height: Int)?
    private var reportedHeadroom: Double = 1
    private let events: Events
    public let timingSession = UUID().uuidString
    private var timingInput: UInt64 = 0
    private(set) var closed = false
    private(set) var closing = false
    private var closeTask: Task<Result<Void, Error>, Never>?
    private var reportingAdmissionFailure = false
    /// Internal observation point for a caller joining an in-flight close. Nil in production.
    /// Tests use it to release a backend gate only after the second caller has joined.
    var onCloseWaiterJoined: (() -> Void)?

    // Masking (see DevelopController+Masks.swift): changes coalesced like the sliders.
    var pendingMaskParams: [MaskParamKey: Float] = [:]
    var pendingMaskGroup: [UInt32: (patch: MaskGroupPatch, interactive: Bool)] = [:]
    var pendingComponent: (group: UInt32, index: UInt32, json: String)?
    var pendingStroke: StrokeCoalescer?
    var maskOverlaySurfaces: [UInt32: IOSurfaceRef] = [:]
    /// Overlay frames (the selected mask as an R8 alpha plane), on the main actor.
    public var onMaskOverlay: ((MaskOverlayFrame) -> Void)?
    /// AI mask progress, on the main actor.
    public var onMaskJob: ((MaskJobUpdate) -> Void)?

    /// `kCVPixelFormatType_32RGBA`: the engine's RGBA8 display-encoded sRGB contract.
    public static let surfacePixelFormat: UInt32 = 0x5247_4241
    /// `kCVPixelFormatType_64RGBAHalf` (`'RGhA'`): the engine's RGBA16F EDR contract.
    public static let floatSurfacePixelFormat: UInt32 = 0x5247_6841

    /// Opens the session off the main actor (the RAW is decoded there).
    /// The library renumbered its items in place; the session is unchanged.
    public func relink(itemID: Int) {
        guard admitsMutation() else { return }
        self.itemID = itemID
    }

    public static func open(_ ref: EngineImageReference, itemID: Int,
                            source: DevelopSourceRoute = .original) async throws -> DevelopController {
        let session = try await Task.detached(priority: .userInitiated) {
            switch source {
            case .original: try ref.engine.openDevelopSession(imageId: ref.imageID)
            case .smartPreview: try ref.engine.openSmartPreviewDevelopSession(imageId: ref.imageID)
            }
        }.value
        return try DevelopController(session: session, itemID: itemID, imageID: ref.imageID, source: source)
    }

    init(session: DevelopSession, itemID: Int, imageID: String,
         source: DevelopSourceRoute = .original) throws {
        self.sourceRoute = source
        self.session = session
        self.itemID = itemID
        self.imageID = imageID
        info = session.info()
        history = try session.historyState()
        events = Events(session: timingSession)
        events.owner = self
        session.setListener(listener: events)
        session.setMaskListener(listener: events)
        try reloadSettings()
    }

    /// Stops rendering and writes pending edits (off the main actor). A failed attempt
    /// leaves the controller and native session available for an explicit retry.
    /// Tasks spawned inside a close callback observe that originating attempt for
    /// their lifetime; a deliberate retry starts from an independent UI task.
    @discardableResult
    public func close() async -> Result<Void, Error> {
        // A child task created by a synchronous close callback belongs to that
        // attempt, even if it first runs after the failing attempt has completed.
        if let inherited = DevelopCloseCallbackContext.attempt,
           inherited.controller === self, let result = inherited.result {
            return result
        }
        if let closeTask {
            onCloseWaiterJoined?()
            return await closeTask.value
        }
        guard !closed else { return .success(()) }
        closing = true
        invalidateDeferredSettingsFlush()
        invalidateDeferredMaskFlush()
        let attempt = DevelopCloseAttemptContext(controller: self)
        let task = Task { @MainActor [self] in
            await DevelopCloseCallbackContext.$attempt.withValue(attempt) {
                await performClose(attempt: attempt)
            }
        }
        closeTask = task
        let result = await task.value
        closeTask = nil
        return result
    }

    private func performClose(attempt: DevelopCloseAttemptContext) async -> Result<Void, Error> {
        if let error = drainPendingForClose() {
            let result: Result<Void, Error> = .failure(error)
            attempt.result = result
            closing = false
            return result
        }
        let session = session
        do {
            try await Task.detached(priority: .utility) { try session.close() }.value
        } catch {
            reportCloseFailure(error)
            let result: Result<Void, Error> = .failure(error)
            attempt.result = result
            closing = false
            return result
        }
        closed = true
        isSaving = false
        // ST-2: the viewport ring, the mask overlay planes and the last frame go now, not when
        // the last reference to this controller (the loupe, a panel) lets go.
        surfaces = [:]
        maskOverlaySurfaces = [:]
        plan = nil
        lastFrame = nil
        histogram = nil
        session.setListener(listener: nil)
        session.setMaskListener(listener: nil)
        onFrame = nil
        onSaved = nil
        onSaveStateChange = nil
        onFailure = nil
        onNeedsFlush = nil
        onPatchSent = nil
        onSettingsReloaded = nil
        onMaskOverlay = nil
        onMaskJob = nil
        onPresentationChange = nil
        attempt.result = .success(())
        return .success(())
    }

    private func drainPendingForClose() -> Error? {
        MainThreadWatchdog.shared.note("DevelopController.close")
        let mask = flushMaskPendingResult(allowClosing: true)
        if let error = mask.error { return error }
        return flushSettingsPendingResult().error
    }

    /// Admission errors are reported once across synchronous callback reentry.
    @discardableResult
    func admitsMutation() -> Bool {
        guard closing || closed else { return true }
        guard !reportingAdmissionFailure else { return false }
        reportingAdmissionFailure = true
        defer { reportingAdmissionFailure = false }
        reportCloseFailure(closed ? DevelopCloseAdmissionError.closed : .closing)
        return false
    }

    func requireMutation() throws {
        guard admitsMutation() else {
            throw closed ? DevelopCloseAdmissionError.closed : .closing
        }
    }

    private func reportCloseFailure(_ error: Error) {
        onFailure?(error.localizedDescription)
    }

    // MARK: Surfaces

    /// Allocates and attaches the surface ring for a viewport of `width × height` device pixels
    /// in display orientation, in the format `presentation` asks for. No-op when the planned
    /// size and the format are unchanged. Returns the plan.
    @discardableResult
    public func attachSurfaces(viewWidth: Int, viewHeight: Int, count: Int = 3) throws -> SurfacePlan {
        try requireMutation()
        lastView = (viewWidth, viewHeight)
        let swap = info.orientation >= 5
        let w = UInt32(max(swap ? viewHeight : viewWidth, 1))
        let h = UInt32(max(swap ? viewWidth : viewHeight, 1))
        let next = session.planSurface(width: w, height: h)
        let float = presentation.floatSurfaces
        if next == plan, !surfaces.isEmpty, float == surfacesAreFloat { return next }
        var created: [UInt32: IOSurfaceRef] = [:]
        for _ in 0..<max(count, 1) {
            let s = float
                ? Self.makeSurface(width: Int(next.width), height: Int(next.height), bytesPerElement: 8,
                                   pixelFormat: Self.floatSurfacePixelFormat)
                : Self.makeSurface(width: Int(next.width), height: Int(next.height))
            guard let s else { throw DevelopError.surface }
            created[IOSurfaceGetID(s)] = s
        }
        // Keep the old ring alive until the engine has switched to the new one.
        for (id, _) in created {
            try session.attachSurface(iosurfaceId: id, width: next.width, height: next.height)
        }
        surfaces = created
        surfacesAreFloat = float
        plan = next
        if !maskOverlaySurfaces.isEmpty { try attachMaskOverlaySurfaces() }
        return next
    }

    public func surface(_ id: UInt32) -> IOSurfaceRef? { surfaces[id] }

    // MARK: EDR presentation (M2-22)

    /// Whether the recipe's HDR toggle is on (live value).
    public var hdrEnabled: Bool { (value(at: HDRControls.enabledPath) as? NSNumber)?.boolValue ?? false }

    /// The recipe's HDR headroom in stops (live value).
    public var hdrStops: Double { number(at: HDRControls.stopsPath) ?? 0 }

    /// Reports the screen showing the viewport (call on screen changes and periodically: the
    /// current headroom follows the display brightness). Switches the ring format when the
    /// presentation changes and tells the engine the display's current headroom.
    public func updateDisplay(_ screen: EDRScreen?) {
        guard admitsMutation() else { return }
        self.screen = screen.map(EDRScreenValues.init)
        syncPresentation()
    }

    /// The patch switching HDR on (with the display's full headroom when none is stored) or off.
    public func hdrPatch(_ on: Bool) -> [String: Any] {
        var output: [String: Any] = ["hdr": on]
        if on, hdrStops <= 0, presentation.defaultStops > 0 { output["hdr_headroom_stops"] = presentation.defaultStops }
        return ["output": output]
    }

    /// Re-resolves the presentation from the last screen and the live HDR toggle.
    func syncPresentation() {
        guard admitsMutation() else { return }
        let next = EDRPresentation.resolve(screen: screen, hdrEnabled: hdrEnabled)
        let old = presentation
        presentation = next
        if EDRPresentation.headroomChanged(next.displayHeadroom, reportedHeadroom)
            || (next.displayHeadroom == 1) != (reportedHeadroom == 1) {
            reportedHeadroom = next.displayHeadroom
            do { try session.setDisplayHeadroom(headroom: Float(next.displayHeadroom)) } catch {
                onFailure?(error.localizedDescription)
            }
        }
        if next.floatSurfaces != surfacesAreFloat, !surfaces.isEmpty, let v = lastView {
            do { try attachSurfaces(viewWidth: v.width, viewHeight: v.height) } catch {
                onFailure?(error.localizedDescription)
            }
        }
        if next != old { onPresentationChange?(next) }
    }

    static func makeSurface(width: Int, height: Int, bytesPerElement: Int = 4,
                            pixelFormat: UInt32 = surfacePixelFormat) -> IOSurfaceRef? {
        let props: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: bytesPerElement,
            kIOSurfaceBytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * bytesPerElement),
            kIOSurfacePixelFormat: pixelFormat,
        ]
        return IOSurfaceCreate(props as CFDictionary)
    }

    // MARK: Settings

    /// Current value of a Basic slider. White balance in As Shot mode reads the as-shot estimate.
    public func value(_ p: DevelopParameter) -> Double {
        let section = settings[p.section] as? [String: Any]
        if p.isWhiteBalance, (section?["mode"] as? String) == "as_shot" {
            return Double(p == .temperature ? info.asShotTemperature : info.asShotTint)
        }
        return (section?[p.field] as? NSNumber)?.doubleValue ?? 0
    }

    public var isAsShotWhiteBalance: Bool {
        ((settings["white_balance"] as? [String: Any])?["mode"] as? String) == "as_shot"
    }

    /// Records a slider value. Interactive values are coalesced to one engine call per display
    /// frame; a final value is sent at once (call `commit` to make it an undo step).
    public func set(_ p: DevelopParameter, _ value: Double, interactive: Bool) {
        guard admitsMutation() else { return }
        var patch: [String: Any] = [p.field: value]
        if p.isWhiteBalance {
            // Moving either slider leaves As Shot: pin the other to its displayed value.
            let other: DevelopParameter = p == .temperature ? .tint : .temperature
            let pendingWB = pending[p.section] as? [String: Any]
            if isAsShotWhiteBalance, pendingWB?[other.field] == nil { patch[other.field] = self.value(other) }
            patch["mode"] = "custom"
        }
        apply(patch: [p.section: patch], interactive: interactive)
    }

    // MARK: Settings by JSON path (the develop panels)

    /// The live settings document (engine `DevelopSettings` JSON), including unsent changes.
    public var settingsObject: [String: Any] { settings }

    /// The live settings re-read from the session: mask groups, AI masks and history moves change
    /// the recipe without a patch, so the cache can lack them. Flushes first; refreshes the cache
    /// without the panels' reload callback.
    public func freshSettings() -> [String: Any] {
        guard admitsMutation() else { return settings }
        _ = flushPending()
        if let json = try? session.getSettingsJson(),
           let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] {
            settings = obj
        }
        return settings
    }

    /// Value at a member path, e.g. `["color", "hsl", "hue", "red"]`.
    public func value(at path: [String]) -> Any? {
        var node: Any? = settings
        for key in path { node = (node as? [String: Any])?[key] }
        return node
    }

    /// Numeric value at a member path, or nil when absent.
    public func number(at path: [String]) -> Double? { (value(at: path) as? NSNumber)?.doubleValue }

    /// Sets one member. Interactive values are coalesced like `set(_:_:interactive:)`.
    public func set(path: [String], _ value: Any, interactive: Bool) {
        guard admitsMutation() else { return }
        apply(patch: Self.patch(path, value), interactive: interactive)
    }

    /// Merges an RFC 7386 patch (nested objects merge, arrays and scalars replace, `NSNull`
    /// removes) into the live settings and queues it for the engine.
    public func apply(patch: [String: Any], interactive: Bool) {
        guard admitsMutation() else { return }
        timingInput &+= 1
        PerformanceTrace.shared.record("input", session: timingSession, input: timingInput, backend: info.backend)
        pending = Self.merge(pending, patch, keepNulls: true)
        settings = Self.merge(settings, patch, keepNulls: false)
        pendingInteractive = interactive
        isInteracting = interactive
        if interactive, let onNeedsFlush { onNeedsFlush() } else { _ = flushPending() }
        if patch["output"] != nil { syncPresentation() }
    }

    /// `["a","b"] + v` → `{"a":{"b":v}}`.
    nonisolated public static func patch(_ path: [String], _ value: Any) -> [String: Any] {
        guard let first = path.first else { return [:] }
        return [first: path.count == 1 ? value : patch(Array(path.dropFirst()), value)]
    }

    /// Compact JSON with sorted keys and shortest round-trip decimals (`0.6`, not
    /// `0.59999999999999998`), as sent to the engine and stored in presets.
    nonisolated public static func encode(_ obj: [String: Any], pretty: Bool = false) -> String? {
        let options: JSONSerialization.WritingOptions = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
        let value = decimalized(obj)
        // Foundation raises an Objective-C exception for NaN/Infinity on macOS;
        // `try?` cannot catch it. Validate before entering the writer.
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated static func decimalized(_ v: Any) -> Any {
        switch v {
        case let d as [String: Any]: return d.mapValues(decimalized)
        case let a as [Any]: return a.map(decimalized)
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID() && CFNumberIsFloatType(n):
            let x = n.doubleValue
            return x.isFinite ? NSDecimalNumber(string: "\(x)") : n
        default: return v
        }
    }

    /// RFC 7386 merge. With `keepNulls` (accumulating a patch) removals stay as `NSNull`.
    nonisolated public static func merge(_ target: [String: Any], _ patch: [String: Any], keepNulls: Bool) -> [String: Any] {
        var out = target
        for (k, v) in patch {
            if v is NSNull {
                if keepNulls { out[k] = v } else { out.removeValue(forKey: k) }
            } else if let obj = v as? [String: Any] {
                out[k] = merge(out[k] as? [String: Any] ?? [:], obj, keepNulls: keepNulls)
            } else {
                out[k] = v
            }
        }
        return out
    }

    /// White balance back to the camera's as-shot values.
    public func setAsShotWhiteBalance() {
        guard admitsMutation() else { return }
        pending["white_balance"] = ["mode": "as_shot"]
        pendingInteractive = false
        _ = flushPending()
        try? reloadSettings()
    }

    /// Sends the coalesced patch, if any. Returns whether a patch was attempted. Rejected
    /// engine writes are reported through `onFailure`.
    @discardableResult
    public func flushPending() -> Bool {
        guard !closing, !closed else { return false }
        let masks = flushMaskPendingResult(allowClosing: false)
        let interactive = pendingInteractive
        let settings = flushSettingsPendingResult()
        if (masks.attempted && masks.error == nil)
            || (settings.attempted && settings.error == nil && !interactive) {
            refreshRenderNotices()
        }
        return masks.attempted || settings.attempted
    }

    private func flushSettingsPendingResult() -> (attempted: Bool, error: Error?) {
        let span = PerformanceTrace.shared.begin("flush", session: timingSession, input: timingInput)
        defer { PerformanceTrace.shared.end(span) }
        guard !pending.isEmpty, !closed else { return (false, nil) }
        guard let json = Self.encode(pending) else {
            let error = DevelopSettingsEncodingError()
            reportCloseFailure(error)
            return (false, error)
        }
        guard !settingsFlushInFlight else {
            settingsFlushRequested = true
            return (false, nil)
        }
        invalidateDeferredSettingsFlush()
        let patch = pending
        let interactive = pendingInteractive
        pending.removeAll(keepingCapacity: true)
        pendingInteractive = false
        settingsFlushInFlight = true
        onPatchSent?(json)
        let ffiSpan = PerformanceTrace.shared.begin("ffi", session: timingSession, input: timingInput)
        defer { PerformanceTrace.shared.end(ffiSpan) }
        var accepted = false
        var failure: Error?
        do {
            try session.setSettings(jsonPatch: json, interactive: interactive)
            accepted = true
        } catch {
            failure = error
            let newerPending = !pending.isEmpty
            let newerInteractive = pendingInteractive
            pending = Self.merge(patch, pending, keepNulls: true)
            pendingInteractive = newerPending ? (interactive && newerInteractive) : interactive
            onFailure?(error.localizedDescription)
        }
        settingsFlushInFlight = false
        let shouldFlushNewerSettings = settingsFlushRequested
        settingsFlushRequested = false
        if accepted, shouldFlushNewerSettings, !pending.isEmpty {
            scheduleDeferredSettingsFlush()
        }
        return (true, failure)
    }

    private func invalidateDeferredSettingsFlush() {
        deferredSettingsFlushID = UUID()
        deferredSettingsFlush?.cancel()
        deferredSettingsFlush = nil
    }

    /// Handles a requested reentrant noninteractive update after the current settings call
    /// returns. Deferring both the host notification and fallback flush prevents recursive
    /// backend calls when a host handles `onNeedsFlush` synchronously.
    private func scheduleDeferredSettingsFlush() {
        deferredSettingsFlushID = UUID()
        let generation = deferredSettingsFlushID
        deferredSettingsFlush?.cancel()
        deferredSettingsFlush = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled,
                  self.deferredSettingsFlushID == generation, !self.closed, !self.closing else { return }
            self.deferredSettingsFlush = nil
            if let onNeedsFlush = self.onNeedsFlush {
                onNeedsFlush()
            } else {
                _ = self.flushPending()
            }
        }
    }

    /// Makes everything since the last commit one undo step labelled `label`.
    @discardableResult
    public func commit(label: String) -> Bool {
        guard admitsMutation() else { return false }
        MainThreadWatchdog.shared.note("DevelopController.commit")
        flushPending()
        let recorded = (try? session.commit(label: label)) ?? false
        if recorded {
            ignoredSettings = (try? session.ignoredSettings()) ?? ignoredSettings
            refreshRenderNotices()
            noteSaveScheduled()
        }
        refreshHistory()
        return recorded
    }

    private func noteSaveScheduled() {
        guard !isSaving else { return }
        isSaving = true
        onSaveStateChange?()
    }

    public func undo() throws -> Bool { try requireMutation(); return try historyMove { try session.undo() } }
    public func redo() throws -> Bool { try requireMutation(); return try historyMove { try session.redo() } }
    public func reset() throws -> Bool { try requireMutation(); return try historyMove { try session.reset() } }

    public func snapshot(named name: String) throws {
        try requireMutation()
        flushPending()
        try session.snapshot(name: name)
        noteSaveScheduled()
        refreshHistory()
    }

    public func restoreSnapshot(named name: String) throws {
        _ = try historyMove { try session.restoreSnapshot(name: name); return true }
    }

    /// Applied steps oldest first, then the undone steps redo would reapply.
    public func historyItems() -> [HistoryItem] { (try? session.historyItems()) ?? [] }

    /// Moves to the state after history step `id` (nil: the original state).
    public func checkoutHistory(_ id: UInt64?) throws -> Bool {
        try requireMutation()
        return try historyMove { try session.checkoutHistory(id: id) }
    }

    /// Turns a step's changes off or back on (recorded as a new step).
    public func setHistoryStep(_ id: UInt64, enabled: Bool) throws -> Bool {
        try requireMutation()
        return try historyMove { try session.setHistoryStepEnabled(id: id, enabled: enabled) }
    }

    /// Named history groups (the agent's "Agent base edit" and redos) with their amount.
    public func historyGroups() -> [HistoryGroupState] { (try? session.historyGroups()) ?? [] }

    /// Amount slider drag: previews `amount` of `group` through the coalesced patch path.
    public func previewGroupAmount(_ group: HistoryGroupState, _ amount: Double) {
        guard admitsMutation() else { return }
        guard let patch = AgentFade.patch(current: settings, withoutJSON: group.withoutJson,
                                          withJSON: group.withJson, amount: amount), !patch.isEmpty else { return }
        apply(patch: patch, interactive: true)
    }

    /// Amount slider release: the engine records the amount as one undo step.
    @discardableResult
    public func commitGroupAmount(_ groupID: UInt32, _ amount: Double) throws -> Bool {
        try requireMutation()
        return try historyMove { try session.commitGroupAmount(groupId: groupID, amount: min(max(amount, 0), AgentFade.maxAmount)) }
    }

    /// Applies a partial recipe (a preset) as one undo step in a new history group, so its Amount
    /// fader (0–200 %) works like the agent group's. Returns the group id.
    @discardableResult
    public func applyPresetGroup(_ patch: [String: Any], name: String, styleID: String) throws -> UInt32 {
        try requireMutation()
        flushPending()
        let id = try session.applyPresetGroup(name: name, styleId: styleID,
                                              patchJson: Self.encode(patch) ?? "{}")
        noteSaveScheduled()
        try reloadSettings()
        return id
    }

    /// Applies a partial recipe (preset) as one undo step labelled `label`.
    @discardableResult
    public func applyPreset(_ patch: [String: Any], label: String) -> Bool {
        guard admitsMutation() else { return false }
        apply(patch: patch, interactive: false)
        let recorded = commit(label: label)
        onSettingsReloaded?()
        return recorded
    }

    // MARK: Tools

    /// Crop tool: the engine renders the whole frame while on.
    public func setCropEditing(_ on: Bool) {
        guard admitsMutation() else { return }
        flushPending()
        do { try session.setCropEditing(editing: on) } catch { onFailure?(error.localizedDescription) }
    }

    /// ⌥ on the Masking slider: frames show the sharpening mask while on.
    public func setMaskingPreview(_ on: Bool) {
        guard admitsMutation() else { return }
        do { try session.setMaskingPreview(enabled: on) } catch { onFailure?(error.localizedDescription) }
    }

    /// 1:1 crop into `surface` (blocking; call off the main actor through `DetailPreviewRenderer`).
    nonisolated public static func renderDetail(session: DevelopSession, into surface: IOSurfaceRef,
                                                centerX: Double, centerY: Double) throws -> DetailPreview {
        try session.renderDetailPreview(iosurfaceId: IOSurfaceGetID(surface),
                                        width: UInt32(IOSurfaceGetWidth(surface)),
                                        height: UInt32(IOSurfaceGetHeight(surface)),
                                        centerX: Float(centerX), centerY: Float(centerY))
    }

    public static func makeDetailSurface(width: Int, height: Int) -> IOSurfaceRef? {
        makeSurface(width: width, height: height)
    }

    private func historyMove(_ body: () throws -> Bool) throws -> Bool {
        try requireMutation()
        MainThreadWatchdog.shared.note("DevelopController.historyMove")
        flushPending()
        let moved = try body()
        if moved { noteSaveScheduled() }
        try reloadSettings()
        return moved
    }

    private func reloadSettings() throws {
        let json = try session.getSettingsJson()
        settings = (try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
        ignoredSettings = (try? session.ignoredSettings()) ?? []
        refreshRenderNotices()
        refreshHistory()
        syncPresentation()
        onSettingsReloaded?()
    }

    private func refreshHistory() {
        if let h = try? session.historyState() { history = h }
    }

    // MARK: Engine callbacks (main actor)

    fileprivate func didRender(_ info: FrameInfo) {
        let span = PerformanceTrace.shared.begin("callback_drain", session: timingSession)
        defer { PerformanceTrace.shared.end(span) }
        PerformanceTrace.shared.record("callback_drain", session: timingSession, generation: info.generation,
                                       width: Int(info.width), height: Int(info.height), level: Int(info.level),
                                       backend: self.info.backend, engineSinkMs: info.renderMs)
        guard !closed else { return }
        let frame = DevelopFrame(info)
        lastFrame = frame
        frameSerial += 1
        histogram = try? session.getHistogram()
        onFrame?(frame)
    }

    fileprivate func didSave(_ hash: String) {
        refreshHistory()
        if isSaving {
            isSaving = false
            onSaveStateChange?()
        }
        onSaved?(hash)
    }

    fileprivate func didFail(_ message: String) { onFailure?(message) }

    /// Forwards engine worker-thread callbacks to the main actor. Holds its owner weakly.
    private final class Events: DevelopListener, MaskListener, @unchecked Sendable {
        let timingSession: String
        init(session: String) { timingSession = session }
        @MainActor weak var owner: DevelopController?
        func frameReady(frame: FrameInfo) {
            PerformanceTrace.shared.record("callback_enqueue", session: timingSession, generation: frame.generation,
                                           width: Int(frame.width), height: Int(frame.height), level: Int(frame.level),
                                           engineSinkMs: frame.renderMs)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.didRender(frame) } }
        }
        func renderFailed(message: String) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.didFail(message) } }
        }
        func saved(recipeHash: String) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.didSave(recipeHash) } }
        }
        func overlayReady(frame: MaskOverlayFrame) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let o = self.owner, !o.closed else { return }
                    o.onMaskOverlay?(frame)
                }
            }
        }
        func aiProgress(update: MaskJobUpdate) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let o = self.owner, !o.closed else { return }
                    o.onMaskJob?(update)
                }
            }
        }
    }
}

// MARK: - Look previews (UX-13 Try cards)

extension DevelopController {
    /// The RFC 7386 patch that undoes `patch` over `base`: the original subtree of every key the
    /// patch touches, `NSNull` where the key did not exist (so the engine falls back to its default).
    nonisolated public static func inverse(of patch: [String: Any], in base: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in patch {
            if let obj = v as? [String: Any], let orig = base[k] as? [String: Any] {
                out[k] = inverse(of: obj, in: orig)
            } else {
                out[k] = base[k] ?? NSNull()
            }
        }
        return out
    }

    /// Renders every look (a settings patch over the live state) into an image at most `maxPixels`
    /// on its long edge, in display orientation, and leaves the live state as it was. The loupe's
    /// surface ring is detached for the pass (the engine renders one ring at a time) and re-planned
    /// after it, which repaints the loupe. Nil where a render failed or timed out. The pass uses the
    /// ring's format (RGBA8 or, on an EDR screen, RGBA16F linear, encoded to sRGB here).
    ///
    /// `minLevel` (ST-2) keeps the pass on a coarse pyramid level: the request shrinks until the
    /// engine plans level `minLevel` or coarser (or the long edge reaches 96 px), so a card never
    /// costs a loupe-sized render. Cancelling the task ends the pass after the current look; the
    /// live state and the loupe ring are restored either way.
    public func renderLooks(_ looks: [[String: Any]], maxPixels: Int, minLevel: Int = 0) async -> [CGImage?] {
        let none = looks.map { _ in CGImage?.none }
        guard admitsMutation(), !looks.isEmpty, maxPixels > 8 else { return none }
        let base = freshSettings()
        let longEdge = Double(max(info.width, info.height, 1))
        var pixels = Double(maxPixels)
        var wanted = session.planSurface(width: UInt32(max(Double(info.width) * pixels / longEdge, 1).rounded(.up)),
                                         height: UInt32(max(Double(info.height) * pixels / longEdge, 1).rounded(.up)))
        while Int(wanted.level) < minLevel, pixels > 96 {
            pixels = max(pixels / 2, 96)
            wanted = session.planSurface(width: UInt32(max(Double(info.width) * pixels / longEdge, 1).rounded(.up)),
                                         height: UInt32(max(Double(info.height) * pixels / longEdge, 1).rounded(.up)))
        }
        let float = presentation.floatSurfaces
        guard let tiny = float
            ? Self.makeSurface(width: Int(wanted.width), height: Int(wanted.height), bytesPerElement: 8, pixelFormat: Self.floatSurfacePixelFormat)
            : Self.makeSurface(width: Int(wanted.width), height: Int(wanted.height)) else { return none }
        let tinyID = IOSurfaceGetID(tiny)
        let log = { (s: String) in
            if ProcessInfo.processInfo.environment["TESSERA_LOOKS_LOG"] == "1" { FileHandle.standardError.write(Data(("looks: " + s + "\n").utf8)) }
        }
        do { try session.attachSurface(iosurfaceId: tinyID, width: wanted.width, height: wanted.height) } catch {
            log("attach failed: \(error)")
            return none
        }
        log("attached \(wanted.width)x\(wanted.height) L\(wanted.level) float=\(float)")
        plan = nil   // the loupe ring is gone: `attachSurfaces` must re-plan afterwards
        var out: [CGImage?] = []
        var applied: [String: Any]?
        for (i, look) in looks.enumerated() {
            if Task.isCancelled { break }
            // One flush per look: undo the previous look and apply this one together.
            let patch = applied.map { Self.merge(Self.inverse(of: $0, in: base), look, keepNulls: true) } ?? look
            applied = look
            let before = frameSerial
            // A non-interactive render draws the planned level; an interactive one stops at the
            // drag level (L7–L8, a 20 × 13 smear on a 153 × 102 card). Neither records history.
            apply(patch: patch, interactive: false)
            let frame = await waitForFrame(surface: tinyID, after: before, level: Int(wanted.level))
            log("look \(i): frame=\(frame.map { "s\($0.surfaceID) L\($0.level) \($0.width)x\($0.height) final=\($0.isFinal)" } ?? "none") last=\(lastFrame.map { "s\($0.surfaceID) L\($0.level) final=\($0.isFinal) overlay=\($0.isOverlay)" } ?? "none") serial=\(frameSerial)/\(before)")
            out.append(frame.flatMap { Self.image(of: tiny, frame: $0, orientation: Int(info.orientation)) })
        }
        while out.count < looks.count { out.append(nil) }   // cancelled before the rest
        if let applied, !closed {
            apply(patch: Self.inverse(of: applied, in: base), interactive: false)
        }
        isInteracting = false
        surfaces = [:]
        if let v = lastView, !closed { _ = try? attachSurfaces(viewWidth: v.width, viewHeight: v.height) }
        return out
    }

    /// The first final frame rendered into `surface` after serial `after`, or nil after 3 s (or
    /// when the task is cancelled, or the session closed).
    /// The first final frame on `surface` after serial `after` whose pyramid level is `level` or
    /// finer; a coarser final frame is kept as the fallback and returned when nothing finer comes
    /// within the wait (UX-17: the engine answers a 153 × 102 request with a 39 × 26 L7 frame
    /// first, and the Try cards showed that smear as the look).
    private func waitForFrame(surface: UInt32, after: Int, level: Int = .max, polls: Int = 300) async -> DevelopFrame? {
        var coarse: DevelopFrame?
        for _ in 0..<polls {
            if frameSerial > after, let f = lastFrame, f.surfaceID == surface, f.isFinal, !f.isOverlay {
                if f.level <= level { return f }
                coarse = f
            }
            if closed || Task.isCancelled { return coarse }
            try? await Task.sleep(for: .milliseconds(16))
        }
        return coarse
    }

    /// The content of a frame surface (RGBA8 sRGB, or RGBA16F linear encoded to sRGB) as an sRGB
    /// image in display orientation.
    nonisolated static func image(of surface: IOSurfaceRef, frame: DevelopFrame, orientation: Int) -> CGImage? {
        let (w, h) = (min(frame.width, IOSurfaceGetWidth(surface)), min(frame.height, IOSurfaceGetHeight(surface)))
        let format = IOSurfaceGetPixelFormat(surface)
        let isFloat = format == 0x5247_6841   // 'RGhA'
        guard w > 0, h > 0, isFloat || format == 0x5247_4241 else { return nil }   // 'RGBA' 8-bit
        IOSurfaceLock(surface, .readOnly, nil)
        let stride = IOSurfaceGetBytesPerRow(surface)
        let base = IOSurfaceGetBaseAddress(surface)
        var bytes = Data(count: w * h * 4)
        bytes.withUnsafeMutableBytes { dst in
            let out = dst.baseAddress!.assumingMemoryBound(to: UInt8.self)
            if isFloat {
                let encode = { (v: Float16) -> UInt8 in
                    let l = min(max(Float(v), 0), 1)
                    let s = l <= 0.0031308 ? l * 12.92 : 1.055 * powf(l, 1 / 2.4) - 0.055
                    return UInt8((s * 255).rounded())
                }
                for y in 0..<h {
                    let row = (base + y * stride).assumingMemoryBound(to: Float16.self)
                    for x in 0..<w {
                        let p = row + x * 4, o = out + (y * w + x) * 4
                        o[0] = encode(p[0]); o[1] = encode(p[1]); o[2] = encode(p[2]); o[3] = 255
                    }
                }
            } else {
                for y in 0..<h {
                    memcpy(out + y * w * 4, base + y * stride, w * 4)
                }
            }
        }
        IOSurfaceUnlock(surface, .readOnly, nil)
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return oriented(image, orientation)
    }

    /// Applies an EXIF orientation (1…8) so the image reads the way the loupe shows it.
    nonisolated static func oriented(_ image: CGImage, _ o: Int) -> CGImage {
        guard (2...8).contains(o) else { return image }
        let (w, h) = (image.width, image.height)
        let swap = o >= 5
        let (ow, oh) = swap ? (h, w) : (w, h)
        guard let ctx = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        // Core Graphics draws y-up: express each EXIF case as a transform of the drawn rectangle.
        var t = CGAffineTransform.identity
        switch o {
        case 2: t = CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(w), y: 0)
        case 3: t = CGAffineTransform(translationX: CGFloat(w), y: CGFloat(h)).rotated(by: .pi)
        case 4: t = CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h))
        case 5: t = CGAffineTransform(scaleX: -1, y: 1).rotated(by: .pi / 2)
        case 6: t = CGAffineTransform(translationX: CGFloat(h), y: 0).rotated(by: .pi / 2)
        case 7: t = CGAffineTransform(translationX: CGFloat(h), y: CGFloat(w)).scaledBy(x: -1, y: 1).rotated(by: -.pi / 2)
        case 8: t = CGAffineTransform(translationX: 0, y: CGFloat(w)).rotated(by: -.pi / 2)
        default: break
        }
        ctx.concatenate(t)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }
}

public enum DevelopError: LocalizedError {
    case surface
    public var errorDescription: String? { "Could not allocate the viewport IOSurface" }
}
