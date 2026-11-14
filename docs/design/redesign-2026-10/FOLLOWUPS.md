# Redesign follow-ups (after UX-10 … UX-14, 2026-10-13)

Open items found while merging and installing the first five work packages. Ordered by how
much they would annoy Rut.

1. **Thumbnails of healed / AI-masked photos.** The thumbnail renderer (`tessera-ffi/src/preview.rs`,
   `render_thumbnail`) failed on DSC02488 after UX-13 wrote a heal spot and AI mask groups into its
   recipe; the grid and filmstrip cell stayed blank. `f7f6bb55` makes the loader fall back to the
   embedded preview and log the engine's reason (`log show --predicate 'subsystem == "dev.tessera.app"'`).
   Still to do: make the thumbnail path render exactly what Develop renders (same mask rasters,
   same retouch hook), or render thumbnails of edited photos from the Develop session's own output.
2. **`tessera render` (CLI) refuses recipes with retouch spots** ("no renderer is registered"):
   register `brush::render_retouch` there as develop.rs and preview.rs do.
3. **Triage thresholds** were calibrated on one Sony shoot (`CullTriage.BlurThresholds`: sharpness
   ≤ min(p15, 0.08), or motion ≥ 0.45 with sharpness ≤ min(p30, 0.25)). Validate on a dim indoor
   shoot and on a phone JPEG folder before trusting the counts.
4. **Header exposure in Cull** ("1/640 f/4") needs `ExposureTime` / `FNumber` in the catalog's
   metadata fields; the scan does not store them yet.
5. **Light appearance** keeps the pre-redesign amber/graphite set; a custom accent does not carry
   into Light until the parity pass (SPEC §2 says dark-only for now).
6. **Clear the crowd** is a background-quieting look, not distraction removal: the LaMa/Remove path
   exists only for Document sessions.
7. **"More from how you usually edit"** runs the style-profile agent; its card shows the plain photo
   until a synchronous recipe from the style profile exists.
8. **Loupe "Shortcuts" hint** still peeks under the agent field in Edit.
9. **Two keystrokes-to-the-wrong-app incidents** during automation: UX-12 and UX-14 both found
   System Events targeting the frontmost app. Rule for every later WP: drive only a copy of a
   few RAWs in the scratch directory, never the owner's real folder, and never by frontmost.
10. **Stray sidecar** `DSC02488.ARW.xmp` in the World Cup folder (WB 6300 K, a heal spot, AI masks)
    was written by those runs; the owner decides whether to delete it.
11. **Deliver (UX-15) leftovers.** Instagram is "fit inside 1080 × 1350", not a 4:5 crop: export has
    no crop, so a landscape photo lands at 1080 × 720 (the cell says so). The size estimate is
    bytes-per-megapixel by format and quality, labelled "about"; the engine could report the
    real figure after a dry run. Engine items carry no pixel size (`PhotoItem.pixelWidth` is 0),
    so Deliver reads the file header through ImageIO per photo (cached); the scan should store
    it with the other metadata (see item 4). Evidence was rendered in-process
    (`DeliverEvidenceTests`, `TESSERA_DELIVER_EVIDENCE` + `TESSERA_DELIVER_SHOOT`) because the
    automation shell had no screen-recording permission; a SwiftUI `ScrollView` draws a white
    ground in those renders, so the grid scrolls only when the cells do not fit.

## After ST-1 / ST-2 (2026-10-16)

12. **Engine memory.** ~~On the 8-RAW sample the footprint sits at 2.3–3.5 GB after closing everything (0.7 GB after the scan alone; ~64 MB per opened photo stays behind). Nothing on the Swift side references it (`EngineSessionMemoryTests`); it is the engine's shared renderer/memo cache and per-image residue in `crates/`. Needs a cap and release-on-close in image-core.~~ Done (ST-3). `TESSERA_MEM_TRACE=1` prints the engine's cache table at scan/open/close (`Engine::memory_report()` over FFI); `sample_shoot_memory_table` (`TESSERA_SAMPLE_SHOOT=<dir>`) is the evidence. The holders were the GPU resident memo (511 MB, never released on close), the recycled device buffers (up to 1 GB) and macOS 26 malloc keeping freed large blocks resident (~650 MB; `malloc_zone_pressure_relief` returns 0). Fix: release the image's memo pages and the session's rasters on close, a memo budget of 15 % of RAM (`TESSERA_CACHE_BUDGET_MB`) in place of 512 MB each, and a global allocator that `mmap`s blocks ≥ 128 KiB so they leave the footprint on free. Engine-only, 8-ARW sample: after closing everything 1.70 GB → 0.31 GB; peak with one session open 1.75 → 1.18 GB; no growth across reopening the same photos. With the shell (`EngineSessionMemoryTests`, five fixture RAWs): 304 MB after closing everything, 1.52 GB peak. The engine-side scan retains nothing (9 MB); the 650 MB the Swift test shows after the scan is the shell's own (the test process and its previews).
13. **`index_folder` scans under the catalog lock** (183–686 ms holds under load): the index crate's scan is one `&mut self` pass (stat → EXIF → write). The UI no longer queues behind it for lookups (separate reader), but `list_images`/`roots` answer Busy during it. Split the scan into read-outside / write-inside passes.
14. **AI masks re-segment on session open** ~~for recipes that already carry AI masks (seen as a 2.5 s `AiMaskJob` on the owner's folder). Load the saved rasters instead.~~ Done (ST-3): computed rasters are stored per image under `mask-cache/<image id>/` when segmentation finishes and loaded (off the session lock, "Loaded" in the panel) on the first render that uses them; only a missing raster segments. Rasters created before ST-3 were never stored, so those recipes segment once more and are stored then. Thumbnails (item 1) could load from the same store.
15. **`getHistogram` per frame and the `DevelopSession` per-tick calls stay on the main actor** by design; measure them under the watchdog on a 61 MP file.
16. **`cargo test -p tessera-ffi` alone fails two understanding tests** (`suggestion_jobs_report_progress…`, `accept_is_catalog_only…`: "blue" no longer maps onto an existing Colors > Blue). They pass when the engine crates are tested together, so it is feature unification in the test build; pin the feature in `tessera-ffi`'s dev-dependencies so the single-crate run matches.
17. **UI collisions reported by the owner on the work Mac** are still unlocated: needs a screenshot and the window size; the layout audit passes at 1440×900 and up.

## UX-15: collisions located (2026-10-16, screenshots on the sample shoot at 1385 × 868 pt)

Item 17 is located. Evidence: `docs/design/redesign-2026-10/evidence/UX-15/` (`before/` and
`after/`, rendered in-process by `CollisionEvidenceTests` with `TESSERA_UX15_EVIDENCE` and
`TESSERA_UX15_SHOOT` on a copy of the five fixture RAWs at 1385 × 868; see its README) and the
session screenshots described here. All on the 8-ARW sample shoot, window 1385 × 868.

**Fixed by the UX-15 collisions package (2026-10-16); what remains is noted per item.**

18. **Deliver drawn over an open Develop session.** Switching Cull → Edit → Deliver with a photo
    open leaves the Edit panel (Light/Color/Detail/Optics/Effects/Edits), the six Try cards, the
    develop tool strip and the "Rendering…" capsule on screen *under and over* Deliver's own
    columns; Deliver's "Finish saving the photo before leaving this workspace" and "Ready. The
    agent can also do this…" lines print across the Try cards. A mode switch must close or
    suspend the develop chrome first (save-and-close like navigation does), and Deliver shows
    only its columns, its grid and the agent field.
    *Done:* `selectShellMode(.deliver)` with a photo open goes through
    `AppModel.returnToLibraryThenDeliver()` (the `navigateAfterDevelopSave` path: save, close,
    leave Edit, then `enterDeliver`); a save that cannot finish keeps Edit up and says so. The
    views gate the Edit panel, the HUDs and the Try cards on `isPhotoEditing && shellMode == .edit`
    and `DeliverView` on `deliverMode && !isPhotoEditing`. `ShellModeSwitchTests`; evidence
    `after/06-deliver-switching.png` (captured 0.3 s after the switch) and `07-deliver-settled.png`.
19. **Edit never leaves "Rendering…".** The loupe showed the photo at thumbnail size (about
    120 × 80 pt, centred, not scaled to the loupe) with a loose "Rendering…" capsule at the top
    of the panel for over a minute. Cause: the develop open waited on the catalog lock held by
    `flush_drive → Index::roots()` (PF-1, fixed on main). The shell side still needs: the
    embedded preview scaled to fit the loupe immediately, the capsule inside the Edits readout
    line rather than floating, and after 2 s a reason ("Waiting for the engine · 12 s").
    *Done:* `LoupePlacement.fit(magnify:)` lets a preview frame (not an engine frame) scale past
    1:1, so the thumbnail and then the embedded preview fill the loupe at once; the histogram
    strip stays empty while opening and the Edits readout carries "Rendering…", then after 2 s
    `DevelopLoadingReadout.text` ("Rendering… · Waiting for the engine · 12 s", a `TimelineView`
    ticking each second from `AppModel.developLoadingSince`). `DevelopLoadingReadoutTests`;
    evidence `after/04-edit-opening.png` (0.4 s after the switch; the fixtures open in under 2 s,
    so the reason text is covered by the unit test only).
20. **Toast over the quick-action chips.** In Cull the "Opened sample-shoot: 8 images" toast
    sits exactly on the "Keep the pick in every burst · Reject the blurry ones · Find closed
    eyes" chip row above the agent field. The toast belongs above the chips (one row up), or
    the chips hide while a toast shows.
    *Done:* the toast is one row up, `Theme.Space.s` above the agent row (chips included), and
    every mode keeps that band clear (`Theme.Height.toastBand` = 44 pt added to the burst view's
    bottom padding, `CullWorkspace.gridBottomInset` and Deliver's preview padding), so it also
    never sits on the burst view's action buttons (where the in-process render had it) or
    Deliver's status line. `ToastLayoutTests` measures the toast, the chips, the burst actions
    and Deliver's status line through `ShellLayoutProbe`; evidence `after/01-cull-toast.png`.
21. **Bottom progress bar in Cull.** "Measuring sharpness and exposure for culling · 0 / 8 ·
    DSC02497.ARW · Stop" is a full-width bar at the bottom while the Cull column already says
    "Sorting the shoot while it loads: 0 of 8 measured". One place: the column line gets the
    Stop control; the bar goes.
    *Done:* `AssistProgressBar` is gone; the Cull column's line reads "Sorting the shoot while
    it loads: n of m measured" (a face pass names itself) with the Stop button
    (`library.assist.stop`). With the panel hidden (Tab) the pass runs without an indicator.
22. **Inspector in Cull is a wall of prose.** With the panel open: Image, Selection (three rows
    of chips), Assist (two-line paragraph), People, Agent Edit (paragraph + button), Keywords
    (field + "Suggested" + paragraph + "Keyword List" + paragraph), Metadata (eight fields +
    paragraph), Photo Edit (button + paragraph). Keep one short line per section at most and
    move the rest to `.help`; Keywords and Metadata collapsed by default in Cull; drop the
    "Photo Edit" section (Edit is a mode).
    *Done:* Assist, People, Agent Edit, Keywords (Suggested, Keyword List) and Metadata keep one
    short line each and carry the explanations as tooltips; Keywords and Metadata start
    collapsed (`PanelSection` remembers the person's choice in `InspectorPanel.<title>`); the
    Photo Edit section is removed (`library.inspector.editPhoto` dropped from the established
    identifiers). Evidence `after/03-cull-loupe-panel.png`. The Image rows stay: they are values,
    not prose.
23. **Grid view.** Burst 3's two thumbnails stayed blank while bursts 1–2 drew (the strip in
    Burst view had drawn them). The built-preview thumbnails carry a "Smart Preview" text label
    inside the cell; a small glyph in the corner, not text. "review" is a bare lowercase link.
    *Done:* a cell whose request returned without an image (the engine declined, the embedded
    preview was unreadable, the preview event stream closed) stayed blank for good:
    `ThumbnailCell.resumeLoading` only re-asked after a *cancelled* request, never a *finished*
    one. The cell now tracks `delivered` and asks again whenever it is shown without an image
    (`PreviewRequest.isFinished`); the loader gives a pending render one more pass after its
    event stream ends and logs every flight that ends empty under `dev.tessera.app`/`thumbnails`
    (there was no log line for this case before, which is why the owner's screenshot had no
    trace). The exact engine-side reason on the owner's shoot is not reproduced here (the
    fixtures render every thumbnail); the log now names it. The Smart Preview state is a
    chip-sized corner glyph (`BadgeOverlayView.smartPreviewGlyphFrame`, tooltip = the text) and
    the row header has a secondary **Review** button (`SecondaryHeaderButton`).
    `ThumbnailRetryTests`; evidence `after/02-cull-grid.png` (the fixtures carry no Smart
    Previews, so the glyph is covered by the layout test).
24. **Raw error text in menus.** Library ▸ Smart Previews shows
    `TesseraFFI.BridgeError.Failure(message: "…")`: `BridgeError` needs `LocalizedError`
    (`errorDescription` = the message) and every surface shows `localizedDescription`.
    *Done:* the generated binding already conformed, with `errorDescription` =
    `String(reflecting:)`; `crates/tessera-ffi/uniffi.toml` now sets
    `omit_localized_error_conformance = true` (the checked-in `TesseraFFI.swift` is edited to
    what the generator emits with it; the next `build-ffi.sh` produces the same) and
    `TesseraCore/BridgeError+LocalizedError.swift` supplies the conformance with the message.
    Audit: `CullShutdownQueue` showed `String(describing:)`, now `localizedDescription`;
    `EngineCall.isBusy` matches the `Busy` case directly. `BridgeErrorDescriptionTests` also
    scans the sources for a `"\(error)"` shown in a status, toast or `Text`.
25. **Mode segmented control ignores raw clicks** (AX press works): the Cull · Edit · Deliver
    control needs a hit target the size of its label row, and a hover state.
    *Done:* each segment of `SegmentedPicker` is now the full row inside the track (the hit
    target and the fill are the same rectangle) and shows the hover fill with primary ink. The
    raw-click report could not be reproduced in-process (there is no pointer in the harness);
    if it persists on the owner's Mac the next thing to check is the macOS 26 toolbar item's
    own hit testing of the principal item.

## UX-16: owner's second pass on 0.7.0 (2026-10-16, screenshots on the sample shoot)

26. **Burst strip badges do not update after a decision.** After "Kept DSC02693.ARW, rejected 1
    in G3" both frames still show the red X badge and the kept one also shows "Pick"; the cell
    badge must follow the decision at once (the toast and column counts did).
    *Done (UX-16):* `AppModel.cull` is unobserved by design, so `state(id:)` registered nothing;
    the burst view read `decisionRevision` itself, but `BurstStripCell` (same `item`, `focused`,
    `isPick` after a decision) was skipped by SwiftUI and kept its old badge. `state(id:)` now
    touches `decisionRevision`, so every view that reads a decision through it re-renders after a
    decision, undo or redo. `UX16FollowupTests.testReadingAStateIsInvalidatedByDecisions`.
27. **"Sharpness" pill in the loupe footer is a bare meter** (a short bar with no number); the
    owner could not tell what it was. Show the value ("Sharpness 0.12") like Score, or the
    word with a level ("Sharpness low"), and give every pill a `.help`.
    *Done:* "Sharpness 0.12" with the bar beside the number ("—" until measured); every pill has
    a tooltip that says what it measures (`SignalPillText`, the sharpness one names the triage
    threshold). `UX16FollowupTests.testSignalPillTexts`, `testSharpnessPillShowsTheValueBesideTheBar`.
28. **Toasts overflow:** "…inal sidecars differ from the offline baseline; both copies reta…" is
    cut at both ends. Toasts wrap to at most two lines inside a max width (`Theme.Width.toast`),
    never clip; long detail goes behind a "Details" affordance.
    *Done:* `ToastView` (its own file) plans its layout with the view's font (`ToastLayout`): a
    short message hugs, a long one takes `Theme.Width.toast` (= the agent field, 560 pt) and
    wraps to two lines; what would need a third line, and the detail lines, sit behind Details /
    Hide / Dismiss. `ToastLayoutTests.testToastPlanHugsShortAndWrapsLong` and
    `testLongToastWrapsInsideTheCapAndStaysInTheWindow` (the owner's message on the real shell).
29. **That conflict should not have fired.** The offline preview for the photo was clean (no
    journaled edits); the sidecars changed because the owner edited the original. Reconnect sync
    must only report a conflict when the journal is dirty; a clean preview whose baseline moved is
    refreshed (rebuilt or re-baselined) silently.
    *Done:* the engine's `smart_preview_info` reports Conflict whenever the original's sidecars
    differ from the preview's baseline, dirty or not; the reconnect sync was already dirty-only
    (`pending_sync_smart_previews`), the toast came from `SmartPreviewRouting.route` refusing to
    open Edit on a clean "conflict". `SmartPreviewSnapshot.isBaselineBehind` (conflict, clean,
    original present) now routes to the original, its badge reads "Behind the original · rebuilt
    in the background", and `OfflineEditSync.run` re-reads each pending id's status: a clean one
    is never synchronized; behind or stale it is rebuilt through `ensure` (counted as
    `refreshed`, no toast). The engine's own rule is unchanged (engine side: `ensure` already
    rebuilds a Conflict). `OfflinePreviewsTests` (four UX-16 cases with the fake API).
30. **⇧⌘Z in Edit ran the agent's "redo" instead of the develop history:** "Redo finished for 0
    photos; 1 failed · DSC02506.ARW: redo intent cannot be safely scoped; specify warmth, tint,
    exposure or contrast". With a Develop session open, Edit ▸ Redo (and Undo) is the develop
    history; the agent's re-run lives under its own command and never under ⇧⌘Z.
    *Done (partly located):* nothing in the app binds ⇧⌘Z to the agent (`UX16FollowupTests.
    testOnlyTheEditMenuBindsShiftCommandZ`); Edit ▸ Redo already called the develop history, and
    with nothing to redo it returned silently (now "Nothing to redo"). What the owner saw is the
    agent's wording: every instruction run (the agent field in Edit included) titled itself
    "Redo “…”" and finished with "Redo finished for n photos", so an agent-field run that the
    engine refused to scope read as a redo. Instruction runs now say "Agent “…”" / "Agent
    finished “…”: n photos". The re-run is Develop ▸ Run Agent Instruction Again (⌥⇧⌘R,
    `AppModel.rerunAgentInstruction`, enabled while a photo is open and an instruction was run).
    If ⇧⌘Z still starts a run on the owner's Mac, the next thing to check is which first
    responder had the key (the agent field's text view undoes typed text, nothing more).
31. **Crop overlay picker (Grid / Thirds) draws nothing** on the loupe while cropping.
    *Done:* the guides were drawn (the picker and the redraw hook were wired) as a half-point
    line at 30 % white, which vanishes on most photos. The segments now come from
    `CropGuides.segments` (TesseraCore, pure) and `LoupeToolOverlay.strokeGuides` draws a
    dark underlay and a one-point `OnImage.guide` line, readable on bright and dark areas.
    `UX16FollowupTests.testCropGuideSegments`, `testCropGuidesAreVisibleWhenStroked` (stroked
    into a bitmap on a mid-grey ground, the line is 0.25 brighter than its surround).
32. **Edits history after "Original":** clicking Original works, but no earlier step can be
    clicked again to return; the readout says "0 steps · saved" while six steps are listed. The
    list is a history: any row selects that state, the readout counts the steps in the list, and
    the current row is marked.
    *Done:* the engine and `DevelopTools.checkout` do return to any listed step after Original
    (`DevelopHistoryCheckoutTests`, on the ARW fixture through the bridge and through the tools);
    the rows after Original were drawn dimmed with no mark and the readout counted applied steps
    only, so they read as dead. The readout now counts the list ("6 steps", "Original · 6
    steps", "at 3 of 6 steps", `EditsReadout`), the current row (or Original) carries the
    selected trait and the highlight, and an undone row's tooltip says it returns there. If a
    click still does nothing on the owner's Mac, the status line now names the move
    ("History: Exposure +0.30") or the failure.
33. **Slider response (PL-1, engine):** Done (`crates/pipeline-cpu/src/tone_math.rs`, evidence in `docs/design/evidence/PL-1/`; a bug fix inside native revision 2, render epoch 4). The original report: the owner reports that apart from Exposure, ±100 on
    Shadows, Highlights, Contrast and Vibrance feels like about ±20 in Lightroom. Calibrate the
    native pipeline's response so ±100 spans a comparable range (see PL-1 brief).
34. **Deliver: the Panel toggle opens an empty pane.** With Deliver up and the column hidden,
    clicking the toolbar Panel toggle shows an empty column instead of What · How · Where
    (`DeliverView` shows `DeliverColumn` on `showInspector`; something else is presenting an
    empty pane — the system `.inspector` or the split view's sidebar). Reproduce in-process
    (the Deliver evidence harness) and fix; the owner saw it at 2000 × 1257 after Cull → Edit →
    Deliver.
    *Not reproduced (UX-16):* `DeliverPanelToggleTests.testPanelToggleInDeliverAfterEditShowsTheDeliverColumn`
    runs the owner's path on the real shell at 2000 × 1257 (engine folder, a real develop
    session, the asynchronous save-and-close into Deliver, then Panel hidden and shown again):
    the Deliver workspace spans the window, no `NSSplitViewItem` with the inspector behaviour is
    presented, and the column is laid out *and drawn* (the bitmap has ink where What · How ·
    Where sit; `TESSERA_UX16_EVIDENCE=<dir>` writes the window PNGs). The test stays as the
    guard; the next thing to check on the owner's Mac is whether the pane was the library
    sidebar (View ▸ Show Library Sidebar restores on leaving Edit) or a transition caught
    mid-way, with a screenshot of the pane's edge.
35. **"Deliv…" truncates in the mode control** at 2000 pt wide: segments take their label's
    intrinsic width (UX-15 item 25 made them full-row buttons; keep the hit target, fix the width).
    *Done:* a hugging `SegmentedPicker` (and each of its segments) is `fixedSize` horizontally,
    so the principal toolbar item cannot squeeze a title; the padded row stays the hit target.
    `DeliverPanelToggleTests.testModeControlKeepsEveryTitleWholeAt2000Points` measures the
    control against its three titles' widths.
36. **The window sits under the Dock** (the agent field and the Try cards were behind it in the
    owner's screenshots): on first launch and on zoom the window frame is constrained to
    `NSScreen.visibleFrame`; a saved frame that overlaps the Dock is pulled up on restore.
    *Done:* `WindowFrameFitting.fit` (pure: shrink to the visible frame, then move inside it)
    is applied when the window is configured (first launch and a restored frame), on zoom
    (`windowWillUseStandardFrame` on the existing window delegate proxy) and when the window
    changes screen; full-screen windows are left alone. `UX16FollowupTests.testWindowFrameFitting`,
    `testWindowIsPulledAboveTheDockOnApply`.

## UX-17: editing dogfood on the scratch shoot (2026-11-03, debug bundle at 1440 × 900 pt)

The owner's verdict on 0.7.1: "there are so many collisions/overlaps"; edit real photos, fix
the collisions, and copy LightCraft/PhotoCraft's editing UI where ours is worse. Findings, in
the order they were hit; *Done* marks what landed in this pass.

37. **The photo sat under the Try cards and the agent field in Edit.** `LoupePlacement.fit`
    centred the picture in the whole Metal view, so its bottom third was behind the cards, the
    field and the status line.
    *Done:* `LoupePlacement.reservedBottom` (set from `LoupeView.bottomInset`, the bottom row +
    spacing in Edit) keeps that band clear and centres the picture above it; the crop frame
    fits the same band (`LoupeToolOverlay.cropFitBounds`).
38. **The agent row, the Try cards and the status line were centred under the Edit panel.**
    `ContentView` centred the bottom row in the window, not in the photo area, so the right
    card and the field's end ran under the 320 pt panel.
    *Done:* the row is inset by the panel's width while it is shown and narrows to the compact
    field when the photo area is too narrow for the full one.
39. **Esc left Edit.** `KeyRouter.handlePhotoEdit` mapped Esc to "return from photo edit" even
    when Edit was entered from Cull, so a stray Esc (meant to end a tool) dropped the session.
    *Done:* Esc returns only from a review edit; in Edit it falls through to the tools.
40. **Masks, Crop and Heal all stayed active at once**, each drawing its own overlay.
    *Done:* showing Masks cancels a crop; beginning a crop hides the mask tools and ends Heal.
41. **Try cards were a 20 × 13 smear.** `renderLooks` attached a 153 × 102 surface and applied
    the look *interactively*, so the engine drew its drag level (L7–L8) and marked it final;
    the first look of every pass also came back empty and rendered twice.
    *Done:* the pass applies non-interactively (the planned level, no history either way) and
    `waitForFrame` takes the first final frame at the planned level or finer, keeping a coarser
    one only as the fallback.
42. **Cull showed the fallback (unedited) thumbnail for a photo with an AI mask**, and the
    engine logged `AI segmentation requires an external raster and is unsupported` for every
    grid request: native RAWs took the preview store's own renderer, which has no mask hooks.
    *Done:* a native RAW whose recipe has an enabled AI component renders like an import
    (`render_imported`), and `MaskShared::load_available_stored` loads the rasters the session
    stored in `mask-cache/<image id>/` so the thumbnail draws the masked groups.
43. **Disabled primary buttons were unreadable** ("Keep the pick, reject the rest" at 38 %
    opacity on the accent fill).
    *Done:* a disabled primary keeps full opacity on the raised fill with secondary text.
44. **A slider clicked with the mouse drew the keyboard focus ring.**
    *Done:* `ValueSlider` draws the ring only when it became first responder from a key event.
45. **Crop panel:** the "Aspect" and "Overlay" labels were caption-grey and the angle slider's
    track was inset from the other sliders. *Done:* body labels; the angle slider shares the
    sliders' edge inset.
46. **Dev builds auto-updated themselves to the release** within a minute of launch (Sparkle's
    feed was in the dev Info.plist). *Done:* `make-app.sh` strips `SUFeedURL` from 0.0.0-dev
    bundles.

Open after this pass (the LightCraft gap):

47. **The Masks panel is the old inspector** (Mask 1/2/3, Components Add/Subtract/Intersect, a
    "Show mask tools" toggle). Copy LightCraft's Masking panel: a row of Subject · Sky ·
    Background · Brush · Linear · Radial · Luminance · Color, then the mask list with the
    adjustments of the selected mask under it; clicking the photo with Masks active picks the
    mask under the pointer (SPEC §tools).
    *Partly done:* the panel opens with LightCraft's "Create new mask" grid (Subject · Sky ·
    Background · People · Objects · Brush · Linear · Radial · Luminance · Color, icon over
    label, four to a row), then the Masks list with an eye toggle for the loupe tools in its
    header, then the selected mask's components and sliders. The Create menu and the checkbox
    are gone (their identifiers live on the grid and the eye). New masks are named after their
    first component's kind, numbered per kind ("Linear Gradient 1", "Subject 2"), instead of
    "Mask N". *Done (UX-18):* a click on the photo with the mask list showing (masking mode, or
    the strip's Masks tool, which shows the list without entering masking mode) and no tool
    armed selects the mask covering the point: the most specific one, covering the least of the
    frame, so a sky click picks Sky and not the Background that also holds it; among equals the
    later mask is on top (`MaskListState.pick`, the group's thumbnail raster). When the picked
    mask is one of the dial's targets the chips and ring follow; with nothing under the pointer
    the dial takes the click as before. The gradient tracks came with item 50.
48. **The empty state (no photo focused) shows the old Image/Selection inspector** instead of
    the Edit panel's empty copy. *Done:* with nothing focused the library panel is one empty
    state ("No photo" and the Edit availability hint, `library.panel.empty`) instead of empty
    Image and Selection sections.
49. **The Deliver "Name" row is empty** on the scratch shoot; the Edits readout truncates at
    the panel width.
    *Name done:* the row is empty only while nothing is to be delivered (no keeps yet); it now
    reads "—" instead of nothing. *Readout done:* it shrinks to 85 % before truncating in the
    middle, and its tooltip carries the whole line.
50. **Edit panel sections** should take LightCraft's shape: label-left value-right sliders on
    thin gradient tracks, Light/Color/Effects/Detail/Optics with Curve, Color Mixer and Color
    Grading as sub-cards, Auto · B&W · Reset in the header.
    *Mostly done (UX-18):* a 3 pt track and 14 pt thumb (SPEC §2 updated); Temp, Tint, the tone
    controls, Vibrance, Saturation and the masks' Hue paint their direction on the track
    (`SliderTrack`, shared by the Edit panel and the mask sliders); Tone Curve, HDR, Color Mixer
    (was "HSL") and Color Grading are `SubCard`s; B&W and Reset sit under the histogram
    (`DevelopQuickActions`). Still open: Auto needs an engine auto-tone in Develop (the merge
    pipeline has one, `merge.rs`, that could be lifted).
51. **"Black and white" did nothing.** `renderable_with` never copied `color.monochrome`, so the
    pipeline's B&W conversion (which `pipeline-cpu` draws) was dropped for every native session,
    Try card and thumbnail. *Done:* an enabled monochrome passes through with its mixer bands
    sanitized like HSL.
52. **Every Try card looked like the base photo.** With item 41 fixed the cards are sharp, but
    Relight, Deeper sky and Clear the crowd move a mask's sliders by amounts that read as the
    same picture at 132 pt, Film look's grain is invisible at that size, and B&W was item 51.
    If the cards still read the same after 51, the looks need bolder patches (LightCraft's
    presets are far bolder) or a before/after split in the card.
    *Done (UX-18):* both. The mask looks move their sliders about twice as far (Relight shadows
    +70, Deeper sky highlights −70 and saturation +40, Clear the crowd exposure −0.8 and saturation
    −60), Film look doubles its grain and grading, and once a look has rendered the left half of
    the card is the photo without it, with a one-point seam.
