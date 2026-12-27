import ArgumentParser
import GuiportCore

#if canImport(GuiportMacAdapter)
import GuiportMacAdapter
#endif

/// Hidden: takes one picture for another guiport process and exits.
struct CaptureHelperCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "capture-helper", abstract: "Take one picture for guiport.", shouldDisplay: false)
    @Option var display: UInt32?
    @Option var window: UInt32?
    @Option var scale: Double = 1
    @Flag(help: "Only check that this process could take a picture.") var check = false

    func run() throws {
        #if canImport(GuiportMacAdapter)
        if check { return print(CaptureHelper.check()) }
        guard let source = display.map(CaptureHelper.Source.display) ?? window.map(CaptureHelper.Source.window) else {
            throw ValidationError("--display or --window is required")
        }
        CaptureHelper.serveOnce(source, scale: scale)
        #else
        throw GuiportError(code: "unsupported", message: "capture-helper is macOS-only")
        #endif
    }
}
