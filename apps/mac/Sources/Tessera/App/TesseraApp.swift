import AppKit
import TesseraCore
import SwiftUI
import Sparkle

@main
struct TesseraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model: AppModel

    init() {
        // M2-56: with --app-dir / TESSERA_APP_DIR, user defaults (the folder registry included) live
        // in that directory; installed before the model first reads them.
        AppDefaultsIsolation.installForLaunch()
        model = AppModel.shared
    }

    var body: some Scene {
        Window("Tessera", id: "main") {
            ContentView.root(model: model)
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            AppCommands(model: model)
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { appDelegate.updaterController?.checkForUpdates(nil) }
                    .disabled(!appDelegate.updatesConfigured)
                    .help(appDelegate.updatesConfigured ? "Check for updates" : "updates not configured for this build")
            }
        }
        // Settings ▸ AI (WP M3-11): providers, Keychain-stored keys, guardrails, style profile.
        // Settings ▸ Appearance (UX-10): accent and ground.
        // Settings ▸ Sync (CS-2): the iCloud account the catalog follows.
        Settings {
            TabView {
                AISettingsView(agent: model.agent, model: model)
                    .tabItem { Label("AI", systemImage: "sparkles") }
                LibrarySettingsView(people: model.people)
                    .tabItem { Label("Library", systemImage: "books.vertical") }
                AppearanceSettingsView()
                    .tabItem { Label("Appearance", systemImage: "paintpalette") }
                SyncSettingsView(sync: model.sync)
                    .tabItem { Label("Sync", systemImage: "icloud") }
                // Settings ▸ Offline (OF-2): previews that survive the drive being unplugged.
                OfflineSettingsView(model: model)
                    .tabItem { Label("Offline", systemImage: "externaldrive.badge.checkmark") }
            }
        }
    }
}

/// Launch handling: activation (also when run as a bare SwiftPM executable), the appearance,
/// the culling key monitor, and the initial library.
///
/// Launch arguments (used by the acceptance script and benchmarks):
///   --folder <path>   open this folder instead of the remembered one
///   --read-only-folder <path>  browse photos without opening an editable library
///   --app-dir <path>  store the index, caches and user defaults (folder registry, panel state) here
///                     (overrides TESSERA_APP_DIR, which does the same)
///   --stub <count>    load <count> synthetic items (e.g. 20000)
///   --benchmark       run the grid scroll benchmark after loading
///   --seed-faces      (hidden test aid) write deterministic synthetic faces (two people) into the
///                     index after opening a folder, for the face strip and per-person filters
///   --fake-planner    (hidden test aid) offer and preselect the scripted FakePlanner in Auto Edit,
///                     so agent runs need no API key or network
///   --fake-tether <folder>  (hidden test aid) File ▸ Tethered Capture… uses a test camera that shoots this
///                     folder's images (on Capture, and every --fake-tether-interval <s> seconds, default 6; 0 = off)
///   --tether          open the Tethered Capture panel after launch
///   --tether-connect  (test aid) also connect to the (single) camera once the folder has loaded
///   --import-lrcat <catalog.lrcat>  open File ▸ Import Lightroom Catalog… with this catalog chosen
///   --front           order the window front without activating (screenshots while another app is active)
///   --nonactivating   background audits: accessory policy, no activation, ignores --front
///                     (with a document self-test flag: SelfTestHost hosts the content in a window behind other apps)
///   --appearance dark|light|system  (test aid) use this appearance for this run only
///   --new-document    (test aid) create a layered document (2400 × 1600; one blank layer on the engine, sample layers
///                     on the stub) after launch. Documents use the engine unless --stub-library is given
///   --document-selftest <dir>  (test aid) ACCEPTANCE §U part 2 on the engine (Edit in Layers on sample.dng, adjustment,
///                     opacity drag timing, undo, save, reopen, export, PSD), step markers on stderr, then quit;
///                     --document-selftest-hold <s> sets the pause per step (2.5)
///   --open-document <file>  open a .tessera-doc / .psd / .psb / flat image in document mode after launch
///   --develop-selftest  once a develop session opens, drag Exposure 0 → +1.5 through the slider path
///                     (60 display-rate steps, then mouse-up) and print frame timings to stderr
///   --develop-panels-selftest  open the first photo in the loupe and drag one control of each develop
///                     panel likewise (TESSERA_SELFTEST_CROP=1|commit also opens/applies a crop)
///   --export-selftest <dir>   (test aid) export every photo with the first (Web) preset into <dir>, then quit
///   --print-pdf-selftest <file.pdf>  (test aid) print a 5 × 4 contact sheet of every photo to a PDF, then quit
///   --keys "<k> <k>…" after loading, feed these keys through the culling key map (self-test aid);
///                     tokens: single characters, left right up down return esc delete,
///                     prefixes "opt-" / "shift-" / "cmd-" (⌘ tokens go to the menu bar); "wait" idles one step
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Sparkle reads the feed, public key, and daily-check defaults from Info.plist.
    lazy var updatesConfigured: Bool = {
        let info = Bundle.main.infoDictionary
        let configured = ["SUPublicEDKey", "SUFeedURL"].allSatisfy {
            guard let value = info?[$0] as? String else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !configured { NSLog("Sparkle updates not configured for this build") }
        return configured
    }()
    lazy var updaterController: SPUStandardUpdaterController? = {
        guard updatesConfigured else { return nil }
        return SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }()
    private var keyRouter: KeyRouter?
    private var commandBridge: AppCommandBridge?
    private var backgroundAuditWindow: BackgroundAuditWindow?
    private let nonactivating = ProcessInfo.processInfo.arguments.contains("--nonactivating")

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(nonactivating ? .accessory : .regular)
        // Tooltips after 250 ms (SPEC §2); the registration domain, so a user default still wins.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 250])
        // Dark unless View ▸ Appearance picks another (DESIGN.md §1; light parity comes later).
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count, let forced = AppearancePreference(rawValue: args[i + 1]) {
            forced.apply()
        } else {
            AppearancePreference.current.apply()
        }
        // Layered documents run on the engine (WP B5-03); `--stub-library` keeps the stub backend.
        AppModel.shared.documents.policy = args.contains("--stub-library") ? .stub : .engine
        // UX-11: the source sidebar stays hidden and the panel state per mode is remembered.
        AppModel.shared.applyShellDefaults()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // ST-2: `TESSERA_HANG_WATCHDOG=1` logs every main-thread stall over 150 ms with the last
        // noted UI location and a sampled stack (stderr).
        if MainThreadWatchdog.isRequested {
            let watchdog = MainThreadWatchdog.shared
            watchdog.onGap = { gap in FileHandle.standardError.write(Data(("watchdog: \(gap)\n").utf8)) }
            watchdog.start()
        }
        // Background diagnostics must not open updater UI or perform scheduled network checks.
        if !nonactivating { _ = updaterController }
        let model = AppModel.shared
        keyRouter = KeyRouter(model: model)
        keyRouter?.install()
        if !nonactivating { NSApp.activate() }
        // CS-2: resolve the iCloud container (off main) and apply the account's records.
        model.sync.start()

        let args = ProcessInfo.processInfo.arguments
        if args.contains("--develop-selftest"), args.contains("--bundle-selftest") {
            // Packaging smoke test: exercise the real launch path without a photo fixture.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                FileHandle.standardError.write(Data("bundle-selftest: launched\n".utf8))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.terminate(nil) }
        }
        func value(after flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if args.contains("--command-socket") {
            if let socketPath = value(after: "--command-socket") {
                do {
                    let registry = AppCommandRegistry(model: model)
                    commandBridge = try AppCommandBridge(socketPath: socketPath) { await registry.handle($0) }
                } catch {
                    NSLog("Command bridge did not start: %@", String(describing: error))
                }
            } else {
                NSLog("--command-socket requires an absolute path in a private directory.")
            }
        }
        if let path = value(after: "--read-only-folder") {
            let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            DispatchQueue.main.async {
                model.mountedSource.open(folder)
            }
        } else if let n = value(after: "--stub").flatMap(Int.init) {
            model.loadStubItems(count: n)
        } else if let path = value(after: "--folder") {
            model.openFolder(URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
        } else if let last = model.lastFolder {
            model.openFolder(last)
        }
        if !args.contains("--nonactivating") { model.refreshLibraryRoots() }
        if let catalog = value(after: "--import-lrcat") {
            // Test aid: open File ▸ Import Lightroom Catalog… with this catalog already chosen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                MainActor.assumeIsolated {
                    model.presentLightroomImport(catalog: URL(fileURLWithPath: (catalog as NSString).expandingTildeInPath))
                }
            }
        }
        let exportDir = value(after: "--export-selftest").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let printPDF = value(after: "--print-pdf-selftest").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        if exportDir != nil || printPDF != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated { model.runOutputSelfTest(exportTo: exportDir, pdf: printPDF) }
            }
        }
        if args.contains("--tether") || args.contains("--tether-connect") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                MainActor.assumeIsolated {
                    if !model.tether.showPanel { model.tether.togglePanel() }
                    if args.contains("--tether-connect") { model.tether.connectWhenReady() }
                }
            }
        }
        if args.contains("--new-document") || value(after: "--open-document") != nil {
            let path = value(after: "--open-document").map { ($0 as NSString).expandingTildeInPath }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                MainActor.assumeIsolated {
                    if let path { model.documents.open(URL(fileURLWithPath: path)) }
                    else { model.documents.newDocument(model.documents.newSettings) }
                }
            }
        }
        if let dir = value(after: "--document-selftest") {
            // Test aid (WP B5-03): ACCEPTANCE §U part 2 on the engine, step by step, then quit.
            let hold = value(after: "--document-selftest-hold").flatMap(Double.init) ?? 2.5
            let test = DocumentSelfTest(model: model, dir: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath), hold: hold)
            Task { @MainActor in await test.run() }
        }
        if let dir = value(after: "--tools-selftest") {
            // Test aid (WP B5-04): ACCEPTANCE §V (layered editor tools) through the viewport's mouse path.
            let hold = value(after: "--tools-selftest-hold").flatMap(Double.init) ?? 2
            let test = ToolsSelfTest(model: model, dir: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath), hold: hold)
            Task { @MainActor in await test.run() }
        }
        // B5-selftest-window: document self-tests under --nonactivating get a background host window and start directly.
        SelfTestHost.launch(model: model)
        if args.contains("--front"), !nonactivating {   // never front a background audit
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { NSApp.windows.first { !($0 is NSPanel) }?.orderFrontRegardless() }
            }
        }
        if let keys = value(after: "--keys") {
            // After the library has loaded; one token every 0.3 s so menus and views update.
            waitForLibrary(then: keys.split(separator: " ").map(String.init))
        }
        if args.contains("--benchmark") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                MainActor.assumeIsolated { model.requestScrollBenchmark() }
            }
        }
        if args.contains("--timing-selftest") || args.contains("--timing-grid-only") {
            if nonactivating {
                let panel = BackgroundAuditWindow(model: model)
                backgroundAuditWindow = panel
                panel.order(.below, relativeTo: 0)
            }
            runTimingSelfTest(model: model)
        }
    }

    private func waitForLibrary(then tokens: [String], polls: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (polls == 0 ? 1.0 : 0.25)) {
            MainActor.assumeIsolated {
                let model = AppModel.shared
                if (model.isLoading || model.library.items.isEmpty) && polls < 60 {
                    self.waitForLibrary(then: tokens, polls: polls + 1)
                } else {
                    self.simulate(tokens: tokens[...])
                }
            }
        }
    }

    private func simulate(tokens: ArraySlice<String>) {
        guard let token = tokens.first else { return }
        simulate(keys: token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainActor.assumeIsolated { self.simulate(tokens: tokens.dropFirst()) }
        }
    }

    private func simulate(keys: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) }) else { return }
        let named: [String: (UInt16, String)] = [
            "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "down": (125, "\u{F701}"), "up": (126, "\u{F700}"),
            "return": (36, "\r"), "esc": (53, "\u{1B}"), "delete": (51, "\u{7F}"),
        ]
        for token in keys.split(separator: " ") where token != "wait" {   // "wait": one idle 0.3 s step
            var t = String(token)
            var flags: NSEvent.ModifierFlags = []
            while let dash = t.firstIndex(of: "-"), t.count > 1, dash != t.startIndex {
                switch t[..<dash] {
                case "opt": flags.insert(.option)
                case "shift": flags.insert(.shift)
                case "cmd": flags.insert(.command)
                default: break
                }
                t = String(t[t.index(after: dash)...])
            }
            var (code, chars) = named[t] ?? (0, t)
            if flags.contains(.shift), flags.contains(.command) { chars = chars.uppercased() }
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                // ⌘ shortcuts belong to the menu bar. An inactive app ignores synthetic key
                // equivalents, so trigger the matching menu item directly.
                if flags.contains(.command) {
                    if !performMenuItem(key: t.lowercased(), flags: flags) { NSLog("--keys: no menu item for %@", token as NSString) }
                } else { _ = keyRouter?.handle(e) }
            }
        }
    }

    private func performMenuItem(key: String, flags: NSEvent.ModifierFlags, in menu: NSMenu? = NSApp.mainMenu) -> Bool {
        guard let menu else { return false }
        menu.update()
        let wanted = flags.intersection([.command, .shift, .option, .control])
        let named: [String: String] = ["delete": "\u{8}"]
        for (i, item) in menu.items.enumerated() {
            if let sub = item.submenu, performMenuItem(key: key, flags: flags, in: sub) { return true }
            var mask = item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control])
            let equivalent = item.keyEquivalent
            if equivalent != equivalent.lowercased() { mask.insert(.shift) }
            let target = named[key] ?? key
            guard !equivalent.isEmpty, equivalent.lowercased() == target || (key == "delete" && equivalent == "\u{7F}"),
                  mask == wanted else { continue }
            // SwiftUI may not refresh enabled state while the app is inactive; the model guards
            // every command itself, so trigger the item regardless.
            let enabled = item.isEnabled
            item.isEnabled = true
            menu.performActionForItem(at: i)
            item.isEnabled = enabled
            return true
        }
        return false
    }

    /// Finder ▸ Open With / double-click on a document type (Info.plist `CFBundleDocumentTypes`).
    /// Folders and other paths (a leftover launch argument) are ignored.
    func application(_ application: NSApplication, open urls: [URL]) {
        let docs = urls.filter { DocumentWorkspace.documentExtensions.contains($0.pathExtension.lowercased()) }
        guard !docs.isEmpty else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { for url in docs { AppModel.shared.documents.open(url) } }
        }
    }

    /// Closes the camera session (finishing accepted downloads) before the process exits.
    func applicationWillTerminate(_ notification: Notification) {
        commandBridge?.stop()
        AppModel.shared.tether.disconnect()
    }

    /// Quit saves and closes an open Develop session itself; it never refuses silently. Only an
    /// export or print still running, or a save that fails, asks the photographer first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        if model.developRecovery.hasActiveReservations {
            model.mainWindow?.makeKeyAndOrderFront(nil)
            guard Self.confirmQuit(
                "An export or print is still running.",
                detail: "Quitting now stops it; files it has not finished are left incomplete.") else {
                return .terminateCancel
            }
        }
        Task { @MainActor in
            if let failure = await model.closeDevelopForQuit(timeout: .seconds(10)) {
                model.mainWindow?.makeKeyAndOrderFront(nil)
                guard Self.confirmQuit("The edits to the open photo could not be saved.",
                                       detail: failure + "\n\nEdits made so far were autosaved as you worked.") else {
                    model.statusMessage = "Develop: " + failure
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            // Join cull workers for at most a few seconds, then quit regardless: a provider
            // stuck on a stalled volume must not turn Quit into Force Quit.
            _ = await model.shutdownCullSessions(timeout: .seconds(3))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private static func confirmQuit(_ message: String, detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppModel.shared.developRecovery.allowsTermination
    }
}
