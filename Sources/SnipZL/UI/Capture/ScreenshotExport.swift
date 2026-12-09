import AppKit
import SnipZLCore
import UniformTypeIdentifiers

/// Exports the rendered image shared by the capture editor and the pinned screenshot.
@MainActor
enum ScreenshotExport {
    static func copy(_ image: CGImage, settings: AppSettings) {
        let item = NSPasteboardItem()
        if let png = AnnotationRenderer.encode(image: image, format: .png) {
            item.setData(png, forType: .png)
        }
        if let tiff = NSBitmapImageRep(cgImage: image).tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        guard !item.types.isEmpty else {
            EphemeralToastHUD.show("无法复制截图", forceHUD: true)
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            EphemeralToastHUD.show("无法写入剪贴板", forceHUD: true)
            return
        }
        playFeedbackSoundIfNeeded(settings)
        EphemeralToastHUD.show("已复制截图（\(image.width) × \(image.height) px）")
    }

    static func save(
        _ image: CGImage,
        settings: AppSettings,
        type: String,
        showSavePanel: Bool
    ) {
        let format = settings.imageFormat
        guard let encoded = AnnotationRenderer.encode(image: image, format: format, jpegQuality: settings.jpegQuality) else {
            EphemeralToastHUD.show("无法编码截图", forceHUD: true)
            return
        }
        let directory = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        let name = settings.makeFileName(type: type, fileExtension: format.fileExtension)

        if showSavePanel {
            let panel = NSSavePanel()
            panel.directoryURL = directory
            panel.nameFieldStringValue = name
            panel.allowedContentTypes = [format == .png ? .png : .jpeg]
            panel.canCreateDirectories = true

            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK, let url = panel.url {
                writeImageData(encoded, to: url, settings: settings)
            }
        } else {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = uniqueFileURL(in: directory, fileName: name)
                writeImageData(encoded, to: url, settings: settings)
            } catch {
                showSaveError(error)
            }
        }
    }

    static func playFeedbackSoundIfNeeded(_ settings: AppSettings) {
        guard settings.playSoundFeedback else { return }
        NSSound(named: NSSound.Name("Pop"))?.play()
    }

    private static func writeImageData(_ data: Data, to url: URL, settings: AppSettings) {
        do {
            try data.write(to: url, options: .atomic)
            playFeedbackSoundIfNeeded(settings)
            EphemeralToastHUD.show("已保存至 \(url.lastPathComponent)")
        } catch {
            showSaveError(error)
        }
    }

    private static func showSaveError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "保存截图失败"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private static func uniqueFileURL(in directory: URL, fileName: String) -> URL {
        let candidate = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            return candidate
        }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        for index in 1...999 {
            let alternative = directory.appendingPathComponent("\(stem)_\(index).\(ext)")
            if !FileManager.default.fileExists(atPath: alternative.path) {
                return alternative
            }
        }
        return directory.appendingPathComponent("\(stem)_\(UUID().uuidString).\(ext)")
    }
}
