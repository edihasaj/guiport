import Foundation
import CoreGraphics
import ImageIO
import AppKit
import UniformTypeIdentifiers
import GuiportCore

enum Screenshot {
    static func defaultPath() -> String {
        let ts = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dir = "artifacts"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return "\(dir)/screenshot-\(ts).png"
    }

    static func hasScreenRecordingPermission() -> Bool {
        // `CGPreflightScreenCaptureAccess()` is a legacy CoreGraphics probe: it is
        // evaluated against the *responsible* host process (the terminal that spawned
        // the CLI) and ignores path-only TCC grants, so it reports "denied" even when
        // guiport's own binary is granted but the hosting terminal is not. When it
        // says yes, trust it; when it says no, fall back to an actual ScreenCaptureKit
        // probe, which is evaluated against guiport's OWN identity (matching the real
        // capture path). Avoids false negatives when run from a terminal that lacks
        // its own Screen Recording grant.
        if CGPreflightScreenCaptureAccess() { return true }
        return ScreenCapture.canCapture()
    }

    static func requestScreenRecordingPermission() -> Bool {
        // Over SSH macOS would ask about `sshd-session`. The agent has just asked
        // about guiport with the probe above.
        if GuiSession.isNeeded, SessionBridge.isDaemonRunning() { return false }
        return CGRequestScreenCaptureAccess()
    }

    static func capture(target: AppTarget?, to path: String) throws -> ScreenshotResult {
        try LockedGate.ensureUnlocked()
        try Doctor.ensureScreenRecordingOrThrow()
        if let target {
            return try captureWindow(target: target, to: path)
        }
        return try captureFullScreen(to: path)
    }

    private static func captureFullScreen(to path: String) throws -> ScreenshotResult {
        guard let main = NSScreen.main else {
            throw GuiportError(code: "no_screen", message: "no main screen")
        }
        let displayId = main.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
        let image = try ScreenCapture.captureDisplay(displayId, scale: main.backingScaleFactor)
        try writePNG(image, to: path)
        return ScreenshotResult(path: path, width: image.width, height: image.height, scope: "screen")
    }

    private static func captureWindow(target: AppTarget, to path: String) throws -> ScreenshotResult {
        guard let info = topWindowInfo(for: target.pid, titleHint: target.windowTitleHint) else {
            throw GuiportError(code: "no_window",
                               message: "could not find a window for \(target.name)",
                               hint: "menu-bar-only apps (EUnifyer, OneDrive, etc.) have no window — try `guiport tree --app \(target.name) --tray` to inspect their status item, or omit --app to screenshot the whole screen.")
        }
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let image = try ScreenCapture.captureWindow(CGWindowID(info.windowNumber), scale: scale)
        try writePNG(image, to: path)
        return ScreenshotResult(path: path, width: image.width, height: image.height, scope: "window")
    }

    /// The window's rectangle cut from a display capture, so floating panels
    /// from other apps over it (autocomplete suggestions, popovers) are kept.
    static func captureRegion(of target: AppTarget, to path: String) throws -> ScreenshotResult {
        try Doctor.ensureScreenRecordingOrThrow()
        guard let info = topWindowInfo(for: target.pid, titleHint: target.windowTitleHint) else {
            throw GuiportError(code: "no_window", message: "could not find a window for \(target.name)")
        }
        let screen = NSScreen.screens.first { screen in
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            return id.map { CGDisplayBounds($0).intersects(info.bounds) } ?? false
        } ?? NSScreen.main
        guard let screen,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            throw GuiportError(code: "no_screen", message: "no display under \(target.name)")
        }
        let scale = screen.backingScaleFactor
        let display = try ScreenCapture.captureDisplay(displayID, scale: scale)
        let bounds = CGDisplayBounds(displayID)
        let local = info.bounds.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let crop = CGRect(x: local.minX * scale, y: local.minY * scale, width: local.width * scale, height: local.height * scale)
        guard let image = display.cropping(to: crop.integral) else {
            throw GuiportError(code: "capture_failed", message: "window region is off screen")
        }
        try writePNG(image, to: path)
        return ScreenshotResult(path: path, width: image.width, height: image.height, scope: "region")
    }

    struct WindowDescriptor {
        let windowNumber: Int
        let title: String?
        let bounds: CGRect
    }

    static func topWindowInfo(for pid: pid_t, titleHint: String?) -> WindowDescriptor? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let arr = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let mine = arr.filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }
        let descriptors: [WindowDescriptor] = mine.compactMap { d in
            guard let n = d[kCGWindowNumber as String] as? Int else { return nil }
            let title = d[kCGWindowName as String] as? String
            var bounds = CGRect.zero
            if let bd = d[kCGWindowBounds as String] as? [String: CGFloat] {
                bounds = CGRect(x: bd["X"] ?? 0, y: bd["Y"] ?? 0, width: bd["Width"] ?? 0, height: bd["Height"] ?? 0)
            }
            // Filter tiny / hidden surfaces.
            if bounds.width < 50 || bounds.height < 50 { return nil }
            return WindowDescriptor(windowNumber: n, title: title, bounds: bounds)
        }
        if let hint = titleHint, !hint.isEmpty {
            let lc = hint.lowercased()
            if let m = descriptors.first(where: { ($0.title ?? "").lowercased().contains(lc) }) {
                return m
            }
        }
        return descriptors.first
    }

    static func writePNG(_ image: CGImage, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let type = UTType.png.identifier as CFString
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            throw GuiportError(code: "write_failed", message: "could not create image destination at \(path)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        if !CGImageDestinationFinalize(dest) {
            throw GuiportError(code: "write_failed", message: "CGImageDestinationFinalize failed")
        }
    }
}
