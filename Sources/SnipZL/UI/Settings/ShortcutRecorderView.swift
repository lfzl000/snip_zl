import AppKit
import Carbon
import SnipZLCore
import SwiftUI

/// Interactive macOS shortcut recorder button supporting live modifier capture, Esc cancel, and Delete clear.
struct ShortcutRecorderButton: View {
    let combo: KeyCombo?
    let onRecord: (KeyCombo?) -> Void

    @State private var isRecording = false
    @State private var eventMonitor: Any?

    var body: some View {
        HStack(spacing: 4) {
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                Text(buttonLabel)
                    .font(.system(.body, design: .monospaced))
                    .frame(minWidth: 112)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isRecording ? Color.accentColor.opacity(0.18) : Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isRecording ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isRecording ? 1.5 : 1)
                    )
            }
            .buttonStyle(.plain)

            if combo != nil && !isRecording {
                Button {
                    onRecord(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除快捷键")
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private var buttonLabel: String {
        if isRecording {
            return "请按下组合键…"
        }
        return combo?.displayString ?? "点击录制"
    }

    private func startRecording() {
        stopRecording()
        isRecording = true

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = UInt32(event.keyCode)

            // Ignore standalone modifier key presses
            if Self.modifierOnlyKeyCodes.contains(keyCode) {
                return nil
            }

            let rawModifiers = event.modifierFlags.intersection([.control, .option, .shift, .command])
            let modifiers = HotkeyModifiers.fromCGEventFlagsRaw(UInt64(rawModifiers.rawValue))

            // Bare Escape cancels recording mode
            if keyCode == UInt32(kVK_Escape) && modifiers.isEmpty {
                stopRecording()
                return nil
            }

            // Bare Delete / Backspace clears current shortcut
            if (keyCode == UInt32(kVK_Delete) || keyCode == UInt32(kVK_ForwardDelete)) && modifiers.isEmpty {
                stopRecording()
                onRecord(nil)
                return nil
            }

            let recorded = KeyCombo(keyCode: keyCode, modifiers: modifiers)
            stopRecording()
            onRecord(recorded)
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    private static let modifierOnlyKeyCodes: Set<UInt32> = [
        UInt32(kVK_Command), UInt32(kVK_RightCommand),
        UInt32(kVK_Shift), UInt32(kVK_RightShift),
        UInt32(kVK_Option), UInt32(kVK_RightOption),
        UInt32(kVK_Control), UInt32(kVK_RightControl),
        UInt32(kVK_CapsLock), UInt32(kVK_Function)
    ]
}
