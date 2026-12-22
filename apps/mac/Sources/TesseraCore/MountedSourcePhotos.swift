import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct MountedSourcePhotos: Sendable {
    public let folders: [String]
    public let photos: [Photo]

    public struct Photo: Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let kind: PhotoKind
        private let file: File

        fileprivate init(name: String, kind: PhotoKind, file: File) {
            self.name = name
            self.kind = kind
            self.file = file
        }

        public func preview(maxPixelSize: Int) -> CGImage? {
            guard let descriptor = try? file.open() else { return nil }
            return preview(descriptor, maxPixelSize: maxPixelSize)
        }

        func readPreview<T>(maxPixelSize: Int, _ body: (String, () -> CGImage?) -> T) throws -> T {
            let descriptor = try file.open()
            let status = descriptor.status
            guard status.st_size > 0, status.st_size <= 256 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            let revision = "\(status.st_dev):\(status.st_ino):\(status.st_size):\(status.st_mtimespec.tv_sec):\(status.st_mtimespec.tv_nsec):\(status.st_ctimespec.tv_sec):\(status.st_ctimespec.tv_nsec)"
            return body(revision) { preview(descriptor, maxPixelSize: maxPixelSize) }
        }

        private func preview(_ descriptor: SourceDescriptor, maxPixelSize: Int) -> CGImage? {
            let context = Unmanaged.passRetained(descriptor)
            var callbacks = CGDataProviderDirectCallbacks(
                version: 0, getBytePointer: nil, releaseBytePointer: nil,
                getBytesAtPosition: { info, buffer, offset, count in
                    guard let info else { return 0 }
                    let descriptor = Unmanaged<SourceDescriptor>.fromOpaque(info).takeUnretainedValue()
                    return max(0, pread(descriptor.fd, buffer, count, offset))
                },
                releaseInfo: { info in
                    if let info { Unmanaged<SourceDescriptor>.fromOpaque(info).release() }
                })
            guard let provider = CGDataProvider(directInfo: context.toOpaque(), size: descriptor.status.st_size,
                                                callbacks: &callbacks) else {
                context.release()
                return nil
            }
            var sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if kind == .raw, let hint = UTType(filenameExtension: (name as NSString).pathExtension),
               hint.conforms(to: .rawImage) {
                sourceOptions[kCGImageSourceTypeIdentifierHint] = hint.identifier
            }
            guard let source = CGImageSourceCreateWithDataProvider(provider, sourceOptions as CFDictionary) else {
                return nil
            }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
        }
    }

    struct Scope: Sendable {
        let root: URL
        private let identity: FileIdentity
        private let volume: URL?
        private let uuid: String?
        private let removable: Bool

        init(root: URL, volume: URL? = nil, uuid: String? = nil, removable: Bool = false) throws {
            self.root = root
            self.volume = volume
            self.uuid = uuid
            self.removable = removable
            if let volume {
                let anchor = try Self.volumeAnchor(volume, uuid: uuid, removable: removable)
                let relative = Array(root.pathComponents.dropFirst(volume.pathComponents.count))
                guard root.pathComponents.starts(with: volume.pathComponents), !relative.isEmpty else { throw staleSource() }
                identity = FileIdentity(try anchor.descend(relative, device: anchor.status.st_dev).status)
                _ = try directory()
            } else {
                identity = FileIdentity(try SourceDescriptor.absoluteDirectory(root).status)
            }
        }

        fileprivate func directory() throws -> SourceDescriptor {
            let directory: SourceDescriptor
            if let volume {
                let anchor = try Self.volumeAnchor(volume, uuid: uuid, removable: removable)
                directory = try anchor.descend(Array(root.pathComponents.dropFirst(volume.pathComponents.count)),
                                               device: anchor.status.st_dev)
            } else {
                directory = try SourceDescriptor.absoluteDirectory(root)
            }
            guard FileIdentity(directory.status) == identity else { throw staleSource() }
            return directory
        }

        private static func volumeAnchor(_ volume: URL, uuid: String?, removable: Bool) throws -> SourceDescriptor {
            let anchor = try SourceDescriptor.absoluteDirectory(volume)
            var filesystem = statfs()
            guard fstatfs(anchor.fd, &filesystem) == 0,
                  filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else { throw staleSource() }
            let mount = withUnsafeBytes(of: &filesystem.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            guard mount == volume.path, let uuid, try MountedSourceVolume(mount: volume).identity == .disk(uuid: uuid)
            else { throw staleSource() }
            if removable {
                let flags = try volume.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey])
                guard flags.volumeIsRemovable == true || flags.volumeIsEjectable == true else { throw staleSource() }
            }
            guard FileIdentity(try SourceDescriptor.absoluteDirectory(volume).status) == FileIdentity(anchor.status)
            else { throw staleSource() }
            return anchor
        }

        func isAvailable() -> Bool { (try? directory()) != nil }

        func photos(limit: Int, names: Set<String>?) throws -> [Photo] {
            try MountedSourcePhotos.list(root: root, folders: [], anchor: directory(), scope: self,
                                         limit: limit, names: names).photos
        }
    }

    public static func list(root: URL, folders: [String]) throws -> Self {
        try list(root: root, folders: folders, anchor: SourceDescriptor.absoluteDirectory(root))
    }

    private static func list(root: URL, folders: [String], anchor: SourceDescriptor,
                             scope: Scope? = nil, limit: Int = .max, names: Set<String>? = nil) throws -> Self {
        let identity = FileIdentity(anchor.status)
        let folder = try anchor.descend(folders, device: identity.device)
        var subfolders: [String] = []
        var photos: [Photo] = []
        let listingFD = dup(folder.fd)
        guard listingFD >= 0 else { throw posixError() }
        guard let entries = fdopendir(listingFD) else {
            let error = posixError()
            close(listingFD)
            throw error
        }
        defer { closedir(entries) }
        var scanned = 0
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw posixError() }
                break
            }
            scanned += 1
            if scope != nil, scanned > limit * 4 { throw CocoaError(.fileReadTooLarge) }
            guard let name = withUnsafePointer(to: &entry.pointee.d_name, { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }), !name.hasPrefix("."), names?.contains(name) ?? true else { continue }
            var status = stat()
            guard fstatat(folder.fd, name, &status, AT_SYMLINK_NOFOLLOW) == 0,
                  status.st_dev == identity.device else { continue }
            switch status.st_mode & S_IFMT {
            case S_IFDIR:
                if scope == nil { subfolders.append(name) }
            case S_IFREG:
                guard scope == nil || status.st_nlink == 1,
                      let kind = PhotoKind.kind(forExtension: (name as NSString).pathExtension) else { continue }
                guard photos.count < limit else { throw CocoaError(.fileReadTooLarge) }
                let file = File(root: root, rootIdentity: identity, folders: folders, name: name,
                                identity: FileIdentity(status), scope: scope)
                photos.append(Photo(name: name, kind: kind, file: file))
            default:
                break
            }
        }
        return Self(folders: subfolders.sorted(by: nameOrder), photos: photos.sorted { nameOrder($0.name, $1.name) })
    }

    private static func nameOrder(_ first: String, _ second: String) -> Bool {
        let comparison = first.localizedStandardCompare(second)
        return comparison == .orderedSame ? first < second : comparison == .orderedAscending
    }
}

private struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ status: stat) {
        device = status.st_dev
        inode = status.st_ino
    }
}

fileprivate struct File: Sendable {
    let root: URL
    let rootIdentity: FileIdentity
    let folders: [String]
    let name: String
    let identity: FileIdentity
    let scope: MountedSourcePhotos.Scope?

    func open() throws -> SourceDescriptor {
        let anchor = try scope?.directory() ?? SourceDescriptor.absoluteDirectory(root)
        guard FileIdentity(anchor.status) == rootIdentity else { throw staleSource() }
        let folder = try anchor.descend(folders, device: rootIdentity.device)
        let file = try SourceDescriptor(openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        guard (file.status.st_mode & S_IFMT) == S_IFREG, FileIdentity(file.status) == identity,
              scope == nil || file.status.st_nlink == 1 else { throw staleSource() }
        return file
    }
}

private final class SourceDescriptor {
    let fd: Int32
    let status: stat
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    init(_ fd: Int32) throws {
        guard fd >= 0 else { throw posixError() }
        var status = stat()
        if fstat(fd, &status) != 0 {
            let error = posixError()
            close(fd)
            throw error
        }
        self.fd = fd
        self.status = status
    }

    deinit { close(fd) }

    static func absoluteDirectory(_ url: URL) throws -> SourceDescriptor {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw staleSource() }
        return try SourceDescriptor(open("/", directoryFlags))
            .descend(Array(url.pathComponents.dropFirst()), device: nil)
    }

    func descend(_ components: [String], device: dev_t?) throws -> SourceDescriptor {
        var directory = self
        for name in components {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
                throw staleSource()
            }
            directory = try SourceDescriptor(openat(directory.fd, name, Self.directoryFlags))
            if let device, directory.status.st_dev != device { throw staleSource() }
        }
        return directory
    }
}

private func posixError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

private func staleSource() -> CocoaError { CocoaError(.fileReadNoSuchFile) }
