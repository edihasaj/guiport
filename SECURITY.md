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
via a HID-level CGEventTap, and performs a real lock
(`SACLockScreenImmediate`, verified via `CGSSessionScreenIsLocked`) on foreign
input, max time, tap failure, uncovered displays, daemon signals, or daemon
death (watchdog on a pipe).

Limits, stated plainly:

- The event tag (`GuardEventTag`) is a **routing hint, not a security
  boundary** against malicious code already running as the user — that code
  can read the constant and tag its own events. The guard protects against
  a person at the keyboard/screen, not against a compromised user account.
- Under Secure Event Input (e.g. password fields), macOS may withhold
  keyboard events from CGEventTaps entirely, so a touch in that state may
  not be seen by the tap. The shield, watchdog, and max-time lock still
  apply; keyboard detection during Secure Event Input is not guaranteed.
- The guard needs Accessibility (for the event tap) and the Aqua daemon.
  It is not a substitute for FileVault, a login password, or locking the
  machine yourself: the session and its keychain stay unlocked underneath.
- Any process of the same user can run `guiport guard stop --keep-unlocked`.
- macOS 13 captures cannot leave the shield out, so they show the cover.

## Hardening tips

- Run replay tests against scratch user accounts or VMs when possible.
- Don't store secrets in YAML test files.
- Review recordings before committing — `record` may capture typed text including passwords.
- Use App-Sandbox-blocking allowlists for which apps guiport may operate (planned).

## Supported versions

Pre-1.0 only the latest minor receives fixes.
