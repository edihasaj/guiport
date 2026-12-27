# Changelog

All notable changes will be documented here. Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.2.3] — 2026-12-27

macOS asks once whether guiport may record the screen, and no longer after every
update.

### Fixed
- "guiport is requesting to bypass the system private window picker" came back
  after every update, because macOS asks once for each place an app records from
  and Homebrew gives every version its own folder. guiport now records from one
  copy of its signed app, `~/.guiport/app/guiport.app`, and updates it there.
  macOS asks about that copy once more. It may still ask again about once a month,
  as it does for every app that records the screen.

## [0.2.2] — 2026-12-27

Apps no longer freeze behind the guard's cover, so streams of a covered Mac keep
running.

### Fixed
- Apps keep drawing under the guard's cover. macOS took them for hidden and stopped
  redrawing them, so most streams on a guarded Mac delivered one frame and then
  nothing until somebody took a screenshot.

## [0.2.1] — 2026-12-27

Pictures of a single window work again, and captures over SSH no longer make
macOS ask about `sshd-session`. After the upgrade, run `guiport agent restart`.

### Fixed
- **Pictures of one window work again.** Since 0.1.80 every `screenshot --app`,
  `find-text --app` and `click-text --app` failed with "the capture helper ended
  without a picture", because macOS ended the helper before it could look at the
  window.
- **No more "sshd-session is requesting to bypass the system private window
  picker" over SSH.** `screenshot`, `find-text`, `click-text`, `stream` and `serve`
  now let the agent in the GUI session record the screen, as clicks and keys
  already did. They need `guiport agent install` once and `guiport agent restart`
  after an upgrade; an outdated agent is reported as `agent_outdated`.
- A client that disconnected before its answer could end the input agent, and
  with it lock a Mac that an agent was using. The agent now keeps running.
- Running guiport's own tests no longer makes macOS ask whether a test build
  without an icon may record the screen. `GUIPORT_FAILURE_SCREENSHOT=0` turns off
  the picture that `run` and `plugin run` save when a step fails.

## [0.2.0] — 2026-12-27

Agents can now work on a Mac that nobody is using, also while it is locked. This
version collects everything since 0.1.3.

- **Use a locked Mac.** After a one-time `sudo guiport unlock setup`, any screen
  command unlocks the Mac behind a dark cover and locks it again after five idle
  minutes. It is off until you set it up.
- **Guarded sessions.** `guiport guard start` covers every display and locks the
  Mac as soon as somebody touches it.
- **Live streams.** `guiport stream` delivers frames continuously, up to 60 per
  second, and reconnects by itself.
- **Several agents at once.** Screenshots, text search and streams from many
  guiport processes no longer get in each other's way.
- **Windows** can inspect and click controls by selector, not only by picture.

### Added
- **Guarded session (macOS).** `guiport guard start|stop|status` runs the Aqua
  daemon with an opaque shield on every display, event taps that
  swallow foreign input, and a real, verified lock on touch, max time, tap
  failure, uncovered displays, daemon signals, or daemon death (watchdog).
  `guiport doctor` now reports a `session` check, and `--app pid:<n>` resolves
  an app by process id. When several processes match a name equally well, the
  one with a matching `--window`, then one with any window, is preferred.
- **Use a Mac while it is locked (macOS, off until set up).** After
  `sudo guiport unlock setup`, screen commands unlock a locked Mac, cover it with
  the guard and lock it again after five idle minutes, a touch, or
  `guard stop`. `guiport guard start --unlock` does the same for a fixed time.
  A root helper keeps the login password and types it through Screen Sharing on
  the Mac itself; the login screen is not changed. See `docs/unlock-design.md`.
- Screen commands fail fast with `screen_locked` when the session is locked
  (previously `find-text` misreported this as a Screen Recording problem).

### Fixed
- A stream and screenshots at the same time no longer slow each other down or
  leave the stream without frames. macOS keeps one capture connection per
  program path, and both cancelled each other's thousands of times a second.
  `stream` now runs from its own signed copy inside `guiport.app`. A second
  stream at the same time takes single pictures instead.
- `stream` keeps going when macOS drops its capture connection, which could
  happen when another guiport process took a picture. It used to end with
  "application connection being interrupted". It now connects again, with the
  same frame count and time limit, and gives up after five losses in a row. A
  stream that a person or macOS stopped on purpose, or that ends because the
  Mac locked, stays ended.
- Screenshots, text search and streams from several guiport processes at once no
  longer fail with `capture_timeout` or "user declined TCCs". macOS keeps one
  capture connection per app, so two guiport processes kept cancelling each
  other. Every still capture now runs in a short-lived helper process, one at a
  time, and a lost connection is tried again. This also covers `serve`.
- A guard that guiport started by unlocking the Mac no longer locks by itself.
  macOS sometimes counted the last key of guiport's own password typing late,
  and the guard took it for a person: it locked the Mac and kept agents out for
  two minutes. A press on the Mac's own keyboard still locks at once.
- Screenshots no longer hang forever when macOS drops the connection to its
  capture service, which happened to two screenshots that started together right
  after an unlock. guiport's captures now take turns, and one that gets no
  answer fails with `capture_timeout` after ten seconds.
- `stream --seconds` on a locked Mac starts counting after the unlock. A short
  stream used to end before its first frame.
- Typed text and clicks no longer pick up a modifier key that macOS believes is
  held, for example a Command key left down by Screen Sharing. Text was silently
  lost as shortcuts.
- `activate` and `type --into` on macOS see the app come to the front. They read
  a cached value, reported `activate_failed` and did not type. A hung app no
  longer holds these commands up for several seconds.
- Windows streams use the native process-termination API for the emergency stop,
  avoiding an ArgumentParser method-name collision during Windows builds.
- The input LaunchAgent identifies its associated guiport bundle in Login Items,
  and installation paths containing XML characters remain valid.
- Streams observe duration and Stop conditions while idle, bound pending frame
  retention and optional archives, and use the capture source's scale.
- Accessibility inspection now bounds tree size, text, time, depth, and cycles,
  and pages children and windows instead of copying unbounded arrays.
- A physical-memory watchdog stops runaway macOS processes before they can
  consume the workstation's memory. Daemon request size and duration and tree
  cache retention are also bounded.
- Stopping `guiport stream`, `screenshot` or `record` with a signal now stops
  the capture. These commands re-launch guiport as its own responsible process
  for Screen Recording, and SIGTERM only reached the wrapper, so a script that
  called `terminate()` left the child streaming. The wrapper now forwards
  SIGTERM, SIGINT and SIGHUP to the child.
- `guiport agent restart` (and `install`) no longer leave the input agent
  stopped. `launchctl bootout` returns before the old service is gone, so the
  immediate `bootstrap` could fail and input commands then reported "Aqua input
  agent not reachable" until a second restart. Both now wait for the old
  service to go, retry the bootstrap briefly, confirm the daemon is running,
  and report `running` in their output.

### Changed
- `guiport stream` now keeps one capture session open for the whole run: a
  ScreenCaptureKit stream on macOS 14 and later, and an `ffmpeg -f x11grab`
  process on Linux X11. It used to take a separate screenshot for every frame,
  which capped a full-screen feed at about 4 frames per second on macOS and
  started a new tool process per frame on Linux. Frames now arrive continuously,
  up to `--fps 60`, and each event includes `captured_at_ms`. Windows, macOS 13
  and Wayland keep one capture per frame.

### Added
- `guiport stream --frames-dir <dir>` keeps every frame as
  `frame-NNNNNN-<epoch ms>.png` instead of only refreshing one path.
- `guiport stream --with-overlays` captures an app window's region of the
  screen, so other apps' floating panels (autocomplete suggestions, popovers)
  are visible. A plain window capture leaves them out. Supported on macOS,
  Windows and Linux X11.

### Fixed
- The input-agent LaunchAgent now survives `brew upgrade`. `agent install` wrote
  the *resolved versioned* binary path (e.g. `…/Cellar/guiport/0.1.64/…`) into
  the plist, so the next upgrade deleted that directory and left the daemon in
  launchd's penalty box until a manual reinstall. It now prefers the stable
  `bin/guiport` symlink, and `agent restart` rewrites the plist before reloading
  so existing installs self-heal on the documented post-upgrade step.
- The controlling-screen overlay now follows display changes. The long-lived
  agent daemon built its border windows once and cached them, so plugging in,
  unplugging, or rearranging a monitor (or changing resolution) left the glow
  bounding the *old* screen — a small square stuck in a corner of the new main
  display instead of an edge indicator around it. The overlay now rebuilds its
  border windows and re-centres the Stop pill on `didChangeScreenParameters`.

### Changed
- Reduced the active screen-edge indicator to a thinner, softer amber border so
  guiport remains visible without distracting from the controlled app.

### Added
- **Persistent computer-use stream.** `guiport stream` emits an NDJSON feed of
  screen or app-window frames while atomically refreshing one stable PNG path.
  It runs until Ctrl-C by default, supports bounded `--seconds` / `--frames`
  sessions, and keeps the on-screen control indicator alive for exactly the
  stream lifetime so agents no longer need separate overlay start/stop steps.
- **Windows: the accessibility tree.** `observe`, `tree`, `find` and selector
  `click` now work on Windows, backed by UI Automation (driven through
  PowerShell's `System.Windows.Automation`, which ships with .NET Framework —
  nothing to install). Until now these threw `uia_pending` and the only way to
  reach a control on Windows was OCR plus a coordinate, which breaks the moment
  a window moves, a pane collapses, or the same text appears twice on screen.

  Control types are mapped onto the role names selectors already normalise to —
  `Edit` → `AXTextField`, `Button` → `AXButton`, `ListItem` → `AXRow` — so
  `guiport click 'button[name="Send"]'` means the same thing on macOS and on
  Windows, and a script written against a Mac runs unchanged on a VM. The raw
  UIA control type is kept as `subrole` for the cases where the platforms really
  do differ. `click --press` invokes through UIA instead of clicking pixels,
  which works even when the target is scrolled out of view or covered.

  Apps that render their own UI can expose little to UIA (some Electron and
  WebView2 surfaces do this); `find-text` reads the same screen with OCR and
  does not depend on the tree, so the fallback is unchanged.
- **On-screen "GuiPort is controlling your screen" indicator + one-key/one-click
  Stop (Codex-style, in the GuiPort amber theme).** While guiport drives the
  machine, the Aqua input-agent daemon paints a pulsing amber glow around every
  screen edge, a soft halo that tracks the cursor, and a small non-activating
  pill at the top — so anyone watching knows guiport is acting, while keeping
  full control of the screen. Pressing the pill's **Stop** button or the **ESC**
  key halts guiport: it raises a shared Stop signal (`~/.guiport/cancel`) that
  every input op — local or forwarded through the agent — checks first, so the
  next `click`/`type`/`hotkey`/`run` step aborts with a clear `cancelled` error
  that surfaces to the driving agent (Claude, Codex, a YAML replay) as a failed
  tool call. The Stop is sticky for a short cool-down (`GUIPORT_CANCEL_WINDOW_MS`,
  default 10s) so a whole burst halts, then auto-heals. New surface: `guiport
  stop`, `guiport resume`, and `guiport overlay demo|status`. The overlay is
  macOS-only; the Stop signal itself is cross-platform. **No login item**: for
  GUI-session use the overlay host is auto-spawned on demand (detached, single
  instance via an flock) the first time guiport touches the screen and
  idle-exits after a few minutes (`GUIPORT_DAEMON_IDLE_MS`, default 5m) — it
  only runs while guiport is actually driving. The persistent `guiport agent
  install` LaunchAgent stays opt-in, only for background-session (e.g. SSH)
  forwarding.
- **Plugin / recipe system — reusable, app-specific flows without app logic in
  core.** Plugins live in a user directory (`~/.guiport/plugins/*.{yaml,yml}`,
  override via `GUIPORT_PLUGINS_DIR` or `--dir`), each targeting one app and
  declaring named **actions** composed of the existing flow steps plus
  `{{param}}` / `{{param|default}}` placeholders. New surface: `guiport plugin
  list` (`--json`) and `guiport plugin run <plugin> <action> key=value …`
  (`--app` override), plus `plugin_list` / `plugin_run` MCP tools. Actions run
  through the same engine as `guiport run`, so failures capture the usual
  `artifacts/fail-*` tree + screenshot. Ships a generic example
  (`examples/plugins/focus-and-type.yaml`) built only from public primitives —
  core carries zero app-specific knowledge. Closes the last item (A) of #1.
- **`activate` flow step** — foreground the flow/plugin app (or `activate:
  <app>`) via the no-relaunch/no-click raise, so keystrokes land where the flow
  intends.
- **`assert` flow step gained state predicates** beyond element existence:
  `frontmost`, `front_title_contains`, and `focused: <selector>` (mirroring
  `guiport assert`), letting flows/plugins verify they're on the right app and
  field before typing. Existing `find` / `exists` asserts are unchanged.
- **Cross-platform CI now builds _and_ tests all three platforms.** The Windows
  and Linux jobs run the platform-agnostic unit tests (`swift test --filter
  GuiportCoreTests`) after building — the filter still compiles every target
  (all adapters + the CLI test target), so a Windows/Linux build break in any
  target fails CI. macOS keeps the full suite. Closes #3.
- **Per-platform support matrix in the README** documenting which verbs work on
  macOS / Windows / Linux and the labeled error each pending verb throws
  (`uia_pending`, `atspi_pending`, `ocr_pending`, `recorder_pending`,
  `unsupported`).

### Changed
- Permission setup now reuses the currently running signed app bundle and no
  longer creates an ad-hoc `~/Applications/guiport.app`. This prevents duplicate
  Screen Recording entries after Homebrew installs or source-build testing.
- `guiport overlay demo` now keeps the glow visible until interrupted and
  animates its halo around the screen without moving the physical cursor,
  instead of looking like it crashed after four seconds. Pass `--seconds
  <duration>` for the previous timed behavior.
- **Homebrew now ships a signed `guiport.app` and runs the CLI from inside it.**
  The release wraps the universal binary in a Developer-ID-signed `guiport.app`
  (`Contents/MacOS/guiport` + `.icns` + `Info.plist`) and the tap installs the
  bundle, symlinking `bin/guiport` into `Contents/MacOS/guiport`. Because the
  running process is now bundle-associated, macOS shows guiport's real logo in
  the Accessibility and Screen Recording panes (instead of the generic
  executable icon) and the TCC grant is keyed to a stable identity that survives
  `brew upgrade` — no manual `.app` step, no duplicate entries. Bundle assembly
  is centralised in `scripts/make-app-bundle.sh`, shared by the release workflow
  and the local/install-script path (which now symlinks into the app too).
  Closes #4.
- `lifecycle launch` / `lifecycle quit` now return an actionable `hint`
  pointing at the roadmap when invoked on Windows/Linux, instead of a bare
  `unsupported` error.
- Release binaries are now signed with the team **Developer ID Application**
  certificate (Applifyer, LLC — team `T8J48M4QVY`) instead of ad-hoc. This gives
  guiport a stable certificate-based designated requirement, so macOS keeps
  Accessibility and Screen Recording (TCC) grants across `brew upgrade` instead
  of resetting them on every cdhash change. CI imports the cert from the
  `MACOS_CERT_P12_BASE64` / `MACOS_CERT_PASSWORD` secrets (sourced from the
  team's `apple-codesign` 1Password vault); unset secrets still fall back to a
  stable-identifier ad-hoc signature.

### Added
- **`guiport activate` / `guiport lifecycle activate`** — foreground a running
  app **without relaunching it and without a synthetic click** (previously
  activation only happened as a side effect of `click`, which moves the mouse
  and can hit content). Uses `NSRunningApplication.activate` on macOS; no-op-safe
  when already frontmost, clear `app_not_found` error when not running. The
  `activate` verb is on the `DesktopAdapter` protocol so Windows
  (`SetForegroundWindow`) and Linux (WM raise) can adopt it behind the same
  surface; unimplemented platforms return an actionable `platform_unsupported`.
- **Frontmost guard for `type` / `hotkey`.** `--into <app>` activates the target
  and verifies it's frontmost before sending keys; `--require-frontmost <app>`
  refuses (nonzero exit) unless the app is *already* frontmost. Prevents
  keystrokes leaking into whatever app happens to be frontmost (a terminal, a
  chat app). The guard fails closed on platforms that can't report the frontmost
  app.
- **`guiport assert`** — cheap, composable state checks between flow steps, with
  a nonzero exit when unmet: `--running`, `--frontmost`,
  `--front-title-contains <s>`, `--focused <selector>`. Reads are depth-1 and
  fast. With no check flag it defaults to a running check. `apps` text output now
  marks the frontmost app `active` (already present in `--json`).
- `guiport doctor --fix` now self-registers `~/Applications/guiport.app` from
  the active binary before firing TCC prompts, so Accessibility and Screen
  Recording panes show a real `guiport` app entry even for Homebrew CLI installs.
  The wrapper now carries the guiport icon when the install includes `icon.icns`.
- **Windows beta.** New `GuiportWindowsAdapter` target backed by Win32: `apps` (EnumWindows + QueryFullProcessImageNameW), `click-at` / `type` / `hotkey` (SendInput, Unicode-aware including surrogate pairs), `screenshot` (GDI BitBlt for the virtual desktop, PrintWindow for a specific window). Wired into the executable via `#if os(Windows)`; non-Windows builds compile the target to nothing. CI now builds on `windows-2022` alongside macOS.
- `scripts/install.ps1` — real PowerShell installer (clones, `swift build -c release`, drops binary in `%LOCALAPPDATA%\Programs\guiport`, adds to user PATH).
- **Linux beta.** New `GuiportLinuxAdapter` target. Session-aware day-1 surface: `xdotool` + `wmctrl` + `scrot`/`import` on X11, `ydotool` + `grim` on Wayland. `apps` uses `wmctrl -lpG` on X11 and a `/proc` walk on Wayland. All shell-outs go through `Process` with discrete argv (never a shell), so user-supplied titles / type-text are safe even with metacharacters. CI now builds on `ubuntu-24.04` alongside macOS + Windows.
- `scripts/install.sh` now installs on Linux too (was a roadmap stub before).
- `scripts/install-macos-app.sh` installs a signed `guiport.app` wrapper with
  the project icon so macOS permission panes show the guiport logo.

### Fixed
- **Windows: `find-text` / `click-text` could hang forever on a busy screen.**
  `WinOCR` called `waitUntilExit()` before draining the OCR script's pipes. A
  pipe holds only tens of KB, so once the script had written that much it
  blocked in its own write and the wait never returned — guiport wedged, and
  took its caller down with it for as long as that caller was willing to wait.
  It needed a screen with enough text to fill the buffer, which is why it looked
  intermittent; a full desktop capture over a busy window does it reliably. Both
  pipes are now drained concurrently before waiting, so neither stream can block
  the other.
- **`screenshot --window <title>` captured the whole desktop instead of the
  window.** The target was only resolved when `--app` was also passed, so
  `--window` alone fell through to the full virtual-desktop path — callers got a
  valid PNG, just of everything, including whatever happened to be covering the
  window they asked for. `--window` now resolves a target on its own (title-only
  resolution already existed in every adapter).
- **Windows: per-window capture picked an arbitrary window of the process.**
  `captureWindow` ignored the resolved `windowTitleHint` and took the *first
  visible* top-level window for the pid, a coin flip for multi-window apps like
  Teams. It now prefers the best title match, falls back to the largest window,
  and skips minimised/zero-area windows (which `PrintWindow` renders blank).
- **Windows: a contaminated capture no longer claims to be a clean one.** When
  `PrintWindow` fails, capture falls back to `BitBlt`, which copies screen pixels
  and therefore includes anything overlapping the window. That result is now
  reported as `scope: "window-bitblt"` so callers can tell the two apart.
- **`brew upgrade guiport` no longer fails with `Errno::ENOENT - guiport.app`.**
  The macOS release tarball shipped `guiport.app` as its sole top-level entry, so
  Homebrew auto-descended into the bundle when staging and the formula's
  `prefix.install "guiport.app"` ran from *inside* it. The release now nests the
  bundle under a versioned wrapper dir (`guiport-X.Y.Z/guiport.app`), the layout
  brew descends into exactly once — leaving the app addressable. Formula unchanged.
- **Screen Recording now works regardless of the launching terminal.** macOS
  attributes Screen Recording *enforcement* to the responsible process — for a
  CLI, the terminal that spawned it — so a terminal lacking (or denied) the grant
  blocked guiport even when guiport's own identity was authorized (Accessibility
  was unaffected, since it is judged on the calling binary). Moving capture to
  ScreenCaptureKit enrolled `com.edihasaj.guiport` as its own TCC subject but did
  not change enforcement, so capture could still fail behind a denied terminal.
  guiport now disclaims responsibility from its parent and re-execs itself
  (`responsibility_spawnattrs_setdisclaim`) for the `screenshot`, `record`, and
  `doctor` commands, becoming its own responsible process so macOS evaluates
  guiport's own grant. The permission check also falls back to a ScreenCaptureKit
  probe (guiport's own identity) when the legacy `CGPreflightScreenCaptureAccess`
  (terminal identity) returns a false negative.
- `doctor --fix` now rebuilds `~/Applications/guiport.app` from scratch. A stale
  wrapper from an older version — e.g. a dangling `Contents/MacOS/guiport` symlink
  into a since-removed Cellar path — made `fileExists` (which follows symlinks)
  report the exec missing, so the copy threw "file exists" and the whole refresh
  was silently swallowed. The registration now removes any existing bundle first.
- macOS TCC identity now uses `com.edihasaj.guiport` consistently in the CLI
  binary and app wrapper, so Screen Recording grants apply to `guiport doctor`
  and screenshot commands.
- **Screen Recording is now attributed to `guiport`, not the host terminal.**
  Screenshot, screenshot-on-failure, OCR (`find-text`), and `doctor --fix`
  enrolment moved off the deprecated CoreGraphics capture APIs
  (`CGDisplayCreateImage` / `CGWindowListCreateImage`) onto ScreenCaptureKit on
  macOS 14+. Those legacy calls made macOS grant Screen Recording to the
  responsible foreground app (e.g. the terminal running the CLI), so `guiport`
  never got its own entry; ScreenCaptureKit enrols `com.edihasaj.guiport` as its
  own subject and prompts for it by name. Falls back to the legacy path on
  macOS 13. `doctor --fix` now attempts a real ScreenCaptureKit frame capture to
  trigger enrolment — listing shareable content alone does not require the
  permission and so never prompted.
- **Release binaries are now Developer-ID signed.** `release.yml` signs the
  universal binary with the Applifyer Developer ID (hardened runtime, stable
  `com.edihasaj.guiport` identifier) when `MACOS_CERT_P12_BASE64` /
  `MACOS_CERT_PASSWORD` secrets are set. A `swift build` binary is only ad-hoc
  signed, so its TCC identity (and any Screen Recording grant) reset on every
  `brew upgrade`; a stable Developer-ID identity persists across upgrades. See
  `docs/RELEASING.md`.

### Pending on Windows
- UIA-backed `tree` / `observe` / `find` / `click <selector>` and WinRT `find-text` / `record` — these throw `uia_pending` / `ocr_pending` / `recorder_pending` with a roadmap hint until COM/WinRT bindings land.

### Pending on Linux
- AT-SPI2 D-Bus tree (`observe` / `tree` / `find` / `click <selector>`), tesseract OCR (`find-text`), evdev/libei recorder, and per-window screenshots on Wayland — throw `atspi_pending` / `ocr_pending` / `recorder_pending` / `wayland_per_window_unsupported` until those backends land.

## [0.1.3] — 2026-05-10

### Added
- `guiport init` — friendly first-run command. Fires Accessibility + Screen Recording prompts, opens the right Settings panes, and prints clear "look for guiport in the list, toggle it on" guidance.

### Fixed
- `guiport doctor --fix` now forces an actual screen-capture attempt (`CGDisplayCreateImage`) when Screen Recording isn't granted, so macOS reliably adds `guiport` to System Settings → Privacy & Security → Screen Recording. Calling `CGRequestScreenCaptureAccess()` alone wasn't always enough on recent macOS; only a real capture attempt enrols the binary into TCC's UI list.

## [0.1.2] — 2026-05-10

### Fixed
- **TCC now tracks guiport as its own subject.** Embedded an `Info.plist` (with `CFBundleIdentifier com.edihasaj.guiport`, `NSAccessibilityUsageDescription`, `NSScreenCaptureUsageDescription`, `NSAppleEventsUsageDescription`) into the binary's `__TEXT,__info_plist` section via SwiftPM linker flags. Result: granting Screen Recording / Accessibility once for guiport is enough — works from Ghostty, Terminal.app, iTerm, opencode, or any other terminal. Previously TCC fell through to the parent terminal because no usage strings were present.

## [0.1.1] — 2026-05-10

### Changed
- **Visual fallback is now automatic.** `click` and `find` fall back to on-screen text matching when an AX selector misses, with no flag needed. If Screen Recording isn't granted, the fallback is silently skipped and the original `no_match` error surfaces with a hint to run `doctor --fix` — no surprise mid-action permission prompts.
- CLI: `--fallback <enum>` removed; `--strict` flag added for opt-out. Result reports `"path": "ax"` or `"path": "ocr"` so callers know which won.
- MCP `click` tool: new `strict: bool` arg. Legacy `fallback: "none"` still mapped to strict for back-compat.
- YAML runner: `click: { selector, strict: true }` for opt-out per step.
- examples/calculator-smoke.yaml: `AllClear` → `Clear` to match macOS 26 Calculator AX.

### Added
- macOS-first MVP: `doctor`, `apps`, `observe`, `tree`, `find`, `click`, `type`, `hotkey`, `screenshot`, `record`, `run`, `serve --mcp`, `bench`.
- Accessibility-tree-first inspection with stable path-based element IDs.
- Selector engine: `role[attr=value][attr~=substring][index]` with role aliases.
- Live recorder via CGEventTap → YAML test scaffold.
- YAML replay runner with wait/find/click/type/hotkey/screenshot/assert and per-failure artifacts (tree JSON + screenshot).
- Tree cache with TTL + explicit invalidation; cached find p50 ≈ 60µs on Finder.
- MCP server (stdio JSON-RPC) exposing the same tools to coding agents.
- Best-effort Electron coaxing (`AXManualAccessibility` + `AXEnhancedUserInterface`).
- Modern icon, hero README, MIT license, Homebrew formula, install scripts.

[Unreleased]: https://github.com/edihasaj/guiport/commits/main
