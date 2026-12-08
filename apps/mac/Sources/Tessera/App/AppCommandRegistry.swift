import AppKit
import CoreFoundation
import TesseraCore

enum AppAction: Equatable {
    case mode(ShellMode)
    case libraryView(ViewMode)
    case navigate(AppModel.Move)
    case toggleInspector
    case cull(CullAction)
    case adjustment(BasicKey, Double, itemID: Int)
    case undo
    case redo
}

extension AppModel {
    @discardableResult
    func dispatch(_ action: AppAction) -> Bool {
        switch action {
        case .mode(let mode): selectShellMode(mode)
        case .libraryView(let view): requestLibraryViewMode(view)
        case .navigate(let direction): navigate(direction, groupwise: false, extend: false)
        case .toggleInspector: toggleInspectorPanel()
        case .cull(let action): return perform(action)
        case .adjustment(let key, let value, let itemID):
            return setAdjustment(key, value, final: true, for: itemID)
        case .undo: undo()
        case .redo: redo()
        }
        return true
    }
}

enum AppControlID {
    static let burstKeep = "library.cull.burst.keep"
    static let burstReject = "library.cull.burst.reject"
    static func workspacePrefix(_ namespace: String) -> String { "\(namespace).toolbar.workspace" }
    static func workspace(_ namespace: String, index: Int) -> String { "\(workspacePrefix(namespace)).\(index)" }
    static func inspector(_ namespace: String) -> String { "\(namespace).toolbar.inspector" }
    static func basic(_ key: BasicKey) -> String { "develop.basic.\(key.rawValue)" }
}

enum AppCommandID: String, CaseIterable {
    case mode = "workspace.mode"
    case view = "workspace.view"
    case navigate = "workspace.navigate"
    case inspector = "workspace.toggle_inspector"
    case decision = "cull.decision"
    case grade = "cull.grade"
    case mark = "cull.mark"
    case basket = "cull.toggle_basket"
    case undo = "history.undo"
    case redo = "history.redo"
    case activate = "control.activate"
    case setValue = "control.set_value"
    case screenshot

    enum Parameter {
        case string
        case choice([String])
        case integer(ClosedRange<Int>)
        case number

        var schema: [String: Any] {
            switch self {
            case .string: ["type": "string"]
            case .choice(let choices): ["type": "string", "enum": choices]
            case .integer(let range): ["type": "integer", "minimum": range.lowerBound, "maximum": range.upperBound]
            case .number: ["type": "number"]
            }
        }

        func accepts(_ value: Any) -> Bool {
            switch self {
            case .string: value is String
            case .choice(let choices): (value as? String).map(choices.contains) ?? false
            case .integer(let range):
                Self.number(value).flatMap { Int(exactly: $0) }.map(range.contains) ?? false
            case .number: Self.number(value) != nil
            }
        }

        static func number(_ value: Any) -> Double? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return number.doubleValue
        }
    }

    var spec: (description: String, params: [String: Parameter]) {
        switch self {
        case .mode: ("Select the Cull, Edit or Deliver workspace.", ["mode": .choice(ShellMode.allCases.map(\.rawValue))])
        case .view: ("Switch the library to grid or loupe.", ["view": .choice(["grid", "loupe"])])
        case .navigate: ("Move the current photo selection.", ["direction": .choice(["left", "right", "up", "down"])])
        case .inspector: ("Show or hide the workspace inspector.", [:])
        case .decision: ("Set the cull decision for the current selection.", ["decision": .choice(["keep", "reject", "undecided"])])
        case .grade: ("Keep and grade the current selection.", ["grade": .integer(1...3)])
        case .mark: ("Toggle a mark on the current selection.", ["mark": .integer(6...9)])
        case .basket: ("Toggle the current selection in the basket.", [:])
        case .undo: ("Undo the last photo edit or cull change.", [:])
        case .redo: ("Redo the last photo edit or cull change.", [:])
        case .activate: ("Activate a button by its ID from controls.", ["id": .string])
        case .setValue: ("Set a visible Basic slider by ID as one undo step.", ["id": .string, "value": .number])
        case .screenshot: ("Capture the current Tessera window as a PNG.", [:])
        }
    }

    var descriptor: [String: Any] {
        let spec = self.spec
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false,
            "properties": spec.params.mapValues(\.schema), "required": spec.params.keys.sorted(),
        ]
        return ["id": rawValue, "description": spec.description, "inputSchema": schema]
    }

    func validate(_ params: [String: Any]) throws {
        let expected = spec.params
        for key in params.keys.sorted() where expected[key] == nil {
            throw AppCommandFailure.invalid("Unknown parameter '\(key)' for \(rawValue).")
        }
        for key in expected.keys.sorted() {
            guard let value = params[key], expected[key]?.accepts(value) == true else {
                throw AppCommandFailure.invalid("Missing or invalid '\(key)' for \(rawValue); see commands.")
            }
        }
    }

    func action(_ params: [String: Any]) throws -> AppAction? {
        try validate(params)
        switch self {
        case .mode: return (params["mode"] as? String).flatMap(ShellMode.init(rawValue:)).map(AppAction.mode)
        case .view: return .libraryView(params["view"] as? String == "grid" ? .grid : .loupe)
        case .navigate:
            switch params["direction"] as? String {
            case "left": return .navigate(.left)
            case "right": return .navigate(.right)
            case "up": return .navigate(.up)
            default: return .navigate(.down)
            }
        case .inspector: return .toggleInspector
        case .decision:
            switch params["decision"] as? String {
            case "keep": return .cull(.keep)
            case "reject": return .cull(.reject)
            default: return .cull(.undecided)
            }
        case .grade: return (params["grade"] as? NSNumber).map { .cull(.grade($0.uint8Value)) }
        case .mark: return (params["mark"] as? NSNumber).map { .cull(.mark($0.uint8Value)) }
        case .basket: return .cull(.toggleBasket)
        case .undo: return .undo
        case .redo: return .redo
        case .activate, .setValue, .screenshot: return nil
        }
    }
}

enum AppCommandFailure: Error {
    case invalid(String)
    case unavailable(String)
    case failed(String)
    case screenshot(String)

    var reply: Data {
        switch self {
        case .invalid(let message): AppCommandWire.errorReply(code: "invalid_params", message: message)
        case .unavailable(let message): AppCommandWire.errorReply(code: "unavailable", message: message)
        case .failed(let message): AppCommandWire.errorReply(code: "command_failed", message: message)
        case .screenshot(let message): AppCommandWire.errorReply(code: "screenshot_failed", message: message)
        }
    }
}

@MainActor
final class AppCommandRegistry {
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    func handle(_ request: Data) async -> Data {
        do {
            guard let packet = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any],
                  Set(packet.keys) == ["version", "command", "params"],
                  let version = packet["version"], AppCommandID.Parameter.number(version) == 1,
                  let command = packet["command"] as? String, let params = packet["params"] as? [String: Any] else {
                throw AppCommandFailure.invalid("Expected {version:1, command:string, params:object}.")
            }
            return try JSONSerialization.data(withJSONObject: ["ok": try await execute(command, params: params)])
        } catch let error as AppCommandFailure {
            return error.reply
        } catch {
            return AppCommandWire.errorReply(code: "internal_error", message: "Unable to encode the command result.")
        }
    }

    private func execute(_ command: String, params: [String: Any]) async throws -> [String: Any] {
        if command == "commands" || command == "controls" {
            guard params.isEmpty else { throw AppCommandFailure.invalid("\(command) takes no parameters.") }
            if command == "commands" { return ["commands": AppCommandID.allCases.map(\.descriptor)] }
            guard let window = readyWindow else { return ["controls": []] }
            return ["controls": controls(in: window).map(\.descriptor)]
        }
        guard let id = AppCommandID(rawValue: command) else { throw AppCommandFailure.invalid("Unknown command '\(command)'.") }
        let action = try id.action(params)
        if id == .screenshot {
            guard let window = model.mainWindow, window.isVisible, !window.isMiniaturized else {
                throw AppCommandFailure.unavailable("No visible Tessera window.")
            }
            do { return try await AppWindowScreenshot.capture(window: window) }
            catch { throw AppCommandFailure.screenshot(String(describing: error)) }
        }
        guard let window = readyWindow, NSEvent.pressedMouseButtons == 0,
              !sliders(in: window).contains(where: \.hasOpenGesture) else {
            throw AppCommandFailure.unavailable("Wait for the Tessera window and finish the current interaction.")
        }
        if let action { return try run(action) }
        guard let widget = params["id"] as? String,
              let control = controls(in: window).first(where: { $0.id == widget }), control.enabled else {
            throw AppCommandFailure.unavailable("Control is not available; refresh controls.")
        }
        switch (id, control.binding) {
        case (.activate, .button(let action)):
            return try run(action)
        case (.setValue, .slider(let key, let slider)):
            guard let input = params["value"], let value = AppCommandID.Parameter.number(input),
                  (slider.minValue...slider.maxValue).contains(value) else {
                throw AppCommandFailure.invalid("Value must be within \(slider.minValue)...\(slider.maxValue).")
            }
            guard let item = model.focusedItem, model.develop?.itemID == item.id else {
                throw AppCommandFailure.unavailable("Wait for the selected photo to finish opening.")
            }
            if value == model.adjustment(key, for: item.id) { return ["changed": false] }
            let result = try run(.adjustment(key, value, itemID: item.id))
            slider.doubleValue = model.adjustment(key, for: item.id)
            return result
        default:
            throw AppCommandFailure.invalid("Use the operation advertised for this control.")
        }
    }

    private var readyWindow: NSWindow? {
        guard let window = model.mainWindow, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, NSApp.modalWindow == nil, !model.isLoading,
              !model.mountedSource.isPresented, model.viewMode != .document else { return nil }
        return window
    }

    private func run(_ action: AppAction) throws -> [String: Any] {
        let available: Bool
        switch action {
        case .mode(.edit): available = model.canEnterPhotoEdit || model.isPhotoEditing
        case .mode, .libraryView, .toggleInspector: available = true
        case .navigate: available = !model.deliverMode && !model.isReviewing && model.source != .people
        case .cull:
            available = model.isLibraryWorkspace && !model.deliverMode && model.source != .people
                && !model.isCachedPreviewLibrary && model.focusedItem != nil
        case .adjustment: available = canAdjust
        case .undo, .redo:
            available = !model.isReviewing && model.source != .people && !model.showingBefore
        }
        guard available else { throw AppCommandFailure.unavailable("Command is not available in this workspace.") }
        guard model.dispatch(action) else { throw AppCommandFailure.failed("The app did not record this change.") }
        return ["dispatched": true]
    }

    private var canAdjust: Bool {
        model.isPhotoEditing && model.developStatus == .ready && !model.showingBefore
            && !DevelopTools.shared.cropActive && !MaskTools.shared.active
    }

    private func sliders(in window: NSWindow) -> [ValueSlider] {
        func collect(_ view: NSView) -> [ValueSlider] {
            if let slider = view as? ValueSlider { return [slider] }
            return view.subviews.flatMap(collect)
        }
        return window.contentView.map(collect) ?? []
    }

    private struct Control {
        enum Binding {
            case button(AppAction)
            case slider(BasicKey, ValueSlider)
        }
        let id: String
        let label: String
        let enabled: Bool
        let binding: Binding

        @MainActor var descriptor: [String: Any] {
            var result: [String: Any] = ["id": id, "label": label, "enabled": enabled]
            switch binding {
            case .button:
                result["command"] = AppCommandID.activate.rawValue
            case .slider(_, let slider):
                result["command"] = AppCommandID.setValue.rawValue
                result["value"] = slider.doubleValue
                result["minimum"] = slider.minValue
                result["maximum"] = slider.maxValue
            }
            return result
        }
    }

    private func controls(in window: NSWindow) -> [Control] {
        let namespace = model.shellMode.axNamespace
        var controls: [Control] = []
        if window.toolbar?.isVisible == true {
            controls = ShellMode.allCases.enumerated().map { index, mode in
                Control(id: AppControlID.workspace(namespace, index: index), label: mode.title,
                        enabled: mode != .edit || model.canEnterPhotoEdit || model.isPhotoEditing,
                        binding: .button(.mode(mode)))
            }
            controls.append(Control(id: AppControlID.inspector(namespace), label: "Inspector",
                                    enabled: true, binding: .button(.toggleInspector)))
        }
        if model.isBurstViewShown, model.focusedItem != nil {
            controls.append(Control(id: AppControlID.burstKeep, label: "Keep this one",
                                    enabled: !model.isCachedPreviewLibrary, binding: .button(.cull(.keep))))
            controls.append(Control(id: AppControlID.burstReject, label: "Reject this one",
                                    enabled: !model.isCachedPreviewLibrary, binding: .button(.cull(.reject))))
        }
        if model.isPhotoEditing && model.showInspector {
            let basicIDs = Dictionary(uniqueKeysWithValues: BasicKey.allCases.map { (AppControlID.basic($0), $0) })
            var visible: [String: [ValueSlider]] = [:]
            for slider in sliders(in: window) where !slider.isHiddenOrHasHiddenAncestor && !slider.visibleRect.isEmpty {
                let id = slider.accessibilityIdentifier()
                guard basicIDs[id] != nil else { continue }
                visible[id, default: []].append(slider)
            }
            for id in visible.keys.sorted() {
                guard let matches = visible[id], matches.count == 1, let slider = matches.first, let key = basicIDs[id] else { continue }
                controls.append(Control(id: id, label: slider.title, enabled: canAdjust && slider.isEnabled,
                                        binding: .slider(key, slider)))
            }
        }
        return controls
    }
}
