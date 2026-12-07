import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Why a window capture produced no image. Top level, so the error can be inspected and shown
/// from any isolation.
enum AppWindowScreenshotFailure: Error, Equatable, CustomStringConvertible {
    case windowNotAvailable
    case screenRecordingDenied
    case shareableContentUnavailable(String)
    case windowNotShareable(UInt32)
    case captureFailed(String)
    case encodingFailed
    case tooLarge(Int)

    var description: String {
        switch self {
        case .windowNotAvailable:
            return "The app window is not on screen yet; there is nothing to capture."
        case .screenRecordingDenied:
            return "Screen Recording permission is required to capture the app window and is not granted."
        case .shareableContentUnavailable(let detail):
            return "The system's window list could not be read: \(detail)"
        case .windowNotShareable(let number):
            return "The system does not offer window \(number) for capture."
        case .captureFailed(let detail):
            return "The window capture failed: \(detail)"
        case .encodingFailed:
            return "The captured image could not be encoded as PNG."
        case .tooLarge(let bytes):
            return "The smallest capture was \(bytes) bytes, over the 20 MiB limit."
        }
    }
}

/// Screenshot of the app's own window, for the local command socket's `screenshot` command.
///
/// Capture goes through ScreenCaptureKit's window filter rather than a display grab: the filter
/// names one window, so the result is that window's content only — no desktop, no other apps —
/// and it includes layer-backed content the app renders in Metal (the loupe and the grid's
/// preview surfaces), which an `NSView` bitmap cache would show blank.
///
/// The payload is `["mime_type": "image/png", "data": <base64>]`, sized to stay well inside the
/// socket's 32 MiB reply cap: the PNG is downscaled (100%, 60%, 35% of the window's pixel size)
/// until it fits `maxPNGBytes`, and the request fails rather than returning an oversized body.
///
/// Limitations, all of which surface as a typed `Failure`:
/// - Screen Recording permission is required by the system. The first capture asks for it; a
///   denial fails every later capture until it is granted in System Settings.
/// - Only windows the system currently reports as shareable can be captured. A window that is
///   still being ordered in, and a window minimised or hidden by the app, may be refused or
///   captured stale. Sheets and popovers are child windows and are not part of the filter, so
///   they are not in the image.
/// - The window frame is measured in points and captured at the window's backing scale, so a
///   window straddling two displays of different scale captures at its own screen's scale.
@MainActor
enum AppWindowScreenshot {
    /// A PNG above this is downscaled before returning; comfortably under the socket's 32 MiB
    /// reply cap once base64-encoded.
    static let maxPNGBytes = 20 * 1024 * 1024

    private static let attemptScales: [CGFloat] = [1, 0.6, 0.35]

    static func capture(window: NSWindow) async throws -> [String: String] {
        let windowNumber = window.windowNumber
        guard windowNumber > 0 else { throw AppWindowScreenshotFailure.windowNotAvailable }
        let size = window.frame.size
        guard size.width >= 1, size.height >= 1 else { throw AppWindowScreenshotFailure.windowNotAvailable }
        try requireScreenRecordingPermission()

        let windowID = UInt32(windowNumber)
        let scale = window.backingScaleFactor > 0 ? window.backingScaleFactor : 2
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true,
                                                                          onScreenWindowsOnly: false)
        } catch {
            throw AppWindowScreenshotFailure.shareableContentUnavailable(error.localizedDescription)
        }
        guard let shareable = content.windows.first(where: { $0.windowID == windowID }) else {
            throw AppWindowScreenshotFailure.windowNotShareable(windowID)
        }
        let filter = SCContentFilter(desktopIndependentWindow: shareable)

        var smallest = 0
        for attempt in attemptScales {
            let configuration = SCStreamConfiguration()
            configuration.width = max(1, Int((size.width * scale * attempt).rounded()))
            configuration.height = max(1, Int((size.height * scale * attempt).rounded()))
            configuration.showsCursor = false
            configuration.scalesToFit = true
            let image: CGImage
            do {
                image = try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                   configuration: configuration)
            } catch {
                throw AppWindowScreenshotFailure.captureFailed(error.localizedDescription)
            }
            guard let png = pngData(for: image) else { throw AppWindowScreenshotFailure.encodingFailed }
            if png.count <= maxPNGBytes {
                return ["mime_type": "image/png", "data": png.base64EncodedString()]
            }
            smallest = png.count
        }
        throw AppWindowScreenshotFailure.tooLarge(smallest)
    }

    private static func requireScreenRecordingPermission() throws {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            guard CGPreflightScreenCaptureAccess() else {
                throw AppWindowScreenshotFailure.screenRecordingDenied
            }
            return
        }
    }

    private static func pngData(for image: CGImage) -> Data? {
        let representation = NSBitmapImageRep(cgImage: image)
        representation.size = NSSize(width: image.width, height: image.height)
        return representation.representation(using: .png, properties: [:])
    }
}
