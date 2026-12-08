import CoreGraphics
import Darwin
import Foundation
import ImageIO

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
            guard let source = CGImageSourceCreateWithDataProvider(
                provider, [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
        }
    }

    public static func list(root: URL, folders: [String]) throws -> Self {
        let anchor = try SourceDescriptor.absoluteDirectory(root)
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
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw posixError() }
                break
            }
            guard let name = withUnsafePointer(to: &entry.pointee.d_name, { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }), !name.hasPrefix(".") else { continue }
            var status = stat()
            guard fstatat(folder.fd, name, &status, AT_SYMLINK_NOFOLLOW) == 0,
                  status.st_dev == identity.device else { continue }
            switch status.st_mode & S_IFMT {
            case S_IFDIR:
                subfolders.append(name)
            case S_IFREG:
                guard let kind = StubLibrary.kind(forExtension: (name as NSString).pathExtension) else { continue }
                let file = File(root: root, rootIdentity: identity, folders: folders, name: name, identity: FileIdentity(status))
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

    func open() throws -> SourceDescriptor {
        let anchor = try SourceDescriptor.absoluteDirectory(root)
        guard FileIdentity(anchor.status) == rootIdentity else { throw staleSource() }
        let folder = try anchor.descend(folders, device: rootIdentity.device)
        let file = try SourceDescriptor(openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        guard (file.status.st_mode & S_IFMT) == S_IFREG, FileIdentity(file.status) == identity else { throw staleSource() }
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
