# SnipZL

A lightweight, native, minimal-dependency macOS 15+ menu bar screenshot and screen recording utility.

## Core Principles

- **macOS 15.0+ Native**: Built with Swift 6, AppKit/SwiftUI, `ScreenCaptureKit`, `AVFoundation`, `VideoToolbox`, `Accelerate`, and Carbon global hotkeys.
- **Ultra-Lightweight & Low Memory**: Menu-bar resident (`LSUIElement`) with ephemeral session teardown and out-of-process on-demand downloadable extensions (`OCR`, `Translate`).
- **Standalone & Minimal Permissions**: Runs independently as a single `.app` with zero virtual audio drivers and zero Accessibility permission requirements.

## Project Structure

- `Sources/SnipZLCore/`: Pure core models, Ephemeral `SessionManager`, Mach `MemoryFootprintMonitor`, 4-level `HotkeyConflictDetector`, Carbon `GlobalHotkeyManager`, `PermissionManager`, `LaunchAtLoginManager`, and `ExtensionManager`.
- `Sources/SnipZL/`: macOS menu bar app (`NSStatusItem`), ephemeral Settings window with interactive shortcut recorder, capture/recording session coordinators.
- `Tests/SnipZLCoreTests/`: Swift Testing unit test suite.
- `Resources/Info.plist`: App bundle metadata (`LSUIElement = true`, permission usage descriptions).
- `scripts/bundle.sh`: Builds and signs standalone `build/SnipZL.app`.

## Build, Test & Run

```bash
# Run unit tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# Build & sign standalone Release app (build/SnipZL.app)
./scripts/bundle.sh release

# Launch the menu bar app
open build/SnipZL.app
```
