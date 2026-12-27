---
summary: "Design of `guiport unlock`: let agents use a Mac that is already locked."
read_when:
  - changing unlock, the unlock helper, or how a guard starts on a locked Mac
---

# Unlocking a locked Mac for agents

macOS does not let programs drive apps behind the lock screen. guiport
therefore unlocks the Mac, covers it with the guard at once, and locks it again
when the work ends. It does not change the login screen: no authorization
plug-in and no edit of the authorization database.

## How it works

```
guiport CLI -> agent daemon (user) -> unlock helper (root) -> Screen Sharing on 127.0.0.1
                    |  arms the guard       holds the password, signs in,
                    |  covers on unlock     types it once, keeps the connection
                    +-- open socket = "keep this Mac unlocked" --+
```

1. The agent daemon arms the guard, then opens the helper's socket and asks for
   an unlock.
2. The helper signs in to Screen Sharing on this Mac (RFB security type 30),
   wakes the lock screen, checks again that the Mac is locked, and types the
   password once.
3. The daemon covers the screen as soon as macOS reports the unlock, and tells
   the helper `guarded`.
4. The helper keeps the Screen Sharing connection open as long as the daemon's
   socket is open. When either closes, macOS locks the Mac. The guard locks too.

Measured on macOS 27.3: the screen was visible for about 0.13 seconds between
the unlock and the cover, and the Mac locked 0.08 seconds after disconnecting.

## Rules that must hold

- Off until the owner runs `sudo guiport unlock setup` on that Mac.
- The password never appears in arguments, environment, logs, errors or the
  user's processes. Clients can ask for an unlock; no request returns it.
- Type only while the Mac is locked. Check before every character, and stop if
  the Mac is not locked, so the password can never land in an app.
- One attempt per request. A refused password is deleted, and unlocking stays
  off until setup runs again. No retries. When a typed password does not unlock
  the Mac twice in a row, unlocking turns itself off (`guiport unlock on`). The
  count is on disk and includes clients that left early.
- When the client leaves while the helper types, the helper deletes what it
  typed. Leftovers would make the next password wrong.
- Before the sign-in, the helper checks that the process at the other end of the
  connection is Apple's, runs as root and lives in the protected system folder.
  Port 5900 is not reserved: with Screen Sharing off, any program could listen
  there and be handed the password.
- No `guarded` message within 3 seconds of the unlock: disconnect, which locks.
- Refuse when another Screen Sharing viewer is connected, when the user is not
  the console user, or when the Mac is already unlocked.
- The helper binary and all its files are owned by root in directories only
  root can write. launchd must never run a binary a user can replace, such as
  the one in Homebrew's folder. Setup copies the whole app, because macOS kills
  a program that is signed as part of an app and runs outside it. It then checks
  the copy's signature and that the copy is the very code that is running.
- Every request and its outcome is logged without secrets.
- Setup checks the password with the account database, not by signing in to
  Screen Sharing: closing that connection would lock the Mac.
- A Mac that guiport unlocked is always locked again, also with
  `guard stop --keep-unlocked`.

## Commands on a locked Mac

`LockedGate.ensureUnlocked()` runs before every command that needs the screen.
On a locked Mac with the helper's socket present it asks the daemon for an
automatic session and waits until the cover is up. Commands that arrive
meanwhile share that unlock.

- An automatic session locks after 5 minutes without a command
  (`GuardConfig.automaticIdle`). `guard start` turns it into a normal one.
- After a person touched the Mac, unlocking is refused for 2 minutes
  (`PersonPresence`, code `unlock_person_present`). Otherwise the next command
  would open the Mac again under their hands. Key presses and clicks are read
  from the hardware counters, which Screen Sharing input does not change.
- macOS adds the password's keys to its session key count late. For two seconds
  after an unlock, the guard's check for hidden key presses therefore ignores
  extra presses in that count. It still reads the hardware count at once.
  guiport's own input does, so the daemon keeps the time of its last input in
  `~/.guiport/last-input`, also across restarts.

## Files

| Path | Owner, mode |
| --- | --- |
| `/Library/PrivilegedHelperTools/com.guiport.unlock-helper.app` | root:wheel; program 0755, other files 0644 |
| `/Library/LaunchDaemons/com.guiport.unlock-helper.plist` | root:wheel 0644 |
| `/Library/Application Support/guiport-unlock/` | root:wheel 0700 |
| `.../config.json` (uid, user name, enabled, version) | root:wheel 0600 |
| `.../credential` (password; excluded from Time Machine) | root:wheel 0600 |
| `/private/var/run/guiport-unlock/helper.sock` | the configured user, 0600; directory root:wheel 0755 |

FileVault protects the credential when the Mac is off. A program with root
rights can read it. That is the same limit as any password a Mac uses by itself.

## Helper socket

Newline-delimited JSON over a Unix stream socket. The helper checks the peer's
uid with `getpeereid` against the configured uid.

| Client sends | Helper replies |
| --- | --- |
| `{"op":"status"}` | `{"ok":true,"enabled":true,"version":"0.1.78","active":false}` |
| `{"op":"unlock"}` | `{"ok":true,"event":"typed"}`, or an error; the socket stays open |
| `{"op":"guarded"}` | `{"ok":true,"event":"holding"}` |
| closes the socket | the helper disconnects and macOS locks |

Errors: `{"ok":false,"code":"...","error":"..."}` with codes `unlock_not_set_up`,
`unlock_disabled`, `unlock_busy`, `unlock_viewer_connected`,
`unlock_not_locked`, `unlock_not_console_user`, `unlock_screen_sharing_off`,
`unlock_password_refused`, `unlock_failed`.

## Code layout

| Part | Files |
| --- | --- |
| Protocol, no I/O | `GuiportCore/RFBHandshake.swift`, `GuiportCore/ModPow.swift`, `GuiportCore/UnlockProtocol.swift`, `GuiportCore/UnlockWire.swift` |
| Loopback client | `GuiportMacAdapter/ScreenSharingClient.swift`, `ScreenSharingOwner.swift` |
| Helper, storage, setup | `GuiportMacAdapter/UnlockHelperServer.swift`, `UnlockChecks.swift`, `UnlockStorage.swift`, `UnlockProgram.swift`, `UnlockSocket.swift`, `UnlockInstaller.swift`, `guiport/Commands/UnlockCommand.swift` |
| Cover at the unlock | `GuiportMacAdapter/GuardUnlocker.swift`, `GuiportMacAdapter/GuardController.swift`, `GuardCommand.swift` |

The helper talks to the client through this protocol, so each can be built and
tested alone:

```swift
public protocol UnlockConnection: AnyObject {
    var isAlive: Bool { get }
    func wake() throws
    /// Both are asked before every key; false stops typing and throws.
    func typePasswordAndReturn(_ password: String, isLocked: () -> Bool, isWanted: () -> Bool) throws
    func close()
}
public protocol UnlockConnecting {
    /// Signs in; throws `UnlockError.passwordRefused` or `.screenSharingOff`.
    func connect(user: String, password: String) throws -> UnlockConnection
}
```

## Limits

- After a restart, somebody must log in once: FileVault and the login window
  come before any of this.
- A sleeping Mac cannot be reached. Screen Sharing must be on.
- Any process of the same user can ask for an unlock, and can claim `guarded`
  without a cover. The helper cannot tell.
- If a person unlocks with Touch ID or a watch in the second the helper types, a
  key or two can reach an app before macOS reports the unlock.
- Setup installs the program it was started as. It cannot know whether another
  program replaced guiport before `sudo` ran.
