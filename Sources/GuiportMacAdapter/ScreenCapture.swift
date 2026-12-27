import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import GuiportCore

/// ScreenCaptureKit-backed capture.
///
/// The legacy CoreGraphics APIs (`CGDisplayCreateImage`, `CGWindowListCreateImage`)
/// are deprecated on macOS 14+ and, worse, make macOS attribute Screen Recording to
/// the *responsible* foreground app (e.g. the terminal hosting the CLI) instead of
/// guiport itself — so guiport never gets its own entry under System Settings →
/// Privacy & Security → Screen Recording.
///
/// ScreenCaptureKit enrols the *calling* binary (`com.edihasaj.guiport`) as its own
/// TCC subject and prompts for it by name. We use it whenever available (macOS 14+,
/// where `SCScreenshotManager` exists) and fall back to the legacy path on macOS 13.
enum ScreenCapture {

    /// Force TCC to enrol guiport as its own Screen Recording subject. Fetching
    /// shareable content triggers the system prompt and adds `com.edihasaj.guiport`
    /// to the Screen Recording list. Errors are intentionally swallowed — this is a
    /// best-effort side effect used by `doctor --fix`.
    static func enrol() {
        if #available(macOS 14.0, *) {
            // Must attempt a real frame capture, not just list shareable content:
            // SCShareableContent listing does NOT require Screen Recording and so
            // never triggers the TCC prompt or enrols the binary. SCScreenshotManager
            // capture does. Errors are swallowed — this is best-effort.
            // Over SSH macOS would ask about `sshd-session`; the agent asks about guiport.
            if GuiSession.isNeeded { _ = canCapture(); return }
            // In this process: it is the one that waits for the person's answer.
            _ = try? CaptureTurn.take { try captureInProcess(.display(CGMainDisplayID()), scale: 1.0) }
        } else {
            _ = CGDisplayCreateImage(CGMainDisplayID())
        }
    }

    /// Non-prompting probe: attempt a tiny real capture and report whether it
    /// succeeded. Unlike `CGPreflightScreenCaptureAccess()`, an `SCScreenshotManager`
    /// capture is evaluated against guiport's own TCC identity rather than the host
    /// terminal's, so it reflects guiport's actual grant. Errors are swallowed.
    static func canCapture() -> Bool {
        if #available(macOS 14.0, *) {
            return isGranted { try captureDisplay(CGMainDisplayID(), scale: 0.02) }
        }
        return CGDisplayCreateImage(CGMainDisplayID()) != nil
    }

    /// macOS refuses at once when the permission is missing. No answer at all, or
    /// a problem with the agent, says nothing about it; the real capture then
    /// reports it.
    static func isGranted(_ probe: () throws -> CGImage) -> Bool {
        do { _ = try probe(); return true } catch {
            guard let error = error as? GuiportError else { return false }
            return error.code == CaptureTurn.timeoutCode || GuiSession.isAgentProblem(error)
        }
    }

    /// Capture a full display by its `CGDirectDisplayID`.
    static func captureDisplay(_ displayID: CGDirectDisplayID, scale: CGFloat) throws -> CGImage {
        if #available(macOS 14.0, *) {
            return try CaptureHelper.capture(.display(displayID), scale: scale)
        }
        guard let image = CGDisplayCreateImage(displayID) else {
            throw GuiportError(code: "capture_failed",
                               message: "CGDisplayCreateImage returned nil",
                               hint: "Grant Screen Recording permission and retry.")
        }
        return image
    }

    /// Capture a single window by its `CGWindowID`.
    static func captureWindow(_ windowID: CGWindowID, scale: CGFloat) throws -> CGImage {
        if #available(macOS 14.0, *) {
            return try CaptureHelper.capture(.window(windowID), scale: scale)
        }
        let opts: CGWindowImageOption = [.boundsIgnoreFraming, .bestResolution]
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, opts) else {
            throw GuiportError(code: "capture_failed",
                               message: "CGWindowListCreateImage returned nil",
                               hint: "Grant Screen Recording permission and retry.")
        }
        return image
    }

    // MARK: - ScreenCaptureKit (macOS 14+)

    /// Connects this process to the capture service. Everything but the capture
    /// helper goes through `CaptureHelper.capture`.
    static func captureInProcess(_ source: CaptureHelper.Source, scale: CGFloat,
                                 timeout: TimeInterval = CaptureTurn.answerLimit) throws -> CGImage {
        guard #available(macOS 14.0, *) else {
            throw GuiportError(code: "capture_failed", message: "ScreenCaptureKit needs macOS 14")
        }
        connectToWindowServer()
        return try runBlocking(timeout: timeout) {
            switch source {
            case .display(let id): return try await captureDisplaySCK(id, scale: scale)
            case .window(let id): return try await captureWindowSCK(id, scale: scale)
            }
        }
    }

    /// ScreenCaptureKit looks up the display of a window through CoreGraphics
    /// without connecting to the window server first. In a process that has not
    /// used it yet, such as the capture helper, macOS then ends the process
    /// ("CGS_REQUIRE_INIT"). Asking for the main display makes the connection.
    static func connectToWindowServer() { _ = CGMainDisplayID() }

    @available(macOS 14.0, *)
    private static func captureDisplaySCK(_ displayID: CGDirectDisplayID, scale: CGFloat) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw GuiportError(code: "capture_failed", message: "no shareable display for id \(displayID)",
                               hint: "Grant Screen Recording permission and retry.")
        }
        // Exclude guard shield windows: guiport's own captures show the apps
        // beneath, not the cover. Legacy macOS 13 capture has no exclusion.
        let filter = SCContentFilter(display: display, excludingWindows: GuardShieldRegistry.excludedWindows(from: content))
        let config = SCStreamConfiguration()
        config.width = Int(CGFloat(display.width) * scale)
        config.height = Int(CGFloat(display.height) * scale)
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    @available(macOS 14.0, *)
    private static func captureWindowSCK(_ windowID: CGWindowID, scale: CGFloat) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw GuiportError(code: "no_window", message: "no shareable window for id \(windowID)",
                               hint: "Grant Screen Recording permission and retry.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    // MARK: - async → sync bridge

    /// Run an async operation to completion from a synchronous (CLI) call site.
    /// Safe because the CLI's calling thread is not part of Swift's cooperative pool,
    /// so blocking it on the semaphore cannot deadlock the awaiting Task.
    ///
    /// macOS can drop the connection to its capture service without ever calling
    /// back. Without a limit the process then hangs, and blocks later captures.
    static func runBlocking<T>(timeout: TimeInterval = CaptureTurn.answerLimit, _ operation: @Sendable @escaping () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do { box.value = .success(try await operation()) }
            catch { box.value = .failure(error) }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            throw CaptureTurn.noAnswer(after: timeout)
        }
        switch box.value {
        case .success(let v): return v
        case .failure(let e): throw e
        case .none:
            throw GuiportError(code: "capture_failed", message: "capture produced no result")
        }
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: Result<T, Error>?
    }
}
