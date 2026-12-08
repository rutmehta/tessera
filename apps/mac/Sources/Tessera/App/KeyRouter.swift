import AppKit
import TesseraCore

/// Culling key map (docs/06 §2–3), installed as a local event monitor so it works regardless of
/// which pane has focus. Keys pass through when a text field is editing, a panel/sheet is up,
/// or ⌘/⌃ is held (menu shortcuts).
///
///   Shell (UX-11): Tab shows / hides the panel in Cull, Edit and Deliver (not while a text field or
///   a native control has the keyboard) · Esc leaves Deliver · ⌘1 ⌘2 ⌘3 and ⌘K are View menu items
///   X reject · U undecided · P keep (auto-advance)       1 / 2 / 3 grade (implies Keep)
///   6 7 8 9 toggle mark · B basket · A auto-advance      G grid · E / Return loupe · Esc grid
///   Loupe: arrows step one frame (← ↑ previous, → ↓ next), as in Lightroom
///   Grid:  arrows move spatially (⇧ extends)
///   Both:  ⌥ ← → previous/next group, ⌥ ↑ ↓ previous/next frame within the group
///   Cull (UX-14): G burst view ↔ grouped grid · burst view: ← → within the burst, ⌥← ⌥→ between
///   bursts (landing on the pick), P / X decide the frame and move to the burst's next undecided
///   frame, then the next burst · grouped grid: ↑ ↓ a burst row at a time
///   K keep the group's suggested best and reject the rest · C compare · ⌫ remove from album
///   Assist (toolbar): Y confirm every suggested decision in view · N dismiss the suggestion here
///   Compare: ← → pick side · Return choose this · Z fit/1:1 · Esc back
///   Masking (loupe): ⇧M brush toolbar on/off (M alone closes it) · O overlay (⇧ colour) · [ ] brush size (⇧ feather) · X invert · ⌫ delete
///   Develop (loupe): S soft proofing on/off · ⇧S gamut warning · \ held shows the original (UX-13) ·
///   M the Masks tool (chips over the photo, the mask list at the top of the panel; UX-16) ·
///   Esc closes the dial, then leaves Heal, then hides the mask chips (`PhotoDial`)
///   Document mode (B5-02, `DocumentKeyMap`): V move · M marquee · Space-drag pan · Tab panels (over the canvas;
///   a focused panel / toolbar view keeps Tab for the key-view loop, B5-21; over such a view ⌫ / ⌦ do
///   nothing and Space presses a focused button once instead of panning, B5-25) ·
///   F screen modes · ⌫ delete layer; no culling key fires. ⌘ shortcuts are Layer / Select / View menu items.
///   Document tools (B5-04, `ToolKeyMap`): V M L W B E S J G C T I H Z (⇧ cycles M / L / W), [ ] size,
///   ⇧[ ⇧] hardness, 0–9 opacity, X swap / D default colours, Return / Esc, ⌫ clears the selection.
///   Channels (B5-08): Q toggles Quick Mask.
///   Vector tools (B5-11): U shapes (⇧ cycles rectangle / ellipse / polygon / line) · P Pen · A Path / Direct
///   Selection (A again or ⇧A cycles, B5-11b); Return finishes a Pen path, Esc cancels a drag or path, ⌫ deletes
///   selected anchors. B5-11b: tool letters also work while a slider or the Layers list has the keyboard.
/// First responders that own their keyboard input. The local monitor must leave their events
/// untouched even when they do not handle a particular key themselves.
@MainActor protocol KeyOwningControl: AnyObject {}

@MainActor
final class KeyRouter {
    private var monitor: Any?
    private let model: AppModel
    private let focusTrace: InspectorFocusTrace?

    init(model: AppModel) {
        self.model = model
        focusTrace = InspectorFocusTrace.configured(arguments: CommandLine.arguments)
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated {
                InspectorFocusTrace.routeEvent(self?.focusTrace, event: e,
                    document: self?.model.viewMode == .document,
                    ownedWindow: self?.model.documents.current?.viewport?.window) {
                    e.type == .keyUp ? (self?.handleKeyUp(e) ?? false) : (self?.handle(e) ?? false)
                }
            }
            return handled ? nil : event
        }
    }

    private func shouldIgnore(_ event: NSEvent) -> Bool {
        if isBusyWindow(event) { return true }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return mods.contains(.command) || mods.contains(.control)
    }

    /// No window, a panel / sheet / modal is up, or a text field or key-owning control has focus.
    private func isBusyWindow(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return true }
        if window is NSPanel || window.attachedSheet != nil || window.sheetParent != nil || NSApp.modalWindow != nil { return true }
        return window.firstResponder is NSText || window.firstResponder is NSTextField || window.firstResponder is KeyOwningControl
    }

    /// ⌘E outside document mode is Library ▸ Edit in Layers (B5-v step 144). It is routed here rather than
    /// left to the menu: the menu's ⌘E is also Layer ▸ Merge Down, and SwiftUI swaps the key equivalent
    /// between the two items when the mode changes; a stale menu item left ⌘E doing nothing in the grid.
    func handleEditInLayers(_ event: NSEvent) -> Bool {
        guard model.viewMode != .document, !model.isReviewing, model.source != .people, !isBusyWindow(event),
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "e" else { return false }
        guard model.documents.opening == nil else { return true }
        model.requestLayeredCopy()
        return true
    }

    /// Space released: the document viewport stops panning. `\` released: the edit comes back (UX-13).
    func handleKeyUp(_ event: NSEvent) -> Bool {
        if event.keyCode == 42, model.showingBefore {
            model.setShowingBefore(false)
            return true
        }
        guard event.keyCode == 49, model.documents.spaceHeld else { return false }
        model.documents.spaceHeld = false
        model.documents.current?.viewport?.cursorDidChange()
        return model.viewMode == .document
    }

    func handle(_ event: NSEvent) -> Bool {
        // A SwiftUI popover does not always take keyboard focus, so the app-level monitor must
        // dismiss it directly on Escape. All other events remain native popover input; none reach
        // the workspace key map while a disclosure is presented.
        if model.loupeDisclosurePresented {
            guard event.keyCode == 53, let dismiss = model.dismissLoupeDisclosure else { return false }
            dismiss()
            model.loupeDisclosurePresented = false
            model.dismissLoupeDisclosure = nil
            return true
        }
        // B5-10c begin: ⌘Return / keypad Enter / Esc reach an active text session whichever view of the
        // document window has the keyboard (e.g. the viewport after a box handle drag).
        if model.viewMode == .document, DocumentText.shared.routeSessionKey(event) { return true }
        // B5-10c end
        if handleEditInLayers(event) { return true }
        // B5-11b: a focused slider, curve or the Layers list does not swallow single-key tool shortcuts.
        if model.viewMode == .document, handleToolLetterOverKeyOwner(event) { return true }
        if shouldIgnore(event) { return false }
        if model.viewMode == .document { return handleDocument(event) }
        // UX-11: Tab shows or hides the panel in Cull, Edit and Deliver (document mode's Tab is above).
        // B5-21 applies here too: a text field (shouldIgnore) or a native control that accepted the
        // keyboard keeps Tab for the key-view loop; ⇧Tab is always the loop.
        if event.keyCode == 48 {
            guard event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty,
                  !Self.controlHasKeyboard(in: event.window) else { return false }
            model.dispatch(.toggleInspector)
            return true
        }
        // UX-11: Deliver covers the Library canvas; Esc returns to Cull and no culling key acts on
        // photos the person cannot see (⌘ shortcuts and the menus still work).
        if model.deliverMode {
            guard event.keyCode == 53 else { return false }
            model.deliverMode = false
            return true
        }
        if model.isReviewing { return handleReview(event) }
        // The People view owns its keys (name fields, Esc); culling keys would act on a hidden photo.
        if model.source == .people && !model.isPhotoEditing { return false }
        // Develop tools receive shortcuts only when a key-owning control is not focused.
        if model.isPhotoEditing {
            // UX-13: `\` held shows the original (released in `handleKeyUp`); Esc closes the dial first.
            if event.keyCode == 42, event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty {
                if !event.isARepeat { model.setShowingBefore(true) }
                return true
            }
            if PhotoDial.shared.model === model, PhotoDial.shared.handleKey(event) { return true }
            if MaskTools.shared.model === model, MaskTools.shared.handleKey(event) { return true }
            if DevelopTools.shared.model === model, DevelopTools.shared.handleKey(event) { return true }
            return handlePhotoEdit(event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shift = mods.contains(.shift)
        let option = mods.contains(.option)
        let loupe = model.viewMode == .loupe
        let comparing = model.viewMode == .compare

        if comparing {
            switch event.keyCode {
            case 36, 76: model.chooseInCompare(); return true                        // Return: choose this
            case 53: model.exitCompare(); return true                                // Esc
            default: break
            }
        }
        switch event.keyCode {
        case 51, 117: model.deletePressed(); return true                          // ⌫ / ⌦
        case 123: model.navigate(.left, groupwise: option, extend: shift); return true
        case 124: model.navigate(.right, groupwise: option, extend: shift); return true
        case 126: model.navigate(.up, groupwise: option, extend: shift); return true
        case 125: model.navigate(.down, groupwise: option, extend: shift); return true
        case 36, 76: model.requestViewMode(loupe ? .grid : .loupe); return true      // Return / Enter
        case 53: if loupe { model.requestViewMode(.grid); return true }; return false  // Esc
        default: break
        }

        guard let ch = event.charactersIgnoringModifiers?.lowercased(), ch.count == 1 else { return false }
        switch ch {
        case "x": model.dispatch(.cull(.reject))
        case "u": model.dispatch(.cull(.undecided))
        case "p": model.dispatch(.cull(.keep))
        case "1", "2", "3": model.dispatch(.cull(.grade(UInt8(ch)!)))
        case "6", "7", "8", "9": model.dispatch(.cull(.mark(UInt8(ch)!)))
        case "b": model.dispatch(.cull(.toggleBasket))
        case "a": model.autoAdvance.toggle(); model.statusMessage = "Auto-advance \(model.autoAdvance ? "on" : "off")"
        case "k": model.keepBestRejectRest()
        case "y": model.assist.confirmAll()
        case "n": model.assist.dismiss(model.targetIDs)
        case "c": comparing ? model.exitCompare() : model.enterCompare()
        case "z" where comparing: model.toggleCompareZoom()
        case "s" where loupe:
            if shift {
                SoftProof.shared.gamutWarning.toggle()
                model.statusMessage = "Gamut warning \(SoftProof.shared.gamutWarning ? "on" : "off")"
            } else {
                SoftProof.shared.toggle()
                model.statusMessage = "Soft proofing \(SoftProof.shared.enabled ? "on" : "off")"
            }
        case "d": model.enterPhotoEdit()
        // UX-14: in Cull, G toggles the burst view and the grouped grid; from the loupe it is the grid.
        case "g": if model.isCullWorkspace { model.toggleCullLayout() } else { model.requestViewMode(.grid) }
        case "e": model.requestViewMode(.loupe)
        default: return false
        }
        return true
    }

    private func handleReview(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: model.backFromReview(); return true
        case 123, 126: model.moveReviewSelection(-1); return true
        case 124, 125: model.moveReviewSelection(1); return true
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "d", "e": model.editReviewedPhoto()
        case "g": model.returnToLibrary(grid: true)
        // Review has no cull/accept-all shortcuts. Each mutation is an explicit row action.
        case "x", "u", "p", "1", "2", "3", "6", "7", "8", "9", "b", "a", "k", "y", "n", "c": break
        default: return false
        }
        return true
    }

    /// Photo Edit has one photo target. Library decision keys never leak into it.
    private func handlePhotoEdit(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        // UX-17: Esc leaves a tool (handled above), never the photo. Lightroom and LightCraft keep
        // you in Develop; the owner lost an edit session to a stray Esc. Review's edit returns.
        case 53: if model.isReviewEditing { model.returnFromPhotoEdit(); return true }; return false
        case 123, 126: model.navigate(.left, groupwise: false, extend: false); return true
        case 124, 125: model.navigate(.right, groupwise: false, extend: false); return true
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "d": model.photoInspectorTab = .develop
        case "m": model.photoInspectorTab = .masks   // the Masks tool took it above when it owns this model
        case "g": model.returnToLibrary(grid: true)
        case "s":
            if event.modifierFlags.contains(.shift) { SoftProof.shared.gamutWarning.toggle() }
            else { SoftProof.shared.toggle() }
        case "x", "u", "p", "1", "2", "3", "6", "7", "8", "9", "b", "a", "k", "y", "n", "c": break
        default: return false
        }
        return true
    }

    /// B5-11b: in document mode a tool letter (U, ⇧U, Z, A …) chooses its tool while a key-owning control
    /// that is not text input has the keyboard (a Properties slider, the curve editor, the Layers list:
    /// their own keys are arrows, Return / Esc and ⌫). Text fields and the Type tool's input keep letters.
    private func handleToolLetterOverKeyOwner(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let window = event.window, !(window is NSPanel), window.attachedSheet == nil,
              window.sheetParent == nil, NSApp.modalWindow == nil,
              let owner = window.firstResponder, owner is KeyOwningControl, !(owner is TextInputView),
              let doc = model.documents.current else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.intersection([.command, .control, .option]).isEmpty else { return false }
        guard case .tool(let t)? = ToolKeyMap.action(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? "",
                                                     mods: flags.contains(.shift) ? .shift : [], current: doc.tool) else { return false }
        if DocumentTools.shared.document === doc {
            DocumentTools.shared.select(t)
        } else {
            doc.tool = t
            doc.viewport?.cursorDidChange()
        }
        return true
    }

    /// B5-21: a view other than the canvas has the keyboard: a native control of the inspector, a panel or
    /// the toolbar (a Layers eye button, the sidebar toggle) or a SwiftUI control's focus proxy under Full
    /// Keyboard Access. Only something that accepted first responder gets here, so a click on empty panel
    /// space leaves the canvas (or nothing) focused. Hidden, invisible or detached responders do not count
    /// (review B1: the Library grid stays attached at opacity 0 behind document mode).
    static func panelViewHasKeyboard(in window: NSWindow?) -> Bool {
        guard let window, let view = window.firstResponder as? NSView, view.window === window,
              view !== window.contentView, !isStrayResponder(view) else { return false }
        var ancestor: NSView? = view
        while let v = ancestor {
            if v is DocumentViewportView { return false }
            ancestor = v.superview
        }
        return true
    }

    /// UX-11: outside document mode, Tab toggles the panel unless a native control (a button, slider or
    /// pop-up of the inspector or toolbar) or a SwiftUI focus proxy under Full Keyboard Access has the
    /// keyboard; the canvas views (grid, loupe, hosting views) are not controls.
    static func controlHasKeyboard(in window: NSWindow?) -> Bool {
        guard let window, let view = window.firstResponder as? NSView, view.window === window, !isStrayResponder(view) else { return false }
        return view is NSControl || String(describing: type(of: view)).contains("KeyViewProxy")
    }

    /// A first responder nobody can see in document mode: hidden, under an alpha-0 ancestor, or the
    /// Library grid / filmstrip (kept alive, invisible, behind the document view).
    static func isStrayResponder(_ view: NSView) -> Bool {
        if view.isHiddenOrHasHiddenAncestor { return true }
        var ancestor: NSView? = view
        while let v = ancestor {
            if v is ThumbnailCollectionView || v.alphaValue <= 0 || (v.layer?.opacity ?? 1) <= 0 { return true }
            ancestor = v.superview
        }
        return false
    }

    /// B5-25: ⌫ / ⌦ and Space while a panel / toolbar view has the keyboard (`panelViewHasKeyboard`).
    /// ⌫ / ⌦ are consumed and do nothing: left alone they would climb the responder chain from a Layers eye
    /// button to `LayersOutlineView` and delete the selected layer. Space presses a focused `NSButton` once
    /// (key repeat ignored, as the B5-16 Dither checkbox and History buttons do) and never starts a canvas pan;
    /// over another focused view (a SwiftUI control's focus proxy) the first Space goes to that view and
    /// repeats are dropped. Returns nil for every other key or when the canvas / nothing has the keyboard.
    static func panelViewKey(_ event: NSEvent) -> Bool? {
        guard event.type == .keyDown, [51, 117, 49].contains(event.keyCode),
              panelViewHasKeyboard(in: event.window), let view = event.window?.firstResponder as? NSView else { return nil }
        if event.keyCode != 49 { return true }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return nil }
        if let button = view as? NSButton {
            if button.isEnabled, !event.isARepeat { button.performClick(nil) }
            return true
        }
        return event.isARepeat
    }

    /// Document mode: only the document key map; culling, develop and mask keys never fire here.
    private func handleDocument(_ event: NSEvent) -> Bool {
        // B5-21: Tab / ⇧Tab walk the native key-view loop while a panel view has the keyboard; Tab shows
        // or hides the panels only over the canvas or with nothing focused.
        if event.keyCode == 48, Self.panelViewHasKeyboard(in: event.window) { return false }
        // B5-25: ⌫ / ⌦ and Space over a focused panel / toolbar view (the Layers list and sliders own their
        // keys and never get here) must not act on the document.
        if let consumed = Self.panelViewKey(event) { return consumed }
        // WP B5-04: tool letters (⇧ cycles a group), [ ] / ⇧[ ⇧] brush size and hardness, 0–9 opacity,
        // X / D colours, Return / Esc (transform, polygon lasso), ⌫ clears a pixel selection.
        if DocumentTools.shared.handleKey(event) { return true }
        // B5-08 begin: Q toggles Quick Mask (a temporary channel that becomes the selection on exit).
        if event.charactersIgnoringModifiers?.lowercased() == "q",
           event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
           model.documents.current != nil {
            DocumentChannels.shared.toggleQuickMask()
            return true
        }
        // B5-08 end
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: DocumentKeyMap.Mods = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.option) { mods.insert(.option) }
        guard let action = DocumentKeyMap.action(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? "",
                                                 mods: mods) else { return false }
        let docs = model.documents
        switch action {
        case .tool(let t):
            docs.current?.tool = t
            docs.current?.viewport?.cursorDidChange()
            DocumentTools.shared.publishHint()   // B5-11b
        case .panHold:
            if !docs.spaceHeld {
                docs.spaceHeld = true
                docs.current?.viewport?.cursorDidChange()
            }
        case .togglePanels:
            docs.togglePanels()
        case .cycleScreenMode: docs.cycleScreenMode()
        case .deleteLayer: docs.current?.deleteSelection()
        default: return false   // ⌘ actions are menu items
        }
        return true
    }
}
