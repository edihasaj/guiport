#if os(macOS)
import AppKit
import CoreGraphics
import ScreenCaptureKit
import GuiportCore

/// Finds the shield's windows so guiport's own captures show the apps beneath.
/// The shield belongs to the daemon while captures usually run in a CLI
/// process, so the windows are recognised by owner and level, not by a list.
public enum GuardShieldRegistry {
    public static func excludedWindows(from content: SCShareableContent) -> [SCWindow] {
        let level = Int(CGShieldingWindowLevel())
        return content.windows.filter {
            $0.windowLayer == level && isGuiport(pid: $0.owningApplication?.processID)
        }
    }

    private static func isGuiport(pid: pid_t?) -> Bool {
        guard let pid else { return false }
        if pid == getpid() { return true }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return (String(cString: buffer) as NSString).lastPathComponent == "guiport"
    }
}

/// One opaque window per display at CGShieldingWindowLevel, on all Spaces,
/// ignoring mouse events so tagged synthetic clicks still reach apps.
@MainActor
final class GuardShield {
    private(set) var windows: [NSWindow] = []
    /// macOS stops redrawing windows that are entirely behind a solid one, so apps
    /// under the cover froze and 12 of 14 streams of them stalled. With this alpha
    /// none did. It lets through 0.001 %, less than the smallest step between two
    /// shades on any display, so nothing can be seen.
    static let alpha: CGFloat = 0.99999
    private let text = "This Mac is locked for an agent. Touch any key to lock it fully."

    /// Cover every display. New covers go up before old ones come down, so a
    /// display change never exposes the desktop. Returns false if any display
    /// is left without a cover.
    func cover() -> Bool {
        let old = windows
        windows = NSScreen.screens.map(makeWindow)
        for window in windows { window.orderFrontRegardless() }
        for window in old { window.orderOut(nil) }
        return !windows.isEmpty && windows.allSatisfy(\.isVisible)
    }

    func remove() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
    }

    func makeWindow(for screen: NSScreen) -> NSWindow {
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.alphaValue = Self.alpha
        w.backgroundColor = OverlayTheme.navy
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 20, weight: .semibold)
        label.textColor = OverlayTheme.bone
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        let host = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        host.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        w.contentView = host
        w.setFrame(screen.frame, display: true)
        return w
    }
}
#endif
