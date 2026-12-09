# SnipZL

English | [简体中文](README_zh.md)

A lightweight, native, zero-dependency macOS 15+ menu bar screenshot and screen recording utility.

## Core Principles

- **macOS 15.0+ Native**: Built with Swift 6, AppKit/SwiftUI, `ScreenCaptureKit`, `AVFoundation`, `VideoToolbox`, `Accelerate`, `ImageIO`, `CoreImage`, `Vision`, `Translation`, and Carbon global hotkeys — with zero third-party dependencies.
- **Ultra-Lightweight & Low Memory**: Menu-bar resident (`LSUIElement`) with ephemeral session teardown and out-of-process extensions installed on demand (`OCR`, `Translate`).
- **Standalone & Minimal Permissions**: Runs independently as a single `.app` with zero virtual audio drivers and zero Accessibility permission requirements.

## Implemented Capabilities

- **Screenshots, Vector Annotations & Pinning**: Multi-display instant freeze, seamless switching between standard and scrolling capture, smart Z-ordered window detection, freehand box selection, 4× pixel magnifier loupe (HEX/RGB readout with `C` color copy), 8-handle resize & arrow-key nudge, editable vector annotations (Rectangle, Ellipse, Line, Arrow, IME-safe Text, Mosaic, Gaussian Blur, Freehand Pen, Highlighter, Step Numbers) with undo/redo, Retina PNG/JPEG export, and floating always-on-top pinned screenshot windows.
- **Manual Scrolling Capture**: Click-through region streaming via `ScreenCaptureKit` and native `Accelerate` (`vDSP`) stitching with scrollbar exclusion, sticky header/footer deduplication, disk-backed strips (zero Accessibility permission), and a post-capture scrolling editor sharing the full annotation toolbar.
- **Screen Recording**: Live translucent multi-display region/window/full-screen selection with aspect-ratio presets (Free / 16:9 / 4:3 / 1:1) and last-region reuse, countdown, click-through recording outline excluded from video, 4-state driverless audio capture (silent / mic / system media audio / soft-clipped mixed or separate dual-track mic + system audio, plus optional per-window app-only audio), pause/resume PTS correction, configurable 30/60 fps, H.264/HEVC, and crash-safe fragmented MP4/MOV hardware encoding.
- **Native Video Trimmer & GIF Export**: Ephemeral `AVFoundation` timeline trimmer with filmstrip thumbnails, draggable start/end brackets, loop preview, spatial video cropping, passthrough lossless MP4/MOV export (with hardware re-encode when cropped), native `ImageIO` GIF export (configurable scale and frame rate, zero FFmpeg), and copy-video-file support.
- **On-Demand Extensions (OCR & Translation)**: Isolated out-of-process `snipzl-ocr-helper` (Apple Vision OCR) and `snipzl-translate-helper` (macOS native offline `Translation`), SHA-256 verified outside the `.app` bundle and auto-exiting on idle so macOS reclaims 100% of ML RAM. Supports in-place translated image rendering as well as optional online translation providers (OpenAI-compatible APIs and DeepL API) with API keys stored securely in macOS Keychain.
- **Global Hotkeys & 4-Level Conflict Detection**: Carbon `RegisterEventHotKey` + dynamic `CopySymbolicHotKeys` inspection + in-app duplicate replacement + live status badges.

## Project Structure

- `Sources/SnipZLCore/`: Pure core models, ephemeral `SessionManager`, Mach `MemoryFootprintMonitor`, 4-level `HotkeyConflictDetector`, Carbon `GlobalHotkeyManager`, `AnnotationStore`/`AnnotationRenderer`, `ScrollStitcher`, `AudioSampleMixer`, `VideoTrimExporter`, `ExtensionManager`/`ExtensionIPCClient`, `OnlineTranslation`, `TranslatedImageRenderer`.
- `Sources/SnipZL/`: macOS menu bar app, Settings UI, and capture/scroll/pin/recording/trimmer/OCR-translate UI coordinators.
- `Sources/SnipZLOCRHelper/`: Out-of-process Vision OCR helper executable.
- `Sources/SnipZLTranslateHelper/`: Out-of-process Offline Translation helper executable.
- `Tests/SnipZLCoreTests/`: Swift Testing unit test suite.
- `scripts/bundle.sh`: Builds and signs standalone `build/SnipZL.app`.
- `scripts/package-extensions.sh`: Builds signed extension helpers and their SHA-256 manifest in `build/extensions/`.
- `scripts/package-release.sh`: Packages the app and its companion extensions into `build/SnipZL.zip`.

## Build, Test & Run

```bash
# Run all unit tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# Build the signed app, companion extensions, and release ZIP
./scripts/package-release.sh

# Launch the menu bar app
open build/SnipZL.app
```

Keep the extracted `extensions/` folder beside `SnipZL.app` so the app can find the helpers on first use. The app verifies each helper before installing it in Application Support. If the files are moved separately, choose the manifest in **Settings → Extensions & Resources**.

For remote distribution, host `extensions-manifest.json` and both helper files in the same directory and set the manifest URL in Settings. Sign the app and helpers with the same identity. An HTTP server that supports byte ranges lets interrupted extension downloads resume from the last saved byte.
