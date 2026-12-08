import Accelerate
import CoreGraphics
import Foundation
import ImageIO

public enum ScrollStitchOutcome: Sendable, Equatable {
    case initialized(heightPixels: Int)
    case unchanged
    case appended(deltaPixels: Int, totalHeightPixels: Int)
    case mismatchOrTooFast
    case reachedMaxHeight(totalHeightPixels: Int)
}

/// Zero-dependency vertical scroll image stitcher using native Accelerate (`vDSP`) and CoreGraphics.
/// Handles scrollbar exclusion, fixed header/footer deduplication, rollback rejection, and disk-backed strip storage.
/// Callers must serialize mutable calls on a single queue.
public final class ScrollStitcher: @unchecked Sendable {
    private struct GraySignature {
        let width: Int
        let height: Int
        let rowStride: Int
        /// Vertical scale from signature row index to original CGImage pixel row.
        let yScale: Int
        /// Normalized luminance [0..255] per row/col.
        let pixels: [Float]
        /// Horizontal/vertical edge energy per row to avoid false matches on blank stripes.
        let rowEnergy: [Float]
    }

    private struct StoredStrip {
        let fileURL: URL
        let heightPixels: Int
    }

    public let maxHeightPixels: Int
    public private(set) var imageWidthPixels: Int = 0
    public private(set) var frameHeightPixels: Int = 0
    public private(set) var totalBodyHeightPixels: Int = 0
    public private(set) var appendedFrameCount: Int = 0

    /// Detected sticky header & footer heights in original pixels.
    public private(set) var fixedHeaderPixels: Int = 0
    public private(set) var fixedFooterPixels: Int = 0

    private let tempDirectory: URL
    private let fileManager = FileManager.default
    private var storedStrips: [StoredStrip] = []
    private var latestFooterImage: CGImage?
    private var previousSignature: GraySignature?
    private var firstSignature: GraySignature?
    private var headerFooterLocked = false

    public var totalEstimatedHeightPixels: Int {
        totalBodyHeightPixels + fixedFooterPixels
    }

    public init(maxHeightPixels: Int = 40_000) {
        self.maxHeightPixels = max(1000, maxHeightPixels)
        self.tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("SnipZLScroll-\(UUID().uuidString)", isDirectory: true)
        try? fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    deinit {
        cleanupTempFiles()
    }

    public func reset() {
        cleanupTempFiles()
        try? fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        storedStrips.removeAll()
        latestFooterImage = nil
        previousSignature = nil
        firstSignature = nil
        headerFooterLocked = false
        imageWidthPixels = 0
        frameHeightPixels = 0
        totalBodyHeightPixels = 0
        fixedHeaderPixels = 0
        fixedFooterPixels = 0
        appendedFrameCount = 0
    }

    public func cleanupTempFiles() {
        try? fileManager.removeItem(at: tempDirectory)
    }

    /// Feeds the next captured frame into the stitcher.
    public func appendFrame(_ frame: CGImage) -> ScrollStitchOutcome {
        guard frame.width >= 32, frame.height >= 32 else {
            return .mismatchOrTooFast
        }

        guard let sig = makeSignature(for: frame) else {
            return .mismatchOrTooFast
        }

        // First frame initializes baseline
        guard let prevSig = previousSignature else {
            imageWidthPixels = frame.width
            frameHeightPixels = frame.height
            previousSignature = sig
            firstSignature = sig
            appendedFrameCount = 1

            if persistStrip(frame) {
                totalBodyHeightPixels = frame.height
                return .initialized(heightPixels: frame.height)
            }
            return .mismatchOrTooFast
        }

        // Dimension mismatch guard
        guard frame.width == imageWidthPixels, frame.height == frameHeightPixels,
              sig.width == prevSig.width, sig.height == prevSig.height else {
            return .mismatchOrTooFast
        }

        // Quick frame-change check: skip identical stationary frames cheaply
        let wholeDiff = meanRowDifference(sigA: prevSig, rowAStart: 0, sigB: sig, rowBStart: 0, rowCount: sig.height)
        if wholeDiff < 1.2 {
            return .unchanged
        }

        // Detect fixed sticky header / footer on first real movement
        if !headerFooterLocked, let firstSig = firstSignature {
            detectStickyRegions(first: firstSig, current: sig)
            if fixedHeaderPixels > 0 || fixedFooterPixels > 0 {
                // Trim sticky footer off the initial stored strip so it isn't duplicated mid-image
                trimFooterFromInitialStripIfNeeded(firstFrameWidth: frame.width)
            }
            headerFooterLocked = true
        }

        let topSig = fixedHeaderPixels / sig.yScale
        let bottomSig = fixedFooterPixels / sig.yScale
        let bodySigHeight = sig.height - topSig - bottomSig
        guard bodySigHeight >= 24 else {
            return .mismatchOrTooFast
        }

        // Find vertical downward scroll offset `deltaSig` in signature rows
        guard let match = findDownwardShift(
            previous: prevSig,
            current: sig,
            topSkip: topSig,
            bottomSkip: bottomSig
        ) else {
            return .mismatchOrTooFast
        }

        let deltaPixels = match.shiftRows * sig.yScale
        guard deltaPixels >= 4 else {
            return .unchanged
        }

        if totalBodyHeightPixels + deltaPixels + fixedFooterPixels > maxHeightPixels {
            return .reachedMaxHeight(totalHeightPixels: totalEstimatedHeightPixels)
        }

        // Extract ONLY the newly revealed bottom band above the sticky footer
        let bodyBottomY = frame.height - fixedFooterPixels
        let cropY = max(fixedHeaderPixels, bodyBottomY - deltaPixels)
        let cropH = bodyBottomY - cropY
        guard cropH > 0,
              let newStrip = frame.cropping(to: CGRect(x: 0, y: cropY, width: frame.width, height: cropH)) else {
            return .mismatchOrTooFast
        }

        guard persistStrip(newStrip) else {
            return .mismatchOrTooFast
        }

        if fixedFooterPixels > 0 {
            latestFooterImage = frame.cropping(
                to: CGRect(x: 0, y: frame.height - fixedFooterPixels, width: frame.width, height: fixedFooterPixels)
            )
        }

        previousSignature = sig
        totalBodyHeightPixels += cropH
        appendedFrameCount += 1

        return .appended(deltaPixels: cropH, totalHeightPixels: totalEstimatedHeightPixels)
    }

    /// Renders a lightweight scaled preview image for the live HUD without decoding full Retina height into RAM.
    public func makePreviewImage(maxWidth: CGFloat = 210) -> CGImage? {
        guard !storedStrips.isEmpty, imageWidthPixels > 0, totalEstimatedHeightPixels > 0 else {
            return nil
        }

        let scale = min(1.0, maxWidth / CGFloat(imageWidthPixels))
        let outW = max(1, Int((CGFloat(imageWidthPixels) * scale).rounded()))
        let outH = max(1, Int((CGFloat(totalEstimatedHeightPixels) * scale).rounded()))
        let clampedOutH = min(outH, 4096)

        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: clampedOutH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        // Draw bottom-aligned window if preview exceeds 4096px tall so user always sees latest stitched tail
        let verticalOffset = max(0, outH - clampedOutH)
        var currentTopPx = 0

        for strip in storedStrips {
            let drawY = CGFloat(currentTopPx) * scale - CGFloat(verticalOffset)
            let drawH = CGFloat(strip.heightPixels) * scale
            currentTopPx += strip.heightPixels

            if drawY + drawH < 0 || drawY > CGFloat(clampedOutH) {
                continue
            }
            if let img = loadStripImage(at: strip.fileURL) {
                // CGContext origin is bottom-left
                let cgY = CGFloat(clampedOutH) - drawY - drawH
                ctx.draw(img, in: CGRect(x: 0, y: cgY, width: CGFloat(outW), height: drawH))
            }
        }

        if let footer = latestFooterImage, fixedFooterPixels > 0 {
            let drawY = CGFloat(currentTopPx) * scale - CGFloat(verticalOffset)
            let drawH = CGFloat(fixedFooterPixels) * scale
            let cgY = CGFloat(clampedOutH) - drawY - drawH
            ctx.draw(footer, in: CGRect(x: 0, y: cgY, width: CGFloat(outW), height: drawH))
        }

        return ctx.makeImage()
    }

    /// Composites all confirmed strips + final sticky footer into a single seamless full-resolution CGImage.
    public func finalizeImage() -> CGImage? {
        guard !storedStrips.isEmpty, imageWidthPixels > 0, totalEstimatedHeightPixels > 0 else {
            return nil
        }

        let totalH = totalEstimatedHeightPixels
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: imageWidthPixels,
            height: totalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        var cursorY = 0 // top-down offset in pixels

        for strip in storedStrips {
            if let img = loadStripImage(at: strip.fileURL) {
                let cgY = totalH - cursorY - strip.heightPixels
                ctx.draw(img, in: CGRect(x: 0, y: cgY, width: imageWidthPixels, height: strip.heightPixels))
            }
            cursorY += strip.heightPixels
        }

        if let footer = latestFooterImage, fixedFooterPixels > 0 {
            let cgY = totalH - cursorY - fixedFooterPixels
            ctx.draw(footer, in: CGRect(x: 0, y: cgY, width: imageWidthPixels, height: fixedFooterPixels))
        }

        return ctx.makeImage()
    }

    // MARK: - Private Matching & Strip Storage

    private func persistStrip(_ image: CGImage) -> Bool {
        guard let pngData = AnnotationRenderer.encode(image: image, format: .png) else {
            return false
        }
        let url = tempDirectory.appendingPathComponent(String(format: "strip_%05d.png", storedStrips.count))
        do {
            try pngData.write(to: url, options: .atomic)
            storedStrips.append(StoredStrip(fileURL: url, heightPixels: image.height))
            return true
        } catch {
            return false
        }
    }

    private func loadStripImage(at url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url) as CFData,
              let src = CGImageSourceCreateWithData(data, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private func trimFooterFromInitialStripIfNeeded(firstFrameWidth: Int) {
        guard fixedFooterPixels > 0,
              storedStrips.count == 1,
              let initial = loadStripImage(at: storedStrips[0].fileURL) else {
            return
        }
        let keepHeight = initial.height - fixedFooterPixels
        guard keepHeight > 0,
              let trimmed = initial.cropping(to: CGRect(x: 0, y: 0, width: firstFrameWidth, height: keepHeight)),
              let footer = initial.cropping(to: CGRect(x: 0, y: keepHeight, width: firstFrameWidth, height: fixedFooterPixels)),
              let pngData = AnnotationRenderer.encode(image: trimmed, format: .png) else {
            return
        }
        try? pngData.write(to: storedStrips[0].fileURL, options: .atomic)
        storedStrips[0] = StoredStrip(fileURL: storedStrips[0].fileURL, heightPixels: keepHeight)
        totalBodyHeightPixels = keepHeight
        latestFooterImage = footer
    }

    /// Downsamples the center content strip (ignoring rightmost scrollbar zone) into a fast Float luminance grid.
    private func makeSignature(for image: CGImage) -> GraySignature? {
        let leftInset = max(4, Int(Double(image.width) * 0.05))
        let rightInset = max(28, Int(Double(image.width) * 0.10))
        let usableW = max(16, image.width - leftInset - rightInset)
        let cropRect = CGRect(x: leftInset, y: 0, width: min(usableW, image.width - leftInset), height: image.height)

        guard let centerCrop = image.cropping(to: cropRect) else { return nil }

        let yScale = image.height > 1200 ? 2 : 1
        let sigW = min(140, max(24, centerCrop.width / 2))
        let sigH = max(16, image.height / yScale)

        var bytes = [UInt8](repeating: 0, count: sigW * sigH)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: sigW,
            height: sigH,
            bitsPerComponent: 8,
            bytesPerRow: sigW,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        // Draw into CGContext (row 0 in `bytes` corresponds to TOP of image in CG bitmap memory!)
        ctx.draw(centerCrop, in: CGRect(x: 0, y: 0, width: sigW, height: sigH))

        var floats = [Float](repeating: 0, count: sigW * sigH)
        vDSP_vfltu8(bytes, 1, &floats, 1, vDSP_Length(bytes.count))

        var rowEnergy = [Float](repeating: 0, count: sigH)
        for y in 0..<sigH {
            let base = y * sigW
            var mean: Float = 0
            floats.withUnsafeBufferPointer { buf in
                vDSP_meanv(buf.baseAddress! + base, 1, &mean, vDSP_Length(sigW))
            }
            var variance: Float = 0
            for x in 0..<sigW {
                let d = floats[base + x] - mean
                variance += d * d
            }
            rowEnergy[y] = variance / Float(sigW)
        }

        return GraySignature(
            width: sigW,
            height: sigH,
            rowStride: sigW,
            yScale: yScale,
            pixels: floats,
            rowEnergy: rowEnergy
        )
    }

    private func detectStickyRegions(first: GraySignature, current: GraySignature) {
        let maxTop = Int(Double(first.height) * 0.30)
        let maxBottom = Int(Double(first.height) * 0.22)

        var staticTop = 0
        for y in 0..<maxTop {
            let diff = singleRowMAD(sigA: first, rowA: y, sigB: current, rowB: y)
            if diff < 2.2 {
                staticTop += 1
            } else {
                break
            }
        }
        // Only treat as a real sticky header if >= 14px tall and not purely uniform blank margin
        let topHasTexture = (0..<staticTop).contains { first.rowEnergy[$0] > 8.0 }
        fixedHeaderPixels = (staticTop * first.yScale >= 14 && topHasTexture) ? (staticTop * first.yScale) : 0

        var staticBottom = 0
        for offset in 0..<maxBottom {
            let y = first.height - 1 - offset
            let diff = singleRowMAD(sigA: first, rowA: y, sigB: current, rowB: y)
            if diff < 2.2 {
                staticBottom += 1
            } else {
                break
            }
        }
        let bottomHasTexture = (0..<staticBottom).contains { first.rowEnergy[first.height - 1 - $0] > 8.0 }
        fixedFooterPixels = (staticBottom * first.yScale >= 14 && bottomHasTexture) ? (staticBottom * first.yScale) : 0
    }

    private struct ShiftMatch {
        let shiftRows: Int
        let score: Float
    }

    /// Coarse-to-fine downward shift estimation using vDSP normalized cross-correlation + MAD verification.
    private func findDownwardShift(
        previous: GraySignature,
        current: GraySignature,
        topSkip: Int,
        bottomSkip: Int
    ) -> ShiftMatch? {
        let bodyStart = topSkip
        let bodyEnd = previous.height - bottomSkip
        let bodyH = bodyEnd - bodyStart

        let minShift = max(2, bodyH / 100)
        let maxShift = Int(Double(bodyH) * 0.78) // Require at least 22% overlap for reliability
        guard maxShift > minShift else { return nil }

        // Coarse pass (step 4 rows)
        var bestCoarseShift = -1
        var bestCoarseMAD: Float = .greatestFiniteMagnitude

        var shift = minShift
        while shift <= maxShift {
            let overlap = bodyH - shift
            let mad = meanRowDifference(
                sigA: previous,
                rowAStart: bodyStart + shift,
                sigB: current,
                rowBStart: bodyStart,
                rowCount: overlap,
                rowStep: 2
            )
            if mad < bestCoarseMAD {
                bestCoarseMAD = mad
                bestCoarseShift = shift
            }
            shift += 4
        }

        guard bestCoarseShift > 0 else { return nil }

        // Fine 1-row refinement pass around best coarse shift
        let fineMin = max(minShift, bestCoarseShift - 5)
        let fineMax = min(maxShift, bestCoarseShift + 5)

        var bestShift = bestCoarseShift
        var bestMAD: Float = .greatestFiniteMagnitude
        var bestNCC: Float = -1

        for s in fineMin...fineMax {
            let overlap = bodyH - s
            let mad = meanRowDifference(
                sigA: previous,
                rowAStart: bodyStart + s,
                sigB: current,
                rowBStart: bodyStart,
                rowCount: overlap,
                rowStep: 1
            )
            if mad < bestMAD {
                bestMAD = mad
                bestShift = s
            }
        }

        let finalOverlap = bodyH - bestShift
        bestNCC = normalizedCorrelation(
            sigA: previous,
            rowAStart: bodyStart + bestShift,
            sigB: current,
            rowBStart: bodyStart,
            rowCount: finalOverlap
        )

        // Strict acceptance gate: high correlation and low pixel error
        guard bestMAD <= 14.0 && (bestNCC >= 0.84 || bestMAD <= 3.5) else {
            return nil
        }

        return ShiftMatch(shiftRows: bestShift, score: bestNCC)
    }

    private func singleRowMAD(sigA: GraySignature, rowA: Int, sigB: GraySignature, rowB: Int) -> Float {
        let count = sigA.width
        let offsetA = rowA * sigA.rowStride
        let offsetB = rowB * sigB.rowStride
        var diff = [Float](repeating: 0, count: count)
        sigA.pixels.withUnsafeBufferPointer { bufA in
            sigB.pixels.withUnsafeBufferPointer { bufB in
                vDSP_vsub(bufB.baseAddress! + offsetB, 1, bufA.baseAddress! + offsetA, 1, &diff, 1, vDSP_Length(count))
            }
        }
        vDSP_vabs(diff, 1, &diff, 1, vDSP_Length(count))
        var mean: Float = 0
        vDSP_meanv(diff, 1, &mean, vDSP_Length(count))
        return mean
    }

    private func meanRowDifference(
        sigA: GraySignature,
        rowAStart: Int,
        sigB: GraySignature,
        rowBStart: Int,
        rowCount: Int,
        rowStep: Int = 1
    ) -> Float {
        guard rowCount > 0 else { return .greatestFiniteMagnitude }
        var accum: Float = 0
        var sampled = 0
        var r = 0
        while r < rowCount {
            accum += singleRowMAD(sigA: sigA, rowA: rowAStart + r, sigB: sigB, rowB: rowBStart + r)
            sampled += 1
            r += rowStep
        }
        return sampled > 0 ? (accum / Float(sampled)) : .greatestFiniteMagnitude
    }

    private func normalizedCorrelation(
        sigA: GraySignature,
        rowAStart: Int,
        sigB: GraySignature,
        rowBStart: Int,
        rowCount: Int
    ) -> Float {
        let len = rowCount * sigA.width
        guard len > 0 else { return 0 }
        let startA = rowAStart * sigA.rowStride
        let startB = rowBStart * sigB.rowStride

        var meanA: Float = 0
        var meanB: Float = 0
        sigA.pixels.withUnsafeBufferPointer { bufA in
            vDSP_meanv(bufA.baseAddress! + startA, 1, &meanA, vDSP_Length(len))
        }
        sigB.pixels.withUnsafeBufferPointer { bufB in
            vDSP_meanv(bufB.baseAddress! + startB, 1, &meanB, vDSP_Length(len))
        }

        var num: Float = 0
        var denA: Float = 0
        var denB: Float = 0
        for i in 0..<len {
            let da = sigA.pixels[startA + i] - meanA
            let db = sigB.pixels[startB + i] - meanB
            num += da * db
            denA += da * da
            denB += db * db
        }

        let denom = sqrt(denA * denB)
        guard denom > 1e-3 else { return 0 }
        return num / denom
    }
}
