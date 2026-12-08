import Darwin
import Foundation
import XCTest
@testable import TesseraCore

final class MountedSourceTests: XCTestCase {
    func testBrowseDecodesAnOriginalWithoutChangingTheSource() throws {
        try withFixture { _, source, outside in
            let inside = source.appendingPathComponent("Day 1")
            let image = source.appendingPathComponent("Main Photo.png")
            let privateImage = outside.appendingPathComponent("Private Photo.png")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
            try png.write(to: image)
            try png.write(to: inside.appendingPathComponent("Second Photo.png"))
            try png.write(to: privateImage)
            try Data("legacy library".utf8).write(to: source.appendingPathComponent("library.json"))
            try Data("old sidecar".utf8).write(to: source.appendingPathComponent("Main Photo.png.xmp"))
            try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("Outside Folder"), withDestinationURL: outside)
            try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("Outside Photo.png"), withDestinationURL: privateImage)
            let original = try snapshot(source)
            let outsideOriginal = try snapshot(outside)

            let location = try MountedSourceLocation(folder: source)
            let root = try location.resolve()
            let listing = try MountedSourcePhotos.list(root: root, folders: [])
            XCTAssertEqual(listing.folders, ["Day 1"])
            XCTAssertEqual(listing.photos.map(\.name), ["Main Photo.png"])
            XCTAssertEqual(listing.photos.first?.preview(maxPixelSize: 32)?.width, 1)
            let nested = try MountedSourcePhotos.list(root: root, folders: ["Day 1"])
            XCTAssertEqual(nested.photos.map(\.name), ["Second Photo.png"])
            XCTAssertNotNil(nested.photos.first?.preview(maxPixelSize: 32))
            for escape in [[".."], ["Outside Folder"], ["Day 1/../../outside"]] {
                XCTAssertThrowsError(try MountedSourcePhotos.list(root: root, folders: escape))
            }
            XCTAssertEqual(try snapshot(source), original)
            XCTAssertEqual(try snapshot(outside), outsideOriginal)
        }
    }

    func testPreviewDoesNotFollowAReplacementSymlink() throws {
        try withFixture { _, source, outside in
            let file = source.appendingPathComponent("Photo.png")
            let privateFile = outside.appendingPathComponent("Photo.png")
            try png.write(to: file)
            try png.write(to: privateFile)
            let listing = try MountedSourcePhotos.list(root: source, folders: [])
            let photo = try XCTUnwrap(listing.photos.first)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: privateFile)
            XCTAssertNil(photo.preview(maxPixelSize: 32))
        }
    }

    func testSMBReconnectByShareWithoutDiskUUID() throws {
        try withFixture { fixture, source, outside in
            let photos = source.appendingPathComponent("My Photos")
            let remount = fixture.appendingPathComponent("Rut photo-1")
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
            try png.write(to: photos.appendingPathComponent("Main Photo.png"))
            let original = try snapshot(source)
            let smb = try XCTUnwrap(URL(string: "smb://reader@photos.example.test/Test%20Photos"))
            let old = try MountedSourceVolume(mount: source, local: false, remountURL: smb)
            let location = try MountedSourceLocation(folder: photos, volume: old)
            let listing = try MountedSourcePhotos.list(root: location.resolve([old]), folders: [])
            let before = try XCTUnwrap(listing.photos.first)

            try FileManager.default.moveItem(at: source, to: remount)
            XCTAssertThrowsError(try location.resolve([]))
            XCTAssertNil(before.preview(maxPixelSize: 32))
            let different = try MountedSourceVolume(mount: source, local: false, remountURL:
                XCTUnwrap(URL(string: "smb://other.example.test/Test%20Photos")))
            XCTAssertThrowsError(try location.resolve([different]))
            let replacement = try MountedSourceVolume(mount: source, local: true, uuid: "different-disk")
            XCTAssertThrowsError(try location.resolve([replacement]))

            let mountedAgain = try MountedSourceVolume(mount: remount, local: false, remountURL:
                XCTUnwrap(URL(string: "smb://photos.example.test:445/Test%20Photos")))
            let root = try location.resolve([different, mountedAgain])
            XCTAssertEqual(root.path, remount.appendingPathComponent("My Photos").path)
            let after = try MountedSourcePhotos.list(root: root, folders: [])
            XCTAssertEqual(after.photos.map(\.name), ["Main Photo.png"])
            XCTAssertNotNil(after.photos.first?.preview(maxPixelSize: 32))
            XCTAssertEqual(try snapshot(remount), original)

            try FileManager.default.moveItem(at: root, to: outside.appendingPathComponent("My Photos"))
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside.appendingPathComponent("My Photos"))
            XCTAssertThrowsError(try MountedSourcePhotos.list(root: location.resolve([mountedAgain]), folders: []))
        }
    }

    private func withFixture(_ body: (URL, URL, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Tessera Mounted Source \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try XCTUnwrap(realpath(directory.path, nil))
        defer { free(path) }
        let fixture = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        let source = fixture.appendingPathComponent("Rut photo", isDirectory: true)
        let outside = fixture.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try body(fixture, source, outside)
    }

    private struct Entry: Equatable {
        var bytes: Data?
        var destination: String?
        var modified: Date?
    }

    private func snapshot(_ folder: URL) throws -> [String: Entry] {
        let fs = FileManager.default
        var result: [String: Entry] = [:]
        for name in try fs.contentsOfDirectory(atPath: folder.path) {
            let file = folder.appendingPathComponent(name)
            let attributes = try fs.attributesOfItem(atPath: file.path)
            let type = attributes[.type] as? FileAttributeType
            result[name] = Entry(bytes: type == .typeRegular ? try Data(contentsOf: file) : nil,
                                 destination: type == .typeSymbolicLink ? try fs.destinationOfSymbolicLink(atPath: file.path) : nil,
                                 modified: attributes[.modificationDate] as? Date)
            if type == .typeDirectory {
                for (subpath, entry) in try snapshot(file) { result["\(name)/\(subpath)"] = entry }
            }
        }
        return result
    }

    private var png: Data {
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4v0ASAARaAbnsJbjdAAAAAElFTkSuQmCC")!
    }
}
