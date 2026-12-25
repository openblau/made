import AppKit
import GhosttyKit

enum GhosttyScrollModifiers {
    /// `ghostty_input_scroll_mods_t` is a packed byte, not a keyboard-modifier
    /// bitset. Bit 0 marks pixel-precise input and bits 1...3 contain momentum.
    static func packedValue(precision: Bool, momentumPhase: NSEvent.Phase) -> Int32 {
        let momentum: Int32 = switch momentumPhase {
        case .began: Int32(GHOSTTY_MOUSE_MOMENTUM_BEGAN.rawValue)
        case .stationary: Int32(GHOSTTY_MOUSE_MOMENTUM_STATIONARY.rawValue)
        case .changed: Int32(GHOSTTY_MOUSE_MOMENTUM_CHANGED.rawValue)
        case .ended: Int32(GHOSTTY_MOUSE_MOMENTUM_ENDED.rawValue)
        case .cancelled: Int32(GHOSTTY_MOUSE_MOMENTUM_CANCELLED.rawValue)
        case .mayBegin: Int32(GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN.rawValue)
        default: Int32(GHOSTTY_MOUSE_MOMENTUM_NONE.rawValue)
        }

        return (precision ? 1 : 0) | (momentum << 1)
    }
}

enum GhosttyCapturedMouseSelectionPolicy {
    static let dragThreshold: Double = 3.0

    static func shouldDeferPress(
        isMouseCaptured: Bool,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        isMouseCaptured && !modifierFlags.contains(.shift)
    }

    static func shouldBeginSelection(clickCount: Int, dragDistance: Double) -> Bool {
        clickCount > 1 || dragDistance >= dragThreshold
    }

    static func selectionModifiers(from modifiers: ghostty_input_mods_e) -> ghostty_input_mods_e {
        ghostty_input_mods_e(rawValue: modifiers.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
    }
}
