import AppKit
import Foundation
import GuiportCore

/// Foreground / frontmost helpers for macOS. Raising an app uses
/// `NSRunningApplication.activate` — no relaunch, no synthetic click, so the
/// mouse never moves and nothing in the app's content gets hit as a side effect.
enum Activation {
    static func activate(target: AppTarget) throws -> ActivationResult {
        guard let running = NSRunningApplication(processIdentifier: target.pid) else {
            throw GuiportError(
                code: "app_not_running",
                message: "'\(target.name)' (pid \(target.pid)) is not running",
                hint: "launch it first: guiport lifecycle launch --app \"\(target.name)\""
            )
        }

        let alreadyFront = isFrontmost(pid: target.pid)
        var activated = false
        if !alreadyFront {
            // The raise was issued. `activate(options:)`'s Bool return is
            // unreliable on macOS 14+ (can report false even when the app comes
            // forward), so we record that we asked and let `frontmost` below
            // reflect the actual settled outcome.
            _ = running.activate(options: [])
            activated = true
            // Activation is asynchronous; poll briefly (≤0.5s) so a follow-up
            // assert/type observes the new frontmost app instead of racing it.
            // By the clock: a hung app takes 0.25 s to not answer.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.5
            while !isFrontmost(pid: target.pid), ProcessInfo.processInfo.systemUptime < deadline {
                usleep(20_000)
            }
        }

        return ActivationResult(
            app: target.name,
            pid: target.pid,
            bundleId: target.bundleId,
            alreadyFrontmost: alreadyFront,
            activated: activated,
            frontmost: isFrontmost(pid: target.pid)
        )
    }

    static func frontmostApp() -> AppInfo? {
        guard let a = frontmostRunningApp() else { return nil }
        let pid = a.processIdentifier
        return AppInfo(
            name: a.localizedName ?? a.bundleIdentifier ?? "pid:\(pid)",
            bundleId: a.bundleIdentifier,
            pid: pid,
            active: true,
            windowCount: AXBridge.windowCount(pid: pid)
        )
    }

    static func isFrontmost(pid: Int32) -> Bool {
        saysItIsFrontmost(pid) ?? (NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
    }

    /// NSWorkspace caches the frontmost app and refreshes it only from the main
    /// run loop, which a command does not run. After an app switch it keeps
    /// naming the old app, so ask the apps themselves. (The system-wide focused
    /// application attribute would be one question, but fails with -25204 here.)
    /// `nil` when the cached app says it is not in front and no other app says
    /// it is: a wrong name would send text to the wrong app.
    static func frontmostRunningApp() -> NSRunningApplication? {
        let cached = NSWorkspace.shared.frontmostApplication
        let answer = cached.flatMap { saysItIsFrontmost($0.processIdentifier) }
        if answer == true || !AXIsProcessTrusted() { return cached }
        let deadline = ProcessInfo.processInfo.systemUptime + 1 // hung apps
        let apps = NSWorkspace.shared.runningApplications
        for policy in [NSApplication.ActivationPolicy.regular, .accessory] {
            for app in apps where app.activationPolicy == policy && app != cached {
                if saysItIsFrontmost(app.processIdentifier) == true { return app }
                if ProcessInfo.processInfo.systemUptime > deadline { break }
            }
        }
        return answer == nil ? cached : nil
    }

    /// `nil` when the app does not answer or Accessibility is not granted.
    private static func saysItIsFrontmost(_ pid: Int32) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &value) == .success else { return nil }
        return value as? Bool
    }
}
