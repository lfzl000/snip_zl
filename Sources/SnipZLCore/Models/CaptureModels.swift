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

/// Core P0 annotation tool kinds.
public enum AnnotationToolKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case select
    case rectangle
    case ellipse
    case line
    case arrow
    case text

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .select: return "选择"
        case .rectangle: return "矩形"
        case .ellipse: return "圆形"
        case .line: return "直线"
        case .arrow: return "箭头"
        case .text: return "文字"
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
        case text(origin: CGPoint, content: String, fontSize: CGFloat, backdrop: TextBackdropStyle)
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
