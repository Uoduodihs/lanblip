# Lanblip — Agent & Contributor Guide

Lanblip is a lightweight, pure-Swift macOS 14+ menu-bar utility combining Snipaste-style screenshot annotation, screen pinning, USB camera quick-capture, and screen recording / GIF & MP4 mini-editing.

## Product Philosophy
- **Keep it lean and native**: Avoid feature bloat, heavy third-party dependencies, bundled audio/image assets when small pure-Swift code suffices, and extra OS permissions (do **not** introduce Accessibility / `CGEventTap` requirements).
- **Prefer portable core logic**: Keep algorithmic pieces (e.g. PCM audio cues, geometry helpers) self-contained and free of private macOS paths so a future Windows port stays consistent.
- **Discuss before non-trivial changes**: Align on UX trade-offs or architectural options before modifying code.

## Build, Run & Signing
- Swift 6.0 (`swift-tools-version: 6.0`, strict concurrency, `.macOS(.v14)`).
- Fast local release build: `./build.sh` → `build/Lanblip.app`
- Official release package: `./build.sh --universal --dmg` → `build/Lanblip-<version>-universal.dmg` (arm64 + x86_64)
- **Stable local TCC permissions**: `build.sh` automatically signs with a local `"Lanblip Dev"` code-signing certificate if present in Keychain; otherwise it falls back to ad-hoc signing (`-`), which changes the CDHash on every rebuild and invalidates macOS Screen Recording approval.

## Architecture & UX Invariants
Preserve these behaviors whenever touching capture, recording, HUD, or hotkey code:

1. **Zero-ripple overlay presentation**
   - Full-screen and HUD `NSPanel` overlays (`ScreenshotOverlayWindow`, `RecordingSelectionWindow`, `RecordingBorderWindow`) must set `animationBehavior = .none`.
   - Populate initial hover/selection state and call `displayIfNeeded()` **before** `orderFrontRegardless()` so frame 1 is pixel-exact with no dark flash or pop-in wobble.

2. **Direct screenshot hotkey while Lanblip's own menu is open**
   - Keep the native `NSMenu` status-bar menu (no custom popover replacement, no Accessibility permission).
   - `HotKeyManager` tracks suspension by reason (`"settings"`, `"statusMenu"`) so Settings shortcut recording and menu tracking never conflict.
   - In `menuWillOpen`, suspend Carbon hotkeys (`reason: "statusMenu"`) and handle shortcuts via a local `.keyDown` monitor. For `.screenshot`, snapshot display geometry synchronously, run `ScreenCaptureEngine.captureDisplays(...)` completely off `@MainActor`, then dismiss menu tracking via `CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)` (`cancelTrackingWithoutAnimation()`), and finally present the frozen overlay.

3. **Immediate crosshair & 8-direction full-edge resize cursors**
   - Selection/crop views must include `.cursorUpdate` in `NSTrackingArea`, override `cursorUpdate(with:)`, and call `invalidateCursorRects` + `refreshCursor()` when surfaced so the crosshair appears immediately without moving the mouse.
   - Hit-test corners first, then the full length of all four borders, using `ResizeCursor` (native `NSCursor.frameResize` on macOS 15+, vector fallback on macOS 14).

4. **Dock & Menu Bar avoidance**
   - Position all floating toolbars, tooltips, recording HUDs, and default camera PiP origins inside `ScreenSafeArea` (`NSScreen.visibleFrame` per display, plus an auto-hide bottom Dock buffer when no permanent side Dock is present).
   - Omit `RecordingBorderWindow` for full-screen recordings.

5. **No duplicate Screen Recording permission alerts**
   - Do not call `CGRequestScreenCaptureAccess()` redundantly after `SCShareableContent` fails.
   - Use `ScreenCaptureEngine.detectSystemPermissionPrompt(callElapsed:)`: if macOS already presented its native consent dialog, stay silent; only show Lanblip's own `NSAlert` when macOS silently rejects.

6. **Synthesized recording audio cues**
   - `RecordingSoundEffects` generates lightweight in-memory PCM/WAV chimes (ascending start, soft descending-tail stop) with no bundled sound files.
   - Keep `SCStreamConfiguration.excludesCurrentProcessAudio = true` so cues are never captured into system audio recordings.

## Git, Versioning & Release Workflow
- **Commits**: Use Conventional Commits (`feat:`, `fix:`, `perf:`, `refactor:`, `docs:`, `chore:`).
- **Versioning (SemVer)**: Never bump versions on routine commits and never reuse/overwrite a version already distributed to users.
- **Changelog**: Record user-facing changes under `## [Unreleased]` in `CHANGELOG.md` (Keep a Changelog format).
- **Cutting a release**:
  1. Bump `CFBundleShortVersionString` and increment `CFBundleVersion` in `Resources/Info.plist`.
  2. Move `## [Unreleased]` items into `## [X.Y.Z] - YYYY-MM-DD` in `CHANGELOG.md`.
  3. Commit `chore(release): vX.Y.Z`, create an annotated tag `git tag -a vX.Y.Z -m "Release vX.Y.Z"`, and push both `main` and the tag.
  4. Build `./build.sh --universal --dmg`, compute `shasum -a 256`, and publish a GitHub Release attaching the universal `.dmg` (include the `xattr -cr /Applications/Lanblip.app` Gatekeeper note while builds are unnotarized).
