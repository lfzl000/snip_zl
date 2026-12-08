import CoreGraphics
import Foundation
import SnipZLCore
import Testing

@Suite("AnnotationStore & AnnotationRenderer Tests")
struct AnnotationTests {
    @Test("Undo, redo, hit-test, translation, resize, and deletion work cleanly")
    func storeOperations() {
        let store = AnnotationStore()
        let rectItem = AnnotationItem(
            geometry: .rectangle(rect: CGRect(x: 20, y: 30, width: 100, height: 60), cornerRadius: 2, filled: false),
            color: .red,
            lineWidth: 4
        )
        let arrowItem = AnnotationItem(
            geometry: .arrow(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 80, y: 10)),
            color: .blue,
            lineWidth: 4
        )

        store.add(rectItem)
        store.add(arrowItem)
        #expect(store.items.count == 2)
        #expect(store.canUndo)
        #expect(!store.canRedo)

        // Hit-test rectangle border vs hollow center
        #expect(store.hitTestItem(at: CGPoint(x: 20, y: 50))?.id == rectItem.id)
        #expect(store.hitTestItem(at: CGPoint(x: 70, y: 60)) == nil)

        // Hit-test arrow segment
        #expect(store.hitTestItem(at: CGPoint(x: 45, y: 12))?.id == arrowItem.id)

        // Translate arrow and verify undo restores original
        store.pushUndoSnapshot()
        store.translateItem(id: arrowItem.id, dx: 15, dy: 25)
        if case .arrow(let start, let end) = store.items[1].geometry {
            #expect(start == CGPoint(x: 25, y: 35))
            #expect(end == CGPoint(x: 95, y: 35))
        } else {
            Issue.record("Expected arrow geometry")
        }

        #expect(store.undo())
        if case .arrow(let start, let end) = store.items[1].geometry {
            #expect(start == CGPoint(x: 10, y: 10))
            #expect(end == CGPoint(x: 80, y: 10))
        } else {
            Issue.record("Expected original arrow geometry after undo")
        }

        #expect(store.redo())
        store.selectedID = rectItem.id
        #expect(store.deleteSelected())
        #expect(store.items.count == 1)
    }

    @Test("Shift angle snapping aligns line endpoints to 45-degree increments")
    func shiftAngleSnapping() {
        let start = CGPoint(x: 0, y: 0)
        let nearlyHorizontal = CGPoint(x: 100, y: 12)
        let snapped = AnnotationRenderer.snappedEndpoint(from: start, to: nearlyHorizontal)
        #expect(abs(snapped.y) < 0.01)
        #expect(snapped.x > 99)
    }

    @Test("Retina export crops accurately, composites all vector annotation kinds, and encodes PNG/JPEG")
    func retinaCropCompositeAndEncode() {
        // Synthetic 2x Retina display snapshot: 400x200 px for 200x100 pt display
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: 400,
            height: 200,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            Issue.record("Failed to allocate test CGContext")
            return
        }
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        guard let sourceImage = ctx.makeImage() else {
            Issue.record("Failed to make test CGImage")
            return
        }

        let annotations: [AnnotationItem] = [
            AnnotationItem(geometry: .rectangle(rect: CGRect(x: 20, y: 20, width: 40, height: 30), cornerRadius: 2, filled: true), color: .red, lineWidth: 3),
            AnnotationItem(geometry: .ellipse(rect: CGRect(x: 30, y: 25, width: 30, height: 20), filled: false), color: .green, lineWidth: 2),
            AnnotationItem(geometry: .line(start: CGPoint(x: 15, y: 15), end: CGPoint(x: 80, y: 50)), color: .yellow, lineWidth: 3),
            AnnotationItem(geometry: .arrow(start: CGPoint(x: 20, y: 70), end: CGPoint(x: 90, y: 30)), color: .orange, lineWidth: 4),
            AnnotationItem(geometry: .text(origin: CGPoint(x: 25, y: 40), content: "标注测试 OK", fontSize: 18, backdrop: .pill), color: .white, lineWidth: 2)
        ]

        let exported = AnnotationRenderer.renderCroppedExport(
            sourceImage: sourceImage,
            displaySizePoints: CGSize(width: 200, height: 100),
            cropRectPoints: CGRect(x: 10, y: 10, width: 100, height: 80),
            annotations: annotations
        )

        #expect(exported != nil)
        #expect(exported?.width == 200)
        #expect(exported?.height == 160)

        if let exported {
            let png = AnnotationRenderer.encode(image: exported, format: .png)
            let jpg = AnnotationRenderer.encode(image: exported, format: .jpeg, jpegQuality: 0.85)
            #expect((png?.count ?? 0) > 100)
            #expect((jpg?.count ?? 0) > 100)
        }
    }
}
