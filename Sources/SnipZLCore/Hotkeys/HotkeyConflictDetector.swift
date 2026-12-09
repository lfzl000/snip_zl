import Carbon
import Foundation

/// Four-level hotkey conflict detection engine (PRD §4.2.3):
/// - L0: Combination validity & critical reserved system shortcuts
/// - L1: In-app duplicate bindings
/// - L2: Dynamically enabled macOS system shortcuts (`CopySymbolicHotKeys`)
/// - L3: High-frequency common application editing shortcuts
/// - L4: Live `RegisterEventHotKey` probe status translation
public struct HotkeyConflictDetector: Sendable {
    private let systemHotKeyProvider: any SystemHotKeyProviding

    public init(systemHotKeyProvider: any SystemHotKeyProviding = SymbolicHotKeyInspector()) {
        self.systemHotKeyProvider = systemHotKeyProvider
    }

    /// Evaluates L0–L3 conflicts for proposing `combo` on `action` given current `bindings`.
    public func evaluate(
        combo: KeyCombo,
        for action: HotkeyAction,
        existingBindings: [HotkeyAction: KeyCombo]
    ) -> [HotkeyConflictIssue] {
        var issues: [HotkeyConflictIssue] = []

        // L0: Structural validity & critical macOS system keys
        if let invalidIssue = validateStructureAndCriticalKeys(combo) {
            issues.append(invalidIssue)
            return issues
        }

        // L1: In-app duplicates (blocking, UI offers one-click replace)
        for (otherAction, otherCombo) in existingBindings where otherAction != action && otherCombo == combo {
            issues.append(
                HotkeyConflictIssue(
                    source: .inAppDuplicate,
                    level: .blocking,
                    title: "与应用内「\(otherAction.displayName)」冲突",
                    detail: "快捷键 \(combo.displayString) 已分配给「\(otherAction.displayName)」，可选择覆盖替换原绑定。",
                    conflictingAction: otherAction
                )
            )
        }

        // L2: Dynamically enabled macOS symbolic hotkeys
        let systemHotKeys = systemHotKeyProvider.enabledSystemHotKeys()
        if let matchedSystem = systemHotKeys.first(where: { $0.combo == combo }) {
            issues.append(
                HotkeyConflictIssue(
                    source: .systemSymbolicHotKey,
                    level: .warning,
                    title: "与 \(matchedSystem.label) 冲突",
                    detail: "当前 macOS 已启用系统快捷键 \(combo.displayString)（\(matchedSystem.label)），建议更换组合键或在系统设置中关闭该系统快捷键。"
                )
            )
        }

        // L3: High-frequency common editing shortcuts
        if let commonDesc = Self.commonAppShortcuts[combo] {
            issues.append(
                HotkeyConflictIssue(
                    source: .commonApplicationShortcut,
                    level: .warning,
                    title: "与常用通用快捷键「\(commonDesc)」重叠",
                    detail: "将 \(combo.displayString) 设为全局热键会拦截其他软件中的「\(commonDesc)」操作，建议搭配 ⌥ 或 ⌃⇧ 组合。"
                )
            )
        }

        return issues
    }

    /// Translates an L4 Carbon `RegisterEventHotKey` failure code into a clear user-facing issue.
    public func registrationFailureIssue(for combo: KeyCombo, osStatus: OSStatus) -> HotkeyConflictIssue {
        let reason: String
        if osStatus == OSStatus(eventHotKeyExistsErr) {
            reason = "快捷键 \(combo.displayString) 已被系统或其他后台应用（如微信、Raycast、Alfred、Snipaste 等）占用，请更换组合键。"
        } else {
            reason = "系统拒绝注册全局快捷键 \(combo.displayString)（错误码 \(osStatus)），可能已被其他应用占用或受系统策略限制。"
        }
        return HotkeyConflictIssue(
            source: .externalRegistrationFailure,
            level: .blocking,
            title: "已被系统或其他应用占用",
            detail: reason
        )
    }

    private func validateStructureAndCriticalKeys(_ combo: KeyCombo) -> HotkeyConflictIssue? {
        // Disallow bare Escape (used to cancel recording/capture)
        if combo.keyCode == UInt32(kVK_Escape), combo.modifiers.isEmpty {
            return HotkeyConflictIssue(
                source: .invalidCombination,
                level: .blocking,
                title: "不能单独使用 Esc 键",
                detail: "Esc 保留用于取消截屏与录屏，请组合修饰键使用。"
            )
        }

        // Non-function keys must include at least one non-Shift modifier
        if !combo.isFunctionKey {
            if combo.modifiers.isEmpty {
                return HotkeyConflictIssue(
                    source: .invalidCombination,
                    level: .blocking,
                    title: "需要包含修饰键",
                    detail: "普通按键必须搭配 ⌘ / ⌥ / ⌃ 修饰键使用，防止拦截日常打字输入。"
                )
            }
            if combo.modifiers == .shift {
                return HotkeyConflictIssue(
                    source: .invalidCombination,
                    level: .blocking,
                    title: "不能仅使用 ⇧（Shift）+ 普通键",
                    detail: "单独使用 Shift 会干扰大写字母和标点输入，请额外搭配 ⌘ / ⌥ / ⌃。"
                )
            }
        }

        // Critical OS shortcuts that must never be hijacked
        if let criticalName = Self.criticalReservedCombos[combo] {
            return HotkeyConflictIssue(
                source: .invalidCombination,
                level: .blocking,
                title: "系统核心保留快捷键（\(criticalName)）",
                detail: "\(combo.displayString) 为 macOS 核心操作「\(criticalName)」，禁止作为全局热键占用。"
            )
        }

        return nil
    }

    private static let criticalReservedCombos: [KeyCombo: String] = [
        KeyCombo(keyCode: UInt32(kVK_ANSI_Q), modifiers: .command): "退出应用",
        KeyCombo(keyCode: UInt32(kVK_Tab), modifiers: .command): "切换应用",
        KeyCombo(keyCode: UInt32(kVK_Escape), modifiers: [.command, .option]): "强制退出应用",
        KeyCombo(keyCode: UInt32(kVK_ANSI_Q), modifiers: [.command, .control]): "锁定屏幕"
    ]

    private static let commonAppShortcuts: [KeyCombo: String] = [
        KeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: .command): "复制",
        KeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: .command): "粘贴",
        KeyCombo(keyCode: UInt32(kVK_ANSI_X), modifiers: .command): "剪切",
        KeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: .command): "撤销",
        KeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: [.command, .shift]): "重做",
        KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: .command): "全选",
        KeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: .command): "保存",
        KeyCombo(keyCode: UInt32(kVK_ANSI_W), modifiers: .command): "关闭窗口",
        KeyCombo(keyCode: UInt32(kVK_ANSI_N), modifiers: .command): "新建",
        KeyCombo(keyCode: UInt32(kVK_ANSI_F), modifiers: .command): "查找",
        KeyCombo(keyCode: UInt32(kVK_ANSI_P), modifiers: .command): "打印",
        KeyCombo(keyCode: UInt32(kVK_ANSI_T), modifiers: .command): "新建标签页",
        KeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: .command): "刷新 / 运行",
        KeyCombo(keyCode: UInt32(kVK_ANSI_H), modifiers: .command): "隐藏当前应用",
        KeyCombo(keyCode: UInt32(kVK_ANSI_M), modifiers: .command): "最小化窗口",
        KeyCombo(keyCode: UInt32(kVK_Space), modifiers: .command): "聚焦搜索 / 启动器"
    ]
}
