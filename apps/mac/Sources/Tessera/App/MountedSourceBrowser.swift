import AppKit
import SwiftUI
import TesseraCore

@MainActor
@Observable
final class MountedSourceBrowser {
    var isPresented = false
    private(set) var title = ""
    private(set) var path: [String] = []
    private(set) var listing: MountedSourcePhotos?
    private(set) var isLoading = false
    private(set) var error: String?
    var selected: MountedSourcePhotos.Photo?

    @ObservationIgnored private var source: MountedSourceLocation?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var watcher: VolumeMountWatcher?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshQueued = false

    func choose(from window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.title = "Browse Read-Only Folder"
        panel.message = "Choose a folder on this Mac or a share mounted in Finder. Tessera won’t write to it."
        panel.prompt = "Browse"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        if let window {
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let folder = panel.url else { return }
                MainActor.assumeIsolated { self?.open(folder) }
            }
        } else if panel.runModal() == .OK, let folder = panel.url {
            open(folder)
        }
    }

    func open(_ folder: URL) {
        source = nil
        title = folder.lastPathComponent
        path = []
        isPresented = true
        watcher = VolumeMountWatcher { [weak self] _ in
            guard let self, self.isPresented else { return }
            if self.isLoading { self.refreshQueued = true }
            else { self.refresh() }
        }
        load(capturing: folder)
    }

    func close() {
        generation += 1
        job?.cancel()
        job = nil
        watcher = nil
        refreshQueued = false
        selected = nil
        listing = nil
        source = nil
        isLoading = false
    }

    func openSubfolder(_ name: String) {
        guard listing?.folders.contains(name) == true else { return }
        path.append(name)
        load()
    }

    func back() {
        guard !path.isEmpty else { return }
        path.removeLast()
        load()
    }

    func refresh() {
        guard isPresented, source != nil, !isLoading else { return }
        load()
    }

    private func load(capturing folder: URL? = nil) {
        job?.cancel()
        generation += 1
        let request = generation
        let location = source
        let components = path
        listing = nil
        selected = nil
        error = nil
        isLoading = true
        job = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<
                (MountedSourceLocation, Result<MountedSourcePhotos, Error>), Error
            > in
                Result {
                    let source: MountedSourceLocation
                    if let location {
                        source = location
                    } else if let folder {
                        source = try MountedSourceLocation(folder: folder)
                    } else {
                        throw CocoaError(.fileReadNoSuchFile)
                    }
                    let listing = Result {
                        let root = try source.resolve()
                        return try MountedSourcePhotos.list(root: root, folders: components)
                    }
                    return (source, listing)
                }
            }.value
            guard let self, self.generation == request, self.isPresented, !Task.isCancelled else { return }
            self.isLoading = false
            switch result {
            case let .success((source, .success(listing))):
                self.source = source
                self.listing = listing
            case let .success((source, .failure)):
                self.source = source
                self.error = "The folder isn’t available. Reconnect the drive or mount the share in Finder, then try again."
            case .failure:
                self.error = "This folder couldn’t be opened. Check its location and permissions, then choose it again."
            }
            if self.refreshQueued {
                self.refreshQueued = false
                self.refresh()
            }
        }
    }
}

private struct MountedSourceImage: View {
    let photo: MountedSourcePhotos.Photo
    let size: Int
    @State private var image: CGImage?
    @State private var finished = false

    private static let readers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "dev.tessera.mounted-source.previews"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    var body: some View {
        ZStack {
            Theme.panel
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if finished {
                Image(systemName: "photo.badge.exclamationmark")
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityLabel("Preview unavailable")
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .clipped()
        .task {
            let photo = photo
            let size = size
            let preview: CGImage? = await withCheckedContinuation { continuation in
                Self.readers.addOperation { continuation.resume(returning: photo.preview(maxPixelSize: size)) }
            }
            guard !Task.isCancelled else { return }
            image = preview
            finished = true
        }
    }
}

struct MountedSourceBrowserView: View {
    @Bindable var browser: MountedSourceBrowser
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let photo = browser.selected {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    Button { browser.selected = nil } label: { Label("All Photos", systemImage: "chevron.left") }
                        .accessibilityIdentifier("mountedSource.allPhotos")
                    MountedSourceImage(photo: photo, size: 2048).id(photo.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text(photo.name).font(Theme.Fonts.label).lineLimit(1)
                }
                .padding(Theme.Space.l)
            } else {
                HStack(spacing: 0) {
                    folders
                    Divider()
                    media
                }
            }
        }
        .frame(width: 820, height: 550)
        .background(Theme.canvas)
        .accessibilityIdentifier("mountedSource.browser")
    }

    private var header: some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: "externaldrive").font(.title2).foregroundStyle(Theme.textSecondary)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(([browser.title] + browser.path).joined(separator: " / "))
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("mountedSource.path")
                Label("Read-only source", systemImage: "lock")
                    .font(Theme.Fonts.label).foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("mountedSource.readOnly")
            }
            Spacer()
            Button { browser.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(browser.isLoading)
                .help("Read the folder again after changes or reconnecting")
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(Theme.Space.l)
        .background(Theme.panel)
    }

    private var folders: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text("Folders").font(.headline)
                if !browser.path.isEmpty {
                    folderButton("Parent Folder", symbol: "chevron.up", action: browser.back)
                }
                ForEach(browser.listing?.folders ?? [], id: \.self) { name in
                    folderButton(name, symbol: "folder") { browser.openSubfolder(name) }
                }
                if browser.listing?.folders.isEmpty == true {
                    Text("No subfolders").font(Theme.Fonts.label).foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(Theme.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 205)
        .background(Theme.panel)
    }

    private func folderButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.theme(.borderless, height: Theme.Height.sectionHeader))
        .help(title)
    }

    @ViewBuilder private var media: some View {
        if browser.isLoading {
            ProgressView("Reading folder…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = browser.error {
            ContentUnavailableView("Folder Unavailable", systemImage: "externaldrive.badge.exclamationmark",
                                   description: Text(error))
        } else if let listing = browser.listing, !listing.photos.isEmpty {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: Theme.Space.m)], spacing: Theme.Space.m) {
                    ForEach(listing.photos) { photo in
                        Button { browser.selected = photo } label: {
                            VStack(alignment: .leading, spacing: Theme.Space.s) {
                                MountedSourceImage(photo: photo, size: 384).frame(height: 110)
                                Text(photo.name).font(Theme.Fonts.label).lineLimit(1).truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(photo.name)
                    }
                }
                .padding(Theme.Space.l)
            }
        } else {
            ContentUnavailableView("No Photos", systemImage: "photo.on.rectangle",
                                   description: Text("Choose a subfolder to browse. Open videos from Finder in Quick Look or QuickTime."))
        }
    }
}
