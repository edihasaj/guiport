import ArgumentParser
import Foundation
import GuiportCore

#if canImport(GuiportMacAdapter)
import GuiportMacAdapter
#endif

/// `sudo guiport unlock setup` — let agents use this Mac while it is locked.
/// See `docs/unlock-design.md`.
struct UnlockCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unlock",
        abstract: "Let agents use this Mac while it is locked (off until set up).",
        subcommands: [Setup.self, Status.self, On.self, Off.self, Remove.self])

    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save this user's password for the unlock helper and start it. Needs sudo.")
        @Flag(name: .long, help: "Read the password from standard input instead of asking for it.")
        var passwordStdin = false
        @OptionGroup var output: OutputOption

        func run() async throws {
            #if canImport(GuiportMacAdapter)
            try UnlockCommand.requireRoot("setup")
            guard let uid = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap(UInt32.init), uid != 0,
                  let user = getpwuid(uid).map({ String(cString: $0.pointee.pw_name) }) else {
                throw GuiportError(code: "unlock_no_user", message: "run setup with sudo from the account agents use")
            }
            try UnlockInstaller.checkScreenSharing()
            let password = try passwordStdin ? UnlockInstaller.passwordFromStandardInput() : UnlockInstaller.askPassword(user: user)
            try UnlockInstaller.install(uid: uid, user: user, password: password)
            GuardEmit.print(["ok": true, "enabled": true, "user": user, "version": GuiportCore.Guiport.version], pretty: output.pretty)
            #else
            throw UnlockCommand.unsupported
            #endif
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Report whether unlocking is set up and in use.")
        @OptionGroup var output: OutputOption
        func run() async throws {
            #if canImport(GuiportMacAdapter)
            GuardEmit.print(UnlockInstaller.status(), pretty: output.pretty)
            #else
            GuardEmit.print(["ok": true, "set_up": false, "enabled": false, "active": false], pretty: output.pretty)
            #endif
        }
    }

    struct On: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Allow unlocking again after `unlock off`. Needs sudo.")
        @OptionGroup var output: OutputOption
        func run() async throws { try UnlockCommand.set(enabled: true, pretty: output.pretty) }
    }

    struct Off: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Refuse unlocking and end a running session, which locks the Mac. Needs sudo.")
        @OptionGroup var output: OutputOption
        func run() async throws { try UnlockCommand.set(enabled: false, pretty: output.pretty) }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete the saved password and the helper. Needs sudo.")
        @OptionGroup var output: OutputOption
        func run() async throws {
            #if canImport(GuiportMacAdapter)
            try UnlockCommand.requireRoot("remove")
            try UnlockInstaller.remove()
            GuardEmit.print(["ok": true, "set_up": false], pretty: output.pretty)
            #else
            throw UnlockCommand.unsupported
            #endif
        }
    }

    static let unsupported = GuiportError(code: "unsupported", message: "unlock is macOS-only")

    private static func set(enabled: Bool, pretty: Bool) throws {
        #if canImport(GuiportMacAdapter)
        try requireRoot(enabled ? "on" : "off")
        try UnlockInstaller.setEnabled(enabled)
        GuardEmit.print(["ok": true, "enabled": enabled], pretty: pretty)
        #else
        throw unsupported
        #endif
    }

    #if canImport(GuiportMacAdapter)
    private static func requireRoot(_ command: String) throws {
        guard geteuid() == 0 else {
            throw GuiportError(code: "unlock_needs_root", message: "this changes a system helper and needs admin rights",
                               hint: "Run `sudo guiport unlock \(command)`.")
        }
    }
    #endif
}

/// Hidden: the root helper launchd runs.
struct UnlockHelperCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unlock-helper", abstract: "Unlock helper daemon.", shouldDisplay: false)
    func run() async throws {
        #if canImport(GuiportMacAdapter)
        try UnlockInstaller.runHelper()
        #else
        throw UnlockCommand.unsupported
        #endif
    }
}
