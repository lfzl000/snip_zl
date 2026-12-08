# SnipZL

A lightweight, native, minimal-dependency macOS 15+ menu bar screenshot and screen recording utility.

## Core Principles

- **macOS 15.0+ Native**: Built with Swift 6, AppKit/SwiftUI, `ScreenCaptureKit`, `AVFoundation`, `VideoToolbox`, `Accelerate`, and Carbon global hotkeys.
- **Ultra-Lightweight & Low Memory**: Menu-bar resident (`LSUIElement`) with ephemeral session teardown and out-of-process on-demand downloadable extensions (`OCR`, `Translate`).
- **Standalone & Minimal Permissions**: Runs independently as a single `.app` with zero virtual audio drivers and zero Accessibility permission requirements.

## Implemented Capabilities

- **Screenshots & Vector Annotations**: Multi-display instant freeze, smart Z-ordered window detection, freehand box selection, 4× pixel magnifier loupe (with `C` hex color copy), 8-handle resize & arrow-key nudge, editable vector Rectangle / Ellipse / Line / Arrow / IME-safe Text annotations with undo/redo and Retina export.
- **Manual Scrolling Capture**: Click-through region streaming via `ScreenCaptureKit` and native `Accelerate` (`vDSP`) stitching with scrollbar exclusion, sticky header/footer deduplication, and disk-backed strips (zero Accessibility permission).
- **Screen Recording**: Live translucent multi-display region/window/full-screen selection, countdown, click-through recording outline excluded from video, 4-state driverless audio capture (silent / mic / system media audio / soft-clipped mixed mic + system audio), pause/resume PTS correction, and crash-safe fragmented MP4 hardware encoding.
- **Native Video Trimmer**: Ephemeral `AVFoundation` timeline trimmer with filmstrip thumbnails, draggable start/end brackets, loop preview, passthrough lossless MP4 export, and copy-video-file support.
- **On-Demand Downloadable Extensions**: Isolated out-of-process `snipzl-ocr-helper` (Apple Vision) and `snipzl-translate-helper` (macOS native offline `Translation`), SHA-256 verified outside the `.app` bundle and auto-exiting on idle so macOS reclaims 100% of ML RAM.
- **Global Hotkeys & 4-Level Conflict Detection**: Carbon `RegisterEventHotKey` + dynamic `CopySymbolicHotKeys` inspection + in-app duplicate replacement + live status badges.

## Project Structure

- `Sources/SnipZLCore/`: Pure core models, Ephemeral `SessionManager`, Mach `MemoryFootprintMonitor`, 4-level `HotkeyConflictDetector`, Carbon `GlobalHotkeyManager`, `AnnotationStore`/`AnnotationRenderer`, `ScrollStitcher`, `AudioSampleMixer`, `VideoTrimExporter`, `ExtensionManager`/`ExtensionIPCClient`.
- `Sources/SnipZL/`: macOS menu bar app, Settings UI, capture/scroll/recording/trimmer/OCR-translate UI coordinators.
- `Sources/SnipZLOCRHelper/`: Out-of-process downloadable Vision OCR executable.
- `Sources/SnipZLTranslateHelper/`: Out-of-process downloadable Offline Translation executable.
- `Tests/SnipZLCoreTests/`: Swift Testing unit test suite.
- `scripts/bundle.sh`: Builds and signs standalone `build/SnipZL.app`.
- `scripts/package-extensions.sh`: Builds downloadable extension helpers and generates SHA-256 manifest in `build/extensions/`.

## Build, Test & Run

```bash
# Run all unit tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# Build & sign standalone Release app (build/SnipZL.app)
./scripts/bundle.sh release

# Build on-demand downloadable extension packages + manifest (build/extensions/)
./scripts/package-extensions.sh release

# Launch the menu bar app
open build/SnipZL.app
```
