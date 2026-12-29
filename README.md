# Reel

A lightweight macOS screen recording app built with Blood 0.0.26 and ScreenCaptureKit.

## Features

**Capture**

- Record a full display, an individual window, or a selected area
- Area selection is adjustable before recording, with a live size readout and
  an optional 16:9 lock
- Pause and resume mid-take; the pause is removed from the finished file
- Discard a ruined take without saving it
- The recording target is remembered across launches, and the menu says what
  the shortcut will capture

**Output**

- H.264 or HEVC, at native resolution or capped to 1440p, 1080p, or 720p
- Configurable frame rate and video quality
- Window recordings can be framed on a background with rounded corners and a
  shadow, in solid or gradient presets
- Click highlighting, so viewers can see clicks and drags
- Optional camera overlay (circle or rounded square, positioned and sized
  during the countdown, before the take starts)
- Optional text overlay for watermark-style labels

**Audio**

- Microphone, system audio, or both, mixed into one track that every player
  plays
- Live input meter, so a muted microphone is obvious before recording

**After the take**

- Preview with trim handles, split-and-delete editing, zoom scenes, undo,
  and video-editor keys (J, K, L, I, O, and the arrows)
- Edits are saved with the recording and come back from Recent Recordings
- Export an edited video, a smaller 720p copy, or a looping GIF, with
  progress and Cancel
- Copy, share, or drag the edited video straight out of the preview
- Record Again to go straight into the next take

**Elsewhere**

- Global shortcuts for start/stop, pause, and discard
- Refuses to start, and stops cleanly, rather than losing a take to a full disk
- Menu bar app with minimal UI; it joins the Dock and Command-Tab only while
  one of its windows is open
- Recordings land in Movies/Reel, named in local time like macOS screen
  recordings
- Automatic updates via Sparkle

## Architecture

Reel separates the shared Blood app from its desktop backend. The shared packages can be tested together with `blood test reel_core reel_platform reel_ui reel_app`.

- `pkg/reel_core` owns recording state, sample timing, overlay geometry, encoding settings, file and timeline rules, and export plans. Preview and export use the same zoom calculations.
- `pkg/reel_ui` draws the picker, settings, overlays, and editor.
- `pkg/reel_platform` defines the services the app needs and provides a fake backend for headless tests.
- `app` contains the shared `reel_app` runner, projections, and effects.
- `pkg/reel_mac` implements those services in Blood. Its Objective-C bridge handles Apple framework objects, asynchronous media pipelines, and native events.
- `app/macos` supplies the macOS services and calls `reel_app.run_cli`. The executable entry point is still `reel.main`.

For a Linux port, implement `reel_platform.Platform` and supply a launcher with the appropriate window and desktop hosts. The shared packages have no dependency on `reel_mac`. Linux capture, audio, encoding, and desktop integration still need a backend. Some UI labels and saved shortcut codes still follow macOS conventions.

`just ratio` measures handwritten production source under `pkg` and `app`. It counts macOS-specific Blood as Blood.

## Requirements

- macOS 26.0 or later
- Blood 0.0.26 (`blood`)
- `just` (optional, for bundle/signing/validation recipes)

## Building and Testing

```bash
just build-app   # Build release binary and assemble .build/Reel.app
just test        # Run Blood workspace tests (blood test)
just check       # Type-check Blood workspace (blood check)
just lint        # Lint Blood workspace (blood lint)
just ratio       # Verify >90% handwritten production Blood source ratio
just validate    # Run check, ratio, docs validation, and script/plist lint
```

Or invoke Blood directly:

```bash
blood build reel.main --release -o .build/release/Reel
blood test
```

## Auto-Updates Setup (for maintainers)

Releases are signed with Sparkle for automatic updates. To set up:

1. Point `SPARKLE_FRAMEWORK_PATH` at `Sparkle.framework` when building release bundles (`just build-app` / `just sign`), and generate an EdDSA keypair with Sparkle's `generate_keys` tool.

2. Add the private key to GitHub Secrets as `SPARKLE_PRIVATE_KEY`

3. Replace `SPARKLE_PUBLIC_KEY_PLACEHOLDER` in `Sources/Info.plist` with the public key

The CI workflow will sign each release and update `appcast.xml` automatically.

## Disclaimer

This is a personal project made for my own use. It is **not supported** in any way — no issues, no PRs, no guarantees it works, no promises it won't set your Mac on fire. Use at your own risk. If it breaks, you get to keep both pieces.

## License

Public Domain (Unlicense) — do whatever you want with it. See [LICENSE](LICENSE).
