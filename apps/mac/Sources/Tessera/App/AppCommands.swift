import TesseraCore
import SwiftUI

/// Menu bar. Single-key culling shortcuts are handled by `KeyRouter`, not bound as key
/// equivalents, so they never fire while typing in a field; docs/shortcuts.md lists them. Titles
/// never carry a shortcut in parentheses (SPEC §7): a chord goes in the key-equivalent column or
/// nowhere.
struct AppCommands: Commands {
    let model: AppModel
    @AppStorage(AppearancePreference.defaultsKey) private var appearance = AppearancePreference.default.rawValue

    private var docMode: Bool { model.viewMode == .document }
    private var docs: DocumentWorkspace { model.documents }
    private var doc: DocumentController? { docMode ? docs.current : nil }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            // Layered documents (WP B5-02).
            Group {
                Button("New Document…") { docs.showNewDocument = true }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Open Document…") { docs.presentOpen() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            StackFileMenuItems(stack: .shared)   // B5-19: File ▸ Automate ▸ Photomerge…
            Divider()
            Button("Open Folder…") { model.presentOpenPanel() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Browse Read-Only Folder…") { model.mountedSource.choose(from: model.mainWindow) }
                .disabled(model.mountedSource.isPresented)
            Menu("Open Recent") {
                ForEach(model.recentFolders, id: \.self) { url in
                    Button(url.path) { model.openFolder(url) }
                }
            }
            .disabled(model.recentFolders.isEmpty)
            Divider()
            Button("Import Lightroom Catalog…") { model.presentLightroomImport() }
                .shortcut(!docMode, "i", [.command, .shift])   // ⇧⌘I is Select ▸ Inverse in document mode (B5-04)
                .disabled(model.lightroomImport.isRunning)
            Divider()
            Button(model.tether.showPanel ? "Hide Tethered Capture" : "Tethered Capture…") { model.tether.togglePanel() }
            Button("Capture") { model.tether.capture() }
                .disabled(model.isCachedPreviewLibrary)
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Divider()
            Button("Export…") { model.presentExport() }
                .shortcut(!docMode, "e", [.command, .shift])
                .disabled(model.exporter.isRunning || docMode)
        }
        CommandGroup(replacing: .printItem) {
            Button("Page Setup…") { model.printing.pageSetup() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Print…") { model.presentPrint() }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(model.printing.isRunning)
        }
        // Always enabled: SwiftUI can leave a stale disabled state on menu items, which would
        // swallow ⌘Z. The engine's session is the source of truth and reports "Nothing to undo".
        // ⌘Z follows the last kind of change: develop edits go to the develop session's history,
        // culling to the cull session's. In the People view it replays people edits, titled with
        // the engine's description ("Undo Merge People").
        CommandGroup(replacing: .undoRedo) {
            Button(model.undoMenuTitle) { model.dispatch(.undo) }
                .keyboardShortcut("z", modifiers: .command)
            Button(model.redoMenuTitle) { model.dispatch(.redo) }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .pasteboard) {
            Button(docMode ? "Select All" : "Select All Images") { model.selectAll() }
                .keyboardShortcut("a", modifiers: .command)
        }
        CommandGroup(before: .sidebar) {
            // UX-11: the three modes of the shell (the toolbar's segmented control) and the agent field.
            Button("Cull") { model.dispatch(.mode(.cull)) }
                .shortcut(!docMode, "1", .command)
                .disabled(docMode)
            Button("Edit") { model.dispatch(.mode(.edit)) }
                .shortcut(!docMode, "2", .command)
                .disabled(docMode || !(model.canEnterPhotoEdit || model.isPhotoEditing))
            Button("Deliver") { model.dispatch(.mode(.deliver)) }
                .shortcut(!docMode, "3", .command)
                .disabled(docMode)
            Button("Review") { model.enterReview() }
                .disabled(docMode)
            Divider()
            Button("Ask the Agent") { model.focusAgentField() }
                .shortcut(!docMode, "k", .command)
                .disabled(docMode)
            Divider()
            Button(model.isReviewEditing ? "Back to Review" : "Back to Library") {
                if model.isPhotoEditing { model.returnFromPhotoEdit() } else { model.returnToLibrary() }
            }
                .disabled(!model.isPhotoEditing && !model.isReviewing)
            Divider()
            // ⌘1 / ⌘2 / ⌘3 are the shell modes above; ⌥⌘1 / 2 / 3 pick the Cull view (G / E / C still route).
            Button("Grid") { model.dispatch(.libraryView(.grid)) }
                .shortcut(!docMode, "1", [.command, .option])
            Button("Loupe") { model.dispatch(.libraryView(.loupe)) }
                .shortcut(!docMode, "2", [.command, .option])
            Button("Compare") { model.requestLibraryCompare() }
                .shortcut(!docMode, "3", [.command, .option])
            Button("Layered Documents") { model.requestViewMode(.document) }
            Divider()
            Group {
            Button("Zoom In") { doc?.viewport?.zoomIn() }
                .shortcut(docMode, "=", .command)
                .disabled(doc == nil)
            Button("Zoom Out") { doc?.viewport?.zoomOut() }
                .shortcut(docMode, "-", .command)
                .disabled(doc == nil)
            Button("Fit on Screen") { doc?.viewport?.zoomToFit() }
                .shortcut(docMode, "0", .command)
                .disabled(doc == nil)
            Button("100 %") { doc?.viewport?.zoomActual() }
                .shortcut(docMode, "1", .command)
                .disabled(doc == nil)
            Button(docs.panelsHidden ? "Show Panels" : "Hide Panels") { docs.togglePanels() }
                .disabled(!docMode)
            Button("Cycle Screen Mode") { docs.cycleScreenMode() }
                .disabled(!docMode)
            }
            Divider()
            Button(model.showInspector ? "Hide Inspector" : "Show Inspector") { model.dispatch(.toggleInspector) }
                .keyboardShortcut("i", modifiers: [.command, .option])
            // UX-11: the source sidebar is hidden by default (its content is the toolbar's folder popover).
            Button(model.librarySidebarShown ? "Hide Library Sidebar" : "Show Library Sidebar") { model.toggleLibrarySidebar() }
                .disabled(docMode || model.isPhotoEditing || model.isReviewing)
            // UX-16: off by default; the burst strip is Cull's strip and Edit moves with ← →.
            Toggle("Filmstrip", isOn: Binding(get: { model.showFilmstrip }, set: { model.showFilmstrip = $0 }))
                .keyboardShortcut("f", modifiers: [.command, .option])
            // UX-16: search left the toolbar (⌘F drops it under the toolbar in Cull) and so did the
            // thumbnail size slider (this submenu and a pinch on the grid).
            Button(model.showSearch ? "Hide Search" : "Search") { model.toggleSearch() }
                .shortcut(!docMode, "f", .command)
                .disabled(docMode || model.isPhotoEditing || model.deliverMode)
            Menu("Thumbnail Size") {
                Button("Larger") { model.stepThumbnailSize(1) }
                    .shortcut(!docMode, "=", .command)
                Button("Smaller") { model.stepThumbnailSize(-1) }
                    .shortcut(!docMode, "-", .command)
            }
            .disabled(docMode || model.isPhotoEditing)
            Picker("Appearance", selection: Binding(get: { appearance }, set: { new in
                appearance = new
                AppearancePreference(rawValue: new)?.apply()
            })) {
                ForEach(AppearancePreference.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Divider()
        }
        CommandMenu("Cull") {
            Group {
            Button("Reject") { model.dispatch(.cull(.reject)) }
            Button("Undecided") { model.dispatch(.cull(.undecided)) }
            Button("Keep") { model.dispatch(.cull(.keep)) }
            Divider()
            Button("Grade 1 · Keep") { model.dispatch(.cull(.grade(1))) }
            Button("Grade 2 · Good") { model.dispatch(.cull(.grade(2))) }
            Button("Grade 3 · Best") { model.dispatch(.cull(.grade(3))) }
            Divider()
            ForEach([UInt8(6), 7, 8, 9], id: \.self) { m in
                Button("Mark \(m): \(MarkStyle.name(m))") { model.dispatch(.cull(.mark(m))) }
            }
            Button("Add to / Remove from \(model.basketTarget)") { model.dispatch(.cull(.toggleBasket)) }
            Menu("Basket Target: \(model.basketTarget)") {
                ForEach(model.albums) { album in
                    Toggle(album.name, isOn: Binding(get: { album.name == model.basketTarget },
                                                     set: { if $0 { model.setBasketTarget(album.name) } }))
                }
                Divider()
                Button("New Album…") { model.promptNewBasketTarget() }
            }
            Divider()
            Button("Keep Best, Reject Rest of Group") { model.keepBestRejectRest() }
            Button("Defect Sweep…") { model.showDefectSweep = true }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Divider()
            Toggle("Assist", isOn: Binding(get: { model.assist.enabled }, set: { model.assist.setEnabled($0) }))
                .keyboardShortcut("a", modifiers: [.command, .option])
            Picker("Assist Mode", selection: Binding(get: { model.agent.preferences.assistAutomated },
                                                     set: { model.assist.setAutomated($0) })) {
                Text("Suggest Decisions to Confirm (Automated)").tag(true)
                Text("Predictions and Order Only (Assisted)").tag(false)
            }
            Toggle("Sort by Keep Confidence", isOn: Binding(get: { model.assist.sortByConfidence },
                                                             set: { model.assist.sortByConfidence = $0 }))
            Button("Confirm All Visible Suggestions (\(model.assist.suggestionCount))") { model.assist.confirmAll() }
                .disabled(!model.assist.enabled)
            Button("Dismiss Suggestion") { model.assist.dismiss(model.targetIDs) }
                .disabled(!model.assist.enabled)
            Button("Analyze Shoot Again") { model.assist.analyze(faces: false, force: true, title: "Measuring sharpness and exposure for culling") }
                .disabled(!model.isEngineBacked || model.assist.isRunning)
            Button("Analyze Faces") { model.assist.analyze(faces: true, force: false, title: "Finding faces") }
                .disabled(!model.isEngineBacked || model.assist.isRunning)
            Button("Clear Person Filter") { model.assist.clearPersonFilter() }
                .disabled(model.assist.personFilter == nil)
            Divider()
            // The plain and ⌥ arrows route through KeyRouter (loupe / grid); ⌥⌘ is the menu chord.
            Button("Next Group") { model.navigate(.right, groupwise: true, extend: false) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Previous Group") { model.navigate(.left, groupwise: true, extend: false) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Next Frame in Group") { model.navigate(.down, groupwise: true, extend: false) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Button("Previous Frame in Group") { model.navigate(.up, groupwise: true, extend: false) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Divider()
            Toggle("Auto-Advance", isOn: Binding(get: { model.autoAdvance }, set: { model.autoAdvance = $0 }))
            Divider()
            Button("Remove from Album") { model.deletePressed() }
            Button("Delete from Disk…") { model.confirmDeleteFromDisk() }
                .keyboardShortcut(.delete, modifiers: .command)
            }
            .disabled(model.isPhotoEditing || model.isReviewing || docMode || model.source == .people || model.isCachedPreviewLibrary)
        }
        documentMenus
        Group {   // M2-50: Library + Photo as one builder item (the builder takes at most 10)
        CommandMenu("Library") {
            SmartPreviewMenu(model: model)
            Divider()
            Button("Open in Layers…") { model.requestLayeredCopy() }
                .shortcut(!docMode, "e", .command)
                .disabled(docMode || model.isReviewing || model.focusedItem == nil)
            Divider()
            Group {
            Button("New Album…") { model.collections.newAlbum() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Album Group…") { model.collections.newGroup() }
            Button("New Smart Album…") { model.collections.newSmartAlbum() }
                .keyboardShortcut("n", modifiers: [.command, .option, .shift])
            Divider()
            Button("Save Filter as Smart Album…") { model.collections.saveFilterAsSmartAlbum() }
            Button("Clear Filter") { model.clearLibraryFilters() }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            Button("Show Photos Not in Any Album") { model.setSource(.notInAlbum) }
            Button("Show People") { model.setSource(.people) }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(!model.isEngineBacked)
            // UX-16: was a toolbar button in the People view.
            Button("Merge Selected People") { Task { await model.people.mergeSelection(); model.peopleDidChange() } }
                .disabled(model.source != .people || !model.people.canMerge || model.people.detailID != nil)
            Divider()
            Button("Suggest Keywords for Selection") { model.collections.understanding.suggestForSelection() }
                .keyboardShortcut("k", modifiers: [.command, .option])
                .disabled(!model.collections.understanding.isAvailable)
            Button("Detect Text in Selection") { model.collections.understanding.detectText() }
                .disabled(!model.collections.understanding.isAvailable)
            }.disabled(model.isCachedPreviewLibrary)
        }
        // M2-50 begin: Photo ▸ Photo Merge / Enhance
        CommandMenu("Photo") { PhotoMenuItems(model: model).disabled(model.isCachedPreviewLibrary) }
        }
        // M2-50 end
        CommandMenu("Develop") {
            Button("Auto Edit…") { model.agent.present() }
                .shortcut(!docMode, "a", [.command, .shift])   // B5-18: ⇧⌘A is Camera Raw Filter… in documents
                .disabled(model.agent.isRunning || model.isCachedPreviewLibrary)
            Button("Agent Review") { model.enterReview() }
                .disabled(docMode)
            // UX-16 (item 30): the agent's re-run has its own command and key; ⇧⌘Z stays the
            // develop history's Redo while a photo is open.
            Button(AppModel.agentRerunTitle) { model.rerunAgentInstruction() }
                .shortcut(!docMode, "r", [.command, .shift, .option])   // = AppModel.agentRerunShortcut
                .disabled(docMode || !model.canRerunAgentInstruction)
            Divider()
            Button("Reset All Settings") { model.resetDevelop() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("New Snapshot…") { model.promptSnapshot() }
                .shortcut(!docMode, "s", [.command, .shift])
            Menu("Restore Snapshot") {
                ForEach(model.developHistory?.snapshots ?? [], id: \.self) { name in
                    Button(name) { model.restoreSnapshot(name) }
                }
            }
            .disabled((model.developHistory?.snapshots ?? []).isEmpty)
            Divider()
            Toggle("Soft Proofing", isOn: Binding(get: { SoftProof.shared.enabled },
                                                          set: { _ in SoftProof.shared.toggle() }))
            Toggle("Gamut Warning", isOn: Binding(get: { SoftProof.shared.gamutWarning },
                                                            set: { SoftProof.shared.gamutWarning = $0 }))
        }
        CommandMenu("Debug") {
            // Engine readouts in the status bar (render timing, the open summary's counts and
            // scan time) are off unless this is on (SPEC §7).
            Toggle("Show Engine Readouts", isOn: Binding(get: { model.showRenderReadout },
                                                         set: { model.showRenderReadout = $0 }))
                .keyboardShortcut("t", modifiers: [.command, .option])
            Divider()
            if StubLibraryDiagnostics.isEnabled {
                Button("Load 20,000 Stub Items") { model.loadStubItems(count: 20_000) }
                    .shortcut(!docMode, "n", [.command, .shift])
            }
            Button("Run Grid Scroll Benchmark") { model.requestScrollBenchmark() }
                .shortcut(!docMode, "b", [.command, .shift])   // ⇧⌘B is Image ▸ Auto Color in document mode (B5-06)
        }
    }

    /// Save items, Layer and Select (document mode, WP B5-02).
    @CommandsBuilder private var documentMenus: some Commands {
        // Close / Save / Save As / Export Flat: ⌘W closes the current document in document mode
        // (asking to save), the window otherwise.
        CommandGroup(replacing: .saveItem) {
            Button(docMode && docs.current != nil ? "Close Document" : "Close") { docs.closeCommand() }
                .keyboardShortcut("w", modifiers: .command)
            Button("Save") { docs.save() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(doc == nil)
            Button("Save As…") { docs.saveAs() }
                .shortcut(docMode, "s", [.command, .shift])
                .disabled(doc == nil)
            Button("Export Flat…") { docs.showExportFlat = true }
                .shortcut(docMode, "e", [.command, .shift])
                .disabled(doc == nil)
            // B5-12: PSD refuses native-only transform / smart filter stacks; this copy rasterizes them.
            Button("Save Rasterized PSD Copy…") { if let doc { DocumentTransforms.shared.saveRasterizedPSD(doc) } }
                .disabled(doc == nil || DocumentTransforms.shared.isCopying(doc))
            Button("Cancel Rasterized PSD Copy") { if let doc { DocumentTransforms.shared.cancelCopy(doc) } }
                .disabled(!DocumentTransforms.shared.isCopying(doc))
            let _ = TransformSelfTest.startIfRequested(docs)   // --transform-selftest=<dir>
        }
        CommandMenu("Layer") { LayerMenu(doc: doc) }
        // Image ▸ Adjustments and Filter (WP B5-05).
        CommandMenu("Image") { ImageMenu(doc: doc, filters: docs.filters) }
        CommandMenu("Filter") { FilterMenu(doc: doc, filters: docs.filters) }
        CommandMenu("Select") {
            // WP B5-04: selection commands and tools (Tools/ToolsMenus.swift).
            SelectMenuItems(doc: doc, docMode: docMode)
            Button("Move") { DocumentTools.shared.select(.move) }
                .disabled(doc == nil)
        }
        // WP B5-04: Edit ▸ Fill…, Clear, Free Transform (⌘T), Transform ▸ (document mode).
        CommandGroup(after: .pasteboard) {
            if docMode {
                Divider()
                EditToolsMenuItems(doc: doc, docMode: docMode)
                // B5-09 begin
                RetouchEditMenuItems(doc: doc)
                // B5-09 end
                StackEditMenuItems(stack: .shared)   // B5-19: Auto-Align / Auto-Blend Layers…
            }
        }
    }
}

/// Layer menu (document mode, WP B5-02). The Layers panel's context menu mirrors it.
struct LayerMenu: View {
    let doc: DocumentController?

    var body: some View {
        let primary = doc?.primary
        let on = doc != nil
        Menu("New") {
            Button("Layer") { doc?.addLayer(.pixel) }
                .shortcut(doc != nil, "n", [.command, .shift])
            Button("Group") { doc?.addLayer(.group(mode: .passThrough)) }
            Menu("Adjustment Layer") {
                // Photoshop's order and groups, then the native-only kinds (WP B5-06).
                ForEach(Array(AdjustmentModel.Kind.layerMenuSections.enumerated()), id: \.offset) { i, section in
                    if i > 0 { Divider() }
                    ForEach(section) { k in Button(k.title) { doc?.addAdjustment(k) } }
                }
            }
            Menu("Fill Layer") {
                ForEach(FillModel.Kind.allCases) { k in Button(k.title) { doc?.addFill(k) } }
            }
        }
        .disabled(!on)
        Button("Duplicate Layer") { doc?.duplicateSelection() }
            .keyboardShortcut("j", modifiers: .command)
            .disabled(primary == nil)
        Button("Delete Layer") { doc?.deleteSelection() }
            .disabled(primary == nil)
        Button("Rename Layer…") { doc?.report?("Double-click the layer name in the Layers panel to rename it") }
            .disabled(primary == nil)
        Divider()
        Button("Group Layers") { doc?.groupSelection() }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(!on)
        Button("Ungroup Layers") { doc?.ungroupSelection() }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(primary?.kind != .group)
        Button(primary?.clipped == true ? "Release Clipping Mask" : "Create Clipping Mask") { doc?.toggleClipping() }
            .keyboardShortcut("g", modifiers: [.command, .option])
            .disabled(primary == nil)
        Divider()
        Menu("Layer Mask") {
            Button("Reveal All") { doc?.addMask(.revealAll) }
                .disabled(primary == nil || primary?.hasMask == true)
            Button("Hide All") { doc?.addMask(.hideAll) }
                .disabled(primary == nil || primary?.hasMask == true)
            Button("From Selection") { doc?.addMask(.fromSelection) }
                .disabled(primary == nil || primary?.hasMask == true || doc?.marquee == nil)
            Divider()
            Button("Delete") { doc?.deleteMask() }
                .disabled(primary?.hasMask != true)
            Button(primary?.hasMask == true && primary?.maskEnabled == false ? "Enable" : "Disable") { doc?.toggleMaskEnabled() }
                .disabled(primary?.hasMask != true)
        }
        .disabled(!on)
        // B5-07 begin
        LayerStyleMenu(doc: doc)
        // B5-07 end
        // B5-10 begin: Layer ▸ Rasterize ▸ Type (one node; undo restores the editable text).
        Divider()
        Button("Convert Text to Pixels") { if let doc { DocumentText.shared.convertToPixels(doc) } }
            .disabled(primary?.kind != .text)
        // B5-10 end
        // B5-11 begin: vector masks, path operations and rasterizing shapes.
        Menu("Vector Mask") {
            Button("Reveal All") { DocumentVector.shared.addVectorMask(fromSelection: false) }
            Button("Current Selection") { DocumentVector.shared.addVectorMask(fromSelection: true) }
                .disabled(doc?.marquee == nil)
            Divider()
            Button("Delete") { DocumentVector.shared.deleteVectorMask() }
        }
        .disabled(primary == nil)
        Menu("Combine Shapes") {
            ForEach(ShapeOperation.allCases) { op in Button(op.title) { DocumentVector.shared.combineSelected(op) } }
        }
        .disabled(!DocumentVector.shared.canCombine)
        Button("Rasterize Shape") { DocumentVector.shared.convertToPixels() }
            .disabled(primary?.kind != .shape)
        // B5-11 end
        Divider()
        Button("Merge Down") { doc?.mergeDown() }
            .shortcut(doc != nil, "e", .command)   // ⌘E is Edit in Layers outside document mode (B5-06)
            .disabled(primary == nil)
        Button("Flatten Image") { doc?.flatten() }
            .disabled(!on)
    }
}

extension View {
    /// A keyboard shortcut only while `enabled` (⌘E is Edit in Layers in the library and Merge
    /// Down in document mode; ⇧⌘S is New Snapshot in develop and Save As in document mode).
    func shortcut(_ enabled: Bool, _ key: KeyEquivalent, _ modifiers: EventModifiers) -> some View {
        keyboardShortcut(enabled ? KeyboardShortcut(key, modifiers: modifiers) : nil)
    }
}
