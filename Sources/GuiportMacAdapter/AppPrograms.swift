import Darwin
import Foundation

/// The two copies of guiport inside `guiport.app`.
///
/// macOS's capture service tells its clients apart by program path and keeps one
/// connection for each. A stream holds its connection for as long as it runs. If
/// screenshots came from the same path, both sides would cancel each other
/// thousands of times a second: slow screenshots and a stream without frames.
enum AppPrograms {
    static let main = "Contents/MacOS/guiport"
    static let stream = "Contents/Helpers/guiport-stream.app/Contents/MacOS/guiport"

    /// The copy that streams, or `nil` when this guiport is not a full app.
    static func forStreams(from path: String) -> String? {
        let path = resolved(path)
        guard !path.hasSuffix("/" + stream), path.hasSuffix("/" + main) else { return nil }
        let copy = path.dropLast(main.count) + stream
        return access(String(copy), X_OK) == 0 ? String(copy) : nil
    }

    /// The copy that does everything else, also when asked by the streaming one.
    static func forEverythingElse(from path: String) -> String {
        path.hasSuffix("/" + stream) ? path.dropLast(stream.count) + main : path
    }

    private static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }
}
