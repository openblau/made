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

func eventModifierFlags(mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
    var flags = NSEvent.ModifierFlags()
    if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
    if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
    if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
    if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
    return flags
}

func ghosttyMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
    var mods: UInt32 = GHOSTTY_MODS_NONE.rawValue
    let rawFlags = flags.rawValue

    if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
    if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
    if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
    if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
    if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }

    if flags.contains(.shift), rawFlags & UInt(NX_DEVICERSHIFTKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue
    }
    if flags.contains(.control), rawFlags & UInt(NX_DEVICERCTLKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue
    }
    if flags.contains(.option), rawFlags & UInt(NX_DEVICERALTKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue
    }
    if flags.contains(.command), rawFlags & UInt(NX_DEVICERCMDKEYMASK) != 0 {
        mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue
    }

    return ghostty_input_mods_e(rawValue: mods)
}

extension NSEvent {
    func ghosttyKeyEvent(
        _ action: ghostty_input_action_e,
        translationMods: NSEvent.ModifierFlags? = nil
    ) -> ghostty_input_key_s {
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(keyCode)
        key.text = nil
        key.composing = false

        key.mods = ghosttyMods(modifierFlags)
        key.consumed_mods = ghosttyMods((translationMods ?? modifierFlags).subtracting([.control, .command]))

        if type == .keyDown || type == .keyUp,
           let chars = characters(byApplyingModifiers: []),
           let codepoint = chars.unicodeScalars.first {
            key.unshifted_codepoint = codepoint.value
        } else {
            key.unshifted_codepoint = 0
        }

        return key
    }

    var ghosttyCharacters: String? {
        guard let characters else { return nil }

        if characters.count == 1,
           let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 {
                return self.characters(byApplyingModifiers: modifierFlags.subtracting(.control))
            }

            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF {
                return nil
            }
        }

        return characters
    }
}
