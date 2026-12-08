import CoreGraphics
import Foundation

/// Handle index for moving or resizing a selected vector annotation.
public enum AnnotationHandle: Equatable, Sendable {
    case body
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case lineStart
    case lineEnd
}

/// Undoable vector annotation state manager for a single ephemeral capture session.
public final class AnnotationStore {
    public static let maxHistoryDepth = 100

    public private(set) var items: [AnnotationItem] = []
    public var selectedID: UUID?

    private var undoStack: [[AnnotationItem]] = []
    private var redoStack: [[AnnotationItem]] = []

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public var selectedItem: AnnotationItem? {
        guard let selectedID else { return nil }
        return items.first { $0.id == selectedID }
    }

    public func pushUndoSnapshot() {
        undoStack.append(items)
        if undoStack.count > Self.maxHistoryDepth {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
    }

    public func add(_ item: AnnotationItem, select: Bool = false) {
        pushUndoSnapshot()
        items.append(item)
        if select {
            selectedID = item.id
        }
    }

    public func updateItem(id: UUID, recordUndo: Bool = false, mutate: (inout AnnotationItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if recordUndo {
            pushUndoSnapshot()
        }
        mutate(&items[index])
    }

    public func deleteSelected() -> Bool {
        guard let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) else {
            return false
        }
        pushUndoSnapshot()
        items.remove(at: index)
        self.selectedID = nil
        return true
    }

    @discardableResult
    public func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        redoStack.append(items)
        items = previous
        if let selectedID, !items.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
        }
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(items)
        items = next
        if let selectedID, !items.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
        }
        return true
    }

    public func clear() {
        items.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
        selectedID = nil
    }

    // MARK: - Geometry & Hit-Testing

    public func boundingBox(of item: AnnotationItem) -> CGRect {
        switch item.geometry {
        case .rectangle(let rect, _, _), .ellipse(let rect, _):
            return rect.standardized
        case .line(let start, let end), .arrow(let start, let end):
            let minX = min(start.x, end.x)
            let minY = min(start.y, end.y)
            let maxX = max(start.x, end.x)
            let maxY = max(start.y, end.y)
            return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
        case .text(let origin, let content, let fontSize, _):
            let size = AnnotationRenderer.measureText(content, fontSize: fontSize)
            return CGRect(x: origin.x, y: origin.y, width: max(size.width + 12, 24), height: max(size.height + 8, fontSize + 8))
        }
    }

    /// Tests control handles on the currently selected annotation first.
    public func hitTestSelectedHandle(at point: CGPoint, tolerance: CGFloat = 10) -> AnnotationHandle? {
        guard let item = selectedItem else { return nil }

        switch item.geometry {
        case .rectangle(let rawRect, _, _), .ellipse(let rawRect, _):
            let rect = rawRect.standardized
            let corners: [(AnnotationHandle, CGPoint)] = [
                (.topLeft, CGPoint(x: rect.minX, y: rect.minY)),
                (.topRight, CGPoint(x: rect.maxX, y: rect.minY)),
                (.bottomLeft, CGPoint(x: rect.minX, y: rect.maxY)),
                (.bottomRight, CGPoint(x: rect.maxX, y: rect.maxY))
            ]
            for (handle, pt) in corners where hypot(point.x - pt.x, point.y - pt.y) <= tolerance {
                return handle
            }
            return nil

        case .line(let start, let end), .arrow(let start, let end):
            if hypot(point.x - start.x, point.y - start.y) <= tolerance { return .lineStart }
            if hypot(point.x - end.x, point.y - end.y) <= tolerance { return .lineEnd }
            return nil

        case .text:
            return nil
        }
    }

    /// Top-most annotation hit test (back-to-front visual stacking order).
    public func hitTestItem(at point: CGPoint, tolerance: CGFloat = 8) -> AnnotationItem? {
        for item in items.reversed() {
            if isPoint(point, hitting: item, tolerance: tolerance) {
                return item
            }
        }
        return nil
    }

    public func translateItem(id: UUID, dx: CGFloat, dy: CGFloat) {
        updateItem(id: id, recordUndo: false) { item in
            switch item.geometry {
            case .rectangle(let rect, let cornerRadius, let filled):
                item.geometry = .rectangle(rect: rect.offsetBy(dx: dx, dy: dy), cornerRadius: cornerRadius, filled: filled)
            case .ellipse(let rect, let filled):
                item.geometry = .ellipse(rect: rect.offsetBy(dx: dx, dy: dy), filled: filled)
            case .line(let start, let end):
                item.geometry = .line(
                    start: CGPoint(x: start.x + dx, y: start.y + dy),
                    end: CGPoint(x: end.x + dx, y: end.y + dy)
                )
            case .arrow(let start, let end):
                item.geometry = .arrow(
                    start: CGPoint(x: start.x + dx, y: start.y + dy),
                    end: CGPoint(x: end.x + dx, y: end.y + dy)
                )
            case .text(let origin, let content, let fontSize, let backdrop):
                item.geometry = .text(
                    origin: CGPoint(x: origin.x + dx, y: origin.y + dy),
                    content: content,
                    fontSize: fontSize,
                    backdrop: backdrop
                )
            }
        }
    }

    public func moveHandle(_ handle: AnnotationHandle, of id: UUID, to point: CGPoint) {
        updateItem(id: id, recordUndo: false) { item in
            switch item.geometry {
            case .rectangle(let rawRect, let cornerRadius, let filled):
                let updated = Self.resizeRect(rawRect.standardized, handle: handle, to: point)
                item.geometry = .rectangle(rect: updated, cornerRadius: cornerRadius, filled: filled)
            case .ellipse(let rawRect, let filled):
                let updated = Self.resizeRect(rawRect.standardized, handle: handle, to: point)
                item.geometry = .ellipse(rect: updated, filled: filled)
            case .line(let start, let end):
                if handle == .lineStart {
                    item.geometry = .line(start: point, end: end)
                } else if handle == .lineEnd {
                    item.geometry = .line(start: start, end: point)
                }
            case .arrow(let start, let end):
                if handle == .lineStart {
                    item.geometry = .arrow(start: point, end: end)
                } else if handle == .lineEnd {
                    item.geometry = .arrow(start: start, end: point)
                }
            case .text:
                break
            }
        }
    }

    private static func resizeRect(_ rect: CGRect, handle: AnnotationHandle, to point: CGPoint) -> CGRect {
        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .topLeft:
            minX = point.x
            minY = point.y
        case .topRight:
            maxX = point.x
            minY = point.y
        case .bottomLeft:
            minX = point.x
            maxY = point.y
        case .bottomRight:
            maxX = point.x
            maxY = point.y
        default:
            break
        }

        return CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(abs(maxX - minX), 4),
            height: max(abs(maxY - minY), 4)
        )
    }

    private func isPoint(_ point: CGPoint, hitting item: AnnotationItem, tolerance: CGFloat) -> Bool {
        let pad = max(tolerance, item.lineWidth * 0.6 + 4)

        switch item.geometry {
        case .rectangle(let rawRect, _, let filled):
            let rect = rawRect.standardized
            let outer = rect.insetBy(dx: -pad, dy: -pad)
            guard outer.contains(point) else { return false }
            if filled { return true }
            let inner = rect.insetBy(dx: pad, dy: pad)
            if inner.width > 0 && inner.height > 0 && inner.contains(point) {
                return false
            }
            return true

        case .ellipse(let rawRect, let filled):
            let rect = rawRect.standardized
            guard rect.insetBy(dx: -pad, dy: -pad).contains(point) else { return false }
            let rx = max(rect.width / 2, 1)
            let ry = max(rect.height / 2, 1)
            let nx = (point.x - rect.midX) / rx
            let ny = (point.y - rect.midY) / ry
            let normDist = hypot(nx, ny)
            if filled {
                return normDist <= 1.0 + pad / min(rx, ry)
            }
            let delta = pad / max(min(rx, ry), 1)
            return abs(normDist - 1.0) <= max(delta, 0.12)

        case .line(let start, let end), .arrow(let start, let end):
            return Self.distanceFromPoint(point, toSegmentStart: start, end: end) <= pad

        case .text:
            return boundingBox(of: item).insetBy(dx: -4, dy: -4).contains(point)
        }
    }

    private static func distanceFromPoint(_ p: CGPoint, toSegmentStart a: CGPoint, end b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let projX = a.x + t * dx
        let projY = a.y + t * dy
        return hypot(p.x - projX, p.y - projY)
    }
}
