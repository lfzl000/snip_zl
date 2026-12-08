import AppKit
import CoreGraphics
import ScreenCaptureKit
import SnipZLCore

/// Frozen Retina snapshot and Z-ordered window list for a single display.
@MainActor
final class DisplayCaptureSnapshot {
    let displayID: CGDirectDisplayID
    let screen: NSScreen
    let displayBoundsCG: CGRect
    let scaleFactor: CGFloat
    var image: CGImage?
    let localWindows: [WindowCandidate]

    init(
        displayID: CGDirectDisplayID,
        screen: NSScreen,
        displayBoundsCG: CGRect,
        scaleFactor: CGFloat,
        image: CGImage,
        localWindows: [WindowCandidate]
    ) {
        self.displayID = displayID
        self.screen = screen
        self.displayBoundsCG = displayBoundsCG
        self.scaleFactor = scaleFactor
        self.image = image
        self.localWindows = localWindows
    }

    /// Explicitly drops the heavy Retina CGImage backing store.
    func releaseImage() {
        image = nil
    }
}

/// Captures all connected displays via macOS 15+ `SCScreenshotManager` and discovers Z-ordered windows.
enum ScreenSnapshotService {
    @MainActor
    static func captureAllDisplays() async throws -> [DisplayCaptureSnapshot] {
        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = shareable.applications.filter { $0.processID == ownPID }

        let allWindowsGlobal = discoverOrderedWindows(excludingPID: ownPID)

        let screenByDisplayID: [CGDirectDisplayID: NSScreen] = Dictionary(
            uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
                guard let id = screen.displayID else { return nil }
                return (id, screen)
            }
        )

        struct CaptureJob: Sendable {
            let displayID: CGDirectDisplayID
            let boundsCG: CGRect
            let scaleFactor: CGFloat
            let pixelWidth: Int
            let pixelHeight: Int
        }

        // Capture each display concurrently for minimal freeze latency across multi-monitor setups.
        var snapshots: [DisplayCaptureSnapshot] = []

        for scDisplay in shareable.displays {
            let displayID = scDisplay.displayID
            guard let screen = screenByDisplayID[displayID] else { continue }

            let boundsCG = CGDisplayBounds(displayID)
            let scale = screen.backingScaleFactor
            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: ownApps,
                exceptingWindows: []
            )

            let config = SCStreamConfiguration()
            config.width = max(1, Int((boundsCG.width * scale).rounded()))
            config.height = max(1, Int((boundsCG.height * scale).rounded()))
            config.showsCursor = false
            config.scalesToFit = false
            config.capturesAudio = false

            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )

            let localBounds = CGRect(origin: .zero, size: boundsCG.size)
            let localWindows: [WindowCandidate] = allWindowsGlobal.compactMap { win in
                let shifted = win.frame.offsetBy(dx: -boundsCG.origin.x, dy: -boundsCG.origin.y)
                let clipped = shifted.intersection(localBounds)
                guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else {
                    return nil
                }
                // Filter out transparent full-screen desktop helper layers (e.g. Finder/Dock full-display backdrops)
                let coversWholeDisplay = abs(clipped.width - localBounds.width) < 2 && abs(clipped.height - localBounds.height) < 2
                if coversWholeDisplay && (win.ownerName == "Dock" || win.ownerName == "Window Server" || win.title.isEmpty && win.layer != 0) {
                    return nil
                }
                return WindowCandidate(
                    id: win.id,
                    ownerName: win.ownerName,
                    title: win.title,
                    frame: clipped,
                    layer: win.layer
                )
            }

            snapshots.append(
                DisplayCaptureSnapshot(
                    displayID: displayID,
                    screen: screen,
                    displayBoundsCG: boundsCG,
                    scaleFactor: scale,
                    image: image,
                    localWindows: localWindows
                )
            )
        }

        return snapshots
    }

    /// Queries WindowServer for strictly front-to-back Z-ordered visible windows in top-left global CG coordinates.
    private static func discoverOrderedWindows(excludingPID ownPID: pid_t) -> [WindowCandidate] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var results: [WindowCandidate] = []
        results.reserveCapacity(list.count)

        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer >= 0 && layer <= 25,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 20, rect.height >= 20 else {
                continue
            }

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 else { continue }

            let ownerName = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String ?? ""

            // Ignore invisible system chrome & cursor windows
            if ownerName == "Window Server" || ownerName == "Spotlight" && rect.width < 40 {
                continue
            }

            results.append(
                WindowCandidate(
                    id: windowID,
                    ownerName: ownerName,
                    title: title,
                    frame: rect,
                    layer: layer
                )
            )
        }

        return results
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}
