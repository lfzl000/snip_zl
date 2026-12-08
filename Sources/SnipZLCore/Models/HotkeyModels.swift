import Carbon
import Foundation

/// All user-configurable global hotkey actions defined in PRD §4.2.
public enum HotkeyAction: String, Codable, Sendable, CaseIterable, Identifiable {
    case captureArea
    case scrollCapture
    case toggleRecording
    case pauseRecording
    case quickOCR
    case quickTranslate

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .captureArea: return "区域 / 窗口截图"
        case .scrollCapture: return "滚动截图"
        case .toggleRecording: return "录屏（开始选区 / 停止）"
        case .pauseRecording: return "暂停 / 继续录屏"
        case .quickOCR: return "快捷文字提取（OCR）"
        case .quickTranslate: return "快捷截图翻译"
        }
    }

    public var subtitle: String {
        switch self {
        case .captureArea: return "冻结屏幕并进入框选 / 智能窗口选择"
        case .scrollCapture: return "手动滚动捕获长图（免辅助功能权限）"
        case .toggleRecording: return "待机时唤醒录屏选区；录制中按下可停止"
        case .pauseRecording: return "仅在录屏会话进行期间临时激活，平时不占用热键"
        case .quickOCR: return "按需扩展功能：框选后直接提取文字"
        case .quickTranslate: return "按需扩展功能：框选后自动 OCR 并翻译"
        }
    }

    /// Whether this hotkey should only be registered dynamically during an active recording session.
    public var isRecordingSessionScoped: Bool {
        self == .pauseRecording
    }

    /// Associated on-demand downloadable extension if this is a non-core feature.
    public var requiredExtension: ExtensionID? {
        switch self {
        case .quickOCR: return .ocr
        case .quickTranslate: return .translate
        default: return nil
        }
    }

    /// Stable numeric ID for Carbon `EventHotKeyID.id`.
    public var carbonHotKeyID: UInt32 {
        switch self {
        case .captureArea: return 1
        case .scrollCapture: return 2
        case .toggleRecording: return 3
        case .pauseRecording: return 4
        case .quickOCR: return 5
        case .quickTranslate: return 6
        }
    }

    /// Recommended default shortcut avoiding macOS system `⌘⇧3/4/5` and common editing chords.
    public var defaultCombo: KeyCombo? {
        switch self {
        case .captureArea:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: .option)
        case .scrollCapture:
            return nil
        case .toggleRecording:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: .option)
        case .pauseRecording:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: [.option, .shift])
        case .quickOCR:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: .option)
        case .quickTranslate:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_T), modifiers: .option)
        }
    }

    public static var defaultBindings: [HotkeyAction: KeyCombo] {
        var result: [HotkeyAction: KeyCombo] = [:]
        for action in Self.allCases {
            if let combo = action.defaultCombo {
                result[action] = combo
            }
        }
        return result
    }
}

/// Normalized modifier flags decoupled from AppKit for pure Swift concurrency & persistence.
public struct HotkeyModifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let control = HotkeyModifiers(rawValue: 1 << 0)
    public static let option = HotkeyModifiers(rawValue: 1 << 1)
    public static let shift = HotkeyModifiers(rawValue: 1 << 2)
    public static let command = HotkeyModifiers(rawValue: 1 << 3)

    /// Carbon `RegisterEventHotKey` modifier mask.
    public var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.control) { flags |= UInt32(controlKey) }
        if contains(.option) { flags |= UInt32(optionKey) }
        if contains(.shift) { flags |= UInt32(shiftKey) }
        if contains(.command) { flags |= UInt32(cmdKey) }
        return flags
    }

    /// Parses modifier flags in `NSEvent.ModifierFlags` / `CGEventFlags` / `CopySymbolicHotKeys` bit layout.
    public static func fromCGEventFlagsRaw(_ rawFlags: UInt64) -> HotkeyModifiers {
        var modifiers: HotkeyModifiers = []
        if (rawFlags & UInt64(CGEventFlags.maskControl.rawValue)) != 0 { modifiers.insert(.control) }
        if (rawFlags & UInt64(CGEventFlags.maskAlternate.rawValue)) != 0 { modifiers.insert(.option) }
        if (rawFlags & UInt64(CGEventFlags.maskShift.rawValue)) != 0 { modifiers.insert(.shift) }
        if (rawFlags & UInt64(CGEventFlags.maskCommand.rawValue)) != 0 { modifiers.insert(.command) }
        return modifiers
    }

    /// Canonical macOS symbol order: ⌃ ⌥ ⇧ ⌘
    public var displaySymbols: String {
        var s = ""
        if contains(.control) { s += "⌃" }
        if contains(.option) { s += "⌥" }
        if contains(.shift) { s += "⇧" }
        if contains(.command) { s += "⌘" }
        return s
    }
}

/// A keyboard shortcut combination (virtual key code + normalized modifiers).
public struct KeyCombo: Codable, Sendable, Equatable, Hashable {
    public let keyCode: UInt32
    public let modifiers: HotkeyModifiers

    public init(keyCode: UInt32, modifiers: HotkeyModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var isFunctionKey: Bool {
        Self.functionKeyCodes.contains(keyCode)
    }

    public var keyDisplayName: String {
        Self.keyNameTable[keyCode] ?? "Key(\(keyCode))"
    }

    public var displayString: String {
        "\(modifiers.displaySymbols)\(keyDisplayName)"
    }

    private static let functionKeyCodes: Set<UInt32> = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
        UInt32(kVK_F13), UInt32(kVK_F14), UInt32(kVK_F15), UInt32(kVK_F16),
        UInt32(kVK_F17), UInt32(kVK_F18), UInt32(kVK_F19)
    ]

    private static let keyNameTable: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
        UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
        UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
        UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
        UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
        UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
        UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",

        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
        UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
        UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
        UInt32(kVK_ANSI_9): "9",

        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Semicolon): ";",
        UInt32(kVK_ANSI_Quote): "'", UInt32(kVK_ANSI_Comma): ",",
        UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`",

        UInt32(kVK_Space): "Space", UInt32(kVK_Return): "↩",
        UInt32(kVK_Tab): "⇥", UInt32(kVK_Delete): "⌫",
        UInt32(kVK_ForwardDelete): "⌦", UInt32(kVK_Escape): "⎋",
        UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_Home): "↖", UInt32(kVK_End): "↘",
        UInt32(kVK_PageUp): "⇞", UInt32(kVK_PageDown): "⇟",

        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3",
        UInt32(kVK_F4): "F4", UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6",
        UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8", UInt32(kVK_F9): "F9",
        UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15",
        UInt32(kVK_F16): "F16", UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18",
        UInt32(kVK_F19): "F19"
    ]
}

/// Severity grade for 4-level hotkey conflict detection.
public enum HotkeyConflictLevel: Int, Sendable, Equatable, Comparable {
    case none = 0
    case warning = 1
    case blocking = 2

    public static func < (lhs: HotkeyConflictLevel, rhs: HotkeyConflictLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum HotkeyConflictSource: String, Sendable, Equatable {
    case invalidCombination
    case inAppDuplicate
    case systemSymbolicHotKey
    case commonApplicationShortcut
    case externalRegistrationFailure
}

public struct HotkeyConflictIssue: Sendable, Equatable, Identifiable {
    public let id: String
    public let source: HotkeyConflictSource
    public let level: HotkeyConflictLevel
    public let title: String
    public let detail: String
    public let conflictingAction: HotkeyAction?

    public init(
        source: HotkeyConflictSource,
        level: HotkeyConflictLevel,
        title: String,
        detail: String,
        conflictingAction: HotkeyAction? = nil
    ) {
        self.id = "\(source.rawValue):\(title):\(conflictingAction?.rawValue ?? "")"
        self.source = source
        self.level = level
        self.title = title
        self.detail = detail
        self.conflictingAction = conflictingAction
    }
}

/// Live health badge for each configured hotkey action in Settings.
public enum HotkeyRegistrationStatus: Sendable, Equatable {
    case unbound
    case standbySessionScoped(warnings: [HotkeyConflictIssue])
    case active(warnings: [HotkeyConflictIssue])
    case conflictFailed(HotkeyConflictIssue)

    public var severity: HotkeyConflictLevel {
        switch self {
        case .unbound:
            return .none
        case .standbySessionScoped(let warnings), .active(let warnings):
            return warnings.isEmpty ? .none : .warning
        case .conflictFailed:
            return .blocking
        }
    }

    public var summaryText: String {
        switch self {
        case .unbound:
            return "未绑定"
        case .standbySessionScoped(let warnings):
            return warnings.isEmpty ? "录屏时激活" : "潜在冲突（录屏时激活）"
        case .active(let warnings):
            return warnings.isEmpty ? "已生效" : "存在潜在冲突"
        case .conflictFailed:
            return "注册失败（已被占用）"
        }
    }

    public var issues: [HotkeyConflictIssue] {
        switch self {
        case .unbound:
            return []
        case .standbySessionScoped(let warnings), .active(let warnings):
            return warnings
        case .conflictFailed(let issue):
            return [issue]
        }
    }
}
