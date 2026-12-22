import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct Request: Decodable {
    let op: String
    var shoots: [ShootConfig]?
    var shoot: String?
    var revision: String?
    var offset: Int?
    var index: Int?
    var size: Int?
    var refresh: Bool?
}

private struct ShootConfig: Decodable {
    let id: String
    let path: String
    let volume: String?
    let uuid: String?
    let removable: Bool?
    let names: [String]?
}

private struct Snapshot {
    let revision = UUID().uuidString.lowercased()
    let photos: [MountedSourcePhotos.Photo]
}

private final class Shoot {
    let config: ShootConfig
    var scope: MountedSourcePhotos.Scope?
    var snapshot: Snapshot?

    init(_ config: ShootConfig) { self.config = config }

    func available() -> Bool {
        if scope == nil {
            scope = try? MountedSourcePhotos.Scope(
                root: URL(fileURLWithPath: config.path, isDirectory: true),
                volume: config.volume.map { URL(fileURLWithPath: $0, isDirectory: true) },
                uuid: config.uuid,
                removable: config.removable == true
            )
        }
        return scope?.isAvailable() == true
    }
}

private final class Viewer {
    private var shoots: [String: Shoot] = [:]
    private let cache = NSCache<NSString, NSData>()

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 600
    }

    func reply(to request: Request) -> [String: Any] {
        switch request.op {
        case "start":
            for config in request.shoots ?? [] { shoots[config.id] = Shoot(config) }
            return ["ok": true]
        case "status":
            return ["available": shoots.mapValues { $0.available() }]
        default:
            break
        }
        guard let id = request.shoot, let shoot = shoots[id] else { return ["error": "not_found"] }
        guard shoot.available(), let scope = shoot.scope else { return ["error": "unmounted"] }

        switch request.op {
        case "list":
            if request.revision == nil && (shoot.snapshot == nil || request.refresh == true) {
                do {
                    let names = shoot.config.names.map { Set($0) }
                    shoot.snapshot = Snapshot(photos: try scope.photos(limit: 20_000, names: names))
                } catch let error as CocoaError where error.code == .fileReadTooLarge {
                    return ["error": "too_many_photos"]
                } catch {
                    return ["error": "unmounted"]
                }
            }
            guard let snapshot = shoot.snapshot, request.revision == nil || snapshot.revision == request.revision,
                  let offset = request.offset, (0...snapshot.photos.count).contains(offset)
            else { return ["error": "stale"] }
            let end = min(offset + 96, snapshot.photos.count)
            let rows = (offset..<end).map { index in
                ["name": snapshot.photos[index].name, "kind": snapshot.photos[index].kind.rawValue]
            }
            return ["revision": snapshot.revision, "total": snapshot.photos.count, "photos": rows]
        case "preview":
            guard let snapshot = shoot.snapshot, snapshot.revision == request.revision,
                  let index = request.index, snapshot.photos.indices.contains(index),
                  let size = request.size, [384, 2048].contains(size)
            else { return ["error": "stale"] }
            do {
                let photo = snapshot.photos[index]
                return try photo.readPreview(maxPixelSize: size) { revision, draw in
                    let key = "\(snapshot.revision):\(index):\(revision):\(size)" as NSString
                    if let jpeg = cache.object(forKey: key) {
                        return ["jpeg": (jpeg as Data).base64EncodedString(), "cached": true]
                    }
                    guard let image = draw(), max(image.width, image.height) <= size,
                          let jpeg = Self.jpeg(image, quality: size == 384 ? 0.76 : 0.85)
                    else { return ["error": "no_preview"] }
                    cache.setObject(jpeg as NSData, forKey: key, cost: jpeg.count)
                    return ["jpeg": jpeg.base64EncodedString(), "cached": false]
                }
            } catch let error as CocoaError where error.code == .fileReadTooLarge {
                return ["error": "no_preview"]
            } catch {
                return ["error": scope.isAvailable() ? "stale_file" : "unmounted"]
            }
        default:
            return ["error": "not_found"]
        }
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }
}

@main
struct TesseraRemoteSource {
    static func main() {
        let viewer = Viewer()
        let decoder = JSONDecoder()
        while let line = readLine() {
            autoreleasepool {
                let request = try? decoder.decode(Request.self, from: Data(line.utf8))
                let reply = request.map { viewer.reply(to: $0) } ?? ["error": "invalid"]
                if let data = try? JSONSerialization.data(withJSONObject: reply) {
                    FileHandle.standardOutput.write(data)
                    FileHandle.standardOutput.write(Data([10]))
                }
            }
        }
    }
}
