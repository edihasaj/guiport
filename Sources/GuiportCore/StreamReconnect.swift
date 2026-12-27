import Foundation

/// Decides whether a live stream that lost its connection to the system's
/// capture service connects again, and how long it waits before that.
///
/// macOS keeps one capture connection per app, so another guiport process that
/// takes a picture can now and then end a running stream.
public struct StreamReconnect: Sendable {
    /// Losses in a row without `healthy` seconds of streaming in between.
    public static let limit = 5
    public static let healthy: TimeInterval = 5
    private var losses = 0

    public init() {}

    /// Seconds to wait before the next try, or `nil` to give up. `ran`: how long
    /// the stream was up, 0 when it did not start.
    public mutating func delay(afterRunning ran: TimeInterval) -> TimeInterval? {
        if ran >= Self.healthy { losses = 0 }
        losses += 1
        return losses > Self.limit ? nil : 0.1 * Double(1 << losses)
    }
}
