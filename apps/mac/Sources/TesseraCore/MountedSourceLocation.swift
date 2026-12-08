import Darwin
import Foundation

public struct MountedSourceLocation: Sendable {
    private let identity: MountedSourceVolume.Identity
    private let relativePath: [String]
    private let originalMount: URL

    public init(folder: URL) throws {
        let folder = try canonicalDirectoryURL(folder)
        let values = try folder.resourceValues(forKeys: [.volumeURLKey, .isDirectoryKey])
        guard values.isDirectory == true, let mount = values.volume else { throw CocoaError(.fileReadNoSuchFile) }
        try self.init(folder: folder, volume: MountedSourceVolume(mount: mount))
    }

    init(folder: URL, volume: MountedSourceVolume) throws {
        let root = volume.mount.pathComponents
        let components = folder.pathComponents
        guard components.starts(with: root),
              !components.contains(".."), !components.contains(".") else { throw CocoaError(.fileReadNoSuchFile) }
        identity = volume.identity
        relativePath = Array(components.dropFirst(root.count))
        originalMount = volume.mount
    }

    public func resolve() throws -> URL {
        guard let mounts = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let candidates = mounts.filter { $0.path == originalMount.path } + mounts.filter { $0.path != originalMount.path }
        return try resolve(candidates.lazy.compactMap { try? MountedSourceVolume(mount: $0) })
    }

    func resolve(_ volumes: some Sequence<MountedSourceVolume>) throws -> URL {
        guard let volume = volumes.first(where: { $0.identity == identity }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return relativePath.reduce(volume.mount) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}

struct MountedSourceVolume: Sendable {
    enum Identity: Equatable, Sendable {
        case smb(host: String, port: Int, share: String)
        case disk(uuid: String)
        case localMount(path: String, device: Int)
    }

    let mount: URL
    let identity: Identity

    init(mount: URL) throws {
        let mount = try canonicalDirectoryURL(mount)
        let values = try mount.resourceValues(forKeys: [.volumeURLForRemountingKey, .volumeIsLocalKey, .volumeUUIDStringKey])
        guard let local = values.volumeIsLocal else { throw CocoaError(.fileReadNoSuchFile) }
        let device: Int?
        if local && values.volumeUUIDString == nil {
            device = (try FileManager.default.attributesOfFileSystem(forPath: mount.path)[.systemNumber] as? NSNumber)?.intValue
        } else {
            device = nil
        }
        try self.init(mount: mount, local: local, remountURL: values.volumeURLForRemounting,
                      uuid: values.volumeUUIDString, device: device)
    }

    init(mount: URL, local: Bool, remountURL: URL? = nil, uuid: String? = nil, device: Int? = nil) throws {
        self.mount = mount
        if local, let uuid {
            identity = .disk(uuid: uuid.lowercased())
        } else if local, let device {
            identity = .localMount(path: mount.path, device: device)
        } else if !local, let url = remountURL, url.scheme?.lowercased() == "smb",
                  let host = url.host?.lowercased(), let share = url.pathComponents.dropFirst().first, !share.isEmpty {
            identity = .smb(host: host, port: url.port ?? 445, share: share.lowercased())
        } else {
            throw CocoaError(.fileReadNoSuchFile)
        }
    }
}

private func canonicalDirectoryURL(_ url: URL) throws -> URL {
    guard url.isFileURL, let path = realpath(url.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
    defer { free(path) }
    return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
}
