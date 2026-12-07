import AppKit
import Observation
import SwiftUI
import TesseraCore
import struct TesseraFFI.FolderHandle
import struct TesseraFFI.HistoryState
import struct TesseraFFI.QueueDelta
import struct TesseraFFI.SearchResult

enum ViewMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case loupe = "Loupe"
    case compare = "Compare"
    case review = "Review"
    /// Layered documents (WP B5-02): viewport, Layers, Properties and History.
    case document = "Document"
    var id: String { rawValue }
}

/// Sidebar sources. Filters are applied when chosen, not live, so decided frames do not vanish mid-cull.
enum LibrarySource: Hashable, Sendable {
    case all
    case album(String)
    case decision(Decision)
    case mark(UInt8)
    /// Derived status: in no album of library.json.
    case notInAlbum
    case smartAlbum(id: Int64, name: String)
    /// Every photo in the group's albums (and nested groups).
    case group(id: Int64, name: String)
    /// The People view (WP M2-40): person tiles over the grid; the photo list stays All Photos.
    case people

    var title: String {
        switch self {
        case .all: "All Photos"
        case .album(let name): name
        case .notInAlbum: "Not in Any Album"
        case .people: "People"
        case .smartAlbum(_, let name), .group(_, let name): name
        case .decision(.keep): "Keeps"
        case .decision(.reject): "Rejects"
        case .decision(.undecided): "Undecided"
        case .mark(let m): MarkStyle.name(m)
        }
    }
}

/// Two frames side by side (docs/06 §3 "Compare"). `active` is 0 (left) or 1 (right).
struct ComparePair: Equatable {
    var ids: [Int]
    var active = 0
    /// Incremented by Z; the compare view toggles fit ↔ 1:1 on change.
    var zoomToggles = 0
    var activeID: Int { ids[active] }
    var otherID: Int { ids[1 - active] }
}

/// Non-modal, auto-dismissing notice. Undoable actions offer an Undo button.
struct Toast: Identifiable, Equatable {
    let id = UUID()
    var message: String
    var undoable: Bool
    /// Extra lines under the message (export failures), shown longer.
    var details: [String] = []
}

/// AppKit views (grid, filmstrip, loupe) observe the model through this protocol instead of SwiftUI
/// observation, so per-item changes on 20k items never invalidate SwiftUI view bodies.
@MainActor protocol LibraryObserver: AnyObject {
    func libraryDidReload()
    /// The library changed in place (catalog change feed: tethered frames, imports, rescans):
    /// `visible` moved from `change.oldKeys` to `change.newKeys`; item ids moved per `change.remap`.
    /// Selection, filters and history are kept; views update without a reload.
    func libraryDidUpdate(_ change: VisibleChange)
    /// `positions` index into `AppModel.visible`.
    func itemsDidChange(_ positions: IndexSet)
    func selectionDidChange(scrollToFocus: Bool)
    func thumbnailSizeDidChange()
    /// UX-14: Cull switched between the burst view and the grouped grid.
    func cullLayoutDidChange()
    func workspaceWillEnterPhotoEdit()
    func workspaceWillEnterReview()
    func workspaceWillLeavePhotoEdit()
    func workspaceDidReturnToLibrary()
    /// The items' previews changed (a saved edit); cells should request them again.
    func thumbnailsDidChange(_ positions: IndexSet)
    /// `AppModel.develop` was opened, replaced or closed.
    func developDidChange()
    /// The engine finished a level into one of the session's surfaces (hot path, main actor).
    func developDidRender(_ frame: DevelopFrame, controller: DevelopController)
}

/// See `LibraryObserver.libraryDidUpdate`.
struct VisibleChange {
    /// Engine image ids of `AppModel.visible`, before and after.
    let oldKeys: [String]
    let newKeys: [String]
    /// New positions whose cells show changed state (decision, badges, group).
    let changed: IndexSet
    /// New positions whose thumbnails must be requested again (recipe or file changed).
    let thumbnails: IndexSet
    /// Old item id → new item id (nil: the photo left the library).
    let remap: (Int) -> Int?
}

extension LibraryObserver {
    func libraryDidUpdate(_ change: VisibleChange) {}
    func thumbnailSizeDidChange() {}
    func cullLayoutDidChange() {}
    func workspaceWillEnterPhotoEdit() {}
    func workspaceWillEnterReview() {}
    func workspaceWillLeavePhotoEdit() {}
    func workspaceDidReturnToLibrary() {}
    func thumbnailsDidChange(_ positions: IndexSet) {}
    func developDidChange() {}
    func developDidRender(_ frame: DevelopFrame, controller: DevelopController) {}
}

/// State of the develop session for the focused image, for the inspector.
enum DevelopStatus: Equatable {
    case none
    case loading
    case ready
    case unavailable(String)
}

/// Which history ⌘Z addresses: the last kind of change the user made.
private enum UndoDomain { case cull, develop }

@MainActor @Observable
final class AppModel {
    typealias DevelopControllerOpener = @MainActor (EngineImageReference, Int) async throws -> DevelopController

    static let shared = AppModel()

    // MARK: Observed summary state (SwiftUI)

    private(set) var library: any PhotoLibrary = StubLibrary.empty
    private(set) var isLoading = false
    private(set) var counts = CullStore.Counts()
    private(set) var focusedItem: PhotoItem?
    private(set) var focusedState = CullState()
    private(set) var focusedStatus = ItemStatus()
    private(set) var focusedIsBest = false
    private(set) var focusedPosition: Int?
    private(set) var selectionCount = 0
    private(set) var source: LibrarySource = .all
    private(set) var visibleCount = 0
    private(set) var recentFolders: [URL] = []
    /// CS-1: every root the index remembers, by volume; detached ones list as "not attached".
    private(set) var libraryRoots: [LibraryRoot] = []
    /// A detached root the person asked to open: it opens when its volume mounts.
    private(set) var pendingMountOpen: LibraryRoot?
    @ObservationIgnored private var mountWatcher: VolumeMountWatcher?
    private(set) var canUndo = false
    private(set) var canRedo = false
    private(set) var basketTarget = EngineLibrary.defaultBasketTarget
    private(set) var albums: [AlbumSummary] = []
    private(set) var isEngineBacked = false
    private(set) var compare: ComparePair? {
        // The inspector and status bar follow the active side.
        didSet { if !relinking, let id = compare?.activeID, id != oldValue?.activeID { select(id: id) } }
    }
    var toast: Toast?
    var showDefectSweep = false
    /// File ▸ Import Lightroom Catalog… (sheet; the import itself runs non-modally).
    let lightroomImport = LightroomImportController()
    var showLightroomImport = false
    /// File ▸ Export… and File ▸ Print… (WP M2-20; see AppModel+Output.swift).
    let exporter = ExportController()
    var showExport = false
    let printing = PrintController()
    var showPrint = false
    /// Albums, groups, smart albums, the filter bar, keywords and metadata (library.json).
    let collections = LibraryModel()
    /// Assisted culling: real signals, learner suggestions, faces and people (WP M3-11).
    let assist = AssistController()
    /// People view, naming, merge / split and the Person facet (WP M2-40).
    let people = PeopleModel()
    /// Thumbnails behind the People view's face crops.
    let faceThumbnails = FaceThumbnails()
    /// Auto Edit, Settings ▸ AI and the agent's review queue (WP M3-11).
    let agent: AgentController
    /// Account-resident state in the iCloud container: preferences, keywords, style profile and
    /// learner, people names, drives (CS-2). Started after launch; inert until then.
    let sync: AccountSync
    var showAutoEdit = false
    // M2-50 begin: Photo ▸ Photo Merge / Enhance (Photo/AppModel+Photo.swift)
    let photoJobs = PhotoJobController()
    // M2-50 end
    /// File ▸ Tethered Capture… (WP M3-12b): the docked Tether panel and its session.
    let tether = TetherController()
    /// Layered documents (WP B5-02): open documents, tabs, New / Open / Save.
    let documents = DocumentWorkspace()
    private(set) var photoEditing = false
    var reviewNavigation = ReviewNavigationState()
    @ObservationIgnored private var explicitEditKey: String?
    private(set) var editingFromReview = false
    var photoInspectorTab: PhotoInspectorTab = .develop
    var layeredCopyRequest: LayeredCopyRequest?
    @ObservationIgnored private var pendingLayeredCopyRequestID: UUID?
    @ObservationIgnored private var layeredCopyStatusOwner: UUID?
    @ObservationIgnored private var workspaceTransition = false
    @ObservationIgnored private var libraryReturnState: LibraryReturnState?
    private struct LibraryReturnState {
        let selection: WorkspaceSelectionBookmark
        let view: ViewMode
        let compareKeys: [String]?
        let compareActive: Int
        let compareZoom: Int
        let modeBeforeCompare: ViewMode
        let sidebarVisibility: NavigationSplitViewVisibility
        let inspectorVisible: Bool
    }

    @ObservationIgnored private var savedNavigationIntent: UUID?
    @ObservationIgnored private var committingSavedNavigation = false
    @ObservationIgnored private var revertingViewMode = false
    private final class PendingFilterDraft {
        let owner: EngineLibrary?
        let generation: Int
        var filter: LibraryFilter
        var personFacet: Set<String>

        init(owner: EngineLibrary?, generation: Int, filter: LibraryFilter,
             personFacet: Set<String>) {
            self.owner = owner
            self.generation = generation
            self.filter = filter
            self.personFacet = personFacet
        }
    }
    private struct BlockedSavedNavigation {
        let intent: UUID
        let owner: EngineLibrary?
        let generation: Int
        let folderRequestID: UUID?
        let filterDraft: PendingFilterDraft?
        let commit: @MainActor () -> Void
    }
    @ObservationIgnored private var blockedSavedNavigation: BlockedSavedNavigation?
    @ObservationIgnored private var navigationCloseGateID: UUID?
    @ObservationIgnored private var navigationClosePending: BlockedSavedNavigation?
    @ObservationIgnored private var currentFolderRequestID: UUID?
    @ObservationIgnored private var folderCallbacks: [UUID: @MainActor (AppModel, Bool) -> Void] = [:]
    var developRecoveries: [DevelopRecoveryCoordinator.Presentation] { developRecovery.presentations }
    var viewMode: ViewMode = .grid {
        didSet {
            guard !revertingViewMode else { return }
            guard viewMode != oldValue else { return }
            if !committingSavedNavigation,
               (developRecovery.hasUnresolvedSessions || developRecovery.hasActiveReservations) {
                // Legacy direct bindings still assign this property. Restore the old
                // value before any workspace observer or teardown can run, then gate.
                let requested = viewMode
                revertingViewMode = true
                viewMode = oldValue
                revertingViewMode = false
                requestViewMode(requested)
                return
            }
            if !workspaceTransition, (oldValue == .review || (viewMode != .loupe && photoEditing)) {
                if photoEditing { liveObservers.forEach { $0.workspaceWillLeavePhotoEdit() } }
                photoEditing = false
                explicitEditKey = nil
                editingFromReview = false
                if let saved = libraryReturnState {
                    documents.columnVisibility = saved.sidebarVisibility
                    showInspector = saved.inspectorVisible
                }
                libraryReturnState = nil
                closeDevelop()
                refreshFocusSummary()
            }
            if viewMode == .compare, compare == nil {
                // Chosen from the toolbar: build a pair, or refuse.
                viewMode = oldValue
                enterCompare()
                return
            }
            if viewMode != .compare {
                compare = nil
                modeBeforeCompare = viewMode == .document ? .grid : viewMode
            }
            if oldValue == .document { documents.didLeaveDocumentMode() }
            if !workspaceTransition { notifySelection(scroll: true) }
        }
    }

    func requestViewMode(_ mode: ViewMode) {
        navigateAfterDevelopSave { [weak self] in
            self?.viewMode = mode
        }
    }

    func requestLibraryViewMode(_ mode: ViewMode) {
        deliverMode = false
        if mode != viewMode || isPhotoEditing || isReviewing {
            supersedePendingLayeredCopyForNavigation()
        }
        navigateAfterDevelopSave { [weak self] in
            guard let self else { return }
            if self.isPhotoEditing || self.isReviewing { self.commitReturnToLibrary(grid: mode == .grid) }
            self.viewMode = mode
        }
    }

    private func commitAdmittedNavigation(_ action: () -> Void) {
        let prior = committingSavedNavigation
        committingSavedNavigation = true
        defer { committingSavedNavigation = prior }
        action()
    }

    func requestLibraryFilter(_ filter: LibraryFilter) {
        mutatePendingFilter { $0.filter = filter }
    }

    func updateLibraryFilter(_ mutate: (inout LibraryFilter) -> Void) {
        mutatePendingFilter { draft in mutate(&draft.filter) }
    }

    private func mutatePendingFilter(_ mutate: (PendingFilterDraft) -> Void) {
        // A filter or Person facet action supersedes a pending Layers destination,
        // even if the active recipe read must reject this request until it drains.
        supersedePendingLayeredCopyForNavigation()
        guard !developRecovery.hasActiveReservations(excluding: navigationCloseGateID) else {
            statusMessage = "Wait for the current photo operation before leaving this workspace"
            return
        }
        if let pending = navigationClosePending ?? blockedSavedNavigation,
           pending.intent == savedNavigationIntent,
           let draft = pending.filterDraft,
           draft.owner === engineLibrary, draft.generation == loadGeneration {
            mutate(draft)
            return
        }
        let draft = PendingFilterDraft(owner: engineLibrary, generation: loadGeneration,
                                       filter: collections.filter, personFacet: people.facet)
        mutate(draft)
        navigateAfterDevelopSave(filterDraft: draft) { [weak self, draft] in
            guard let self else { return }
            if self.isPhotoEditing || self.isReviewing { self.commitReturnToLibrary(grid: false) }
            if self.collections.filter != draft.filter { self.collections.commitFilter(draft.filter) }
            if self.people.facet != draft.personFacet {
                // ST-2: the facet's frames come from the engine on a worker; the grid follows.
                Task { await self.people.setFacet(draft.personFacet); self.refreshVisible() }
            }
        }
    }

    private func navigateAfterDevelopSave(folderRequestID: UUID? = nil,
                                          filterDraft: PendingFilterDraft? = nil,
                                          _ commit: @escaping @MainActor () -> Void) {
        // A second navigation may replace the first while the *same* Develop
        // close is pending. Other recipe readers still block admission.
        guard !developRecovery.hasActiveReservations(excluding: navigationCloseGateID) else {
            statusMessage = "Wait for the current photo operation before leaving this workspace"
            if let folderRequestID { finishFolderRequest(folderRequestID, loaded: false) }
            return
        }
        let intent = UUID()
        let sourceOwner = engineLibrary
        let sourceGeneration = loadGeneration
        let supersededFolder = navigationClosePending?.folderRequestID
            ?? blockedSavedNavigation?.folderRequestID
        let pending = BlockedSavedNavigation(intent: intent, owner: sourceOwner,
                                             generation: sourceGeneration,
                                             folderRequestID: folderRequestID,
                                             filterDraft: filterDraft, commit: commit)
        savedNavigationIntent = intent
        blockedSavedNavigation = nil
        if navigationCloseGateID != nil { navigationClosePending = pending }
        if let supersededFolder, supersededFolder != folderRequestID {
            finishFolderRequest(supersededFolder, loaded: false)
        }
        guard savedNavigationIntent == intent else { return }
        if navigationCloseGateID != nil { return }
        guard developRecovery.hasUnresolvedSessions else { commitAdmittedNavigation(commit); return }
        guard let owner = developLibrary, let controller = develop else {
            blockedSavedNavigation = pending
            statusMessage = "Finish saving the photo before leaving this workspace"
            return
        }
        let imageID = controller.imageID
        let gate = developRecovery.reserveInitiate(owner: owner, imageIDs: [imageID])
        navigationCloseGateID = gate.id
        navigationClosePending = pending
        closeDevelop()
        Task { [weak self] in
            defer { gate.finish() }
            let result = await gate.result()
            guard let self, self.navigationCloseGateID == gate.id else { return }
            let latest = self.navigationClosePending
            self.navigationCloseGateID = nil
            self.navigationClosePending = nil
            guard let latest, self.savedNavigationIntent == latest.intent,
                  self.loadGeneration == latest.generation,
                  self.engineLibrary === latest.owner,
                  self.developLibrary === owner || self.developLibrary == nil else {
                if let requestID = latest?.folderRequestID {
                    self.finishFolderRequest(requestID, loaded: false)
                }
                return
            }
            guard result.isSaved, !self.developRecovery.hasUnresolvedSessions,
                  !self.developRecovery.hasActiveReservations(excluding: gate.id) else {
                self.blockedSavedNavigation = latest
                self.statusMessage = "Finish saving the photo before leaving this workspace"
                return
            }
            self.commitAdmittedNavigation(latest.commit)
        }
    }

    func retryDevelopRecovery(_ sessionID: DevelopRecoveryCoordinator.SessionID) {
        guard !developRecovery.hasActiveReservations else {
            statusMessage = "Wait for the current photo operation before retrying the save"
            return
        }
        let statusAtRetry = statusMessage
        let task = developRecovery.retryClose(sessionID)
        Task { [weak self] in
            let result = await task.value
            guard let self else { return }
            switch result {
            case .saved:
                if let blocked = self.blockedSavedNavigation,
                   self.savedNavigationIntent == blocked.intent,
                   self.engineLibrary === blocked.owner,
                   self.loadGeneration == blocked.generation,
                   !self.developRecovery.hasActiveReservations,
                   !self.developRecovery.hasUnresolvedSessions {
                    self.blockedSavedNavigation = nil
                    if statusAtRetry == "Finish saving the photo before leaving this workspace",
                       self.statusMessage == statusAtRetry {
                        self.statusMessage = nil
                    }
                    self.commitAdmittedNavigation(blocked.commit)
                }
            case .failed(_, let message):
                self.statusMessage = "Develop: \(message)"
            }
        }
    }

    func keepEditingDevelopRecovery() {
        let folderRequestID = blockedSavedNavigation?.folderRequestID
        savedNavigationIntent = UUID()
        blockedSavedNavigation = nil
        if let requestID = folderRequestID {
            finishFolderRequest(requestID, loaded: false)
        }
        // No workspace mutation happened before admission, so the original editor
        // and its callbacks remain attached when its close attempt failed.
    }

    func canKeepEditingDevelopRecovery(_ sessionID: DevelopRecoveryCoordinator.SessionID) -> Bool {
        developSessionID == sessionID && develop != nil
    }
    var autoAdvance = true
    var showInspector = true
    /// UX-16: the filmstrip is off by default (View ▸ Filmstrip, remembered); in Cull the burst
    /// strip is the only strip, and Edit moves with ← → (the folder button says "n of 226").
    var showFilmstrip = UserDefaults.standard.bool(forKey: AppModel.filmstripKey) {
        didSet { UserDefaults.standard.set(showFilmstrip, forKey: Self.filmstripKey) }
    }
    static let filmstripKey = "ShowFilmstrip"
    /// UX-11 / UX-15: the Deliver workspace (What · How · Where over the Library canvas; see
    /// AppModel+Deliver.swift). Cleared by every Library / Edit / Review navigation.
    var deliverMode = false {
        didSet { if !deliverMode { deliverResult = nil } }
    }
    /// UX-15: the What and How rows, remembered across launches.
    var deliverWhat: DeliverWhat = DeliverWhat(rawValue: UserDefaults.standard.string(forKey: AppModel.deliverWhatKey) ?? "") ?? .keeps {
        didSet { if deliverWhat != oldValue { UserDefaults.standard.set(deliverWhat.rawValue, forKey: Self.deliverWhatKey) } }
    }
    var deliverHow: DeliverHow = DeliverHow(rawValue: UserDefaults.standard.string(forKey: AppModel.deliverHowKey) ?? "") ?? .web {
        didSet { if deliverHow != oldValue { UserDefaults.standard.set(deliverHow.rawValue, forKey: Self.deliverHowKey) } }
    }
    /// UX-15: the last export Deliver finished ("Done · n files · Reveal"); cleared by the next
    /// change of What or How and by leaving Deliver.
    var deliverResult: DeliverResult?
    /// UX-15: pixel sizes read from the files' headers for photos the library does not size
    /// (engine items), by item id.
    @ObservationIgnored var deliverPixelSizes: [Int: (width: Int, height: Int)] = [:]
    /// UX-11: bumped by ⌘K; the agent field of the current mode takes the keyboard.
    var agentFieldFocusRequest = 0
    /// UX-16: ⌘F shows the search bar under the toolbar in Cull; the bump gives its field the keyboard.
    var showSearch = false
    var searchFieldFocusRequest = 0
    /// UX-14: Cull shows one burst at a time or the grid grouped by burst (G); remembered.
    var cullLayout: CullLayout = CullLayout(rawValue: UserDefaults.standard.string(forKey: AppModel.cullLayoutKey) ?? "") ?? .burst {
        didSet { if cullLayout != oldValue { cullLayoutDidChange() } }
    }
    /// UX-14: the triage row (or quick action) the Cull view is filtered by.
    var cullFilter: CullFilter?
    /// UX-14: bumped by every cull change (decisions, undo, redo), so SwiftUI views that read
    /// `cull` directly (the burst view, the triage column) re-render.
    private(set) var decisionRevision = 0
    /// UX-12: the run the agent field started on the focused photo; its plan shows as change cards
    /// in the Edit panel's Agent section until Keep or Undo all (see AppModel+Shell.swift).
    var agentFieldRun: AgentFieldRun?
    /// UX-16 (item 30): the last instruction the agent field ran in Edit; Develop ▸ Run Agent
    /// Instruction Again (its own command and shortcut, never the standard redo key) repeats it.
    var lastAgentInstruction: String?
    /// UX-12 / UX-13: the panel slider the loupe dial targets. The matching slider row draws
    /// highlighted (`ValueSlider.dialHighlighted`); nil clears it. Set it when the dial opens on a
    /// control and clear it when the dial closes.
    var highlightedDevelopControl: DevelopPanelControl?
    /// UX-13: the Before button or `\` is held; the loupe shows the original (AppModel+Shell).
    var showingBefore = false
    /// The history step to return to when the Before hold ends.
    @ObservationIgnored var beforeHeadStep: UInt64?
    var thumbnailSize: Double = 176 {
        didSet { if thumbnailSize != oldValue { liveObservers.forEach { $0.thumbnailSizeDidChange() } } }
    }
    var isCachedPreviewLibrary: Bool { engineLibrary?.isReadOnly == true }
    func reopenCachedPreviewLibrary() {
        guard let folder = engineLibrary?.folder else { return }
        openFolder(folder)
    }

    private(set) var smartPreviews = SmartPreviewController()
    private(set) var preferSmartPreviews = SmartPreviewPreference.read()
    private(set) var developSourceRoute: DevelopSourceRoute?
    private(set) var smartPreviewSelectionRevision = 0
    private(set) var smartPreviewBatchActive = false
    private(set) var smartPreviewCancelRequested = false
    /// What just happened, in one line. UX-16: there is no status bar; a new message shows as
    /// the toast for 3 s (nil clears nothing: a message that was shown stays until it expires).
    var statusMessage: String? {
        didSet { if let statusMessage, statusMessage != oldValue { showToast(statusMessage, undoable: false, seconds: 3) } }
    }
    @ObservationIgnored private var developRenderNotice: String?
    /// The open photo's omitted-setting notices, shown persistently in the loupe.
    /// Independent of `statusMessage`, so a newer status never hides them.
    private(set) var developRenderNoticeList: [String] = []
    /// Set by the loupe view: colour space and EDR headroom of the current screen.
    var loupeInfo = ""
    /// A Loupe disclosure owns workspace keys while open; Escape dismisses the active disclosure.
    @ObservationIgnored var loupeDisclosurePresented = false
    @ObservationIgnored var dismissLoupeDisclosure: (@MainActor () -> Void)?
    private(set) var developStatus: DevelopStatus = .none {
        didSet {
            // UX-15 (item 19): when the open started, for the Edits readout's "Waiting for the
            // engine · 12 s" after two seconds.
            if developStatus == .loading { if oldValue != .loading { developLoadingSince = Date() } }
            else if developLoadingSince != nil { developLoadingSince = nil }
        }
    }
    /// When the current develop open began; nil unless `developStatus == .loading`.
    private(set) var developLoadingSince: Date?
    /// ST-2: the open photo's recipe is waiting for the engine's writer thread ("saving…"), and
    /// when it last landed ("saved"). The UI never waits for either.
    private(set) var developSaving = false
    private(set) var developSavedAt: Date?
    /// "saving…" / "saved" for the Edits section readout (nil before the first change).
    var developSaveLabel: String? { developSaving ? "saving…" : developSavedAt != nil ? "saved" : nil }
    /// Bumped when develop values change outside a slider drag (open, undo, reset, snapshot).
    private(set) var developRevision = 0
    private(set) var developHistory: HistoryState?
    /// Bumped when the agent rewrote recipes (inspector provenance refreshes).
    private(set) var agentRevision = 0
    /// "render: L3 → L2, 7.8 ms", throttled to 10 Hz; shown when `showRenderReadout`.
    private(set) var renderReadout: String?
    var showRenderReadout = UserDefaults.standard.bool(forKey: AppModel.renderReadoutKey) {
        didSet { UserDefaults.standard.set(showRenderReadout, forKey: Self.renderReadoutKey) }
    }

    // MARK: Unobserved hot state (AppKit)

    @ObservationIgnored let loader: ThumbnailLoader
    @ObservationIgnored private(set) var cull = StubLibrary.empty.makeCullController()
    /// Visible item ids in display order (group by group), after the sidebar filter.
    @ObservationIgnored private(set) var visible: [Int] = []
    /// id -> position in `visible`, or -1.
    @ObservationIgnored private(set) var positionOfID: [Int] = []
    @ObservationIgnored private(set) var selection = IndexSet()
    @ObservationIgnored private(set) var focus: Int?
    @ObservationIgnored private var anchor: Int?
    /// Reported by the grid layout for ↑/↓ spatial navigation.
    @ObservationIgnored var gridColumns = 1
    @ObservationIgnored private var observers: [WeakObserver] = []
    /// Develop session for the focused RAW while the loupe shows it (docs/11 §1.2).
    @ObservationIgnored private(set) var develop: DevelopController?
    @ObservationIgnored private var developTask: Task<Void, Never>?
    @ObservationIgnored private var activeDevelopOpen: UUID?
    /// Captured when opening, before a folder switch can replace `library`.
    @ObservationIgnored private var developLibrary: EngineLibrary?
    @ObservationIgnored private(set) var developRecovery = DevelopRecoveryCoordinator()
    @ObservationIgnored private var developSessionID: DevelopRecoveryCoordinator.SessionID?
    @ObservationIgnored private var undoDomain = UndoDomain.cull
    @ObservationIgnored private var pendingReadout: String?
    @ObservationIgnored private var developSelfTestRan = false
    @ObservationIgnored private let developControllerOpener: DevelopControllerOpener
    @ObservationIgnored private var selfTestFrames: [DevelopFrame]?
    @ObservationIgnored private var readoutTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var catalogGeneration = 0
    /// True while quitting retires cull sessions; reset if that shutdown does not join.
    @ObservationIgnored private(set) var isShuttingDownCull = false
    @ObservationIgnored let cullShutdowns = CullShutdownQueue()
    @ObservationIgnored private var modeBeforeCompare: ViewMode = .grid
    /// In-place library updates (M2-28): one catalog pull at a time, coalesced.
    @ObservationIgnored private var syncInFlight = false
    @ObservationIgnored private var syncRequested = false
    @ObservationIgnored private var syncWaiters: [@MainActor @Sendable () -> Void] = []
    /// Item ids are being renumbered: property observers must not treat it as navigation.
    @ObservationIgnored private var relinking = false
    /// Bumped by every in-place library update (views holding item ids refresh).
    private(set) var libraryRevision = 0

    private struct WeakObserver { weak var value: (any LibraryObserver)? }

    private static let lastFolderKey = "LastFolderPath"
    private static let recentFoldersKey = "RecentFolderPaths"
    private static let basketTargetKey = "BasketTarget"
    static let renderReadoutKey = "ShowRenderReadout"

    init(
        agent: AgentController = AgentController(),
        sync: AccountSync = AccountSync(),
        developControllerOpener: @escaping DevelopControllerOpener = { ref, itemID in
            try await DevelopController.open(ref, itemID: itemID)
        },
        thumbnailLoader: ThumbnailLoader? = nil
    ) {
        self.agent = agent
        self.sync = sync
        self.developControllerOpener = developControllerOpener
        self.loader = thumbnailLoader ?? ThumbnailLoader()
        recentFolders = (UserDefaults.standard.stringArray(forKey: Self.recentFoldersKey) ?? [])
            .map { URL(fileURLWithPath: $0) }
        basketTarget = UserDefaults.standard.string(forKey: Self.basketTargetKey) ?? EngineLibrary.defaultBasketTarget
        collections.app = self
        assist.app = self
        agent.app = self
        tether.app = self
        documents.app = self
        sync.app = self
        people.onPeopleChange = { [weak self] in self?.peopleDidChange() }
        people.onMerge = { [weak self] target, sources in self?.sync.peopleDidMerge(target: target, sources: sources) }
        AppearanceSettings.shared.onChange = { [weak self] in self?.sync.preferencesDidChange() }
        lightroomImport.presentSheet = { [weak self] in
            // Re-assert the binding on the next turn so a dismissal still in flight cannot swallow it.
            self?.showLightroomImport = false
            DispatchQueue.main.async { self?.showLightroomImport = true }
        }
        lightroomImport.openLibrary = { [weak self] folder, message in self?.openFolder(folder, message: message, alreadyIndexed: true) }
        installOutputHandlers()
        mountWatcher = VolumeMountWatcher { [weak self] _ in self?.volumesDidChange() }
    }

    // MARK: Roots by volume (CS-1)

    /// Re-reads the index's roots (off the main actor). With an engine library open its engine
    /// is used; otherwise the per-machine index is opened for the listing.
    func refreshLibraryRoots() {
        let engine = engineLibrary?.engine
        Task.detached(priority: .utility) {
            let roots = (try? engine.map { engine in try EngineBusy.waiting { try engine.roots() }.map(LibraryRoot.init) }
                         ?? LibraryRoot.list()) ?? []
            await MainActor.run {
                self.libraryRoots = roots
                self.openPendingRootIfAttached()
                self.offlinePreviews.refreshRootCoverage(paths: roots.filter { !$0.attached }.map(\.path)) // OF-2
            }
        }
    }

    /// Opens an attached root; a detached one is remembered and opens when its drive mounts.
    func openRoot(_ root: LibraryRoot) {
        if root.attached {
            pendingMountOpen = nil
            openFolder(root.url)
        } else {
            pendingMountOpen = root
            statusMessage = root.attachMessage
            refreshLibraryRoots()
        }
    }

    private func volumesDidChange() {
        refreshLibraryRoots()
        offlineVolumesDidChange() // OF-2: reopen an offline library whose drive is back; write journals
    }

    private func openPendingRootIfAttached() {
        guard let pending = pendingMountOpen,
              let root = libraryRoots.first(where: { $0.id == pending.id }), root.attached else { return }
        pendingMountOpen = nil
        openFolder(root.url, message: "Opened \(root.name) from “\(root.volumeName ?? root.name)”")
    }

    /// Opens the import sheet (a finished report stays until Done; a running import has no sheet).
    func presentLightroomImport(catalog: URL? = nil) {
        guard !lightroomImport.isRunning else { return }
        if let catalog { lightroomImport.open(catalog) }
        showLightroomImport = true
    }

    // MARK: Observers

    func addObserver(_ o: any LibraryObserver) {
        observers.removeAll { $0.value == nil }
        observers.append(WeakObserver(value: o))
    }

    var liveObservers: [any LibraryObserver] { observers.compactMap(\.value) }

    // MARK: Library loading

    var lastFolder: URL? {
        UserDefaults.standard.string(forKey: Self.lastFolderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Folder"
        panel.message = "Choose a folder of JPEG or RAW images"
        panel.prompt = "Open"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = lastFolder?.deletingLastPathComponent() ?? lastFolder
        if let window = mainWindow {
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                MainActor.assumeIsolated { self?.openFolder(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            openFolder(url)
        }
    }

    /// Drag-a-folder: a dropped folder opens, a dropped file opens its folder. Returns whether it was taken.
    @discardableResult
    func openDroppedURLs(_ urls: [URL]) -> Bool {
        guard let url = urls.first(where: { $0.isFileURL }) else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        openFolder(isDirectory.boolValue ? url : url.deletingLastPathComponent())
        return true
    }

    var mainWindow: NSWindow? {
        NSApp.keyWindow.flatMap { $0 is NSPanel ? nil : $0 } ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
    }

    /// `then` runs after the load (success or failure; the tether session restores its view on reloads).
    func openFolder(_ url: URL, message: String? = nil, alreadyIndexed: Bool = false, then: (@MainActor (AppModel, _ loaded: Bool) -> Void)? = nil) {
        guard !developRecovery.hasActiveReservations(excluding: navigationCloseGateID) else {
            statusMessage = "Wait for the current photo operation before opening another folder"
            then?(self, false)
            return
        }
        let superseded = currentFolderRequestID
        let requestID = UUID()
        currentFolderRequestID = requestID
        if let then { folderCallbacks[requestID] = then }
        if let superseded { finishFolderRequest(superseded, loaded: false) }
        guard currentFolderRequestID == requestID else { return }
        navigateAfterDevelopSave(folderRequestID: requestID) { [weak self] in
            guard let self, self.currentFolderRequestID == requestID else { return }
            self.commitOpenFolder(url, message: message, alreadyIndexed: alreadyIndexed, requestID: requestID)
        }
    }

    private func finishFolderRequest(_ id: UUID, loaded: Bool) {
        if currentFolderRequestID == id { currentFolderRequestID = nil }
        let callback = folderCallbacks.removeValue(forKey: id)
        callback?(self, loaded)
    }

    private func commitOpenFolder(_ url: URL, message: String?, alreadyIndexed: Bool, requestID: UUID) {
        if isPhotoEditing || isReviewing { commitReturnToLibrary(grid: false) }
        // Reopening the current folder rescans in place. Catalog import has already
        // indexed its references and must never enter this recursive scan path.
        if !alreadyIndexed, let lib = engineLibrary, let folder = lib.folder, !isLoading,
           !lib.isReadOnly, folder.path == url.path {
            rescan(lib, message: message, requestID: requestID) { [weak self] _, loaded in
                self?.finishFolderRequest(requestID, loaded: loaded)
            }
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        let useStub = ProcessInfo.processInfo.arguments.contains("--stub-library")
        let seedFaces = ProcessInfo.processInfo.arguments.contains("--seed-faces")
        let target = basketTarget
        isLoading = true
        statusMessage = "Reading \(url.lastPathComponent)…"
        Task.detached(priority: .userInitiated) {
            let result = Result<(any PhotoLibrary, CullController.InitialSnapshot), Error> {
                let library: any PhotoLibrary = useStub
                    ? try StubLibrary.scan(folder: url)
                    : alreadyIndexed ? try EngineLibrary.openIndexed(folder: url, basketTarget: target)
                    : try EngineLibrary.open(folder: url, basketTarget: target)
                return (library, CullController.prepare(library))
            }
            await MainActor.run {
                guard generation == self.loadGeneration,
                      self.currentFolderRequestID == requestID else {
                    if case .success(let (lib, _)) = result, let retired = lib as? EngineLibrary {
                        self.retireCull(retired)
                    }
                    self.finishFolderRequest(requestID, loaded: false)
                    return
                }
                self.isLoading = false
                switch result {
                case .success(let (lib, snapshot)):
                    self.rememberOpenedFolder(lib, replacing: url)
                    self.install(lib, snapshot: snapshot)
                    self.assist.libraryDidLoad(seedFaces: seedFaces)
                    self.openPeople()
                    if self.isCachedPreviewLibrary {
                        // OF-2 copy: the drive and its previews, nothing about caches or catalogs.
                        self.statusMessage = OfflineCopy.openedOffline(volume: self.libraryVolumeName, previews: lib.items.count)
                        self.finishFolderRequest(requestID, loaded: true)
                        return
                    }
                    // The RAW / group counts and the scan time are engine readouts: behind
                    // Debug ▸ Show Engine Readouts (SPEC §7).
                    let raws = lib.items.lazy.filter { $0.kind == .raw }.count
                    let multi = lib.groups.lazy.filter { $0.count > 1 }.count
                    let summary = "Opened \(lib.title): \(lib.items.count.formatted()) images"
                    let readouts = " (\(raws.formatted()) RAW), \(lib.groups.count.formatted()) groups (\(multi.formatted()) with 2+), \(Self.ms(lib.scanDuration))"
                    self.statusMessage = message ?? summary + (self.showRenderReadout ? readouts : "")
                        + (seedFaces ? ", synthetic faces seeded" : "")
                    self.finishFolderRequest(requestID, loaded: true)
                case .failure(let error):
                    // A root whose drive is not attached waits for the mount instead of failing.
                    if let root = self.libraryRoots.first(where: { $0.path == url.path && !$0.attached }) {
                        self.openRoot(root)
                    } else {
                        self.statusMessage = error.localizedDescription
                    }
                    self.finishFolderRequest(requestID, loaded: false)
                }
            }
        }
    }

    func loadStubItems(count: Int) {
        loadGeneration += 1
        isLoading = false
        let lib = StubLibrary.synthetic(count: count)
        install(lib)
        assist.libraryDidLoad(seedFaces: false)
        statusMessage = "Generated \(count.formatted()) stub items in \(lib.groups.count.formatted()) groups, \(Self.ms(lib.scanDuration))"
    }

    /// Record only a successfully opened library's authoritative folder. EngineLibrary
    /// captures index handle.path while online; cached opens already carry that identity.
    /// `defaults` permits isolated persistence regression tests without personal history edits.
    func rememberOpenedFolder(_ library: any PhotoLibrary, replacing requested: URL? = nil,
                              defaults: UserDefaults = .standard) {
        // A background audit's copied fixture is not a new personal recent-folder preference.
        guard !ProcessInfo.processInfo.arguments.contains("--nonactivating"),
              let folder = library.folder else { return }
        defaults.set(folder.path, forKey: Self.lastFolderKey)
        // Lexical comparison only: never canonicalize a disconnected original or old recent.
        var recents = (defaults.stringArray(forKey: Self.recentFoldersKey) ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            .filter { $0.path != folder.path && $0.path != requested?.path }
        recents.insert(folder, at: 0)
        recentFolders = Array(recents.prefix(8))
        defaults.set(recentFolders.map(\.path), forKey: Self.recentFoldersKey)
        refreshLibraryRoots()
        sync.driveDidChange(folder: folder, photos: library.items.count)
    }

    /// Retire a library immediately at the host boundary; join its native worker off-main.
    private func retireCull(_ lib: EngineLibrary) {
        lib.onCatalogChange(nil)
        let session = lib.session
        let engine = lib.engine
        // The drive carries what this session changed (CS-1): write it before letting go.
        cullShutdowns.enqueue { try session.shutdown(); _ = try engine.flushDriveState() }
    }

    /// App termination waits here, at most `timeout`, without blocking the main actor's
    /// event loop. Quitting proceeds whatever the outcome: hash cache writes are atomic,
    /// so exiting while a stuck provider runs loses at most one cached hash. A failed or
    /// timed-out shutdown resets the shutdown state so the model is never left disabled.
    func shutdownCullSessions(timeout: Duration = .seconds(3)) async -> CullShutdownQueue.DrainOutcome {
        isShuttingDownCull = true
        loadGeneration += 1
        catalogGeneration += 1
        syncWaiters.removeAll()
        syncRequested = false
        if let lib = engineLibrary { retireCull(lib) }
        let outcome = await cullShutdowns.drain(timeout: timeout)
        if outcome != .joined { isShuttingDownCull = false }
        return outcome
    }

    func install(_ lib: any PhotoLibrary, snapshot: CullController.InitialSnapshot? = nil) {
        guard !isShuttingDownCull else {
            if let engine = lib as? EngineLibrary { retireCull(engine) }
            return
        }
        catalogGeneration += 1
        if photoEditing { liveObservers.forEach { $0.workspaceWillLeavePhotoEdit() } }
        if let saved = libraryReturnState {
            documents.columnVisibility = saved.sidebarVisibility
            showInspector = saved.inspectorVisible
        }
        photoEditing = false
        explicitEditKey = nil
        editingFromReview = false
        libraryReturnState = nil
        layeredCopyRequest = nil
        pendingLayeredCopyRequestID = nil
        deliverMode = false
        cullFilter = nil
        if viewMode == .review {
            workspaceTransition = true
            viewMode = .grid
            workspaceTransition = false
        }
        loader.removeAll()
        if let retired = library as? EngineLibrary, retired !== (lib as? EngineLibrary) {
            retireCull(retired)
        }
        syncWaiters.removeAll()
        syncRequested = false
        smartPreviews.cancel() // any captured old native operation still drains on its owner
        smartPreviews.select(imageID: nil)
        library = lib
        let previewAPI = (lib as? EngineLibrary).map { SmartPreviewAPI.live(engine: $0.engine) }
        let previews = SmartPreviewController(api: previewAPI,
                                              thumbnailSource: (lib as? EngineLibrary)?.isReadOnly == true ? .smartPreview : .original)
        smartPreviews = previews
        installOfflinePreviews(lib, api: previewAPI) // OF-2
        previews.onChange = { [weak self, weak previews] imageID in
            guard let self, let previews, self.smartPreviews === previews,
                  let id = self.engineLibrary?.itemOfImage[imageID] else { return }
            self.libraryItemsChanged([id])
        }
        previews.onThumbnailInvalidation = { [weak self, weak previews] imageID in
            guard let self, let previews, self.smartPreviews === previews,
                  let id = self.engineLibrary?.itemOfImage[imageID] else { return }
            self.loader.invalidate(self.library.items[id])
            self.libraryRevision += 1
            let positions = IndexSet(self.positionOfID.indices.contains(id) && self.positionOfID[id] >= 0
                                     ? [self.positionOfID[id]] : [])
            self.liveObservers.forEach { $0.thumbnailsDidChange(positions) }
        }
        cull = snapshot.map { CullController(library: lib, snapshot: $0) } ?? lib.makeCullController()
        isEngineBacked = cull.isEngineBacked
        closeDevelop()
        source = .all
        people.install(cull.isEngineBacked && !cull.isReadOnly ? cull : nil)
        faceThumbnails.removeAll()
        collections.install(lib)
        compare = nil
        if viewMode == .compare { viewMode = modeBeforeCompare }
        rebuildVisible()
        selection = visible.isEmpty ? [] : [0]
        focus = visible.isEmpty ? nil : 0
        anchor = focus
        refreshSummary()
        liveObservers.forEach { $0.libraryDidReload() }
        notifySelection(scroll: true)
        if let engine = lib as? EngineLibrary, !engine.isReadOnly {
            let generation = catalogGeneration
            engine.onCatalogChange { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self, let engine, self.engineLibrary === engine,
                          self.catalogGeneration == generation, !self.isShuttingDownCull else { return }
                    self.syncLibrary()
                }
            }
            // Changes committed between the scan and now (a tether frame in flight).
            syncLibrary()
        }
        agent.libraryInstalled(lib)
        sync.libraryInstalled()
    }

    /// `keeping`: an in-place update. Those items stay whatever the filters say now (filters
    /// apply when chosen, not live), and only `admitting` items are checked against them.
    private func rebuildVisible(keeping: Set<Int>? = nil, admitting: Set<Int> = []) {
        let items = library.items
        // Engine search result for the source's scope + the filter bar (nil: not needed).
        let matches = collections.matches
        let matched = matches.map(Set.init)
        let base: [Int]
        let passes: (Int) -> Bool
        switch source {
        case .all, .notInAlbum, .smartAlbum, .group, .people:
            base = Array(items.indices)
            passes = { matched?.contains($0) != false }
        case .album(let name):
            // Manual album order (docs/06 §4.2); the search keeps it too.
            if keeping == nil {
                base = matches ?? cull.members(ofAlbum: name)
                passes = { _ in true }
            } else {
                base = cull.members(ofAlbum: name)
                passes = { matched?.contains($0) != false }
            }
        case .decision(let d):
            base = Array(items.indices)
            passes = { self.cull[$0].decision == d && matched?.contains($0) != false }
        case .mark(let m):
            base = Array(items.indices)
            passes = { self.cull[$0].mark == m && matched?.contains($0) != false }
        }
        // Assisted culling: the per-person filter, then the confidence order (docs/06 §3).
        let person = assist.personFilter
        // Filter bar ▸ Person (frames with any of the chosen people) intersects every other filter.
        let facetItems = people.facetItems
        // UX-14: a triage row (or quick action) narrows the view further.
        let triaged = cullFilter.map { $0.items(in: assist.triage) }
        let shown: (Int) -> Bool = { id in
            passes(id) && person?.items.contains(id) != false && facetItems?.contains(id) != false
                && triaged?.contains(id) != false
        }
        if let keeping {
            visible = base.filter { keeping.contains($0) || (admitting.contains($0) && shown($0)) }
        } else {
            visible = base.filter(shown)
        }
        if assist.enabled, assist.sortByConfidence, !assist.order.isEmpty {
            var rank = [Int: Int](minimumCapacity: assist.order.count)
            for (n, id) in assist.order.enumerated() { rank[id] = n }
            visible = visible.enumerated().sorted { a, b in
                let (ra, rb) = (rank[a.element] ?? Int.max, rank[b.element] ?? Int.max)
                return ra != rb ? ra < rb : a.offset < b.offset
            }.map(\.element)
        }
        positionOfID = Array(repeating: -1, count: items.count)
        for (p, id) in visible.enumerated() { positionOfID[id] = p }
        visibleCount = visible.count
    }

    func setSource(_ s: LibrarySource) {
        if s != source { supersedePendingLayeredCopyForNavigation() }
        navigateAfterDevelopSave { [weak self] in self?.commitSetSource(s) }
    }

    /// Saving a new smart album opens it and clears the temporary filter as
    /// one navigation after any active Develop close.
    func showSavedSmartAlbum(id: Int64, name: String, clearFilter: Bool) {
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self else { return }
            self.commitSetSource(.smartAlbum(id: id, name: name))
            if clearFilter { self.collections.commitFilter(LibraryFilter()) }
        }
    }

    private func commitSetSource(_ s: LibrarySource) {
        if isPhotoEditing || isReviewing { commitReturnToLibrary(grid: false) }
        let opening = s == .people && source != .people
        refreshVisible {
            source = s
            collections.refreshMatches()
        }
        if opening { openPeople() }
    }

    // MARK: People (WP M2-40)

    /// Sidebar ▸ People: the incremental clustering job off the main actor, then the tiles.
    func openPeople() {
        guard isEngineBacked, !isCachedPreviewLibrary else { return }
        Task { [weak self] in
            await self?.people.refresh()
            self?.reportPeople()
        }
    }

    /// After Analyze Faces: new faces join identities (or become new ones).
    func peopleAfterFaceAnalysis() {
        Task { [weak self] in
            await self?.people.refresh()
            self?.peopleDidChange()
        }
    }

    /// Names, merges, splits or moves changed identities: the face strip, the inspector's People
    /// panel and the Person facet follow.
    func peopleDidChange() {
        assist.refreshPeople()
        assist.refreshFaces(force: true)
        reportPeople()
        if people.facetItems != nil { refreshVisible() }
        sync.peopleDidChange()
    }

    private func reportPeople() {
        if let message = people.message { statusMessage = message }
    }

    func togglePersonFacet(_ id: String) {
        mutatePendingFilter { draft in
            if !draft.personFacet.insert(id).inserted { _ = draft.personFacet.remove(id) }
        }
    }

    func setPersonFacet(_ ids: Set<String>) {
        mutatePendingFilter { $0.personFacet = ids }
    }

    func clearLibraryFilters() {
        mutatePendingFilter { draft in
            draft.filter = LibraryFilter()
            draft.personFacet = []
        }
    }

    /// People ▸ Show Photos: All Photos with the Person facet set to this person.
    func showPhotos(of id: String) {
        navigateAfterDevelopSave { [weak self] in
            guard let self else { return }
            if self.isPhotoEditing || self.isReviewing { self.commitReturnToLibrary(grid: false) }
            self.refreshVisible {
                self.source = .all
                self.collections.refreshMatches()
            }
            Task { await self.people.setFacet([id]); self.refreshVisible() }
            self.viewMode = .grid
            if let person = self.people.person(id) {
                self.statusMessage = "\(person.displayName): \(self.visibleCount.formatted()) photo\(self.visibleCount == 1 ? "" : "s")"
            }
        }
    }

    /// Re-applies the source and filter bar, keeping the focused photo when it is still visible.
    func refreshVisible(keepingExisting: Bool = false, _ change: () -> Void = {}) {
        let focusedID = focus.map { visible[$0] }
        let selectedIDs = selection.map { visible[$0] }
        let oldVisible = visible
        change()
        if keepingExisting {
            rebuildVisible(keeping: Set(visible), admitting: Set(library.items.indices))
        } else {
            rebuildVisible()
        }
        if keepingExisting, visible == oldVisible { return }
        if let focusedID, positionOfID[focusedID] >= 0 {
            focus = positionOfID[focusedID]
        } else {
            focus = visible.isEmpty ? nil : 0
        }
        selection = IndexSet(selectedIDs.compactMap { id in
            positionOfID.indices.contains(id) && positionOfID[id] >= 0 ? positionOfID[id] : nil
        })
        if selection.isEmpty { selection = focus.map { IndexSet(integer: $0) } ?? [] }
        anchor = focus
        refreshFocusSummary()
        if keepingExisting, let lib = engineLibrary {
            let update = VisibleChange(oldKeys: oldVisible.map { lib.imageIDs[$0] },
                                       newKeys: visible.map { lib.imageIDs[$0] }, changed: [], thumbnails: [], remap: { $0 })
            liveObservers.forEach { $0.libraryDidUpdate(update) }
        } else {
            liveObservers.forEach { $0.libraryDidReload() }
        }
        notifySelection(scroll: !keepingExisting)
    }

    // MARK: In-place library updates (M2-28)

    static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Pulls catalog changes into the open library in place: tethered frames, imports, rescans
    /// and other writers. One pull at a time; calls during a pull are coalesced into one more.
    /// `then` runs after a pull that started after this call.
    func syncLibrary(then: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isShuttingDownCull, let lib = engineLibrary, !lib.isReadOnly else { then?(); return }
        if let then { syncWaiters.append(then) }
        guard !syncInFlight else { syncRequested = true; return }
        syncInFlight = true
        syncRequested = false
        let waiters = syncWaiters
        syncWaiters = []
        let search = collections.updateSearch()
        Task.detached(priority: .userInitiated) {
            // Pull metadata changes and ready background hashes; pixel work never runs on this call.
            let result = Result { try lib.session.syncChanges() }
            let matches = try? search?.collect()
            await MainActor.run {
                self.syncInFlight = false
                if !self.isShuttingDownCull, self.engineLibrary === lib {
                    switch result {
                    case .success(let delta): self.apply(delta, to: lib, search: search, matches: matches)
                    case .failure(let error): self.statusMessage = "Library update failed: \(error.localizedDescription)"
                    }
                }
                waiters.forEach { $0() }
                if self.syncRequested || !self.syncWaiters.isEmpty { self.syncLibrary() }
            }
        }
    }

    /// Re-indexes the open folder in the background, then applies what changed in place.
    private func rescan(_ lib: EngineLibrary, message: String?, requestID: UUID? = nil,
                        then: (@MainActor (AppModel, _ loaded: Bool) -> Void)?) {
        guard let folder = lib.folder else { return }
        statusMessage = "Updating \(folder.lastPathComponent)…"
        let target = basketTarget
        Task.detached(priority: .userInitiated) {
            let result = Result<(FolderHandle?, EngineLibrary?), Error> {
                if try !LibraryOpenRouter.originalFolderAvailable(folder) {
                    return (nil, try EngineLibrary.cachedPreviews(folder: folder))
                }
                let handle = try lib.engine.indexFolder(path: folder.path)
                if handle.path != folder.path {
                    // An online path may have been replaced by a symlink. The old
                    // CullSession belongs to its old identity; reopen against the new
                    // index path rather than mutating that live session's folder.
                    let canonical = URL(fileURLWithPath: handle.path, isDirectory: true)
                    return (nil, try EngineLibrary.scan(folder: canonical, basketTarget: target))
                }
                return (handle, nil)
            }
            await MainActor.run {
                guard self.engineLibrary === lib,
                      requestID == nil || self.currentFolderRequestID == requestID else {
                    if case .success(let (_, replacement)) = result, let replacement {
                        self.retireCull(replacement)
                    }
                    then?(self, false)
                    return
                }
                switch result {
                case .success(let (handle, replacement)):
                    if let replacement {
                        self.rememberOpenedFolder(replacement, replacing: folder)
                        self.install(replacement)
                        self.assist.libraryDidLoad(seedFaces: false)
                        self.statusMessage = replacement.isReadOnly
                            ? OfflineCopy.openedOffline(volume: self.libraryVolumeName, previews: replacement.items.count) // OF-2
                            : "Opened \(replacement.title): \(replacement.items.count.formatted()) images"
                        then?(self, true)
                        return
                    }
                    guard let handle else { then?(self, false); return }
                    self.rememberOpenedFolder(lib, replacing: folder)
                    self.syncLibrary {
                        guard requestID == nil || self.currentFolderRequestID == requestID else {
                            then?(self, false)
                            return
                        }
                        self.statusMessage = message ?? "Updated \(lib.title): \(handle.updated) changed, \(lib.items.count.formatted()) images"
                        then?(self, true)
                    }
                case .failure(let error):
                    self.statusMessage = error.localizedDescription
                    then?(self, false)
                }
            }
        }
    }

    private func apply(_ delta: QueueDelta, to lib: EngineLibrary,
                       search: LibraryModel.UpdateSearch?, matches: SearchResult?) {
        if delta.reset {
            // The change log no longer covers this session: a full reload is the fallback.
            if let folder = lib.folder { reopen(folder) }
            return
        }
        let oldKeys = visible.map { lib.imageIDs[$0] }
        let selected = Set(selection.compactMap { oldKeys.indices.contains($0) ? oldKeys[$0] : nil })
        let focusKey = focus.flatMap { oldKeys.indices.contains($0) ? oldKeys[$0] : nil }
        let anchorKey = anchor.flatMap { oldKeys.indices.contains($0) ? oldKeys[$0] : nil }
        guard let update = lib.apply(delta) else {
            if let folder = lib.folder { reopen(folder) }
            return
        }
        guard !update.isEmpty else { return }
        cull.libraryDidUpdate(update)
        if !update.updated.isEmpty { tether.decisionsDidChange() }
        // A decision rewrites the recipe (its selection) and so its hash: only other recipe or
        // file changes mean new pixels. Develop and agent saves refresh their own thumbnails.
        var stale: [Int] = []
        for (id, fields) in update.updated where fields.file || (fields.recipe && !fields.selection) {
            loader.invalidate(lib.items[id])
            stale.append(id)
        }
        if update.inserted.isEmpty, update.removed.isEmpty, !update.groupsChanged, !update.idsMoved {
            // Rows changed in place (decisions from another writer, scores, edits): redraw cells.
            // A changed file or recipe also invalidated preview pixels above. Notify
            // the Review preview, which observes this revision rather than grid observers.
            if !stale.isEmpty { libraryRevision += 1 }
            refreshSummary()
            collections.cullDidChange(albums: false)
            let positions = { (ids: [Int]) in
                IndexSet(ids.compactMap { self.positionOfID.indices.contains($0) && self.positionOfID[$0] >= 0 ? self.positionOfID[$0] : nil })
            }
            let changed = positions(update.updated.map { $0.id })
            let thumbnails = positions(stale)
            liveObservers.forEach { $0.thumbnailsDidChange(thumbnails); $0.itemsDidChange(changed) }
            return
        }
        collections.catalog?.libraryDidUpdate(lib)
        let remap: (Int) -> Int? = { update.newID($0) }
        collections.applyUpdateSearch(search, result: matches, remap: remap)
        relinking = true
        assist.libraryDidUpdate(remap)
        people.libraryDidUpdate(remap)
        agent.libraryDidUpdate(lib)
        if let d = develop {
            if let id = remap(d.itemID) { d.relink(itemID: id) } else { closeDevelop() }
        }
        if var pair = compare {
            let ids = pair.ids.compactMap(remap)
            if ids.count == 2 {
                pair.ids = ids
                compare = pair
            } else {
                compare = nil
                if viewMode == .compare { viewMode = modeBeforeCompare }
            }
        }
        relinking = false
        let keeping = Set(oldKeys.compactMap { lib.itemOfImage[$0] })
        reflow(lib: lib, oldKeys: oldKeys, selected: selected, focusKey: focusKey, anchorKey: anchorKey,
               keeping: keeping, admitting: Set(update.inserted), updated: update.updated.map { $0.id }, stale: stale,
               remap: remap)
        tether.libraryDidUpdate()
    }

    /// Shows items that joined an album or passed the source after the fact (a tethered frame
    /// filed into the session album), without re-filtering what is already visible.
    func admit(_ ids: [Int]) {
        guard let lib = engineLibrary else { return }
        cull.reloadLibrary()
        let fresh = ids.filter { lib.items.indices.contains($0) && !(positionOfID.indices.contains($0) && positionOfID[$0] >= 0) }
        let oldKeys = visible.map { lib.imageIDs[$0] }
        collections.refreshMatches(preservingVisible: true)
        reflow(lib: lib, oldKeys: oldKeys,
               selected: Set(selection.compactMap { oldKeys.indices.contains($0) ? oldKeys[$0] : nil }),
               focusKey: focus.flatMap { oldKeys.indices.contains($0) ? oldKeys[$0] : nil },
               anchorKey: anchor.flatMap { oldKeys.indices.contains($0) ? oldKeys[$0] : nil },
               keeping: Set(visible), admitting: Set(fresh), updated: ids, stale: [], remap: { $0 })
    }

    /// Rebuilds `visible` in place and tells the views what moved (no reload, no scroll reset).
    private func reflow(lib: EngineLibrary, oldKeys: [String], selected: Set<String>, focusKey: String?,
                        anchorKey: String?, keeping: Set<Int>, admitting: Set<Int>, updated: [Int], stale: [Int],
                        remap: @escaping (Int) -> Int?) {
        let oldFocus = focus
        rebuildVisible(keeping: keeping, admitting: admitting)
        let newKeys = visible.map { lib.imageIDs[$0] }
        var position = [String: Int](minimumCapacity: newKeys.count)
        for (p, key) in newKeys.enumerated() { position[key] = p }
        selection = IndexSet(selected.compactMap { position[$0] })
        focus = focusKey.flatMap { position[$0] } ?? (visible.isEmpty ? nil : min(oldFocus ?? 0, visible.count - 1))
        if selection.isEmpty, let focus { selection = [focus] }
        anchor = anchorKey.flatMap { position[$0] } ?? focus
        func positions(_ ids: [Int]) -> IndexSet {
            IndexSet(ids.compactMap { positionOfID.indices.contains($0) && positionOfID[$0] >= 0 ? positionOfID[$0] : nil })
        }
        let change = VisibleChange(oldKeys: oldKeys, newKeys: newKeys, changed: positions(updated),
                                   thumbnails: positions(stale), remap: remap)
        libraryRevision += 1
        refreshSummary()
        liveObservers.forEach { $0.libraryDidUpdate(change) }
        notifySelection(scroll: false)
    }

    /// Full reload of `folder`, keeping the source (fallback when changes cannot be applied).
    private func reopen(_ folder: URL) {
        loadGeneration += 1
        let generation = loadGeneration
        let target = basketTarget
        Task.detached(priority: .userInitiated) {
            let result = Result { try EngineLibrary.open(folder: folder, basketTarget: target) }
            await MainActor.run {
                guard case .success(let lib) = result else { return }
                guard generation == self.loadGeneration, !self.isShuttingDownCull else {
                    self.retireCull(lib)
                    return
                }
                let source = self.source
                self.rememberOpenedFolder(lib, replacing: folder)
                self.install(lib)
                if !lib.isReadOnly, source != .all { self.setSource(source) }
            }
        }
    }

    // MARK: Accessors for AppKit views

    func item(at position: Int) -> PhotoItem { library.items[visible[position]] }
    func state(at position: Int) -> CullState { cull[visible[position]] }
    func status(at position: Int) -> ItemStatus { cull.statuses[visible[position]] }
    func isSuggestedBest(_ item: PhotoItem) -> Bool { cull.isSuggestedBest(item) }
    /// Assist's pre-filled decision for the cell (automated mode, undecided frames only).
    func suggestion(at position: Int) -> Decision? { assist.suggestion(for: visible[position]) }
    func groupSize(of item: PhotoItem) -> Int { library.groups[item.groupID].count }
    func indexInGroup(of item: PhotoItem) -> Int { item.id - library.groups[item.groupID].lowerBound }
    func item(id: Int) -> PhotoItem { library.items[id] }
    /// A photo's decision. `cull` is unobserved (per-item changes on 20k items must not
    /// invalidate SwiftUI bodies), so this read registers `decisionRevision` instead: a SwiftUI
    /// view that reads a state through here re-renders after every decision, undo and redo
    /// (UX-16 item 26: the burst strip cell kept its old badge because its own inputs had not
    /// changed and only its parent read the revision).
    func state(id: Int) -> CullState {
        _ = decisionRevision
        return cull[id]
    }

    // MARK: Library / Photo Edit workspace

    var isReviewing: Bool { viewMode == .review }
    var isReviewEditing: Bool { editingFromReview && isPhotoEditing }
    var isLibraryWorkspace: Bool { !isPhotoEditing && !isReviewing && viewMode != .document }
    var isPhotoEditing: Bool { photoEditing && viewMode != .document }
    var editTarget: PhotoItem? { isPhotoEditing ? focusedItem : nil }
    var canEnterPhotoEdit: Bool {
        if isReviewing { return reviewTargetItem.map { canOpenReviewEdit($0) } ?? false }
        return focusedItem != nil && source != .people && viewMode != .document
    }
    /// Empty panels describe the actual session state instead of sending Edit back to Loupe.
    var photoEditAvailabilityHint: String {
        switch developStatus {
        case .none: "Choose an editable photo and enter Photo Edit (D)"
        case .loading: "Opening photo…"
        case .unavailable(let reason): reason
        case .ready: ""
        }
    }

    var workspaceScope: String {
        if isReviewing { return selectedReviewEntry == nil ? "No review photo selected" : "Review actions apply to 1 photo" }
        if isPhotoEditing {
            guard let item = editTarget else { return "No photo selected" }
            return item.kind == .synthetic ? "Preview only · STUB" : "Editing 1 photo · \(item.kind.rawValue)" + (develop?.imageID == item.engineImage?.imageID ? developSourceRoute.map { " · " + $0.label } ?? "" : "")
        }
        if source == .people { return "People directory" }
        if compare != nil { return "Active candidate · decisions apply to 1 photo" }
        let count = focus.map { selection.contains($0) ? selectionCount : 1 } ?? 0
        if count == 0 { return "No photos selected" }
        return count == 1 ? "Decisions apply to 1 photo" : "\(count) selected · decisions apply to \(count) photos"
    }

    func workspaceKey(for item: PhotoItem) -> String {
        item.engineImage?.imageID ?? item.url?.standardizedFileURL.path ?? "stub:\(item.seed):\(item.id)"
    }

    private struct CapturedPhotoTarget {
        let owner: EngineLibrary?
        let imageID: String?
        let key: String
    }

    private func capturePhotoTarget(id: Int) -> CapturedPhotoTarget? {
        guard library.items.indices.contains(id) else { return nil }
        let item = library.items[id]
        return CapturedPhotoTarget(owner: engineLibrary, imageID: item.engineImage?.imageID,
                                   key: workspaceKey(for: item))
    }

    private func resolvePhotoTarget(_ target: CapturedPhotoTarget) -> Int? {
        guard engineLibrary === target.owner else { return nil }
        if let owner = target.owner, let imageID = target.imageID {
            return owner.itemOfImage[imageID]
        }
        return library.items.firstIndex { workspaceKey(for: $0) == target.key }
    }

    func requestLayeredCopy() {
        guard !isReviewing, source != .people, viewMode != .document, let item = focusedItem else { return }
        if let owner = engineLibrary, let imageID = item.engineImage?.imageID,
           agent.isMutating(imageID: imageID, library: owner) {
            statusMessage = "This photo is being updated; open it in Layers after the operation finishes"
            return
        }
        pendingLayeredCopyRequestID = nil
        layeredCopyRequest = LayeredCopyRequest(item: item, library: engineLibrary)
    }

    func createRequestedLayeredCopy() {
        guard let request = layeredCopyRequest else { return }
        layeredCopyRequest = nil
        guard request.library === engineLibrary else { return }
        if let owner = request.library, let imageID = request.item.engineImage?.imageID,
           agent.isMutating(imageID: imageID, library: owner) { return }
        pendingLayeredCopyRequestID = request.id
        guard let owner = request.library, let imageID = request.item.engineImage?.imageID else {
            pendingLayeredCopyRequestID = nil
            guard !developRecovery.hasUnresolvedSessions,
                  !developRecovery.hasActiveReservations else {
                statusMessage = "Finish saving the photo before opening Layers"
                return
            }
            if isPhotoEditing || isReviewing { commitReturnToLibrary(grid: false) }
            documents.editInLayers(request.item)
            return
        }
        let selected = selection
        let focusedKey = focusedItem.map { workspaceKey(for: $0) }
        let source = self.source
        let view = viewMode
        let generation = loadGeneration
        let barrier = prepareForRecipeRead(imageIDs: [imageID], library: owner)
        let savingMessage = "Saving photo before opening Layers…"
        layeredCopyStatusOwner = request.id
        statusMessage = savingMessage
        Task { [weak self] in
            var backendOwnsGate = false
            defer {
                if !backendOwnsGate {
                    barrier.finish()
                    if self?.pendingLayeredCopyRequestID == request.id { self?.pendingLayeredCopyRequestID = nil }
                    if self?.layeredCopyStatusOwner == request.id {
                        if self?.statusMessage == savingMessage { self?.statusMessage = nil }
                        self?.layeredCopyStatusOwner = nil
                    }
                }
            }
            guard await barrier.result().isSaved else {
                if self?.pendingLayeredCopyRequestID == request.id {
                    self?.statusMessage = "Finish saving this photo before opening Layers"
                    self?.pendingLayeredCopyRequestID = nil
                    self?.layeredCopyStatusOwner = nil
                }
                return
            }
            guard let self else { return }
            guard !self.developRecovery.hasUnresolvedSessions,
                  self.pendingLayeredCopyRequestID == request.id, self.engineLibrary === owner,
                  self.loadGeneration == generation,
                  !self.agent.isMutating(imageID: imageID, library: owner),
                  self.source == source, self.viewMode == view,
                  self.selection == selected,
                  self.focusedItem.map({ self.workspaceKey(for: $0) }) == focusedKey else { return }
            if self.isPhotoEditing || self.isReviewing {
                self.commitAdmittedNavigation { self.commitReturnToLibrary(grid: false) }
            }
            let dispatchedSource = self.source
            let dispatchedView = self.viewMode
            let dispatchedSelection = self.selection
            let dispatchedFocus = self.focusedItem.map { self.workspaceKey(for: $0) }
            backendOwnsGate = true
            self.documents.editInLayers(request.item, statusPublication: .caller, activateDocument: false) { [weak self, barrier] outcome in
                // DocumentWorkspace installs/selects before settling. This caller
                // publishes the destination only after the backend reservation drains.
                let mayShowInstalled: Bool
                if let model = self {
                    mayShowInstalled = model.pendingLayeredCopyRequestID == request.id
                        && model.engineLibrary === owner
                        && model.loadGeneration == generation
                        && model.source == dispatchedSource
                        && model.viewMode == dispatchedView
                        && model.selection == dispatchedSelection
                        && model.focusedItem.map({ model.workspaceKey(for: $0) }) == dispatchedFocus
                } else { mayShowInstalled = false }
                barrier.finish()
                guard let self else { return }
                if self.layeredCopyStatusOwner == request.id {
                    if self.statusMessage == savingMessage { self.statusMessage = nil }
                    self.layeredCopyStatusOwner = nil
                }
                if self.pendingLayeredCopyRequestID == request.id { self.pendingLayeredCopyRequestID = nil }
                if case .installed = outcome, mayShowInstalled {
                    self.requestViewMode(.document)
                    self.statusMessage = nil
                }
                // A backend may fail after the user has installed another
                // library or chosen another destination. Its cleanup still
                // drains, but its error no longer owns the visible status.
                if mayShowInstalled {
                    if case .failed(let message) = outcome { self.statusMessage = message }
                    if case .rejected(let message) = outcome { self.statusMessage = message }
                }
            }
        }
    }

    private func rememberLibraryPlace() {
        guard libraryReturnState == nil else { return }
        let keys = visible.map { workspaceKey(for: library.items[$0]) }
        func key(_ position: Int?) -> String? { position.flatMap { keys.indices.contains($0) ? keys[$0] : nil } }
        libraryReturnState = LibraryReturnState(
            selection: WorkspaceSelectionBookmark(order: keys, selected: Set(selection.compactMap { key($0) }),
                                                   focus: key(focus), anchor: key(anchor)),
            view: viewMode, compareKeys: compare?.ids.map { workspaceKey(for: library.items[$0]) },
            compareActive: compare?.active ?? 0, compareZoom: compare?.zoomToggles ?? 0,
            modeBeforeCompare: modeBeforeCompare,
            sidebarVisibility: documents.columnVisibility, inspectorVisible: showInspector)
    }

    func enterPhotoEdit() {
        deliverMode = false
        if isReviewing { editReviewedPhoto(); return }
        guard canEnterPhotoEdit, !isPhotoEditing else { return }
        rememberLibraryPlace()
        liveObservers.forEach { $0.workspaceWillEnterPhotoEdit() }
        beginPhotoEdit()
    }

    private func beginPhotoEdit() {
        workspaceTransition = true
        photoEditing = true
        documents.columnVisibility = .detailOnly
        viewMode = .loupe
        workspaceTransition = false
        refreshFocusSummary()
        notifySelection(scroll: false)
    }

    func returnToLibrary(grid: Bool = false) {
        guard isPhotoEditing || isReviewing, libraryReturnState != nil else { return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in self?.commitReturnToLibrary(grid: grid) }
    }

    /// UX-15 (item 18): Deliver chosen with a photo open. The session saves and closes through the
    /// navigation path first, like leaving for the Library does; Deliver is entered only once the
    /// Edit workspace has been left, so nothing of Edit draws under or over Deliver's columns.
    /// A save that cannot finish keeps Edit on screen and says so (`statusMessage`).
    func returnToLibraryThenDeliver() {
        guard isPhotoEditing || isReviewing, libraryReturnState != nil else { enterDeliver(); return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self else { return }
            self.commitReturnToLibrary(grid: false)
            self.enterDeliver()
        }
    }

    private func commitReturnToLibrary(grid: Bool) {
        guard isPhotoEditing || isReviewing, let saved = libraryReturnState else { return }
        if isPhotoEditing { liveObservers.forEach { $0.workspaceWillLeavePhotoEdit() } }
        workspaceTransition = true
        photoEditing = false
        explicitEditKey = nil
        editingFromReview = false
        documents.columnVisibility = saved.sidebarVisibility
        showInspector = saved.inspectorVisible
        libraryReturnState = nil
        let keys = visible.map { workspaceKey(for: library.items[$0]) }
        let restored = saved.selection.resolve(in: keys)
        relinking = true
        selection = restored.selected
        focus = restored.focus
        anchor = restored.anchor
        if !grid, saved.view == .compare, let pair = saved.compareKeys {
            let ids = pair.compactMap { key in keys.firstIndex(of: key).map { visible[$0] } }
            compare = ids.count == 2 ? ComparePair(ids: ids, active: saved.compareActive, zoomToggles: saved.compareZoom) : nil
            viewMode = compare == nil ? .loupe : .compare
        } else {
            viewMode = grid ? .grid : saved.view
        }
        modeBeforeCompare = saved.modeBeforeCompare
        relinking = false
        workspaceTransition = false
        refreshFocusSummary()
        notifySelection(scroll: false)
        liveObservers.forEach { $0.workspaceDidReturnToLibrary() }
        if restored.usedFallback { statusMessage = "The original photo left this view; returned to its nearest available neighbor" }
    }

    /// Source/filter changes are explicit Library navigation, never a hidden edit-scope mutation.
    func leavePhotoEditForLibraryChange() {
        if isPhotoEditing || isReviewing { returnToLibrary() }
    }

    // MARK: Review destination (session-local)

    var selectedReviewEntry: AgentReviewEntry? {
        reviewNavigation.selectedID.flatMap { agent.queue.entry($0) }
    }

    var reviewTargetItem: PhotoItem? {
        guard let entry = selectedReviewEntry, let target = agent.queueTarget(entry),
              let id = agent.currentItem(for: target), library.items.indices.contains(id) else { return nil }
        return library.items[id]
    }

    var reviewUnavailableReason: String? {
        guard let entry = selectedReviewEntry else { return nil }
        if let reason = entry.unavailableReason { return reason }
        guard let owner = agent.reviewLibrary else { return "This review has no available library owner." }
        guard engineLibrary === owner else {
            return "This queue belongs to another library session. Its actions are unavailable here."
        }
        return reviewTargetItem == nil ? "This photo is no longer available in the open library." : nil
    }

    /// Observation reserves this owner/photo through the caller's actual read or cancellation.
    /// It does not itself initiate an active editor close.
    func pendingDevelopSaveBarrier(imageID: String, library owner: EngineLibrary) -> DevelopRecoveryCoordinator.Gate {
        developRecovery.reserveObserve(owner: owner, imageIDs: [imageID])
    }

    func reconcileReviewNavigation() {
        reviewNavigation.reconcile(queue: agent.queue, generation: agent.reviewGeneration)
    }

    func enterReview() {
        guard viewMode != .document else { return }
        if isReviewEditing { returnFromPhotoEdit(); return }
        navigateAfterDevelopSave { [weak self] in self?.commitEnterReview() }
    }

    private func commitEnterReview() {
        deliverMode = false
        if isPhotoEditing { commitReturnToLibrary(grid: false) }
        guard !isReviewing else { reconcileReviewNavigation(); return }
        rememberLibraryPlace()
        liveObservers.forEach { $0.workspaceWillEnterReview() }
        reconcileReviewNavigation()
        statusMessage = nil
        workspaceTransition = true
        documents.columnVisibility = .detailOnly
        showInspector = true
        viewMode = .review
        workspaceTransition = false
        agent.persistReviewCursor()
        notifySelection(scroll: false)
    }

    func selectReviewPhoto(_ imageID: String) {
        navigateAfterDevelopSave { [weak self] in self?.commitSelectReviewPhoto(imageID) }
    }

    private func commitSelectReviewPhoto(_ imageID: String) {
        reviewNavigation.select(imageID, queue: agent.queue)
        agent.persistReviewCursor()
    }

    func moveReviewSelection(_ delta: Int) {
        navigateAfterDevelopSave { [weak self] in self?.commitMoveReviewSelection(delta) }
    }

    private func commitMoveReviewSelection(_ delta: Int) {
        if isReviewEditing { liveObservers.forEach { $0.workspaceWillLeavePhotoEdit() } }
        reviewNavigation.move(delta, queue: agent.queue)
        agent.persistReviewCursor()
        if isReviewEditing {
            explicitEditKey = reviewTargetItem.map { workspaceKey(for: $0) }
            // Missing rows must return to Review, never edit the underlying Library focus.
            guard explicitEditKey != nil else { returnFromPhotoEdit(); return }
            refreshFocusSummary()
            notifySelection(scroll: false)
        }
    }

    private func canOpenReviewEdit(_ item: PhotoItem) -> Bool {
        guard let ref = item.engineImage, let owner = engineLibrary else { return item.kind == .synthetic }
        return !agent.isMutating(imageID: ref.imageID, library: owner)
    }

    func editReviewedPhoto() {
        guard isReviewing, let item = reviewTargetItem, canOpenReviewEdit(item) else { return }
        openReviewPhotoForEditing(item.id)
    }

    func returnFromPhotoEdit() {
        guard isReviewEditing else { returnToLibrary(); return }
        navigateAfterDevelopSave { [weak self] in self?.commitReturnFromPhotoEdit() }
    }

    private func commitReturnFromPhotoEdit() {
        guard isReviewEditing else { return }
        liveObservers.forEach { $0.workspaceWillLeavePhotoEdit() }
        workspaceTransition = true
        photoEditing = false
        explicitEditKey = nil
        editingFromReview = false
        viewMode = .review
        workspaceTransition = false
        refreshFocusSummary()
        notifySelection(scroll: false)
    }

    func backFromReview() {
        if reviewNavigation.isDrafting { reviewNavigation.cancelRedo() }
        else { returnToLibrary() }
    }

    func acceptReviewedPhoto(advance: Bool) {
        guard isReviewing, let entry = selectedReviewEntry, let target = agent.queueTarget(entry) else { return }
        let generation = agent.reviewGeneration
        agent.accept(target) { [weak self] succeeded in
            guard let self, self.isReviewing, advance else { return }
            self.reviewNavigation.advanceAfterAccept(imageID: entry.imageID, generation: generation,
                                                     succeeded: succeeded, queue: self.agent.queue)
        }
    }

    func revertReviewedPhoto() {
        guard isReviewing, let entry = selectedReviewEntry, let target = agent.queueTarget(entry) else { return }
        agent.revert(target)
    }

    func redoReviewedPhoto() {
        let instruction = reviewNavigation.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isReviewing, !instruction.isEmpty, let entry = selectedReviewEntry,
              let target = agent.queueTarget(entry), agent.currentItem(for: target) != nil,
              !agent.isRunning, agent.busy.isEmpty else { return }
        agent.redo(target, instruction: instruction)
        reviewNavigation.cancelRedo()
    }

    // MARK: Selection

    /// A newer explicit destination abandons the Layers destination, even when
    /// its recipe-read reservation must keep draining before navigation admits.
    /// The handoff completion still owns clearing its status and finishing its gate.
    private func supersedePendingLayeredCopyForNavigation() {
        pendingLayeredCopyRequestID = nil
    }

    /// From mouse interaction in a collection view.
    func setSelectionFromUI(_ positions: IndexSet, clicked: Int?) {
        if positions.allSatisfy({ visible.indices.contains($0) }),
           clicked.map({ visible.indices.contains($0) }) ?? true,
           positions != selection || (clicked != nil && clicked != focus) {
            supersedePendingLayeredCopyForNavigation()
        }
        let sourceRevision = libraryRevision
        navigateAfterDevelopSave { [weak self] in
            guard let self, self.libraryRevision == sourceRevision else { return }
            self.commitSelectionFromUI(positions, clicked: clicked)
        }
    }

    private func commitSelectionFromUI(_ positions: IndexSet, clicked: Int?) {
        selection = positions
        if let clicked { focus = clicked; anchor = clicked }
        else if let f = focus, !positions.contains(f) { focus = positions.first; anchor = focus }
        refreshFocusSummary()
        notifySelection(scroll: false)
    }

    func select(position: Int, extend: Bool = false) {
        if visible.indices.contains(position),
           extend || selection != IndexSet(integer: position) || focus != position {
            supersedePendingLayeredCopyForNavigation()
        }
        let sourceRevision = libraryRevision
        navigateAfterDevelopSave { [weak self] in
            guard let self, self.libraryRevision == sourceRevision else { return }
            self.commitSelect(position: position, extend: extend)
        }
    }

    /// A grid double-click is one navigation: its selection must survive the
    /// Develop close along with the requested Loupe mode.
    func selectAndShowInLoupe(position: Int) {
        guard visible.indices.contains(position), let target = capturePhotoTarget(id: visible[position]) else { return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self, let id = self.resolvePhotoTarget(target),
                  self.positionOfID.indices.contains(id), self.positionOfID[id] >= 0 else { return }
            self.commitSelect(position: self.positionOfID[id], extend: false)
            self.viewMode = .loupe
        }
    }

    /// Tether auto-advance keeps Compare open, but otherwise selects and opens
    /// the newly filed frame as one admitted action.
    func selectAndAutoAdvance(id: Int) {
        guard positionOfID.indices.contains(id), positionOfID[id] >= 0,
              let target = capturePhotoTarget(id: id) else { return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self, let currentID = self.resolvePhotoTarget(target),
                  self.positionOfID.indices.contains(currentID), self.positionOfID[currentID] >= 0 else { return }
            self.commitSelect(position: self.positionOfID[currentID], extend: false)
            if self.viewMode != .compare { self.viewMode = .loupe }
        }
    }

    /// A tether tile first tries the current source, then its session album.
    /// Both the fallback source and final selection share the same save gate.
    func revealTetherItem(_ id: Int, fallbackAlbum: String?) {
        guard let target = capturePhotoTarget(id: id) else { return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self, let currentID = self.resolvePhotoTarget(target) else { return }
            if !(self.positionOfID.indices.contains(currentID) && self.positionOfID[currentID] >= 0),
               let fallbackAlbum {
                self.commitSetSource(.album(fallbackAlbum))
            }
            guard self.positionOfID.indices.contains(currentID), self.positionOfID[currentID] >= 0 else { return }
            self.commitSelect(position: self.positionOfID[currentID], extend: false)
        }
    }

    private func commitSelect(position: Int, extend: Bool) {
        guard !visible.isEmpty else { return }
        let p = min(max(position, 0), visible.count - 1)
        if extend, let a = anchor {
            selection = IndexSet(integersIn: min(a, p)...max(a, p))
        } else {
            selection = [p]
            anchor = p
        }
        focus = p
        refreshFocusSummary()
        notifySelection(scroll: true)
    }

    func select(id: Int) {
        if positionOfID.indices.contains(id), positionOfID[id] >= 0 { select(position: positionOfID[id]) }
    }

    func selectAll() {
        if viewMode == .document { documents.current?.selectAll(); return }
        guard !isReviewing, !isReviewEditing, !visible.isEmpty else { return }
        if selection != IndexSet(integersIn: 0..<visible.count) {
            supersedePendingLayeredCopyForNavigation()
        }
        navigateAfterDevelopSave { [weak self] in self?.commitSelectAll() }
    }

    private func commitSelectAll() {
        guard !visible.isEmpty else { return }
        selection = IndexSet(integersIn: 0..<visible.count)
        refreshFocusSummary()
        notifySelection(scroll: false)
    }

    func notifySelection(scroll: Bool) {
        // Identity, not just the count: a same-size selection can have different mixed fields.
        collections.focusDidChange()
        smartPreviewSelectionRevision += 1
        refreshSmartPreviewSelection()
        if let d = develop, d.itemID != focusedItem?.id { closeDevelop() }
        for o in liveObservers { o.selectionDidChange(scrollToFocus: scroll) }
    }

    // MARK: Navigation

    enum Move { case left, right, up, down }

    /// Grid: spatial arrows. Loupe: one frame at a time. `groupwise` (⌥ + arrows): ←/→ between groups,
    /// ↑/↓ within a group (docs/06 §3). Unfiltered, group moves come from the Rust session.
    func navigate(_ move: Move, groupwise: Bool, extend: Bool) {
        MainThreadWatchdog.shared.note("AppModel.navigate")
        if isReviewing || isReviewEditing {
            moveReviewSelection(move == .left || move == .up ? -1 : 1)
            return
        }
        if viewMode == .compare {
            if move == .left || move == .right { setCompareActive(move == .left ? 0 : 1) }
            return
        }
        guard let f = focus else { if !visible.isEmpty { select(position: 0) }; return }
        // UX-14: the burst view lands on the next burst's pick; ← → stay inside the burst. The
        // grouped grid's ↑ ↓ move a burst row at a time.
        if isBurstViewShown, !extend {
            switch (move, groupwise) {
            case (.right, true), (.down, false): moveBurst(1); return
            case (.left, true), (.up, false): moveBurst(-1); return
            case (.right, false): stepInBurst(1); return
            case (.left, false): stepInBurst(-1); return
            default: break
            }
        } else if isGroupedGridShown, !groupwise, !extend, move == .up || move == .down {
            moveBurst(move == .down ? 1 : -1)
            return
        }
        if groupwise {
            let groupMove: GroupMove = switch move {
            case .right: .nextGroup
            case .left: .previousGroup
            case .down: .nextInGroup
            case .up: .previousInGroup
            }
            let target: Int?
            if source == .all {
                do { target = try cull.navigate(groupMove, from: visible[f]).map { positionOfID[$0] } }
                catch { statusMessage = "Navigation failed: \(error.localizedDescription)"; return }
            } else {
                target = localGroupMove(groupMove, from: f)
            }
            guard let target, target >= 0 else {
                statusMessage = switch groupMove {
                case .nextGroup: "Last group"
                case .previousGroup: "First group"
                case .nextInGroup: "Last frame in group"
                case .previousInGroup: "First frame in group"
                }
                return
            }
            select(position: target)
            return
        }
        let cols = viewMode == .grid ? max(gridColumns, 1) : 1
        let target: Int = switch move {
        case .left: f - 1
        case .right: f + 1
        case .up: f - cols
        case .down: f + cols
        }
        guard target >= 0, target < visible.count else { return }
        select(position: target, extend: extend)
    }

    private func groupID(at p: Int) -> Int { library.items[visible[p]].groupID }

    /// Same semantics as `crates/cull`, over the filtered positions.
    private func localGroupMove(_ move: GroupMove, from f: Int) -> Int? {
        let g = groupID(at: f)
        switch move {
        case .nextGroup:
            var p = f + 1
            while p < visible.count, groupID(at: p) == g { p += 1 }
            return p < visible.count ? p : nil
        case .previousGroup:
            var start = f
            while start > 0, groupID(at: start - 1) == g { start -= 1 }
            guard start > 0 else { return nil }
            let pg = groupID(at: start - 1)
            var p = start - 1
            while p > 0, groupID(at: p - 1) == pg { p -= 1 }
            return p
        case .nextInGroup:
            return f + 1 < visible.count && groupID(at: f + 1) == g ? f + 1 : nil
        case .previousInGroup:
            return f > 0 && groupID(at: f - 1) == g ? f - 1 : nil
        }
    }

    // MARK: Culling

    func perform(_ action: CullAction) {
        guard !isPhotoEditing, !isReviewing else { return }
        if let pair = compare {
            run { try self.cull.apply(action, to: [pair.activeID]) }
            return
        }
        guard let f = focus else { return }
        let positions = selection.contains(f) ? selection : IndexSet(integer: f)
        let ids = positions.map { visible[$0] }
        guard run({ try self.cull.apply(action, to: ids) }) else { return }
        if isBurstViewShown, action.advances, positions.count == 1 {
            advanceInBurst(from: f)
        } else if autoAdvance, action.advances, positions.count == 1, f + 1 < visible.count {
            select(position: f + 1)
        }
    }

    /// Visible item ids in display order.
    var visibleIDs: [Int] { visible }

    /// A cull mutation from another controller (assist): reflected like a key press.
    @discardableResult
    func runCull(_ body: () throws -> CullChange) -> Bool { run(body) }

    /// Assist predictions changed: re-sort when sorting by confidence, else redraw the cells.
    func assistDidChange() {
        if assist.sortByConfidence || !assist.enabled {
            refreshVisible()
        } else {
            liveObservers.forEach { $0.itemsDidChange(IndexSet(integersIn: 0..<visibleCount)) }
        }
    }

    func assistItemsChanged(_ ids: [Int]) {
        var positions = IndexSet()
        for id in ids where positionOfID.indices.contains(id) && positionOfID[id] >= 0 { positions.insert(positionOfID[id]) }
        liveObservers.forEach { $0.itemsDidChange(positions) }
    }

    /// Runs a controller mutation and reflects its changes. Returns false on failure.
    @discardableResult
    private func run(_ body: () throws -> CullChange) -> Bool {
        do {
            didChange(try body())
            return true
        } catch {
            statusMessage = "Could not save decision: \(error.localizedDescription)"
            refreshSummary()
            return false
        }
    }

    /// K: keep the group's suggested best, reject the rest (one undo step), then move on.
    func keepBestRejectRest() {
        guard let f = focus else { return }
        let item = self.item(at: f)
        guard groupSize(of: item) > 1 else {
            statusMessage = "Keep best needs a group of 2 or more frames"
            return
        }
        do {
            let (best, change) = try cull.keepBestRejectRest(group: item.groupID)
            didChange(change)
            showToast("Kept \(library.items[best].name), rejected \(groupSize(of: item) - 1) in G\(item.groupID + 1)", undoable: true)
            if isBurstViewShown { if !autoAdvance || !moveBurst(1) { select(id: best) } }
            else if autoAdvance, let next = localGroupMove(.nextGroup, from: f) { select(position: next) }
            else { select(id: best) }
        } catch {
            statusMessage = "Keep best failed: \(error.localizedDescription)"
        }
    }

    /// Edit ▸ Undo / Redo titles: the People view names the engine's people edit.
    var undoMenuTitle: String { isReviewing ? "Undo (Edit photo first)" : isPhotoEditing ? "Undo Photo Edit" : viewMode != .document && source == .people ? people.undoTitle : "Undo" }
    var redoMenuTitle: String { isReviewing ? "Redo (Edit photo first)" : isPhotoEditing ? "Redo Photo Edit" : viewMode != .document && source == .people ? people.redoTitle : "Redo" }

    func undo() {
        if viewMode == .document {
            if let doc = documents.current { doc.undo() } else { statusMessage = "Nothing to undo" }
            return
        }
        if isReviewing { statusMessage = "Use Edit photo to undo recipe changes"; return }
        // The People view (grid or detail) is frontmost: ⌘Z replays the engine's people history.
        if source == .people && !isPhotoEditing {
            Task { await people.undo(); reportPeople() }
            return
        }
        if isPhotoEditing {
            guard let d = develop, d.itemID == focusedItem?.id, d.history.canUndo else { statusMessage = "Nothing to undo"; return }
            developHistoryMove("Undo", label: d.history.headLabel) { try d.undo() }
            return
        }
        if let d = develop, d.history.canUndo, undoDomain == .develop || !cull.canUndo {
            developHistoryMove("Undo", label: d.history.headLabel) { try d.undo() }
            return
        }
        do {
            guard let change = try cull.undo() else { statusMessage = "Nothing to undo"; return }
            didChange(change)
            if let current = change.current ?? (change.ids.count == 1 ? change.ids[0] : nil), compare == nil {
                select(id: current)
            }
            statusMessage = "Undo: \(change.ids.count) image\(change.ids.count == 1 ? "" : "s")"
            if toast?.undoable == true { toast = nil }
            if assist.enabled { assist.refresh() }
        } catch {
            statusMessage = "Undo failed: \(error.localizedDescription)"
        }
    }

    func redo() {
        if viewMode == .document {
            if let doc = documents.current { doc.redo() } else { statusMessage = "Nothing to redo" }
            return
        }
        if isReviewing { statusMessage = "Use Edit photo to redo recipe changes"; return }
        if source == .people && !isPhotoEditing {
            Task { await people.redo(); reportPeople() }
            return
        }
        if isPhotoEditing {
            guard let d = develop, d.itemID == focusedItem?.id, d.history.canRedo else { statusMessage = "Nothing to redo"; return }
            developHistoryMove("Redo", label: nil) { try d.redo() }
            return
        }
        if let d = develop, d.history.canRedo, undoDomain == .develop || !cull.canRedo {
            developHistoryMove("Redo", label: nil) { try d.redo() }
            return
        }
        do {
            guard let change = try cull.redo() else { statusMessage = "Nothing to redo"; return }
            didChange(change)
            if let current = change.current, compare == nil { select(id: current) }
            statusMessage = "Redo: \(change.ids.count) image\(change.ids.count == 1 ? "" : "s")"
            if assist.enabled { assist.refresh() }
        } catch {
            statusMessage = "Redo failed: \(error.localizedDescription)"
        }
    }

    private func didChange(_ change: CullChange) {
        undoDomain = .cull
        decisionRevision += 1
        tether.decisionsDidChange()
        assist.itemsDecided(change.ids)
        collections.cullDidChange(albums: change.albumsChanged)
        var positions = IndexSet()
        for id in change.ids where positionOfID[id] >= 0 { positions.insert(positionOfID[id]) }
        refreshSummary()
        liveObservers.forEach { $0.itemsDidChange(positions) }
    }

    private func refreshSummary() {
        counts = cull.counts
        canUndo = cull.canUndo
        canRedo = cull.canRedo
        if albums != cull.albums {
            albums = cull.albums
            collections.reloadNodes()
        }
        if basketTarget != cull.basketTarget { basketTarget = cull.basketTarget }
        refreshFocusSummary()
    }

    private func refreshFocusSummary() {
        let explicit = explicitEditKey.flatMap { key -> PhotoItem? in
            if let owner = engineLibrary {
                return owner.itemOfImage[key].map { owner.items[$0] }
            }
            return library.items.first { workspaceKey(for: $0) == key }
        }
        let libraryItem = focus.flatMap { visible.indices.contains($0) ? item(at: $0) : nil }
        if let it = explicitEditKey == nil ? libraryItem : explicit {
            let f = positionOfID.indices.contains(it.id) && positionOfID[it.id] >= 0 ? positionOfID[it.id] : nil
            if focusedItem != it {
                // Renumbered by an in-place update: same photo, no reload of its panels.
                let samePhoto = it.engineImage != nil && focusedItem?.engineImage == it.engineImage
                focusedItem = it
                if !samePhoto {
                    assist.refreshFaces()
                }
            }
            if focusedPosition != f { focusedPosition = f }
            let s = cull[it.id]
            if focusedState != s { focusedState = s }
            let st = cull.statuses[it.id]
            if focusedStatus != st { focusedStatus = st }
            let best = cull.isSuggestedBest(it)
            if focusedIsBest != best { focusedIsBest = best }
            cull.setCurrent(it.id)
        } else {
            focusedItem = nil
            focusedPosition = nil
            focusedState = CullState()
            focusedStatus = ItemStatus()
            focusedIsBest = false
        }
        if selectionCount != selection.count {
            selectionCount = selection.count
        }
    }

    // MARK: Toast

    /// Bottom centre above the agent row: 5 s for an undoable action, 15 s with details, 3 s for
    /// a status message. A plain status never replaces an undoable toast that is still up.
    func showToast(_ message: String, undoable: Bool, details: [String] = [], seconds: Double? = nil) {
        if !undoable, details.isEmpty, let current = toast, current.undoable || !current.details.isEmpty { return }
        let t = Toast(message: message, undoable: undoable, details: details)
        toast = t
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds ?? (details.isEmpty ? 5 : 15)))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }

    // MARK: Basket and albums

    func setBasketTarget(_ name: String) {
        do {
            try cull.setBasketTarget(name)
            UserDefaults.standard.set(cull.basketTarget, forKey: Self.basketTargetKey)
            refreshSummary()
            liveObservers.forEach { $0.itemsDidChange(IndexSet(integersIn: 0..<visibleCount)) }
            statusMessage = "Basket target: \(cull.basketTarget)"
        } catch {
            statusMessage = "Could not set basket target: \(error.localizedDescription)"
        }
    }

    func promptNewBasketTarget() {
        let alert = NSAlert()
        alert.messageText = "New Basket Album"
        alert.informativeText = "B adds the focused photos to this album. The album is created on the first add."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Album name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Set Target")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard let window = mainWindow else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            let name = field.stringValue
            MainActor.assumeIsolated {
                if response == .alertFirstButtonReturn { self?.setBasketTarget(name) }
            }
        }
    }

    /// Photos the next library action applies to: the selection, else the focused photo
    /// (the active side in compare).
    var targetIDs: [Int] { targetIDs(limit: Int.max) }

    /// Panels compare a bounded sample. Do not materialize Select All's 20k IDs
    /// just to discard everything after the first 500.
    func targetIDs(limit: Int) -> [Int] {
        guard limit > 0, !isReviewing else { return [] }
        if isPhotoEditing { return focusedItem.map { [$0.id] } ?? [] }
        if let pair = compare { return [pair.activeID] }
        guard let f = focus else { return [] }
        let positions = selection.contains(f) ? selection : IndexSet(integer: f)
        return positions.prefix(limit).map { visible[$0] }
    }

    /// library.json changed outside the cull session (sidebar, add to album, keyword tree).
    func libraryDidChange(message: String? = nil) {
        cull.reloadLibrary()
        refreshSummary()
        refreshVisible { collections.refreshMatches() }
        if let message { statusMessage = message }
    }

    // MARK: Safe delete (docs/06 §4.2)

    /// ⌫: inside an album removes from that album only, and says so. Elsewhere it does nothing
    /// destructive and points at the separate "Delete from Disk…" command.
    func deletePressed() {
        switch source {
        case .smartAlbum, .notInAlbum:
            statusMessage = "\(source.title) is a saved search: change its rule to change what it shows. Nothing was removed."
            return
        case .group:
            statusMessage = "Open an album to remove photos from it. Nothing was removed."
            return
        default: break
        }
        guard case .album(let name) = source else {
            statusMessage = "Delete only removes photos from an album. To remove files use Cull ▸ Delete from Disk… (⌘⌫)"
            return
        }
        guard let f = focus else { return }
        let positions = selection.contains(f) ? selection : IndexSet(integer: f)
        let ids = positions.map { visible[$0] }
        guard run({ try self.cull.removeFromAlbum(name, ids: ids) }) else { return }
        showToast("Removed \(ids.count) from “\(name)”. Files were not deleted.", undoable: true)
        setSource(.album(name))
    }

    func confirmDeleteFromDisk() {
        guard isEngineBacked, let f = focus, let window = mainWindow else {
            statusMessage = "Delete from Disk needs a folder of real files"
            return
        }
        let positions = compare != nil ? IndexSet() : (selection.contains(f) ? selection : IndexSet(integer: f))
        let ids = compare.map { [$0.activeID] } ?? positions.map { visible[$0] }
        let n = ids.count
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = n == 1 ? "Move “\(library.items[ids[0]].name)” to the Trash?"
            : "Move \(n) photos to the Trash?"
        alert.informativeText = "The original files and their sidecars (.xmp, edits) move to the Trash and are removed "
            + "from every album. This cannot be undone with ⌘Z; use Put Back in the Finder."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn else { return }
                self?.deleteFromDisk(ids)
            }
        }
    }

    /// The trashed photos leave the catalog and the open library in place (the rest of the
    /// library, its filters and the undo history stay).
    private func deleteFromDisk(_ ids: [Int]) {
        guard let lib = engineLibrary else { return }
        let imageIDs = ids.filter(lib.imageIDs.indices.contains).map { lib.imageIDs[$0] }
        do {
            let trashed = try cull.moveToTrash(ids)
            let msg = "Moved \(trashed.count) photo\(trashed.count == 1 ? "" : "s") to the Trash"
            showToast(msg, undoable: false)
            _ = try lib.engine.forgetMissing(imageIds: imageIDs)
            syncLibrary { self.statusMessage = msg }
        } catch {
            statusMessage = "Delete from disk failed: \(error.localizedDescription)"
            _ = try? lib.engine.forgetMissing(imageIds: imageIDs)
            syncLibrary()
        }
    }

    // MARK: Compare (2-up)

    /// C: the two selected frames, or the focused frame and its neighbour in the group.
    func enterCompare() {
        navigateAfterDevelopSave { [weak self] in self?.commitEnterCompare() }
    }

    /// The Compare menu command returns from Edit/Review and opens Compare in
    /// the same saved navigation, so a pending close cannot discard the return.
    func requestLibraryCompare() {
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self else { return }
            if self.isPhotoEditing || self.isReviewing { self.commitReturnToLibrary(grid: false) }
            self.commitEnterCompare()
        }
    }

    private func commitEnterCompare() {
        guard let f = focus else { return }
        var ids: [Int]
        if selection.count >= 2 {
            ids = selection.prefix(2).map { visible[$0] }
        } else {
            let id = visible[f]
            let next = localGroupMove(.nextInGroup, from: f) ?? localGroupMove(.previousInGroup, from: f)
                ?? (f + 1 < visible.count ? f + 1 : (f > 0 ? f - 1 : nil))
            guard let next else { statusMessage = "Compare needs two photos"; return }
            ids = [id, visible[next]].sorted()
        }
        modeBeforeCompare = viewMode == .compare ? modeBeforeCompare : viewMode
        compare = ComparePair(ids: ids, active: ids[0] == visible[f] ? 0 : 1)
        viewMode = .compare
        statusMessage = "Compare: ← → pick side · Return chooses (keep it, reject the other) · Z zoom · Esc back"
    }

    func exitCompare() {
        let focusID = compare?.activeID
        viewMode = modeBeforeCompare
        if let focusID { select(id: focusID) }
    }

    func setCompareActive(_ side: Int) {
        guard var pair = compare, pair.active != side else { return }
        pair.active = side
        compare = pair
    }

    func toggleCompareZoom() {
        compare?.zoomToggles += 1
    }

    /// Return in compare: keep the active frame, reject the other (one undo step). The next
    /// undecided frame of the group takes the rejected side; otherwise compare ends.
    func chooseInCompare() {
        guard let pair = compare else { return }
        let winner = pair.activeID, loser = pair.otherID
        guard run({ try self.cull.decide([(winner, .keep), (loser, .reject)]) }) else { return }
        let group = library.groups[library.items[winner].groupID]
        let challenger = group.first { id in
            id != winner && id != loser && cull[id].decision == .undecided && positionOfID[id] >= 0
        }
        if let challenger {
            var next = pair
            next.ids[1 - pair.active] = challenger
            compare = next
            statusMessage = "Kept \(library.items[winner].name). Next challenger: \(library.items[challenger].name)"
        } else {
            showToast("Kept \(library.items[winner].name), rejected \(library.items[loser].name)", undoable: true)
            exitCompare()
        }
    }

    // MARK: Defect sweep

    func defectFindings(_ rules: [DefectRule]) -> [DefectFinding] {
        do { return try cull.defectSweep(rules) } catch {
            statusMessage = "Defect sweep failed: \(error.localizedDescription)"
            return []
        }
    }

    func applyDefectSweep(_ ids: [Int]) {
        guard !ids.isEmpty else { return }
        guard run({ try self.cull.apply(.reject, to: ids) }) else { return }
        showToast("Rejected \(ids.count) frame\(ids.count == 1 ? "" : "s") from the defect sweep", undoable: true)
    }

    // MARK: Smart Previews (source-only native API integration)

    var smartPreviewTargets: [SmartPreviewTarget] {
        // Observe selection identity through its existing revision, not only count.
        _ = libraryRevision
        _ = smartPreviewSelectionRevision
        _ = focusedItem
        _ = selectionCount
        return targetIDs.compactMap { id in
            guard library.items.indices.contains(id) else { return nil }
            let item = library.items[id]
            guard item.kind == .raw, let ref = item.engineImage else { return nil }
            return SmartPreviewTarget(id: ref.imageID, name: item.name)
        }
    }

    func smartPreviewBadge(for item: PhotoItem) -> String? {
        guard let ref = item.engineImage else { return nil }
        if ref.lightroomSmartPreview { return "Smart Preview" }
        return smartPreviews.libraryBadge(imageID: ref.imageID)
    }

    private func refreshSmartPreviewSelection() {
        let item = focusedItem
        smartPreviews.select(imageID: item?.kind == .raw ? item?.engineImage?.imageID : nil)
    }

    func checkSmartPreviewStatus() {
        let item = focusedItem
        smartPreviews.select(imageID: item?.kind == .raw ? item?.engineImage?.imageID : nil, refresh: true)
    }

    func setPreferSmartPreviews(_ value: Bool) {
        guard preferSmartPreviews != value, !developRecovery.hasActiveReservations else { return }
        guard let owner = engineLibrary, let item = focusedItem, let ref = item.engineImage else {
            preferSmartPreviews = value
            UserDefaults.standard.set(value, forKey: SmartPreviewPreference.key)
            return
        }
        let generation = loadGeneration
        let barrier = prepareForRecipeRead(imageIDs: [ref.imageID], library: owner)
        Task { [weak self] in
            let result = await barrier.result()
            // Reopening inside an active read reservation is forbidden. Release only
            // after actual close/drain, then perform the same owner/generation checks.
            barrier.finish()
            guard let self, self.engineLibrary === owner, self.loadGeneration == generation,
                  self.focusedItem?.engineImage?.imageID == ref.imageID else { return }
            guard result.isSaved else {
                self.statusMessage = "Finish saving this photo before changing editing source"
                return
            }
            self.preferSmartPreviews = value
            UserDefaults.standard.set(value, forKey: SmartPreviewPreference.key)
            self.smartPreviews.invalidateStatus(imageID: ref.imageID)
            if self.viewMode == .loupe, let current = self.focusedItem { self.openDevelop(for: current) }
        }
    }

    func cancelSmartPreviewBatch() {
        smartPreviewCancelRequested = true
        smartPreviews.cancel()
    }

    func runSmartPreviewBatch(_ action: SmartPreviewController.Action) {
        let targets = smartPreviewTargets
        guard !targets.isEmpty else {
            statusMessage = "Select indexed RAW photos to manage Smart Previews"
            return
        }
        guard !smartPreviewBatchActive, let owner = engineLibrary,
              !developRecovery.hasActiveReservations,
              !targets.contains(where: { agent.isMutating(imageID: $0.id, library: owner) }) else { return }
        let controller = smartPreviews
        let generation = loadGeneration
        // Retain the same recipe-read reservation through the entire native drain.
        let barrier = prepareForRecipeRead(imageIDs: Set(targets.map(\.id)), library: owner)
        smartPreviewBatchActive = true
        smartPreviewCancelRequested = false
        Task { [weak self, controller] in
            defer {
                barrier.finish()
                self?.smartPreviewBatchActive = false
                if let self, self.smartPreviews === controller, self.loadGeneration == generation,
                   self.engineLibrary === owner, self.viewMode == .loupe, self.develop == nil,
                   !self.developRecovery.hasUnresolvedSessions, let item = self.focusedItem {
                    self.openDevelop(for: item)
                }
            }
            let result = await barrier.result()
            guard let self, self.engineLibrary === owner, self.loadGeneration == generation,
                  self.smartPreviews === controller else { return }
            guard result.isSaved else {
                self.statusMessage = "Smart Previews: finish saving pending photo edits first"
                return
            }
            guard !self.smartPreviewCancelRequested else { return }
            await controller.run(action, targets: targets)
            // Results belong to the captured batch; no global status overwrite after selection changes.
            if self.smartPreviews === controller { self.refreshSmartPreviewSelection() }
        }
    }

    // MARK: Offline previews (OF-2) — begin
    // docs/design/offline/SPEC.md "OF-2: app contract". Everything offline-specific in this
    // class lives between these markers; the other touches are one-liners marked `OF-2`.

    /// The background builder for the open library (one per `install`, like `smartPreviews`).
    private(set) var offlinePreviews = OfflinePreviews()
    @ObservationIgnored private var offlineAPI: SmartPreviewAPI?
    @ObservationIgnored private var offlineSyncTask: Task<Void, Never>?

    /// The drive the open folder lives on, by name (the roots list, else the `/Volumes/<name>`
    /// path), for the offline copy. Nil on the boot volume or with no folder.
    var libraryVolumeName: String? {
        guard let folder = library.folder else { return nil }
        if let root = libraryRoots.first(where: { $0.path == folder.path }), let name = root.volumeName { return name }
        let parts = folder.pathComponents
        if parts.count > 2, parts[1] == "Volumes" { return parts[2] }
        return nil
    }

    /// The Edit header's position line says the preview, not the original, is open.
    var editingOfflinePreviewLabel: String? {
        isPhotoEditing && develop != nil && developSourceRoute == .smartPreview ? OfflineCopy.editingOfflinePreview : nil
    }

    /// The empty state and banner copy for an offline library.
    var offlineEmptyMessage: String { OfflineCopy.emptyMessage(volume: libraryVolumeName) }
    var offlineBanner: String { OfflineCopy.banner(volume: libraryVolumeName) }

    private func installOfflinePreviews(_ lib: any PhotoLibrary, api: SmartPreviewAPI?) {
        offlinePreviews.cancel()
        offlineSyncTask?.cancel()
        offlineSyncTask = nil
        offlineAPI = api
        let engine = lib as? EngineLibrary
        let controller = OfflinePreviews(
            api: api, folder: engine?.folder?.path, originalAvailable: engine?.isReadOnly == false,
            isKeeper: { [weak self] imageID in
                guard let self, let itemID = self.engineLibrary?.itemOfImage[imageID],
                      self.library.items.indices.contains(itemID) else { return false }
                return self.cull[itemID].decision == .keep
            },
            gate: { [weak self] in
                guard let self else { return "closed" }
                if self.developStatus == .loading { return "a photo is opening" }
                if self.developRecovery.hasActiveReservations { return "an export or print is running" }
                if self.smartPreviewBatchActive { return "a Smart Preview batch is running" }
                if self.assist.isRunning { return "the folder is being measured for culling" }
                return nil
            })
        controller.onPhotoBuilt = { [weak self, weak controller] imageID in
            guard let self, let controller, self.offlinePreviews === controller else { return }
            self.offlinePhotoDidChange(imageID)
        }
        offlinePreviews = controller
        controller.start()
        controller.refreshRootCoverage(paths: libraryRoots.filter { !$0.attached }.map(\.path))
        if engine != nil, engine?.isReadOnly == false { syncPendingOfflineEdits() }
    }

    /// A preview was made or synchronized: its status badge and thumbnail are stale.
    private func offlinePhotoDidChange(_ imageID: String) {
        smartPreviews.invalidateStatus(imageID: imageID)
        guard let itemID = engineLibrary?.itemOfImage[imageID], library.items.indices.contains(itemID) else { return }
        loader.invalidate(library.items[itemID])
        libraryRevision += 1
        let positions = IndexSet(positionOfID.indices.contains(itemID) && positionOfID[itemID] >= 0 ? [positionOfID[itemID]] : [])
        liveObservers.forEach { $0.thumbnailsDidChange(positions) }
    }

    /// A Develop session for the photo is open or opening: its journal waits for the next reconnect.
    private func isDevelopOpen(imageID: String, owner: EngineLibrary) -> Bool {
        if develop?.imageID == imageID { return true }
        if developRecovery.matchingSession(owner: owner, imageID: imageID) != nil { return true }
        return activeDevelopOpen != nil && focusedItem?.engineImage?.imageID == imageID
    }

    /// Reconnect: journaled offline edits for photos in the open (online) library are written to
    /// the sidecars one at a time off the main actor; one toast says how many.
    func syncPendingOfflineEdits() {
        guard let lib = engineLibrary, !lib.isReadOnly, let api = offlineAPI, offlineSyncTask == nil else { return }
        let ids = Set(lib.imageIDs)
        offlineSyncTask = Task { @MainActor [weak self] in
            let outcome = await OfflineEditSync.run(
                api: api, libraryIDs: ids,
                isOpen: { id in self?.isDevelopOpen(imageID: id, owner: lib) ?? true },
                shouldContinue: { self?.engineLibrary === lib },
                didSynchronize: { id, _ in self?.offlinePhotoDidChange(id) })
            guard let self else { return }
            self.offlineSyncTask = nil
            guard self.engineLibrary === lib else { return }
            if let text = outcome.toast { self.showToast(text, undoable: false) }
            if outcome.wrote + outcome.failed + outcome.refreshed > 0 { self.offlinePreviews.refreshCoverage() }
        }
    }

    /// A volume mounted or unmounted: an offline library whose drive is back reopens on the
    /// originals (which runs the sync); an online one checks for journals to write.
    private func offlineVolumesDidChange() {
        guard let lib = engineLibrary, let folder = lib.folder else { return }
        if lib.isReadOnly {
            let generation = loadGeneration
            Task.detached(priority: .utility) {
                let available = (try? LibraryOpenRouter.originalFolderAvailable(folder)) ?? false
                await MainActor.run {
                    guard available, generation == self.loadGeneration, self.engineLibrary === lib, !self.isLoading else { return }
                    self.openFolder(folder, message: "Opened \(lib.title) from “\(self.libraryVolumeName ?? lib.title)”")
                }
            }
        } else {
            syncPendingOfflineEdits()
        }
    }

    /// Settings ▸ "Make this folder available offline now".
    func makeFolderAvailableOffline() { offlinePreviews.buildNow() }

    // MARK: Offline previews (OF-2) — end

    // MARK: Develop (Basic panel on the engine)

    /// Opens the session for an indexed photo. Called by the loupe when it shows an image.
    func openDevelop(for item: PhotoItem) {
        MainThreadWatchdog.shared.note("AppModel.openDevelop")
        // The matching owner/photo's pending sessions were captured before the
        // mutation began. Do not create a new stale session after that barrier.
        if let owner = engineLibrary, let ref = item.engineImage,
           agent.isMutating(imageID: ref.imageID, library: owner) { return }
        if let controller = develop, let owner = engineLibrary, let ref = item.engineImage,
           developLibrary === owner, controller.imageID == ref.imageID {
            if controller.itemID != item.id { controller.relink(itemID: item.id) }
            liveObservers.forEach { $0.developDidChange() }
            return
        }
        guard item.kind != .synthetic, let ref = item.engineImage, let owner = engineLibrary else {
            developStatus = .unavailable(item.kind == .synthetic
                ? "Stub items have no pixels to develop" : "Develop needs an indexed photo (\(item.kind.rawValue))")
            return
        }
        guard developRecovery.canOpen(owner: owner, imageID: ref.imageID) else {
            developStatus = .unavailable("Finish saving this photo before opening another editor")
            return
        }
        closeDevelop()
        developStatus = .loading
        let generation = loadGeneration
        let opener = developControllerOpener
        let preferPreview = preferSmartPreviews
        let previews = smartPreviews
        let volumeName = libraryVolumeName // OF-2: for the missing-preview message
        // Establish the explicit open target synchronously; an old async opener
        // may never change a newer selection while awaiting asset validation.
        previews.select(imageID: item.kind == .raw ? ref.imageID : nil)
        let token = UUID()
        let recovery = developRecovery
        let task = Task { [weak self, recovery, owner] in
            defer {
                self?.settlePendingDevelopOpen(token: token)
                recovery.finishOpen(token: token)
            }
            do {
                let controller: DevelopController
                if item.kind == .raw {
                    let snapshot = try await previews.statusForOpening(imageID: ref.imageID)
                    try Task.checkCancellation()
                    controller = try await SmartPreviewRouting.open(snapshot, preferPreview: preferPreview, volumeName: volumeName) { route in
                        switch route {
                        case .original: try await opener(ref, item.id)
                        case .smartPreview: try await DevelopController.open(ref, itemID: item.id, source: .smartPreview)
                        }
                    }
                } else {
                    controller = try await opener(ref, item.id)
                }
                guard recovery.producedOpen(controller, owner: owner, token: token) else { return }
                guard let self, !Task.isCancelled, self.activeDevelopOpen == token, generation == self.loadGeneration,
                      self.engineLibrary === owner,
                      self.focusedItem?.engineImage?.imageID == ref.imageID else {
                    let id = recovery.register(owner: owner, controller: controller,
                                               displayName: item.name)
                    recovery.transferOpen(token: token, to: id)
                    _ = await recovery.requestClose(id).value
                    return
                }
                let id = self.install(develop: controller, library: owner)
                recovery.transferOpen(token: token, to: id)
            } catch {
                guard let self, !Task.isCancelled, self.activeDevelopOpen == token,
                      generation == self.loadGeneration, self.engineLibrary === owner,
                      self.focusedItem?.engineImage?.imageID == ref.imageID else { return }
                self.developStatus = .unavailable(error.localizedDescription)
            }
        }
        developTask = task
        activeDevelopOpen = token
        recovery.beginOpen(owner: owner, imageID: ref.imageID, token: token, task: task)
    }

    /// A cancelled or superseded opener may still return a controller that must
    /// be closed by the recovery registry. Its UI loading state belongs only to
    /// this token; a later owner/photo opener must keep its own status.
    private func settlePendingDevelopOpen(token: UUID) {
        guard activeDevelopOpen == token else { return }
        activeDevelopOpen = nil
        developTask = nil
        if develop == nil, developStatus == .loading {
            developStatus = .none
            liveObservers.forEach { $0.developDidChange() }
        }
    }

    private func install(develop controller: DevelopController, library owner: EngineLibrary?)
        -> DevelopRecoveryCoordinator.SessionID {
        developTask = nil
        activeDevelopOpen = nil
        let sessionID = developRecovery.register(owner: owner, controller: controller,
            displayName: focusedItem?.name ?? controller.imageID,
            onClose: { [weak self] id, outcome in
                self?.publishDevelopClose(outcome, sessionID: id)
            })
        developSessionID = sessionID
        develop = controller
        developSourceRoute = controller.sourceRoute
        developLibrary = owner
        developStatus = .ready
        developHistory = controller.history
        developRevision += 1
        developSaving = controller.isSaving
        developSavedAt = nil
        controller.onSaveStateChange = { [weak self, weak controller] in
            guard let self, let controller, self.develop === controller else { return }
            self.developSaving = controller.isSaving
        }
        controller.onFrame = { [weak self, weak controller] frame in
            guard let self, let controller else { return }
            self.developDidRender(frame, controller)
            self.updateDevelopRenderNotice(controller)
        }
        // The item id can change while the session is open (in-place library updates).
        controller.onSaved = { [weak self, weak controller, weak owner] _ in
            guard let self, let controller, let owner, self.engineLibrary === owner,
                  let itemID = owner.itemOfImage[controller.imageID] else { return }
            self.developDidSave(itemID: itemID, source: controller.sourceRoute)
        }
        controller.onFailure = { [weak self] message in self?.statusMessage = "Develop: \(message)" }
        if ProcessInfo.processInfo.arguments.contains("--develop-selftest"), !developSelfTestRan {
            developSelfTestRan = true
            enterPhotoEdit()
            runDevelopSelfTest(controller)
        } else if ProcessInfo.processInfo.arguments.contains("--hdr-selftest"), !developSelfTestRan {
            developSelfTestRan = true
            enterPhotoEdit()
            runHDRSelfTest(controller)
        }
        updateDevelopRenderNotice(controller, initial: true)
        if developRenderNotice == nil && !controller.ignoredSettings.isEmpty {
            statusMessage = "Develop: \(controller.ignoredSettings.count) imported setting(s) are kept but not rendered yet"
        }
        liveObservers.forEach { $0.developDidChange() }
        return sessionID
    }

    /// Notices for `item` only while it is the photo open in Develop.
    func developRenderNotices(for item: PhotoItem?) -> [String] {
        guard let develop, let imageID = item?.engineImage?.imageID,
              imageID == develop.imageID else { return [] }
        return developRenderNoticeList
    }

    /// A late frame cannot publish another photo's note or replace a newer error.
    /// Reads the controller's cached notices: no FFI call or session lock per frame.
    private func updateDevelopRenderNotice(_ controller: DevelopController, initial: Bool = false) {
        guard develop === controller else { return }
        let previous = developRenderNotice
        let notices = controller.renderNotices
        if developRenderNoticeList != notices { developRenderNoticeList = notices }
        let message = notices.isEmpty ? nil : "Develop: " + notices.joined(separator: " ")
        developRenderNotice = message
        if let message {
            if initial || statusMessage == previous || statusMessage == nil { statusMessage = message }
        } else if statusMessage == previous {
            statusMessage = nil
        }
    }

    /// Starts one shared close. A failure retains the editor and its callbacks.
    private func publishDevelopClose(_ outcome: DevelopRecoveryCoordinator.Outcome,
                                     sessionID: DevelopRecoveryCoordinator.SessionID) {
        guard developSessionID == sessionID else { return }
        switch outcome {
        case .saved:
            if statusMessage == developRenderNotice { statusMessage = nil }
            developRenderNotice = nil
            developRenderNoticeList = []
            develop = nil
            developSourceRoute = nil
            developLibrary = nil
            developSessionID = nil
            developStatus = .none
            developHistory = nil
            developSaving = false
            developSavedAt = nil
            renderReadout = nil
        case .failed(_, let message):
            guard developRecovery.presentations.contains(where: { presentation in
                guard presentation.id == sessionID,
                      case .failed = presentation.phase else { return false }
                return true
            }) else { return }
            developStatus = .ready
            statusMessage = "Develop: \(message)"
        }
        liveObservers.forEach { $0.developDidChange() }
    }

    @discardableResult
    func closeDevelop() -> Task<DevelopRecoveryCoordinator.Outcome, Never>? {
        MainThreadWatchdog.shared.note("AppModel.closeDevelop")
        let cancelledPendingOpen = activeDevelopOpen != nil
        developTask?.cancel()
        developTask = nil
        activeDevelopOpen = nil
        if cancelledPendingOpen, develop == nil, developStatus == .loading {
            developStatus = .none
            liveObservers.forEach { $0.developDidChange() }
        }
        guard let sessionID = developSessionID else { return nil }
        let task = developRecovery.requestClose(sessionID)
        return task
    }

    /// Quit: saves and closes every Develop session, waiting at most `timeout`. Returns the first
    /// save failure to put to the photographer; nil when everything saved or the bound elapsed
    /// (edits autosave as they are made, so a close that never returns loses nothing on disk).
    func closeDevelopForQuit(timeout: Duration) async -> String? {
        closeDevelop()
        let closes = developRecovery.requestCloseAll()
        guard !closes.isEmpty else { return nil }
        statusMessage = "Saving edits before quitting…"
        let (outcomes, sink) = AsyncStream<String?>.makeStream()
        Task {
            var failure: String?
            for close in closes {
                if case .failed(_, let message) = await close.value, failure == nil { failure = message }
            }
            sink.yield(failure)
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            sink.yield(nil)
        }
        var first = outcomes.makeAsyncIterator()
        let failure = await first.next() ?? nil
        timer.cancel()
        sink.finish()
        return failure
    }

    /// Reserve target photos before a consumer can suspend or read their recipes.
    func prepareForRecipeRead(imageIDs: Set<String>, library owner: EngineLibrary) -> DevelopRecoveryCoordinator.Gate {
        let gate = developRecovery.reserveInitiate(owner: owner, imageIDs: imageIDs)
        if developLibrary === owner, let controller = develop, imageIDs.contains(controller.imageID) {
            closeDevelop()
        }
        return gate
    }

    func prepareForAgent(imageIDs: Set<String>, library owner: EngineLibrary) -> DevelopRecoveryCoordinator.Gate {
        prepareForRecipeRead(imageIDs: imageIDs, library: owner)
    }

    private func developDidRender(_ frame: DevelopFrame, _ controller: DevelopController) {
        offlinePreviews.noteLoupeFrame() // OF-2: the builder stays quiet for 2 s after a frame
        for o in liveObservers { o.developDidRender(frame, controller: controller) }
        selfTestFrames?.append(frame)
        guard showRenderReadout, frame.isFinal else { return }
        pendingReadout = frame.readout
        if readoutTask == nil {
            readoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                self.renderReadout = self.pendingReadout
                self.readoutTask = nil
            }
        }
    }

    /// Recipe + XMP were written: refresh the grid thumbnail (recipe-hash keyed) and the status.
    private func developDidSave(itemID: Int, source: DevelopSourceRoute) {
        MainThreadWatchdog.shared.note("AppModel.developDidSave")
        // Autosaves must not repeatedly hash/decode full originals and proxies.
        if library.items.indices.contains(itemID), let ref = library.items[itemID].engineImage {
            smartPreviews.didSave(imageID: ref.imageID, source: source)
        }
        if let d = develop, d.itemID == itemID {
            developHistory = d.history
            developSaving = d.isSaving
            developSavedAt = Date()
        }
        guard library.items.indices.contains(itemID) else { return }
        loader.invalidate(library.items[itemID])
        if library.items[itemID].engineImage?.previewSource == .smartPreview { libraryRevision += 1 }
        var positions = IndexSet()
        if positionOfID.indices.contains(itemID), positionOfID[itemID] >= 0 { positions.insert(positionOfID[itemID]) }
        refreshFocusSummary()
        liveObservers.forEach { $0.thumbnailsDidChange(positions); $0.itemsDidChange(positions) }
        // The derived status (edited / exported) is one catalog read: on a worker (ST-2), then
        // the cell redraws.
        let generation = loadGeneration
        Task { [weak self] in
            guard let self, await self.cull.refreshStatusesOffMain([itemID]), self.loadGeneration == generation else { return }
            self.libraryItemsChanged([itemID])
        }
    }

    /// Items whose derived status changed outside a cull action (an export): redraw their cells.
    func libraryItemsChanged(_ itemIDs: [Int]) {
        var positions = IndexSet()
        for id in itemIDs where positionOfID.indices.contains(id) && positionOfID[id] >= 0 { positions.insert(positionOfID[id]) }
        refreshFocusSummary()
        liveObservers.forEach { $0.itemsDidChange(positions) }
    }

    /// `--develop-selftest`: the Exposure slider's own path (coalesced per display frame, then a
    /// final mouse-up commit), timed by the engine's `render_ms` per frame.
    private func runDevelopSelfTest(_ controller: DevelopController) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))   // first paint settles
            guard let self, self.develop === controller else {
                SelfTestHost.logLibraryResult("develop-selftest", "FAIL controller lost before test")
                SelfTestHost.finishLibraryTest("develop-selftest", failures: 1)
                return
            }
            self.selfTestFrames = []
            let id = controller.itemID
            let steps = ProcessInfo.processInfo.arguments.contains("--timing-selftest") ? 120 : 60
            for i in 0...steps {
                self.setAdjustment(.exposure, 1.5 * Double(i) / Double(steps), final: i == steps, for: id)
                if SelfTestHost.isBackground || ProcessInfo.processInfo.arguments.contains("--timing-selftest") {
                    controller.flushPending() // background windows may pause their display link
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            try? await Task.sleep(for: .seconds(1))
            self.developRevision += 1   // the sliders were bypassed: show the new values
            let frames = self.selfTestFrames ?? []
            self.selfTestFrames = nil
            let drag = frames.filter { $0.dirtyStage == "Tone" }.map(\.renderMs).sorted()
            guard !drag.isEmpty else {
                SelfTestHost.logLibraryResult("develop-selftest", "FAIL no tone frames")
                SelfTestHost.finishLibraryTest("develop-selftest", failures: 1)
                return
            }
            let q = { (p: Double) in drag[Int(Double(drag.count - 1) * p)] }
            let level = frames.last.map { "L\($0.level)" } ?? "?"
            let line = String(format: "develop-selftest: %d tone frames at %@, engine sink median %.1f ms, p90 %.1f ms, max %.1f ms (not app input-to-display); backend %@; residency unavailable; history: %@",
                              drag.count, level, q(0.5), q(0.9), q(1), controller.info.backend,
                              controller.history.headLabel ?? "-")
            FileHandle.standardError.write(Data((line + "\n").utf8))
            self.statusMessage = line
            SelfTestHost.finishLibraryTest("develop-selftest", failures: 0)
        }
    }

    /// `--hdr-selftest` (M2-22): switches HDR on, drags the headroom slider 0 → max like a user
    /// would (coalesced per display frame), reports the ring format, the frame's peak value and
    /// the float-path frame times, then leaves HDR on for a screenshot. On an SDR screen (without
    /// `TESSERA_EDR_OVERRIDE`) it reports the SDR fallback instead.
    private func runHDRSelfTest(_ controller: DevelopController) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))   // first paint settles
            guard let self, self.develop === controller else {
                SelfTestHost.logLibraryResult("hdr-selftest", "FAIL controller lost before test")
                SelfTestHost.finishLibraryTest("hdr-selftest", failures: 1)
                return
            }
            let say = { (line: String) in
                FileHandle.standardError.write(Data((line + "\n").utf8))
                self.statusMessage = line
            }
            let p = controller.presentation
            DevelopTools.shared.apply(controller.hdrPatch(true), final: true, label: "HDR On")
            try? await Task.sleep(for: .seconds(1))
            guard controller.presentation.floatSurfaces else {
                say(String(format: "hdr-selftest: %@; ring %@; HDR stays in the recipe (hdr=%@), loupe SDR",
                           p.readout, controller.surfacesAreFloat ? "RGBA16F" : "RGBA8",
                           controller.hdrEnabled ? "on" : "off"))
                let validFallback = controller.hdrEnabled && !controller.surfacesAreFloat
                say(validFallback ? "hdr-selftest: N/A EDR float rendering on SDR presentation; SDR fallback verified"
                    : "hdr-selftest: FAIL invalid SDR fallback")
                SelfTestHost.finishLibraryTest("hdr-selftest", failures: validFallback ? 0 : 1)
                return
            }
            self.selfTestFrames = []
            let maxStops = controller.presentation.maxStops
            let control = HDRControls.headroom(maxStops: maxStops)
            for i in 0...30 {
                DevelopTools.shared.set(control, maxStops * Double(i) / 30, final: i == 30)
                if SelfTestHost.isBackground { controller.flushPending() }
                try? await Task.sleep(for: .milliseconds(16))
            }
            try? await Task.sleep(for: .seconds(1))
            self.developRevision += 1
            let frames = (self.selfTestFrames ?? []).filter { $0.isFinal && !$0.isOverlay }
            self.selfTestFrames = nil
            let times = frames.map(\.renderMs).sorted()
            guard let last = frames.last, let surface = controller.surface(last.surfaceID), !times.isEmpty else {
                say("hdr-selftest: FAIL no frames")
                SelfTestHost.finishLibraryTest("hdr-selftest", failures: 1)
                return
            }
            let q = { (x: Double) in times[Int(Double(times.count - 1) * x)] }
            // Peak linear value of the float frame (values above 1.0 are EDR headroom).
            var peak: Float = 0
            let float = IOSurfaceGetPixelFormat(surface) == DevelopController.floatSurfacePixelFormat
            if float {
                IOSurfaceLock(surface, .readOnly, nil)
                let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: Float16.self)
                let stride = IOSurfaceGetBytesPerRow(surface) / 2
                for y in 0..<last.height {
                    for x in 0..<last.width {
                        for c in 0..<3 { peak = max(peak, Float(base[y * stride + x * 4 + c])) }
                    }
                }
                IOSurfaceUnlock(surface, .readOnly, nil)
            }
            let engine = (try? controller.session.presentationHeadroom()) ?? 0
            say(String(format: "hdr-selftest: %@; ring %@; engine headroom %.1f×; frame peak %.2f; %d headroom frames at L%d, render median %.1f ms, p90 %.1f ms, max %.1f ms; backend %@; history: %@",
                       controller.presentation.readout, float ? "RGBA16F" : "RGBA8", engine, peak, times.count,
                       last.level, q(0.5), q(0.9), q(1), controller.info.backend, controller.history.headLabel ?? "-"))
            if !float { say("hdr-selftest: FAIL expected float surface") }
            SelfTestHost.finishLibraryTest("hdr-selftest", failures: float ? 0 : 1)
        }
    }

    func adjustment(_ key: BasicKey, for itemID: Int) -> Double {
        guard let d = develop, d.itemID == itemID, let p = key.parameter else { return defaultValue(key) }
        return d.value(p)
    }

    /// Double-click target: as-shot white balance, zero otherwise.
    func defaultValue(_ key: BasicKey) -> Double {
        guard let d = develop else { return key.defaultValue }
        switch key {
        case .temperature: return Double(d.info.asShotTemperature)
        case .tint: return Double(d.info.asShotTint)
        default: return key.defaultValue
        }
    }

    /// Hot path from the NSControl slider: no SwiftUI state is touched while dragging. Values are
    /// coalesced per display frame; the final value (mouse-up) becomes one undo step.
    func setAdjustment(_ key: BasicKey, _ value: Double, final: Bool, for itemID: Int) {
        guard let d = develop, d.itemID == itemID, let p = key.parameter else { return }
        if final, p.isWhiteBalance, value == defaultValue(key) {
            d.setAsShotWhiteBalance()
        } else {
            d.set(p, value, interactive: !final)
        }
        guard final else { return }
        d.commit(label: key.historyLabel(value))
        undoDomain = .develop
        developHistory = d.history
    }

    /// Records the live develop changes as one undo step (the develop panels and tools).
    func commitDevelop(label: String) {
        guard let d = develop else { return }
        d.commit(label: label)
        undoDomain = .develop
        developHistory = d.history
    }

    /// UX-13: the Before toolbar button or `\` held shows the photo's original state through the
    /// history checkout the Edits stack uses (no step is recorded); releasing returns to the head
    /// step. Nothing happens with nothing to compare (no applied step).
    func setShowingBefore(_ on: Bool) {
        guard let d = develop, developStatus == .ready, isPhotoEditing, on != showingBefore else { return }
        if on {
            d.flushPending()
            guard let head = d.historyItems().first(where: { $0.isHead && $0.applied }) else { return }
            beforeHeadStep = head.id
            guard (try? d.checkoutHistory(nil)) != nil else { beforeHeadStep = nil; return }
        } else if let head = beforeHeadStep {
            beforeHeadStep = nil
            _ = try? d.checkoutHistory(head)
        }
        showingBefore = on
        developHistory = d.history
        developRevision += 1
    }

    func resetDevelop() {
        guard let d = develop else { return }
        developHistoryMove("Reset", label: nil) { try d.reset() }
    }

    func restoreSnapshot(_ name: String) {
        guard let d = develop else { return }
        developHistoryMove("Snapshot “\(name)”", label: nil) { try d.restoreSnapshot(named: name); return true }
    }

    func promptSnapshot() {
        guard let d = develop, let window = mainWindow else {
            statusMessage = "Snapshots need a RAW open in the loupe"
            return
        }
        let alert = NSAlert()
        alert.messageText = "New Snapshot"
        alert.informativeText = "Names the current develop state so you can return to it."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = "Snapshot \(d.history.snapshots.count + 1)"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn, let self, let d = self.develop else { return }
                do {
                    try d.snapshot(named: name)
                    self.developHistory = d.history
                    self.statusMessage = "Snapshot “\(name)” saved"
                } catch {
                    self.statusMessage = "Snapshot failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func developHistoryMove(_ verb: String, label: String?, _ body: () throws -> Bool) {
        guard let d = develop else { return }
        do {
            let moved = try body()
            undoDomain = .develop
            developHistory = d.history
            developRevision += 1
            statusMessage = moved ? [verb, label].compactMap { $0 }.joined(separator: ": ") : "Nothing to \(verb.lowercased())"
        } catch {
            statusMessage = "\(verb) failed: \(error.localizedDescription)"
        }
    }

    // MARK: Agent edits (WP M3-11)

    /// Inspection callers (People and tether) retain Library Loupe and its culling keys.
    func showInLoupe(_ itemID: Int) {
        guard let target = capturePhotoTarget(id: itemID) else { return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self, let currentID = self.resolvePhotoTarget(target) else { return }
            self.commitShowInLoupe(currentID)
        }
    }

    /// A People face's Show in Loupe command also leaves the People source.
    /// Keep that source change and focus change in one saved navigation.
    func showInAllPhotosLoupe(_ itemID: Int) {
        guard let target = capturePhotoTarget(id: itemID) else { return }
        supersedePendingLayeredCopyForNavigation()
        navigateAfterDevelopSave { [weak self] in
            guard let self, let currentID = self.resolvePhotoTarget(target) else { return }
            self.commitSetSource(.all)
            self.commitShowInLoupe(currentID)
        }
    }

    private func commitShowInLoupe(_ itemID: Int) {
        if isPhotoEditing || isReviewing { commitReturnToLibrary(grid: false) }
        if positionOfID.indices.contains(itemID), positionOfID[itemID] < 0 {
            assist.clearPersonFilter()
            if positionOfID[itemID] < 0 { commitSetSource(.all) }
        }
        if positionOfID.indices.contains(itemID), positionOfID[itemID] >= 0 {
            commitSelect(position: positionOfID[itemID], extend: false)
        }
        viewMode = .loupe
    }

    /// Review's explicit edit target is independent of the filtered Library selection.
    func openReviewPhotoForEditing(_ itemID: Int) {
        guard isReviewing, library.items.indices.contains(itemID),
              canOpenReviewEdit(library.items[itemID]) else { return }
        editingFromReview = true
        explicitEditKey = workspaceKey(for: library.items[itemID])
        beginPhotoEdit()
    }

    /// The agent changed these photos' recipes: thumbnails, derived status, the inspector's
    /// provenance, and the develop session of the focused photo (reopened on the new recipe).
    func agentDidEdit(_ itemIDs: [Int]) {
        var positions = IndexSet()
        for id in itemIDs where library.items.indices.contains(id) {
            loader.invalidate(library.items[id])
            if positionOfID[id] >= 0 { positions.insert(positionOfID[id]) }
        }
        cull.refreshStatuses(itemIDs)
        refreshFocusSummary()
        liveObservers.forEach { $0.thumbnailsDidChange(positions); $0.itemsDidChange(positions) }
        agentRevision += 1
        if viewMode == .loupe, let item = focusedItem, itemIDs.contains(item.id), develop == nil {
            openDevelop(for: item)
        }
    }

    // MARK: Misc

    func requestScrollBenchmark() {
        viewMode = .grid
        for o in liveObservers { (o as? ScrollBenchmarkRunner)?.runScrollBenchmark() }
    }

    static func ms(_ t: TimeInterval) -> String {
        t < 1 ? "\(Int((t * 1000).rounded())) ms" : String(format: "%.2f s", t)
    }
}

@MainActor protocol ScrollBenchmarkRunner: AnyObject {
    func runScrollBenchmark()
}
