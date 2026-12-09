import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure CoreGraphics vector annotation renderer and Retina-sharp image exporter.
/// Shared between live flipped-view preview and offscreen Retina export for exact 1:1 WYSIWYG output.
public enum AnnotationRenderer {
    private static let imageContext = CIContext()
    /// Renders a list of annotations into a top-left-origin (flipped) CGContext in point coordinates.
    public static func draw(
        annotations: [AnnotationItem],
        in context: CGContext,
        selectedID: UUID? = nil,
        drawSelectionHandles: Bool = false,
        sourceImage: CGImage? = nil,
        sourceSize: CGSize = .zero
    ) {
        for item in annotations {
            draw(item: item, in: context, sourceImage: sourceImage, sourceSize: sourceSize)
            if drawSelectionHandles, item.id == selectedID {
                drawSelectionOverlay(for: item, in: context)
            }
        }
    }

    /// Renders a single annotation in top-left-origin (flipped) coordinates.
    public static func draw(
        item: AnnotationItem, in context: CGContext, sourceImage: CGImage? = nil, sourceSize: CGSize = .zero
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        let cgColor = CGColor(
            srgbRed: item.color.red,
            green: item.color.green,
            blue: item.color.blue,
            alpha: item.color.alpha
        )
        context.setStrokeColor(cgColor)
        context.setFillColor(cgColor)
        context.setLineWidth(item.lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        switch item.geometry {
        case .rectangle(let rawRect, let cornerRadius, let filled):
            let rect = rawRect.standardized
            let path = CGPath(
                roundedRect: rect,
                cornerWidth: min(cornerRadius, rect.width / 2),
                cornerHeight: min(cornerRadius, rect.height / 2),
                transform: nil
            )
            if filled {
                let fillColor = CGColor(
                    srgbRed: item.color.red,
                    green: item.color.green,
                    blue: item.color.blue,
                    alpha: item.color.alpha * 0.22
                )
                context.setFillColor(fillColor)
                context.addPath(path)
                context.fillPath()
            }
            context.addPath(path)
            context.strokePath()

        case .ellipse(let rawRect, let filled):
            let rect = rawRect.standardized
            if filled {
                let fillColor = CGColor(
                    srgbRed: item.color.red,
                    green: item.color.green,
                    blue: item.color.blue,
                    alpha: item.color.alpha * 0.22
                )
                context.setFillColor(fillColor)
                context.fillEllipse(in: rect)
            }
            context.strokeEllipse(in: rect)

        case .line(let start, let end):
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()

        case .arrow(let start, let end):
            drawArrow(from: start, to: end, lineWidth: item.lineWidth, color: cgColor, in: context)

        case .redaction(let rect, let mosaic):
            drawRedaction(rect: rect, mosaic: mosaic, strength: item.lineWidth, sourceImage: sourceImage,
                          sourceSize: sourceSize, in: context)

        case .stroke(let points, let highlighted):
            guard let first = points.first else { return }
            context.setLineWidth(item.strokeDisplayWidth)
            if highlighted {
                context.setAlpha(0.42)
                context.setBlendMode(.multiply)
            }
            context.move(to: first)
            context.addLines(between: points)
            context.strokePath()

        case .step(let center, let number):
            let radius = item.stepRadius
            let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.fillEllipse(in: rect)
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, radius * 1.25, nil)
            let luminance = item.color.red * 0.213 + item.color.green * 0.715 + item.color.blue * 0.072
            let ink = CGColor(gray: luminance > 0.68 ? 0 : 1, alpha: 1)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: String(number), attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink
                ]
            ))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: center.x - width / 2, y: center.y + (ascent - descent) / 2)
            CTLineDraw(line, context)

        case .text(let origin, let content, let fontSize, let backdrop):
            drawText(content, at: origin, fontSize: fontSize, color: cgColor, backdrop: backdrop, in: context)
        }
    }

    private static func drawRedaction(
        rect: CGRect, mosaic: Bool, strength: CGFloat, sourceImage: CGImage?, sourceSize: CGSize, in context: CGContext
    ) {
        guard rect.width > 0, rect.height > 0 else { return }
        // An unavailable effect still covers the source pixels.
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(rect)
        guard let sourceImage, sourceSize.width > 0, sourceSize.height > 0 else { return }

        let sx = CGFloat(sourceImage.width) / sourceSize.width
        let sy = CGFloat(sourceImage.height) / sourceSize.height
        let full = CIImage(cgImage: sourceImage)
        let pixels = CGRect(x: rect.minX * sx, y: full.extent.height - rect.maxY * sy,
                            width: rect.width * sx, height: rect.height * sy)
            .integral.intersection(full.extent)
        guard !pixels.isEmpty, !pixels.isNull else { return }
        let input = full.cropped(to: pixels).clampedToExtent()
        let output: CIImage?
        if mosaic {
            let filter = CIFilter.pixellate()
            filter.inputImage = input
            filter.center = CGPoint(x: pixels.midX, y: pixels.midY)
            filter.scale = Float(max(8, strength * 5) * sx)
            output = filter.outputImage
        } else {
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = input
            filter.radius = Float(max(3, strength * 3) * sx)
            output = filter.outputImage
        }
        guard let output, let filtered = imageContext.createCGImage(output, from: pixels) else { return }
        let frame = CGRect(x: pixels.minX / sx, y: (full.extent.height - pixels.maxY) / sy,
                           width: pixels.width / sx, height: pixels.height / sy)
        context.clip(to: rect)
        context.translateBy(x: 0, y: frame.minY + frame.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(filtered, in: frame)
    }

    /// Exports a Retina-resolution cropped `CGImage` composited with all vector annotations.
    public static func renderCroppedExport(
        sourceImage: CGImage,
        displaySizePoints: CGSize,
        cropRectPoints: CGRect,
        annotations: [AnnotationItem]
    ) -> CGImage? {
        let normalizedCrop = cropRectPoints.standardized
        guard normalizedCrop.width >= 1,
              normalizedCrop.height >= 1,
              displaySizePoints.width > 0,
              displaySizePoints.height > 0 else {
            return nil
        }

        let scaleX = CGFloat(sourceImage.width) / displaySizePoints.width
        let scaleY = CGFloat(sourceImage.height) / displaySizePoints.height

        let pixelX = max(0, Int((normalizedCrop.origin.x * scaleX).rounded()))
        let pixelY = max(0, Int((normalizedCrop.origin.y * scaleY).rounded()))
        let maxW = max(1, sourceImage.width - pixelX)
        let maxH = max(1, sourceImage.height - pixelY)
        let pixelW = min(maxW, max(1, Int((normalizedCrop.width * scaleX).rounded())))
        let pixelH = min(maxH, max(1, Int((normalizedCrop.height * scaleY).rounded())))

        let pixelRect = CGRect(x: pixelX, y: pixelY, width: pixelW, height: pixelH)
        guard let cropped = sourceImage.cropping(to: pixelRect) else {
            return nil
        }

        guard !annotations.isEmpty else {
            return cropped
        }

        let colorSpace = sourceImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        // Draw cropped background image filling full pixel buffer (CGContext default bottom-left origin).
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH))

        // Transform into flipped top-left-origin point space aligned with cropRectPoints.origin.
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: scaleX, y: -scaleY)
        ctx.translateBy(x: -normalizedCrop.origin.x, y: -normalizedCrop.origin.y)

        draw(annotations: annotations, in: ctx, sourceImage: sourceImage, sourceSize: displaySizePoints)
        return ctx.makeImage()
    }

    /// Encodes a `CGImage` into PNG or JPEG binary data via native `ImageIO`.
    public static func encode(
        image: CGImage,
        format: ImageExportFormat,
        jpegQuality: Double = 0.9
    ) -> Data? {
        let data = NSMutableData()
        let utType: CFString = (format == .png)
            ? (UTType.png.identifier as CFString)
            : (UTType.jpeg.identifier as CFString)

        guard let destination = CGImageDestinationCreateWithData(data, utType, 1, nil) else {
            return nil
        }

        var options: [CFString: Any] = [:]
        if format == .jpeg {
            options[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(1.0, jpegQuality))
        }

        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }

    /// Snaps an endpoint to 0° / 45° / 90° increments when Shift is held during line/arrow drawing.
    public static func snappedEndpoint(from start: CGPoint, to rawEnd: CGPoint) -> CGPoint {
        let dx = rawEnd.x - start.x
        let dy = rawEnd.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.01 else { return rawEnd }
        let angle = atan2(dy, dx)
        let step = CGFloat.pi / 4.0
        let snapped = (angle / step).rounded() * step
        return CGPoint(x: start.x + cos(snapped) * length, y: start.y + sin(snapped) * length)
    }

    /// Computes multi-line text bounds using CoreText for consistent hit-testing and pill backdrop sizing.
    public static func measureText(_ content: String, fontSize: CGFloat) -> CGSize {
        let lines = content.components(separatedBy: .newlines)
        let font = CTFontCreateWithName("PingFangSC-Medium" as CFString, fontSize, nil)
        let lineHeight = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font) + 3

        var maxWidth: CGFloat = 0
        for line in lines {
            let attr = NSAttributedString(
                string: line.isEmpty ? " " : line,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            let ctLine = CTLineCreateWithAttributedString(attr)
            let width = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            maxWidth = max(maxWidth, width)
        }

        return CGSize(
            width: max(maxWidth, fontSize),
            height: max(lineHeight * CGFloat(max(lines.count, 1)), lineHeight)
        )
    }

    // MARK: - Private Drawing Primitives

    private static func drawArrow(
        from start: CGPoint,
        to end: CGPoint,
        lineWidth: CGFloat,
        color: CGColor,
        in context: CGContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 1 else { return }

        let angle = atan2(dy, dx)
        let headLength = min(length * 0.45, max(13, lineWidth * 4.2))
        let headHalfWidth = headLength * 0.46
        let shaftStop = max(0, length - headLength * 0.72)

        let shaftEnd = CGPoint(
            x: start.x + cos(angle) * shaftStop,
            y: start.y + sin(angle) * shaftStop
        )

        context.setStrokeColor(color)
        context.setLineWidth(lineWidth)
        context.move(to: start)
        context.addLine(to: shaftEnd)
        context.strokePath()

        let ux = cos(angle)
        let uy = sin(angle)
        let px = -uy
        let py = ux

        let baseCenter = CGPoint(
            x: end.x - ux * headLength,
            y: end.y - uy * headLength
        )
        let leftWing = CGPoint(
            x: baseCenter.x + px * headHalfWidth,
            y: baseCenter.y + py * headHalfWidth
        )
        let rightWing = CGPoint(
            x: baseCenter.x - px * headHalfWidth,
            y: baseCenter.y - py * headHalfWidth
        )
        let notch = CGPoint(
            x: end.x - ux * (headLength * 0.78),
            y: end.y - uy * (headLength * 0.78)
        )

        context.setFillColor(color)
        context.beginPath()
        context.move(to: end)
        context.addLine(to: leftWing)
        context.addLine(to: notch)
        context.addLine(to: rightWing)
        context.closePath()
        context.fillPath()
    }

    private static func drawText(
        _ content: String,
        at origin: CGPoint,
        fontSize: CGFloat,
        color: CGColor,
        backdrop: TextBackdropStyle,
        in context: CGContext
    ) {
        guard !content.isEmpty else { return }

        let font = CTFontCreateWithName("PingFangSC-Medium" as CFString, fontSize, nil)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        let lineHeight = ascent + descent + leading + 3
        let measured = measureText(content, fontSize: fontSize)

        let boxRect = CGRect(
            x: origin.x,
            y: origin.y,
            width: measured.width + 12,
            height: measured.height + 8
        )

        switch backdrop {
        case .none:
            break
        case .pill:
            let bgColor = CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.78)
            context.setFillColor(bgColor)
            let pillPath = CGPath(roundedRect: boxRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.addPath(pillPath)
            context.fillPath()
        case .shadow:
            context.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: 3.5,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85)
            )
        }

        let lines = content.components(separatedBy: .newlines)
        for (idx, line) in lines.enumerated() {
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
            let attrStr = NSAttributedString(string: line, attributes: attrs)
            let ctLine = CTLineCreateWithAttributedString(attrStr)

            let baselineY = origin.y + 4 + ascent + CGFloat(idx) * lineHeight

            // CoreText draws upright in standard (unflipped) Y-up text space; flip text matrix in flipped CGContext.
            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
            context.textPosition = CGPoint(x: origin.x + 6, y: baselineY)
            CTLineDraw(ctLine, context)
            context.restoreGState()
        }
    }

    private static func drawSelectionOverlay(for item: AnnotationItem, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }

        let accent = CGColor(srgbRed: 0.05, green: 0.52, blue: 1.0, alpha: 0.95)
        let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

        switch item.geometry {
        case .rectangle(let rawRect, _, _), .ellipse(let rawRect, _), .redaction(let rawRect, _):
            let rect = rawRect.standardized
            context.setStrokeColor(accent)
            context.setLineWidth(1)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.stroke(rect.insetBy(dx: -3, dy: -3))
            context.setLineDash(phase: 0, lengths: [])

            let pts = [
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.minX, y: rect.maxY),
                CGPoint(x: rect.maxX, y: rect.maxY)
            ]
            drawHandles(pts, fill: white, stroke: accent, in: context)

        case .line(let start, let end), .arrow(let start, let end):
            drawHandles([start, end], fill: white, stroke: accent, in: context)

        case .stroke, .step:
            context.setStrokeColor(accent)
            context.setLineWidth(1)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.stroke(item.pointBounds.insetBy(dx: -3, dy: -3))

        case .text(let origin, let content, let fontSize, _):
            let size = measureText(content, fontSize: fontSize)
            let box = CGRect(x: origin.x, y: origin.y, width: size.width + 12, height: size.height + 8)
            context.setStrokeColor(accent)
            context.setLineWidth(1)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.stroke(box.insetBy(dx: -2, dy: -2))
        }
    }

    private static func drawHandles(_ points: [CGPoint], fill: CGColor, stroke: CGColor, in context: CGContext) {
        let radius: CGFloat = 4.5
        context.setFillColor(fill)
        context.setStrokeColor(stroke)
        context.setLineWidth(1.5)
        for pt in points {
            let circle = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
            context.fillEllipse(in: circle)
            context.strokeEllipse(in: circle)
        }
    }
}
