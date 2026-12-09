import CoreGraphics
import Foundation

/// The dictation hotkeys OpenFlow supports natively through its event tap.
/// fn is the Wispr Flow default; the others are common "spare" keys that
/// don't collide with typing.
public enum DictationHotkey: String, Codable, CaseIterable, Sendable {
    case fn
    case rightCommand
    case rightOption
    case f19

    public var displayName: String {
        switch self {
        case .fn: return "fn (Globe)"
        case .rightCommand: return "Right ⌘"
        case .rightOption: return "Right ⌥"
        case .f19: return "F19"
        }
    }

    /// Virtual key code carried in the CGEvent.
    var keyCode: Int64 {
        switch self {
        case .fn: return 63           // kVK_Function
        case .rightCommand: return 54 // kVK_RightCommand
        case .rightOption: return 61  // kVK_RightOption
        case .f19: return 80          // kVK_F19
        }
    }

    /// Whether the key arrives as a `.flagsChanged` (modifier) event.
    var isModifier: Bool {
        switch self {
        case .fn, .rightCommand, .rightOption: return true
        case .f19: return false
        }
    }

    var modifierFlag: CGEventFlags? {
        switch self {
        case .fn: return .maskSecondaryFn
        case .rightCommand: return .maskCommand
        case .rightOption: return .maskAlternate
        case .f19: return nil
        }
    }
}

/// Global chord that reads the current selection aloud. Works in every app,
/// including Electron ones (VS Code, Slack, Discord) whose custom context
/// menus never show the macOS Services item.
public enum ReadAloudHotkey: String, Codable, CaseIterable, Sendable {
    case controlOptionR
    case controlOptionS
    case f18
    case off

    public var displayName: String {
        switch self {
        case .controlOptionR: return "⌃⌥R"
        case .controlOptionS: return "⌃⌥S"
        case .f18: return "F18"
        case .off: return "Off"
        }
    }

    var keyCode: Int64? {
        switch self {
        case .controlOptionR: return 15 // kVK_ANSI_R
        case .controlOptionS: return 1  // kVK_ANSI_S
        case .f18: return 79            // kVK_F18
        case .off: return nil
        }
    }

    /// Modifiers that must all be held; ⌘ and ⇧ must not be.
    var requiredFlags: CGEventFlags {
        switch self {
        case .controlOptionR, .controlOptionS: return [.maskControl, .maskAlternate]
        case .f18, .off: return []
        }
    }

    public func matches(keyCode: Int64, flags: CGEventFlags) -> Bool {
        guard let expected = self.keyCode, keyCode == expected else { return false }
        let relevant: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
        return flags.intersection(relevant) == requiredFlags
    }
}

/// Turns raw tap events into semantic hotkey-down / hotkey-up / esc signals.
public final class HotkeyManager {
    public var hotkey: DictationHotkey = .fn
    /// Also start dictation with the middle mouse button (scroll wheel click).
    /// Works next to `hotkey`. While on, the middle click is swallowed so the
    /// app under the pointer does not see it.
    public var middleMouseEnabled = false
    public var readAloudHotkey: ReadAloudHotkey = .controlOptionR
    /// Read Aloud chord pressed (main thread). The keystroke is swallowed.
    public var onReadAloudHotkey: (() -> Void)?

    /// Called on hotkey press (main thread — the tap runs on the main run loop).
    public var onHotkeyDown: (() -> Void)?
    /// Called on hotkey release with the held duration.
    public var onHotkeyUp: ((TimeInterval) -> Void)?
    /// Esc pressed. Return true to swallow the keystroke (only honored when the
    /// tap is swallow-capable); return false to let it through to the app.
    public var onEsc: (() -> Bool)?

    private let tap = EventTap()
    private var pressedAt: Date?
    /// The middle button is down and its press was swallowed.
    private var middleDown = false
    /// The current press started with the middle button (not the keyboard key).
    private var middleOwnsPress = false
    /// CGEvent mouse button number of the scroll wheel click.
    private static let middleButton: Int64 = 2

    public init() {
        tap.handler = { [weak self] event, type in
            self?.handle(event, type: type) ?? false
        }
    }

    /// Starts listening. Returns false when the tap can't be created
    /// (permissions missing).
    @discardableResult
    public func start() -> Bool {
        tap.start(swallowCapable: true)
    }

    public func stop() {
        tap.stop()
    }

    public var isRunning: Bool { tap.isRunning }
    public var canSwallowEvents: Bool { !tap.isListenOnly }

    /// The tap callback. Public so tests can feed it synthetic events.
    public func handle(_ event: CGEvent, type: CGEventType) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        switch type {
        case .flagsChanged where hotkey.isModifier && keyCode == hotkey.keyCode:
            guard let flag = hotkey.modifierFlag else { return false }
            let isDown = event.flags.contains(flag)
            if isDown, pressedAt == nil {
                pressedAt = Date()
                onHotkeyDown?()
            } else if !isDown, !middleOwnsPress, let started = pressedAt {
                pressedAt = nil
                onHotkeyUp?(Date().timeIntervalSince(started))
            }
            // Never swallow flagsChanged: other apps need consistent modifier state.
            return false

        case .keyDown where !hotkey.isModifier && keyCode == hotkey.keyCode:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !isRepeat, pressedAt == nil {
                pressedAt = Date()
                onHotkeyDown?()
            }
            return true // swallow the dedicated dictation key

        case .keyUp where !hotkey.isModifier && keyCode == hotkey.keyCode:
            if !middleOwnsPress, let started = pressedAt {
                pressedAt = nil
                onHotkeyUp?(Date().timeIntervalSince(started))
            }
            return true

        case .otherMouseDown where middleMouseEnabled
            && event.getIntegerValueField(.mouseEventButtonNumber) == Self.middleButton:
            guard !middleDown else { return true }
            middleDown = true
            if pressedAt == nil {
                pressedAt = Date()
                middleOwnsPress = true
                onHotkeyDown?()
            }
            return true // swallow: no middle click reaches the app

        case .otherMouseUp where middleDown
            && event.getIntegerValueField(.mouseEventButtonNumber) == Self.middleButton:
            middleDown = false
            if middleOwnsPress, let started = pressedAt {
                middleOwnsPress = false
                pressedAt = nil
                onHotkeyUp?(Date().timeIntervalSince(started))
            }
            return true

        case .keyDown where readAloudHotkey.matches(keyCode: keyCode, flags: event.flags):
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !isRepeat { onReadAloudHotkey?() }
            return true

        case .keyDown where keyCode == 53: // kVK_Escape
            return onEsc?() ?? false

        default:
            return false
        }
    }
}
