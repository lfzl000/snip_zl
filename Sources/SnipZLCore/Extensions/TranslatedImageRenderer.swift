import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation

public enum TranslatedImageRenderer {
    private static let imageContext = CIContext()

    public static func render(source: CGImage, blocks: [OCRTextBlock], translations: [String]) -> CGImage? {
        guard !blocks.isEmpty, blocks.count == translations.count,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let image = CIImage(cgImage: source)
        let bounds = image.extent
        context.draw(source, in: bounds)

        for (block, translation) in zip(blocks, translations) {
            let rect = CGRect(x: block.x * bounds.width, y: (1 - block.y - block.height) * bounds.height,
                              width: block.width * bounds.width, height: block.height * bounds.height)
                .integral.intersection(bounds)
            guard rect.width >= 3, rect.height >= 3,
                  !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let area = rect.insetBy(dx: -1, dy: -1).intersection(bounds)
            let background = backgroundColor(around: area, image: image, space: colorSpace)
            let luminance = CGFloat(background[0]) * 0.213 + CGFloat(background[1]) * 0.715 + CGFloat(background[2]) * 0.072
            let ink = CGColor(gray: luminance > 125 ? 0.08 : 0.98, alpha: 1)
            context.setFillColor(red: CGFloat(background[0]) / 255, green: CGFloat(background[1]) / 255,
                                 blue: CGFloat(background[2]) / 255, alpha: 1)
            context.fill(area)

            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: translation.components(separatedBy: .newlines).joined(separator: " "),
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(
                        .system, rect.height * 0.86, nil
                    ) ?? CTFontCreateWithName("Helvetica" as CFString, rect.height * 0.86, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink
                ]
            ))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let textWidth = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let scale = min(1, rect.width / max(textWidth, 1))
            context.saveGState()
            context.clip(to: area)
            context.textMatrix = CGAffineTransform(scaleX: scale, y: 1)
            context.textPosition = CGPoint(x: rect.minX, y: rect.midY - (ascent - descent) / 2)
            CTLineDraw(line, context)
            context.restoreGState()
        }
        return context.makeImage()
    }

    private static func backgroundColor(around rect: CGRect, image: CIImage, space: CGColorSpace) -> [UInt8] {
        let edge = rect.maxY + 3 <= image.extent.maxY ? rect.maxY : rect.minY - 3
        let sample = CGRect(x: rect.minX, y: edge, width: rect.width, height: 3).intersection(image.extent)
        guard !sample.isEmpty, !sample.isNull else { return [248, 248, 248, 255] }
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = sample
        guard let output = average.outputImage else { return [248, 248, 248, 255] }
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes {
            guard let base = $0.baseAddress else { return }
            imageContext.render(output, toBitmap: base, rowBytes: 4, bounds: output.extent,
                                format: .RGBA8, colorSpace: space)
        }
        return pixel[3] == 0 ? [248, 248, 248, 255] : pixel
    }
}
