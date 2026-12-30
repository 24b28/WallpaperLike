# WallpaperLike

A native, ultra-low-overhead live wallpaper engine for macOS (Sonoma 14.0+), built in Swift for Apple Silicon with minimal `WindowServer` compositing overhead and long uptime.

## Features

### Phase 1 — Core App & Hardware Video Engine
- **Menu-Bar-Only Agent (`LSUIElement = YES`)** — Runs quietly in the menu bar with no Dock icon and optional Launch at Login (`SMAppService.mainApp`).
- **Multi-Monitor Desktop Window Layer** — One borderless, strictly opaque `NSWindow` per connected `NSScreen` keyed by `CGDirectDisplayID`, pinned at `CGWindowLevelForKey(.desktopWindow)` (with a live `+ 1` stacking toggle) and resilient to display hot-plug, disconnect, and resolution changes.
- **Hardware-Decoded Gapless Video Loop** — `AVQueuePlayer` + `AVPlayerLooper` + `AVPlayerLayer` using modern async `AVAsset` loading APIs, `contentsScale = 1.0` default (optional Retina scale), and disabled audio `AVPlayerItemTrack`s when muted so the audio decoder stays idle.
- **Extended-Pause Snapshot & Teardown** — Explicit per-display lifecycle state machine (`playing` → `paused` → `snapshotted` → `playing`). After 45 seconds of continuous pause, captures the current frame to a static `CGImage` layer and releases decode/GPU/WebKit resources until the desktop becomes visible again.
- **Smart Pause Policies**
  - **Coverage-based occlusion (`>= 95%`)** — Uses `CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)` (no Screen Recording permission required) with exact 2D sweep-line union coverage for overlapping/tiled opaque normal-layer windows, plus fullscreen Space detection.
  - **Event-driven + coalesced checks** — Triggered on Space/app switches with a low-frequency `.utility` QoS fallback timer (`1.5s` leeway).
  - **Power & thermal awareness** — Pauses on display sleep and battery (configurable), immediately freezes to a static snapshot on Low Power Mode or `.serious`/`.critical` thermal states, and scales playback rate on `.fair` thermal state or secondary displays.
- **Per-Display Controls & JSON Persistence** — Per-display engine picker (`Video` / `Metal` / `Web`), fill mode (`Fill` / `Fit` / `Stretch`), playback rate, mute/volume, optional dimming overlay (removed from the layer tree at 0% to keep compositing opaque), background-QoS thumbnails (`ImageIO` / `AVAssetImageGenerator`), persisted to `~/Library/Application Support/WallpaperLike/config.json`.

### Phase 2 — Metal Shaders, HEVC Ingest & Web Wallpapers
- **Metal Shader Engine (`CAMetalLayer`)** — `.bgra8Unorm`, `maximumDrawableCount = 2`, configurable `0.5x–1.0x` render scale, macOS 14 `CADisplayLink` with `preferredFrameRateRange` (24/30/60 fps) that truly pauses (`isPaused = true`), `autoreleasepool`-wrapped full-screen draws with `.dontCare` load actions, built-in `half`-precision Aurora MSL template + custom `.metal` loader, optional passive global cursor tracking, and optional zero-copy video post-processing (`AVPlayerItemVideoOutput` + `CVMetalTextureCache` with periodic flushes).
- **HEVC Ingest Transcoder** — One-click hardware VideoToolbox `AVAssetReader` / `AVAssetWriter` transcoder converting heavy 4K60 sources to display-matched HEVC at 30 fps (optionally stripping audio).
- **`WKWebView` Engine** — Injects `requestAnimationFrame` FPS throttling (default 30 fps) and `document.hidden` / `visibilitychange` mirroring, shares a single `WKWebView` when multiple displays load the same URL, and snapshots + tears down WebKit on extended pause to reclaim helper-process memory.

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
│   ├── WallpaperEngine.swift        # Common engine protocol (Video, Metal, WebKit)
│   ├── Video/
│   │   ├── VideoWallpaperEngine.swift
│   │   └── ThumbnailGenerator.swift
│   ├── Metal/
│   │   ├── ShaderTemplates.swift    # Built-in half-precision Aurora MSL template
│   │   ├── MetalVideoTextureBridge.swift
│   │   ├── MetalShaderEngine.swift
│   │   └── HEVCIngestTranscoder.swift
│   └── Web/
│       ├── WebWallpaperScripts.swift
│       └── WebWallpaperEngine.swift
└── Tests/
    ├── AppConfigTests.swift
    ├── OcclusionGeometryTests.swift
    ├── PlaybackStateMachineTests.swift
    └── Phase2EnginesTests.swift
```
