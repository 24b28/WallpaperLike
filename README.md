# WallpaperLike

A native, ultra-low-overhead live wallpaper engine for macOS (Sonoma 14.0+), built in Swift for Apple Silicon with minimal `WindowServer` compositing overhead and long uptime.

## Features (Phase 1)

- **Menu-Bar-Only Agent (`LSUIElement = YES`)** — Runs quietly in the menu bar with no Dock icon and optional Launch at Login (`SMAppService.mainApp`).
- **Multi-Monitor Desktop Window Layer** — One borderless, strictly opaque `NSWindow` per connected `NSScreen` keyed by `CGDirectDisplayID`, pinned at `CGWindowLevelForKey(.desktopWindow)` (with a live `+ 1` debug stacking toggle) and resilient to display hot-plug, disconnect, and resolution changes.
- **Hardware-Decoded Gapless Video Loop** — `AVQueuePlayer` + `AVPlayerLooper` + `AVPlayerLayer` using modern async `AVAsset` loading APIs, `contentsScale = 1.0` default (optional Retina scale), and disabled audio `AVPlayerItemTrack`s when muted so the audio decoder stays idle.
- **Extended-Pause Snapshot & Teardown** — Explicit per-display lifecycle state machine (`playing` → `paused` → `snapshotted` → `playing`). After 45 seconds of continuous pause, captures the current frame to a static `CGImage` layer and releases `AVQueuePlayer`/`AVPlayerLooper` decode buffers until the desktop becomes visible again.
- **Smart Pause Policies**
  - **Coverage-based occlusion (`>= 95%`)** — Uses `CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)` (no Screen Recording permission required) with exact 2D sweep-line union coverage for overlapping/tiled opaque normal-layer windows, plus fullscreen Space detection.
  - **Event-driven + coalesced checks** — Triggered on Space/app switches with a low-frequency `.utility` QoS fallback timer (`1.5s` leeway).
  - **Power & thermal awareness** — Pauses on display sleep and battery (configurable), immediately freezes to a static snapshot on Low Power Mode or `.serious`/`.critical` thermal states, and scales playback rate on `.fair` thermal state or secondary displays.
- **Per-Display Controls & JSON Persistence** — Per-display video picker (`.mp4`/`.mov`), fill mode (`Fill` / `Fit` / `Stretch`), playback rate, mute/volume, optional dimming overlay (removed from the layer tree at 0% to keep compositing opaque), background-QoS thumbnails (`ImageIO` / `AVAssetImageGenerator`), persisted to `~/Library/Application Support/WallpaperLike/config.json`.

## Requirements

- macOS 14.0 (Sonoma) or newer (Apple Silicon recommended)
- Swift 6.0+ / Xcode 16+

## Build, Run & Test

```bash
# Run unit tests
swift test

# Quick dev launch (menu-bar only, no Dock icon)
swift run WallpaperLike

# Build and launch an unsandboxed .app bundle (required for Launch at Login)
./Scripts/bundle_app.sh release
open build/WallpaperLike.app
```

> **Tip:** If the macOS system wallpaper renders above the video on your macOS build, enable **Desktop Level +1 (Debug Stacking)** in the menu-bar popover.

## Project Structure

```text
├── Package.swift
├── Scripts/
│   └── bundle_app.sh                # Packages release/debug binary into build/WallpaperLike.app
├── App/
│   ├── Resources/Info.plist         # LSUIElement = YES, unsandboxed dev metadata
│   ├── WallpaperLikeApp.swift       # AppKit entry point (.accessory activation policy)
│   ├── AppDelegate.swift            # NSStatusItem, NSPopover, SMAppService Launch at Login
│   └── MenuBarPopoverView.swift     # Lightweight SwiftUI controls
├── Core/
│   ├── WallpaperCoordinator.swift   # MainActor orchestrator for displays, engines, and monitors
│   ├── State/
│   │   ├── AppConfig.swift          # Codable config + background JSON ConfigStore
│   │   └── PlaybackStateMachine.swift
│   ├── Windows/
│   │   ├── DesktopWallpaperWindow.swift
│   │   └── DisplayWindowManager.swift
│   └── Monitors/
│       ├── OcclusionGeometry.swift  # Pure 2D sweep-line union coverage evaluator
│       ├── OcclusionMonitor.swift
│       ├── PowerMonitor.swift       # Display sleep, IOKit AC/battery, Low Power Mode
│       └── ThermalMonitor.swift
├── Engines/
│   ├── WallpaperEngine.swift        # Engine protocol (Phase 1 Video; Phase 2 Metal & WebKit)
│   └── Video/
│       ├── VideoWallpaperEngine.swift
│       └── ThumbnailGenerator.swift
└── Tests/
    ├── AppConfigTests.swift
    ├── OcclusionGeometryTests.swift
    └── PlaybackStateMachineTests.swift
```

## Roadmap (Phase 2)

- **Metal Shader Engine (`CAMetalLayer`)** — `CADisplayLink` frame pacing (24–30 fps default), `half`-precision MSL templates, passive global cursor tracking, and zero-copy `CVMetalTextureCache` video post-processing.
- **HEVC Ingest Transcoder** — One-time `VideoToolbox` / `AVAssetExportSession` helper for converting heavy AV1/VP9/4K60 sources to display-matched HEVC.
- **`WKWebView` Engine** — `requestAnimationFrame` fps throttling shim, `document.hidden` mirroring, and snapshot teardown on extended pause.
