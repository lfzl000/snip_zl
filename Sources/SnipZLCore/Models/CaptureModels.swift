import CoreGraphics
import Foundation

/// Metadata describing an individual connected display at capture time.
public struct DisplaySnapshotMeta: Sendable, Equatable, Identifiable {
    public let id: CGDirectDisplayID
    public let frame: CGRect
    public let scaleFactor: CGFloat

    public init(id: CGDirectDisplayID, frame: CGRect, scaleFactor: CGFloat) {
        self.id = id
        self.frame = frame
        self.scaleFactor = scaleFactor
    }
}

/// Candidate window detected under cursor for smart window capture.
public struct WindowCandidate: Sendable, Equatable, Identifiable {
    public let id: CGWindowID
    public let ownerName: String
    public let title: String
    public let frame: CGRect
    public let layer: Int

    public init(id: CGWindowID, ownerName: String, title: String, frame: CGRect, layer: Int) {
        self.id = id
        self.ownerName = ownerName
        self.title = title
        self.frame = frame
        self.layer = layer
    }

    public var displayLabel: String {
        let base = title.isEmpty ? ownerName : "\(ownerName) · \(title)"
        return "\(base) (\(Int(frame.width)) × \(Int(frame.height)))"
    }
}

/// Supported screenshot file formats.
public enum ImageExportFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case png
    case jpeg

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .png: return "PNG（无损）"
        case .jpeg: return "JPEG（高压缩）"
        }
    }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }
}

/// Measurement unit shown in the screenshot loupe / selection badge.
public enum DimensionUnit: String, Codable, Sendable, CaseIterable, Identifiable {
    case points
    case pixels

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .points: return "逻辑点 (pt)"
        case .pixels: return "物理像素 (px)"
        }
    }
}

/// Color readout format inside the screenshot magnifier loupe.
public enum LoupeColorFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case hex
    case rgb

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hex: return "HEX (#RRGGBB)"
        case .rgb: return "RGB (R, G, B)"
        }
    }
}

/// Menu bar idle icon style selectable in General settings.
public enum MenuBarIconStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case viewfinder
    case scissors
    case compactDot

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .viewfinder: return "取景框（默认）"
        case .scissors: return "裁剪剪刀"
        case .compactDot: return "极简圆点"
        }
    }

    public var symbolName: String {
        switch self {
        case .viewfinder: return "camera.viewfinder"
        case .scissors: return "scissors"
        case .compactDot: return "smallcircle.filled.circle"
        }
    }
}

/// Post-capture/export completion feedback presentation style.
public enum CompletionNoticeStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case toastHUD
    case systemNotification
    case silent

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .toastHUD: return "轻量浮窗（Toast HUD）"
        case .systemNotification: return "macOS 系统通知"
        case .silent: return "静默无提示"
        }
    }
}

/// Per-tool persisted annotation style memory.
public struct ToolStylePreset: Codable, Sendable, Equatable {
    public var color: RGBA
    public var lineWidth: CGFloat
    public var fontSize: CGFloat
    public var filled: Bool
    public var cornerRadius: CGFloat
    public var backdrop: TextBackdropStyle

    public init(
        color: RGBA = .red,
        lineWidth: CGFloat = 4.0,
        fontSize: CGFloat = 24.0,
        filled: Bool = false,
        cornerRadius: CGFloat = 0.0,
        backdrop: TextBackdropStyle = .shadow
    ) {
        self.color = color
        self.lineWidth = lineWidth
        self.fontSize = fontSize
        self.filled = filled
        self.cornerRadius = cornerRadius
        self.backdrop = backdrop
    }
}

/// Available annotation tools.
public enum AnnotationToolKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case select
    case rectangle
    case ellipse
    case line
    case arrow
    case text
    case mosaic
    case blur
    case pen
    case highlighter
    case step

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .select: return "选择"
        case .rectangle: return "矩形"
        case .ellipse: return "圆形"
        case .line: return "直线"
        case .arrow: return "箭头"
        case .text: return "文字"
        case .mosaic: return "马赛克"
        case .blur: return "高斯模糊"
        case .pen: return "自由画笔"
        case .highlighter: return "荧光笔"
        case .step: return "步骤编号"
        }
    }
}

/// RGBA color value decoupled from AppKit/SwiftUI for pure model serialization & rendering.
public struct RGBA: Codable, Sendable, Equatable, Hashable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public static let red = RGBA(red: 0.96, green: 0.26, blue: 0.21)
    public static let orange = RGBA(red: 1.00, green: 0.58, blue: 0.00)
    public static let yellow = RGBA(red: 1.00, green: 0.80, blue: 0.00)
    public static let green = RGBA(red: 0.20, green: 0.78, blue: 0.35)
    public static let blue = RGBA(red: 0.00, green: 0.48, blue: 1.00)
    public static let white = RGBA(red: 1.00, green: 1.00, blue: 1.00)
    public static let black = RGBA(red: 0.11, green: 0.11, blue: 0.12)
}

/// Text readability backdrop style for text annotations.
public enum TextBackdropStyle: String, Codable, Sendable, CaseIterable {
    case none
    case shadow
    case pill
}

/// Editable vector annotation model stored per capture session (never pre-rasterized).
public struct AnnotationItem: Identifiable, Sendable, Equatable {
    public enum Geometry: Sendable, Equatable {
        case rectangle(rect: CGRect, cornerRadius: CGFloat, filled: Bool)
        case ellipse(rect: CGRect, filled: Bool)
        case line(start: CGPoint, end: CGPoint)
        case arrow(start: CGPoint, end: CGPoint)
        case redaction(rect: CGRect, mosaic: Bool)
        case stroke(points: [CGPoint], highlighted: Bool)
        case step(center: CGPoint, number: Int)
        case text(origin: CGPoint, content: String, fontSize: CGFloat, backdrop: TextBackdropStyle)
    }

    public var tool: AnnotationToolKind {
        switch geometry {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .line: return .line
        case .arrow: return .arrow
        case .text: return .text
        case .redaction(_, let mosaic): return mosaic ? .mosaic : .blur
        case .stroke(_, let highlighted): return highlighted ? .highlighter : .pen
        case .step: return .step
        }
    }

    public mutating func translate(dx: CGFloat, dy: CGFloat) {
        func offset(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + dx, y: point.y + dy) }
        switch geometry {
        case .rectangle(let rect, let radius, let filled):
            geometry = .rectangle(rect: rect.offsetBy(dx: dx, dy: dy), cornerRadius: radius, filled: filled)
        case .ellipse(let rect, let filled):
            geometry = .ellipse(rect: rect.offsetBy(dx: dx, dy: dy), filled: filled)
        case .line(let start, let end):
            geometry = .line(start: offset(start), end: offset(end))
        case .arrow(let start, let end):
            geometry = .arrow(start: offset(start), end: offset(end))
        case .text(let origin, let content, let fontSize, let backdrop):
            geometry = .text(origin: offset(origin), content: content, fontSize: fontSize, backdrop: backdrop)
        case .redaction(let rect, let mosaic):
            geometry = .redaction(rect: rect.offsetBy(dx: dx, dy: dy), mosaic: mosaic)
        case .stroke(let points, let highlighted):
            geometry = .stroke(points: points.map(offset), highlighted: highlighted)
        case .step(let center, let number):
            geometry = .step(center: offset(center), number: number)
        }
    }

    public var strokeDisplayWidth: CGFloat {
        tool == .highlighter ? lineWidth * 4 : lineWidth
    }

    public var stepRadius: CGFloat { max(10, lineWidth * 3) }

    public var pointBounds: CGRect {
        switch geometry {
        case .step(let center, _):
            return CGRect(x: center.x, y: center.y, width: 0, height: 0)
                .insetBy(dx: -stepRadius, dy: -stepRadius)
        case .stroke(let points, _):
            var rect = CGRect.null
            for point in points { rect = rect.union(CGRect(origin: point, size: .zero)) }
            let inset = strokeDisplayWidth / 2
            return rect.insetBy(dx: -inset, dy: -inset)
        default:
            return .null
        }
    }

    public let id: UUID
    public var geometry: Geometry
    public var color: RGBA
    public var lineWidth: CGFloat

    public init(
        id: UUID = UUID(),
        geometry: Geometry,
        color: RGBA = .red,
        lineWidth: CGFloat = 3.0
    ) {
        self.id = id
        self.geometry = geometry
        self.color = color
        self.lineWidth = lineWidth
    }
}
