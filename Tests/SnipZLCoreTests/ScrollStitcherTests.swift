import CoreGraphics
import Foundation
import SnipZLCore
import Testing

@Suite("ScrollStitcher Tests")
struct ScrollStitcherTests {
    /// Generates a textured tall document image with distinct color/pattern stripes per row band.
    private func makeTallDocumentImage(width: Int, height: Int) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw unique non-repeating visual bars at every 18px vertical step
        for band in 0..<(height / 18) {
            let y = band * 18
            let r = CGFloat((band * 53) % 200) / 255.0
            let g = CGFloat((band * 97) % 200) / 255.0
            let b = CGFloat((band * 151) % 200) / 255.0
            let barW = CGFloat(40 + ((band * 37) % (width - 60)))
            let barX = CGFloat(10 + ((band * 29) % max(10, width - Int(barW) - 20)))
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
            ctx.fill(CGRect(x: barX, y: CGFloat(y + 3), width: barW, height: 10))
        }

        return ctx.makeImage()!
    }

    /// Composes a simulated viewport frame with optional sticky header (top) and sticky footer (bottom).
    private func makeViewportFrame(
        document: CGImage,
        scrollY: Int,
        viewportHeight: Int,
        stickyHeaderHeight: Int = 0
    ) -> CGImage {
        let w = document.width
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: w,
            height: viewportHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        let bodyH = viewportHeight - stickyHeaderHeight
        if let bodySlice = document.cropping(to: CGRect(x: 0, y: scrollY, width: w, height: bodyH)) {
            // CGContext origin is bottom-left; body occupies [0 ..< bodyH] in CG coords when header is at top
            ctx.draw(bodySlice, in: CGRect(x: 0, y: 0, width: w, height: bodyH))
        }

        if stickyHeaderHeight > 0 {
            let topY = viewportHeight - stickyHeaderHeight
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.16, blue: 0.24, alpha: 1))
            ctx.fill(CGRect(x: 0, y: topY, width: w, height: stickyHeaderHeight))
            ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: 16, y: topY + 10, width: 70, height: 12))
            ctx.fill(CGRect(x: w - 64, y: topY + 10, width: 40, height: 12))
        }

        return ctx.makeImage()!
    }

    @Test("Stitches sequential downward scroll frames accurately and skips unchanged frames")
    func stitchesDownwardFrames() {
        let doc = makeTallDocumentImage(width: 240, height: 600)
        let stitcher = ScrollStitcher(maxHeightPixels: 5000)
        defer { stitcher.cleanupTempFiles() }

        let f0 = makeViewportFrame(document: doc, scrollY: 0, viewportHeight: 220)
        let f1 = makeViewportFrame(document: doc, scrollY: 80, viewportHeight: 220)
        let f2 = makeViewportFrame(document: doc, scrollY: 160, viewportHeight: 220)

        let r0 = stitcher.appendFrame(f0)
        #expect(r0 == .initialized(heightPixels: 220))

        // Identical frame should be reported unchanged
        let rDup = stitcher.appendFrame(f0)
        #expect(rDup == .unchanged)

        let r1 = stitcher.appendFrame(f1)
        if case .appended(let delta, let total) = r1 {
            #expect(abs(delta - 80) <= 3)
            #expect(abs(total - 300) <= 3)
        } else {
            Issue.record("Expected .appended for f1, got \(r1)")
        }

        let r2 = stitcher.appendFrame(f2)
        if case .appended(let delta, let total) = r2 {
            #expect(abs(delta - 80) <= 3)
            #expect(abs(total - 380) <= 5)
        } else {
            Issue.record("Expected .appended for f2, got \(r2)")
        }

        let finalImage = stitcher.finalizeImage()
        #expect(finalImage != nil)
        #expect(finalImage?.width == 240)
        #expect(abs((finalImage?.height ?? 0) - 380) <= 5)
    }

    @Test("Detects sticky fixed header and deduplicates it across stitched frames")
    func deduplicatesStickyHeader() {
        let doc = makeTallDocumentImage(width: 240, height: 600)
        let stitcher = ScrollStitcher(maxHeightPixels: 5000)
        defer { stitcher.cleanupTempFiles() }

        let f0 = makeViewportFrame(document: doc, scrollY: 0, viewportHeight: 220, stickyHeaderHeight: 34)
        let f1 = makeViewportFrame(document: doc, scrollY: 70, viewportHeight: 220, stickyHeaderHeight: 34)

        _ = stitcher.appendFrame(f0)
        let r1 = stitcher.appendFrame(f1)

        #expect(stitcher.fixedHeaderPixels >= 28 && stitcher.fixedHeaderPixels <= 38)
        if case .appended(let delta, _) = r1 {
            #expect(abs(delta - 70) <= 4)
        } else {
            Issue.record("Expected .appended with sticky header deduplication, got \(r1)")
        }
    }
}
