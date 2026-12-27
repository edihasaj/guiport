import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import GuiportCore
import ScreenCaptureKit
import VideoToolbox

/// One ScreenCaptureKit stream kept open for the whole `guiport stream` run.
///
/// The one-shot path lists shareable content and captures a still for every
/// frame, which caps the feed at a few frames per second and adds jitter
/// between frames. A persistent `SCStream` delivers frames as the screen
/// changes, up to the requested rate, until the caller stops it.
@available(macOS 14.0, *)
public enum LiveCapture {
    /// Streams frames until `shouldStop` returns true.
    /// - Parameters:
    ///   - target: window to follow; nil streams the main display.
    ///   - withOverlays: for a window target, capture that region of the display
    ///     instead of the lone window, so floating panels drawn by other apps
    ///     (autocomplete ghosts, popovers) are included.
    ///   - framesDir: when set, every frame is also kept as `frame-NNNNNN-<ms>.png`.
    public static func run(
        _ request: LiveStreamRequest,
        shouldStop: @escaping @Sendable (Int) -> Bool,
        onFrame: @escaping (StreamFrame, Int) -> Void
    ) async throws {
        let (target, fps, withOverlays, output, framesDir) =
            (request.target, request.fps, request.withOverlays, request.output, request.framesDir)
        try LockedGate.ensureUnlocked()
        try Doctor.ensureScreenRecordingOrThrow()
        let receiver = FrameReceiver()
        // The monitor below ends the frames when the caller wants to stop.
        let isStopped: @Sendable () -> Bool = { receiver.isFinished || shouldStop(receiver.deliveredFrames) }
        var policy = StreamReconnect(), hasRun = false
        var connection: Connection?
        defer { if let stream = connection?.stream { Task { try? await stream.stopCapture() } } }

        /// Connects, also again after macOS dropped the connection. Returns
        /// without one when the caller wants to stop.
        func connect(after loss: Error?) async throws {
            var loss = loss, ran = connection.map { ProcessInfo.processInfo.systemUptime - $0.since } ?? 0
            connection = nil
            while !isStopped() {
                if let loss {
                    // A locked Mac ends a stream for good. Never unlock it again here.
                    guard isDroppedConnection(loss, hasRun: hasRun), !GuardSession.isLocked(),
                          let delay = policy.delay(afterRunning: ran) else { throw loss }
                    let until = ProcessInfo.processInfo.systemUptime + delay
                    while ProcessInfo.processInfo.systemUptime < until, !isStopped() {
                        try await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if isStopped() { return }
                }
                do {
                    connection = try await open(target: target, withOverlays: withOverlays, fps: fps,
                                                receiver: receiver, isStopped: isStopped)
                    hasRun = true
                    return
                } catch { loss = error; ran = 0 }
            }
        }

        var sequence = 0
        var archive = StreamArchiveBudget()
        // A static/minimized app may produce no frames. Wake the iterator when
        // its duration/Stop predicate changes instead of waiting for a new frame.
        let monitor = DispatchSource.makeTimerSource(queue: DispatchQueue(
            label: "guiport.stream-idle-stop", autoreleaseFrequency: .workItem))
        monitor.schedule(deadline: .now(), repeating: .milliseconds(100))
        monitor.setEventHandler {
            // Also without new frames, a running stream is work.
            if UnlockSession.isSetUp { UnlockSession.noteActivity() }
            if shouldStop(receiver.deliveredFrames) { receiver.finish() }
        }
        monitor.resume()
        defer { monitor.cancel() }
        try await connect(after: nil)
        for await event in receiver.events {
            if shouldStop(sequence) { break }
            guard case .frame(let image, let capturedAt) = event else {
                // Not for a stream that has been replaced meanwhile.
                if case .ended(let error, let ended) = event, ended === connection?.stream {
                    try await connect(after: error)
                }
                continue
            }
            guard let scope = connection?.scope else { continue }
            try autoreleasepool { try writeAtomically(image, to: output) }
            sequence += 1
            receiver.delivered(sequence)
            var archived: String?
            if let framesDir {
                try archive.reserveFile(at: output)
                let path = StreamArchive.path(in: framesDir, sequence: sequence, capturedAt: capturedAt)
                // Reuse the already encoded PNG; don't retain/encode a second
                // full-size bitmap for an archive copy.
                try FileManager.default.copyItem(atPath: output, toPath: path)
                archived = path
            }
            onFrame(StreamFrame(path: output, archivedPath: archived, width: image.width, height: image.height,
                                scope: scope, capturedAt: capturedAt), sequence)
            if shouldStop(sequence) { break }
        }
        if let stream = connection?.stream {
            connection = nil
            // Another process may have taken the connection just now. All frames
            // are delivered, so that is no failure.
            do { try await stream.stopCapture() } catch where isDroppedConnection(error, hasRun: true) {}
        }
    }

    private struct Connection {
        let stream: SCStream
        let scope: String
        let since: TimeInterval
    }

    private static func open(
        target: AppTarget?, withOverlays: Bool, fps: Double, receiver: FrameReceiver, isStopped: @escaping @Sendable () -> Bool
    ) async throws -> Connection {
        let turn = CaptureTurn(unless: isStopped)
        defer { turn.end() }
        let (filter, sourceRect, sourcePixels, scope) = try await CaptureTurn.answered(unless: isStopped) {
            try await contentFilter(target: target, withOverlays: withOverlays)
        }
        let dimensions = try StreamGeometry.dimensions(width: sourcePixels.width, height: sourcePixels.height)
        let config = SCStreamConfiguration()
        config.minimumFrameInterval = CMTime(seconds: 1 / fps, preferredTimescale: 600)
        config.queueDepth = 3
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.width = dimensions.width
        config.height = dimensions.height
        if let sourceRect { config.sourceRect = sourceRect }
        if scope == "window" { config.ignoreShadowsSingleWindow = true }

        let stream = SCStream(filter: filter, configuration: config, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
        receiver.follow(stream)
        do {
            try await CaptureTurn.answered(unless: isStopped) {
                try await stream.startCapture()
                // Given up on meanwhile: it would hold the connection.
                if !receiver.isFollowing(stream) { try? await stream.stopCapture() }
            }
        } catch {
            receiver.follow(nil)
            throw error
        }
        return Connection(stream: stream, scope: scope, since: ProcessInfo.processInfo.systemUptime)
    }

    /// macOS took the connection away or never answered. Not when a person or
    /// macOS stopped the stream on purpose (`userStopped`, `systemStoppedStream`).
    /// `hasRun`: the stream had permission before, so a refusal now is a
    /// connection that was cancelled while it started.
    static func isDroppedConnection(_ error: Error, hasRun: Bool) -> Bool {
        if let error = error as? GuiportError { return error.code == CaptureTurn.timeoutCode }
        let error = error as NSError
        guard error.domain == SCStreamErrorDomain, let code = SCStreamError.Code(rawValue: error.code) else { return false }
        switch code {
        case .failedApplicationConnectionInterrupted, .failedApplicationConnectionInvalid: return true
        case .failedToStart, .userDeclined: return hasRun
        default: return false
        }
    }

    private static func contentFilter(
        target: AppTarget?, withOverlays: Bool
    ) async throws -> (SCContentFilter, CGRect?, CGSize, String) {
        ScreenCapture.connectToWindowServer()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target else {
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                throw GuiportError(code: "capture_failed", message: "no shareable display",
                                   hint: "Grant Screen Recording permission and retry.")
            }
            let filter = SCContentFilter(display: display, excludingWindows: GuardShieldRegistry.excludedWindows(from: content))
            let scale = CGFloat(filter.pointPixelScale)
            return (filter, nil, CGSize(width: filter.contentRect.width * scale,
                                       height: filter.contentRect.height * scale), "screen")
        }
        guard let info = Screenshot.topWindowInfo(for: target.pid, titleHint: target.windowTitleHint),
              let window = content.windows.first(where: { $0.windowID == CGWindowID(info.windowNumber) }) else {
            throw GuiportError(code: "no_window", message: "could not find a window for \(target.name)",
                               hint: "Omit --app to stream the whole screen.")
        }
        guard withOverlays else {
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = CGFloat(filter.pointPixelScale)
            return (filter, nil, CGSize(width: filter.contentRect.width * scale,
                                       height: filter.contentRect.height * scale), "window")
        }
        // Display coordinates are global points with a top-left origin, like the
        // window frame, so the window's rectangle on its display is a subtraction.
        guard let display = content.displays.first(where: { $0.frame.intersects(window.frame) }) ?? content.displays.first else {
            throw GuiportError(code: "capture_failed", message: "no display under \(target.name)")
        }
        let region = window.frame.intersection(display.frame)
            .offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let filter = SCContentFilter(display: display, excludingWindows: GuardShieldRegistry.excludedWindows(from: content))
        let scale = CGFloat(filter.pointPixelScale)
        return (filter, region, CGSize(width: region.width * scale, height: region.height * scale), "region")
    }

    private static func writeAtomically(_ image: CGImage, to path: String) throws {
        let destination = URL(fileURLWithPath: path)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).next-\(ProcessInfo.processInfo.processIdentifier)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try writePNG(image, to: temporary.path)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    private static func writePNG(_ image: CGImage, to path: String) throws {
        try Screenshot.writePNG(image, to: path)
    }
}

/// Receives sample buffers on a private queue and hands complete frames to an
/// async sequence, also across reconnects. Idle frames (nothing changed on screen) are skipped by
/// ScreenCaptureKit, so the feed only carries real changes.
@available(macOS 14.0, *)
final class FrameReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "guiport.live-capture")
    private let lock = NSLock()
    private var count = 0
    private var finished = false
    /// Late calls from a stream that ended or was replaced are ignored.
    private var current: SCStream?
    enum Event { case frame(CGImage, Date), ended(Error, SCStream) }
    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation

    override init() {
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        super.init()
    }

    func follow(_ stream: SCStream?) {
        lock.lock()
        defer { lock.unlock() }
        current = stream
    }

    func isFollowing(_ stream: SCStream) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current === stream
    }

    /// The buffer keeps only the newest event. Nothing may follow `ended`, or
    /// the reader would wait forever.
    private func send(_ event: Event, from stream: SCStream) {
        lock.lock()
        defer { lock.unlock() }
        guard current === stream else { return }
        if case .ended = event { current = nil }
        continuation.yield(event)
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    var deliveredFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func delivered(_ count: Int) {
        lock.lock()
        self.count = count
        lock.unlock()
    }

    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
        continuation.finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        autoreleasepool {
            guard type == .screen, isFollowing(stream), sampleBuffer.isValid,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: statusRaw) == .complete,
                  let pixelBuffer = sampleBuffer.imageBuffer else { return }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &image)
            if let image { send(.frame(image, Date()), from: stream) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        send(.ended(error, stream), from: stream)
    }
}
