import Foundation

/// Lightweight, UserDefaults-backed preferences store (zero external persistence engines).
@MainActor
public final class AppSettings: ObservableObject {
    private enum Keys {
        static let saveDirectoryPath = "capture.saveDirectoryPath"
        static let fileNameTemplate = "capture.fileNameTemplate"
        static let imageFormat = "capture.imageFormat"
        static let jpegQuality = "capture.jpegQuality"
        static let includeWindowShadow = "capture.includeWindowShadow"
        static let showLoupe = "capture.showLoupe"
        static let dimensionUnit = "capture.dimensionUnit"
        static let loupeColorFormat = "capture.loupeColorFormat"
        static let rightClickCancelsCapture = "capture.rightClickCancelsCapture"
        static let maxScrollHeightPoints = "capture.maxScrollHeightPoints"
        static let toolStyles = "capture.toolStyles.v1"

        static let playSoundFeedback = "general.playSoundFeedback"
        static let menuBarIconStyle = "general.menuBarIconStyle"
        static let completionNoticeStyle = "general.completionNoticeStyle"

        static let recordingFrameRate = "recording.frameRate"
        static let recordingCodec = "recording.codec"
        static let recordingContainer = "recording.container"
        static let recordingShowsCursor = "recording.showsCursor"
        static let recordingCountdown = "recording.countdownSeconds"
        static let recordingAudio = "recording.audioSelection"
        static let postRecordingAction = "recording.postAction"
        static let lastRecordingRegion = "recording.lastRegion.v1"

        static let extensionManifestURL = "extensions.manifestURL"
        static let ocrAutoCloseAfterCopy = "extensions.ocrAutoCloseAfterCopy"
        static let ocrRecognitionLanguages = "extensions.ocrRecognitionLanguages"
        static let translateTargetLanguage = "extensions.translateTargetLanguage"
        static let translationProvider = "extensions.translationProvider"
        static let translationEndpoints = "extensions.translationEndpoints"
        static let onlineTranslationModel = "extensions.onlineTranslationModel"
        static let disabledExtensionIDs = "extensions.disabledIDs"
    }

    private let defaults: UserDefaults

    @Published public var saveDirectoryPath: String {
        didSet { defaults.set(saveDirectoryPath, forKey: Keys.saveDirectoryPath) }
    }

    @Published public var fileNameTemplate: String {
        didSet { defaults.set(fileNameTemplate, forKey: Keys.fileNameTemplate) }
    }

    @Published public var imageFormat: ImageExportFormat {
        didSet { defaults.set(imageFormat.rawValue, forKey: Keys.imageFormat) }
    }

    @Published public var jpegQuality: Double {
        didSet { defaults.set(jpegQuality, forKey: Keys.jpegQuality) }
    }

    @Published public var includeWindowShadow: Bool {
        didSet { defaults.set(includeWindowShadow, forKey: Keys.includeWindowShadow) }
    }

    @Published public var showLoupe: Bool {
        didSet { defaults.set(showLoupe, forKey: Keys.showLoupe) }
    }

    @Published public var dimensionUnit: DimensionUnit {
        didSet { defaults.set(dimensionUnit.rawValue, forKey: Keys.dimensionUnit) }
    }

    @Published public var loupeColorFormat: LoupeColorFormat {
        didSet { defaults.set(loupeColorFormat.rawValue, forKey: Keys.loupeColorFormat) }
    }

    @Published public var rightClickCancelsCapture: Bool {
        didSet { defaults.set(rightClickCancelsCapture, forKey: Keys.rightClickCancelsCapture) }
    }

    @Published public var maxScrollHeightPoints: Int {
        didSet { defaults.set(maxScrollHeightPoints, forKey: Keys.maxScrollHeightPoints) }
    }

    @Published public var toolStyles: [AnnotationToolKind: ToolStylePreset] {
        didSet {
            let raw = Dictionary(uniqueKeysWithValues: toolStyles.map { ($0.key.rawValue, $0.value) })
            if let data = try? JSONEncoder().encode(raw) {
                defaults.set(data, forKey: Keys.toolStyles)
            }
        }
    }

    @Published public var playSoundFeedback: Bool {
        didSet { defaults.set(playSoundFeedback, forKey: Keys.playSoundFeedback) }
    }

    @Published public var menuBarIconStyle: MenuBarIconStyle {
        didSet { defaults.set(menuBarIconStyle.rawValue, forKey: Keys.menuBarIconStyle) }
    }

    @Published public var completionNoticeStyle: CompletionNoticeStyle {
        didSet { defaults.set(completionNoticeStyle.rawValue, forKey: Keys.completionNoticeStyle) }
    }

    @Published public var recordingFrameRate: RecordingFrameRate {
        didSet { defaults.set(recordingFrameRate.rawValue, forKey: Keys.recordingFrameRate) }
    }

    @Published public var recordingCodec: RecordingCodec {
        didSet { defaults.set(recordingCodec.rawValue, forKey: Keys.recordingCodec) }
    }

    @Published public var recordingContainer: RecordingContainer {
        didSet { defaults.set(recordingContainer.rawValue, forKey: Keys.recordingContainer) }
    }

    @Published public var recordingShowsCursor: Bool {
        didSet { defaults.set(recordingShowsCursor, forKey: Keys.recordingShowsCursor) }
    }

    @Published public var recordingCountdown: Int {
        didSet { defaults.set(recordingCountdown, forKey: Keys.recordingCountdown) }
    }

    @Published public var recordingAudio: AudioCaptureSelection {
        didSet {
            if let data = try? JSONEncoder().encode(recordingAudio) {
                defaults.set(data, forKey: Keys.recordingAudio)
            }
        }
    }

    @Published public var postRecordingAction: PostRecordingAction {
        didSet { defaults.set(postRecordingAction.rawValue, forKey: Keys.postRecordingAction) }
    }

    @Published public var lastRecordingRegion: SavedRecordingRegion? {
        didSet {
            if let region = lastRecordingRegion, let data = try? JSONEncoder().encode(region) {
                defaults.set(data, forKey: Keys.lastRecordingRegion)
            } else {
                defaults.removeObject(forKey: Keys.lastRecordingRegion)
            }
        }
    }

    @Published public var extensionManifestURL: String {
        didSet { defaults.set(extensionManifestURL, forKey: Keys.extensionManifestURL) }
    }

    @Published public var ocrAutoCloseAfterCopy: Bool {
        didSet { defaults.set(ocrAutoCloseAfterCopy, forKey: Keys.ocrAutoCloseAfterCopy) }
    }

    @Published public var ocrRecognitionLanguages: [String] {
        didSet { defaults.set(ocrRecognitionLanguages, forKey: Keys.ocrRecognitionLanguages) }
    }

    @Published public var translationProvider: TranslationProvider {
        didSet { defaults.set(translationProvider.rawValue, forKey: Keys.translationProvider) }
    }

    @Published public var translationEndpoints: [String: String] {
        didSet { defaults.set(translationEndpoints, forKey: Keys.translationEndpoints) }
    }

    @Published public var onlineTranslationModel: String {
        didSet { defaults.set(onlineTranslationModel, forKey: Keys.onlineTranslationModel) }
    }

    @Published public var translateTargetLanguage: String {
        didSet { defaults.set(translateTargetLanguage, forKey: Keys.translateTargetLanguage) }
    }

    @Published public var disabledExtensionIDs: Set<ExtensionID> {
        didSet {
            defaults.set(disabledExtensionIDs.map(\.rawValue), forKey: Keys.disabledExtensionIDs)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let desktopURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())

        self.saveDirectoryPath = defaults.string(forKey: Keys.saveDirectoryPath) ?? desktopURL.path
        self.fileNameTemplate = defaults.string(forKey: Keys.fileNameTemplate) ?? "SnipZL_{type}_{yyyy-MM-dd}_{HH-mm-ss}"
        self.imageFormat = ImageExportFormat(rawValue: defaults.string(forKey: Keys.imageFormat) ?? "") ?? .png
        self.jpegQuality = defaults.object(forKey: Keys.jpegQuality) as? Double ?? 0.9
        self.includeWindowShadow = defaults.object(forKey: Keys.includeWindowShadow) as? Bool ?? false
        self.showLoupe = defaults.object(forKey: Keys.showLoupe) as? Bool ?? true
        self.dimensionUnit = DimensionUnit(rawValue: defaults.string(forKey: Keys.dimensionUnit) ?? "") ?? .points
        self.loupeColorFormat = LoupeColorFormat(rawValue: defaults.string(forKey: Keys.loupeColorFormat) ?? "") ?? .hex
        self.rightClickCancelsCapture = defaults.object(forKey: Keys.rightClickCancelsCapture) as? Bool ?? true
        self.maxScrollHeightPoints = defaults.object(forKey: Keys.maxScrollHeightPoints) as? Int ?? 20_000

        if let styleData = defaults.data(forKey: Keys.toolStyles),
           let decoded = try? JSONDecoder().decode([String: ToolStylePreset].self, from: styleData) {
            var mapped: [AnnotationToolKind: ToolStylePreset] = [:]
            for (k, v) in decoded {
                if let kind = AnnotationToolKind(rawValue: k) {
                    mapped[kind] = v
                }
            }
            self.toolStyles = mapped
        } else {
            self.toolStyles = [:]
        }

        self.playSoundFeedback = defaults.object(forKey: Keys.playSoundFeedback) as? Bool ?? true
        self.menuBarIconStyle = MenuBarIconStyle(rawValue: defaults.string(forKey: Keys.menuBarIconStyle) ?? "") ?? .viewfinder
        self.completionNoticeStyle = CompletionNoticeStyle(rawValue: defaults.string(forKey: Keys.completionNoticeStyle) ?? "") ?? .toastHUD

        self.recordingFrameRate = RecordingFrameRate(rawValue: defaults.integer(forKey: Keys.recordingFrameRate)) ?? .fps60
        self.recordingCodec = RecordingCodec(rawValue: defaults.string(forKey: Keys.recordingCodec) ?? "") ?? .h264
        self.recordingContainer = RecordingContainer(rawValue: defaults.string(forKey: Keys.recordingContainer) ?? "") ?? .mp4
        self.recordingShowsCursor = defaults.object(forKey: Keys.recordingShowsCursor) as? Bool ?? true
        self.recordingCountdown = defaults.object(forKey: Keys.recordingCountdown) as? Int ?? 3

        if let audioData = defaults.data(forKey: Keys.recordingAudio),
           let decoded = try? JSONDecoder().decode(AudioCaptureSelection.self, from: audioData) {
            self.recordingAudio = decoded
        } else {
            self.recordingAudio = AudioCaptureSelection()
        }

        self.postRecordingAction = PostRecordingAction(rawValue: defaults.string(forKey: Keys.postRecordingAction) ?? "") ?? .openTrimmer
        if let regionData = defaults.data(forKey: Keys.lastRecordingRegion),
           let decodedRegion = try? JSONDecoder().decode(SavedRecordingRegion.self, from: regionData) {
            self.lastRecordingRegion = decodedRegion
        } else {
            self.lastRecordingRegion = nil
        }

        let savedManifestURL = defaults.string(forKey: Keys.extensionManifestURL)
        let oldDefault = "https://github.com/lfzl000/snip_zl/releases/latest/download/extensions-manifest.json"
        self.extensionManifestURL = savedManifestURL == oldDefault ? "" : (savedManifestURL ?? "")
        self.ocrAutoCloseAfterCopy = defaults.object(forKey: Keys.ocrAutoCloseAfterCopy) as? Bool ?? true
        self.ocrRecognitionLanguages = defaults.stringArray(forKey: Keys.ocrRecognitionLanguages)
            ?? ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        self.translationProvider = defaults.string(forKey: Keys.translationProvider)
            .flatMap(TranslationProvider.init(rawValue:)) ?? .offline
        self.translationEndpoints = defaults.dictionary(forKey: Keys.translationEndpoints) as? [String: String] ?? [:]
        self.onlineTranslationModel = defaults.string(forKey: Keys.onlineTranslationModel) ?? "gpt-4o-mini"
        self.translateTargetLanguage = defaults.string(forKey: Keys.translateTargetLanguage) ?? "zh-Hans"

        let disabledRaw = defaults.stringArray(forKey: Keys.disabledExtensionIDs) ?? []
        self.disabledExtensionIDs = Set(disabledRaw.compactMap(ExtensionID.init(rawValue:)))
    }

    public func style(for tool: AnnotationToolKind) -> ToolStylePreset {
        if let preset = toolStyles[tool] { return preset }
        return tool == .highlighter ? ToolStylePreset(color: .yellow) : ToolStylePreset()
    }

    public func updateStyle(for tool: AnnotationToolKind, mutate: (inout ToolStylePreset) -> Void) {
        var preset = style(for: tool)
        mutate(&preset)
        toolStyles[tool] = preset
    }

    public func isExtensionEnabled(_ id: ExtensionID) -> Bool {
        !disabledExtensionIDs.contains(id)
    }

    public func setExtensionEnabled(_ id: ExtensionID, enabled: Bool) {
        if enabled {
            disabledExtensionIDs.remove(id)
        } else {
            disabledExtensionIDs.insert(id)
        }
    }

    /// Generates an output file name from the configured naming template.
    public func makeFileName(type: String, fileExtension: String, date: Date = Date()) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let datePart = dateFormatter.string(from: date)

        dateFormatter.dateFormat = "HH-mm-ss"
        let timePart = dateFormatter.string(from: date)

        let stem = fileNameTemplate
            .replacingOccurrences(of: "{type}", with: type)
            .replacingOccurrences(of: "{yyyy-MM-dd}", with: datePart)
            .replacingOccurrences(of: "{HH-mm-ss}", with: timePart)

        return "\(stem).\(fileExtension)"
    }
}
