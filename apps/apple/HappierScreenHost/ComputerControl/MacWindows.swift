import AppKit
import ApplicationServices
import HappierKit
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// The Mac's windows as the window server lists them, which is where their ids come from (Accessibility
/// has none), and their pictures.
struct MacWindow {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let frame: CGRect
    let isOnScreen: Bool

    var ref: String { "w\(id)" }

    /// The ordinary windows, front to back: no menus, panels of the system, or nameless ones out of sight.
    static func all() -> [MacWindow] {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0, let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 40, frame.height > 40 else { return nil }
            let title = info[kCGWindowName as String] as? String ?? ""
            let isOnScreen = info[kCGWindowIsOnscreen as String] as? Bool ?? false
            return isOnScreen || !title.isEmpty ? MacWindow(id: id, pid: pid, title: title, frame: frame, isOnScreen: isOnScreen) : nil
        }
    }

    /// The one an Accessibility window is: same app and place, and same title if several share it.
    static func matching(_ element: AXElement, among windows: [MacWindow]) -> MacWindow? {
        guard let frame = element.frame else { return nil }
        let pid = element.pid, title = element.string(kAXTitleAttribute) ?? ""
        let same = windows.filter { $0.pid == pid && abs($0.frame.minX - frame.minX) < 2 && abs($0.frame.minY - frame.minY) < 2
            && abs($0.frame.width - frame.width) < 2 && abs($0.frame.height - frame.height) < 2 }
        return same.first { $0.title == title } ?? same.first
    }
}

struct MacPicture {
    /// As much detail as a model looks at; more only makes it slower to send.
    private static let longestSide = 1_568.0
    private static let quality = 0.75

    let data: Data
    let width: Int
    let height: Int

    var json: JSONValue {
        ["mimeType": "image/jpeg", "data": .string(data.base64EncodedString()), "width": .number(Double(width)), "height": .number(Double(height))]
    }

    /// A window, even with others over it, or the main display. Waits for the capture: never call it on the
    /// main thread.
    static func take(of window: CGWindowID?) throws(ComputerControlError) -> MacPicture {
        nonisolated(unsafe) var result: Result<CGImage, Error> = .failure(CancellationError())
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { result = .success(try await capture(window)) } catch { result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 15) == .success else { throw .init(.timeout, "macOS didn't take the screenshot in time.") }
        do {
            let image = try result.get()
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw HostError("no JPEG encoder") }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw HostError("the JPEG encoder failed") }
            return MacPicture(data: data as Data, width: image.width, height: image.height)
        } catch let error as ComputerControlError {
            throw error
        } catch {
            throw .init(.unavailable, "The screenshot failed: \(error.localizedDescription)")
        }
    }

    private static func capture(_ window: CGWindowID?) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let filter: SCContentFilter
        if let window {
            guard let found = content.windows.first(where: { $0.windowID == window }) else {
                throw ComputerControlError(.windowNotFound, "Window w\(window) can't be captured; it may have closed.")
            }
            filter = SCContentFilter(desktopIndependentWindow: found)
        } else {
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                throw ComputerControlError(.unavailable, "This Mac has no display to capture.")
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let config = SCStreamConfiguration()
        let pixels = CGSize(width: filter.contentRect.width * Double(filter.pointPixelScale), height: filter.contentRect.height * Double(filter.pointPixelScale))
        let shrink = min(1, longestSide / max(pixels.width, pixels.height, 1))
        config.width = max(1, Int(pixels.width * shrink))
        config.height = max(1, Int(pixels.height * shrink))
        config.showsCursor = window == nil
        config.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}
