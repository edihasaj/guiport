# Security Policy

## Reporting a vulnerability

Email **edihasaj@gmail.com** with details. Do not file a public GitHub issue.

Please include:

- A description of the vulnerability.
- Steps to reproduce.
- Affected version/commit.
- Expected vs. observed impact.

You'll get an acknowledgement within 72 hours and a status update within 7 days.

## Threat model

guiport requires Accessibility and Screen Recording permissions to function. With those granted, it can:

- Read the full UI of any running app (AX tree + screenshots).
- Synthesize keyboard and mouse input as the current user.
- Press buttons via `AXPress`.

That power is the point — but it means **only run guiport binaries you trust**. Treat YAML test files like shell scripts: anyone who can write them can drive your machine.

## Guarded sessions

`guiport guard` (macOS) shields every display, swallows non-guiport input
via event taps at the HID level (local devices) and the session level
(Screen Sharing), and performs a real lock
(`SACLockScreenImmediate`, verified via `CGSSessionScreenIsLocked`) on foreign
input, max time, tap failure, uncovered displays, daemon signals, or when the
daemon dies or stops responding for 5 seconds (watchdog process).

Limits, stated plainly:

- The event tag (`GuardEventTag`) is a **routing hint, not a security
  boundary** against malicious code already running as the user — that code
  can read the constant and tag its own events. The guard protects against
  a person at the keyboard/screen, not against a compromised user account.
- Under Secure Event Input (a focused password field, or Terminal with Secure
  Keyboard Entry) macOS may hide key presses from event taps. The guard then
  compares macOS's own count of key presses with the ones guiport posted, ten
  times a second, and locks when somebody else typed. The first keys can still
  **reach the focused app** before the lock. `guiport guard status` reports
  `secure_input`. For two seconds after guiport itself unlocked the Mac, this
  check covers only the Mac's own keyboards, because macOS counts the keys of the
  unlock late. Unlocking is refused while someone is connected by Screen Sharing.
- Media, brightness and other system keys are not refused.
- Input that skips event taps is not seen: Voice Control and Siri, programs that
  post events straight to one app (`CGEventPostToPid`) or use Accessibility
  actions, and devices an app reads by itself, such as game controllers.
- If macOS turns the taps off because the Mac stalls, input can pass until they
  are back on, at most about a second. A second loss within 5 seconds locks.
- Clicks, keys, scrolling and trackpad gestures count as a touch from any source, including
  remote-control tools. A bare pointer move locks only when it comes from
  hardware; one posted by another program, such as a keep-awake helper, is
  refused without locking.
- The guard needs Accessibility (for the event tap) and the Aqua daemon.
  It is not a substitute for FileVault, a login password, or locking the
  machine yourself: the session and its keychain stay unlocked underneath.
- Any process of the same user can run `guiport guard stop --keep-unlocked`.
- macOS 13 captures cannot leave the shield out, so they show the cover.

## Unlocking a locked Mac

`sudo guiport unlock setup` is off by default and changes what a locked Mac
protects. A root helper keeps the account's login password in
`/Library/Application Support/guiport-unlock/`, readable by root only, and types
it on the lock screen over a Screen Sharing connection from the Mac to itself.

- **Any process of the configured user can unlock the Mac**, also one that talks
  to the helper directly and never shows the cover. It cannot read the password.
- Any program with root rights can read the password. FileVault protects it
  while the Mac is off. Time Machine leaves the file out.
- The screen is visible for about 0.1 seconds between the unlock and the cover.
- The helper types only while macOS reports the Mac as locked, asks again before
  every key, and signs in only to Apple's own Screen Sharing process.
- A refused password is deleted. When a typed password does not unlock the Mac
  twice in a row, unlocking turns itself off, so macOS does not block sign-in after repeated failures.
- A Mac that guiport unlocked is locked again when the work ends, also with
  `guard stop --keep-unlocked`, and when guiport or the helper dies.
- Setup needs Screen Sharing, which other computers on the network can then
  reach. Allow only the users who need it.
- On a computer managed by a company, ask before setting this up.

## Hardening tips

- Run replay tests against scratch user accounts or VMs when possible.
- Don't store secrets in YAML test files.
- Review recordings before committing — `record` may capture typed text including passwords.
- Use App-Sandbox-blocking allowlists for which apps guiport may operate (planned).

## Supported versions

Pre-1.0 only the latest minor receives fixes.
