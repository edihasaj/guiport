import AppKit
import Foundation
import GuiportCore

enum AppRegistry {
    /// List running apps with windows. `onlyWithWindows` filters out background apps.
    static func list(onlyWithWindows: Bool = false) throws -> [AppInfo] {
        let workspace = NSWorkspace.shared
        var infos: [AppInfo] = []
        for running in workspace.runningApplications {
            guard running.activationPolicy != .prohibited else { continue }
            let pid = running.processIdentifier
            let count = AXBridge.windowCount(pid: pid)
            if onlyWithWindows, count == 0 { continue }
            infos.append(AppInfo(
                name: running.localizedName ?? running.bundleIdentifier ?? "pid:\(pid)",
                bundleId: running.bundleIdentifier,
                pid: pid,
                active: running.isActive,
                windowCount: count
            ))
        }
        return infos.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Resolve an app target. If `name` is nil, uses the frontmost app.
    /// Accepts `pid:<n>` and prefers candidates with a matching window.
    static func resolve(name: String?, windowTitle: String? = nil) throws -> AppTarget {
        let running = NSWorkspace.shared.runningApplications
        if let name {
            let visible = running.filter { $0.activationPolicy != .prohibited }
            // Asking an app for its windows is an IPC round trip that can stall
            // on a hung app, so ask only the processes that match.
            let matching = AppResolution.parsePID(name) != nil ? visible
                : AppResolution.matches(visible, name: name, bundleId: \.bundleIdentifier, appName: \.localizedName)
            let single = matching.count == 1 || AppResolution.parsePID(name) != nil
            let candidates: [AppCandidate] = matching.map { r in
                AppCandidate(name: r.localizedName ?? r.bundleIdentifier ?? "pid:\(r.processIdentifier)",
                             bundleId: r.bundleIdentifier, pid: r.processIdentifier,
                             windowCount: single ? 0 : AXBridge.windowCount(pid: r.processIdentifier),
                             windowTitles: single ? [] : AXBridge.windowTitles(pid: r.processIdentifier))
            }
            let hit = try AppResolution.resolve(candidates: candidates, name: name, windowTitle: windowTitle)
            return AppTarget(name: hit.name, bundleId: hit.bundleId, pid: hit.pid, windowTitleHint: windowTitle)
        } else {
            guard let frontmost = NSWorkspace.shared.frontmostApplication else {
                throw GuiportError(code: "no_frontmost", message: "no frontmost app", hint: "specify --app")
            }
            return AppTarget(
                name: frontmost.localizedName ?? "frontmost",
                bundleId: frontmost.bundleIdentifier,
                pid: frontmost.processIdentifier,
                windowTitleHint: windowTitle
            )
        }
    }
}
