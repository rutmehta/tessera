import Foundation

/// What kind of file backs an item. `synthetic` items are generated stub data.
public enum PhotoKind: String, Sendable {
    case raw = "RAW"
    case jpeg = "JPEG"
    case png = "PNG"
    case heif = "HEIF"
    case tiff = "TIFF"
    case synthetic = "STUB"

    static let rawExtensions: Set<String> = [
        "3fr", "ari", "arw", "cr2", "cr3", "crw", "dcr", "dng", "erf", "fff", "iiq", "k25", "kdc",
        "mef", "mos", "mrw", "nef", "nrw", "orf", "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw", "x3f",
    ]
    static let jpegExtensions: Set<String> = ["jpg", "jpeg", "jpe"]
    static let otherExtensions: [String: PhotoKind] = [
        "png": .png, "heic": .heif, "heif": .heif, "hif": .heif, "tif": .tiff, "tiff": .tiff,
    ]

    static func kind(forExtension ext: String) -> PhotoKind? {
        let ext = ext.lowercased()
        if rawExtensions.contains(ext) { return .raw }
        if jpegExtensions.contains(ext) { return .jpeg }
        return otherExtensions[ext]
    }
}
