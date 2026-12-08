import Carbon
import Foundation

/// A single currently enabled macOS system shortcut discovered dynamically.
public struct SystemSymbolicHotKey: Sendable, Equatable {
    public let combo: KeyCombo
    public let label: String

    public init(combo: KeyCombo, label: String) {
        self.combo = combo
        self.label = label
    }
}

/// Abstraction over macOS `CopySymbolicHotKeys` to enable deterministic unit tests.
public protocol SystemHotKeyProviding: Sendable {
    func enabledSystemHotKeys() -> [SystemSymbolicHotKey]
}

/// L2 Detector: Dynamically queries macOS enabled system shortcuts via Carbon `CopySymbolicHotKeys`.
public struct SymbolicHotKeyInspector: SystemHotKeyProviding, Sendable {
    public init() {}

    public func enabledSystemHotKeys() -> [SystemSymbolicHotKey] {
        var unmanagedArray: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&unmanagedArray)
        guard status == noErr, let cfArray = unmanagedArray?.takeRetainedValue() else {
            return []
        }

        guard let entries = cfArray as? [[String: Any]] else {
            return []
        }

        let enabledKey = kHISymbolicHotKeyEnabled as String
        let codeKey = kHISymbolicHotKeyCode as String
        let modifiersKey = kHISymbolicHotKeyModifiers as String

        var result: [SystemSymbolicHotKey] = []
        result.reserveCapacity(entries.count)

        for entry in entries {
            guard let isEnabled = entry[enabledKey] as? Bool, isEnabled,
                  let rawCode = entry[codeKey] as? Int,
                  let rawModifiers = entry[modifiersKey] as? Int,
                  rawCode >= 0 else {
                continue
            }

            let modifiers = HotkeyModifiers.fromCGEventFlagsRaw(UInt64(bitPattern: Int64(rawModifiers)))
            let combo = KeyCombo(keyCode: UInt32(rawCode), modifiers: modifiers)
            let label = Self.knownSystemLabel(for: combo) ?? "macOS 系统已启用的快捷键"
            result.append(SystemSymbolicHotKey(combo: combo, label: label))
        }

        return result
    }

    /// Friendly labels for well-known macOS default symbolic shortcuts.
    public static func knownSystemLabel(for combo: KeyCombo) -> String? {
        knownLabels[combo]
    }

    private static let knownLabels: [KeyCombo: String] = [
        KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]): "macOS 系统「截取整个屏幕」",
        KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift, .control]): "macOS 系统「截屏并复制到剪贴板」",
        KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift]): "macOS 系统「截取所选区域」",
        KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift, .control]): "macOS 系统「截取所选区域到剪贴板」",
        KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: [.command, .shift]): "macOS 系统「截屏与录制选项」",
        KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.command]): "macOS Spotlight 聚焦搜索",
        KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.command, .option]): "Finder 搜索窗口",
        KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.control]): "macOS 切换输入法",
        KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.control, .option]): "macOS 选择下一个输入源",
        KeyCombo(keyCode: UInt32(kVK_UpArrow), modifiers: [.control]): "调度中心（Mission Control）",
        KeyCombo(keyCode: UInt32(kVK_DownArrow), modifiers: [.control]): "应用程序窗口",
        KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: [.control]): "向左切换桌面空间",
        KeyCombo(keyCode: UInt32(kVK_RightArrow), modifiers: [.control]): "向右切换桌面空间",
        KeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: [.command, .control]): "查询词典"
    ]
}
