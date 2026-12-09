import CoreGraphics
import Testing
import OpenFlowCore

@Suite struct MiddleMouseHotkeyTests {
    private func mouse(_ type: CGEventType, button: CGMouseButton = .center) -> CGEvent {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button)!
    }

    private func fn(down: Bool) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 63, keyDown: true)!
        event.flags = down ? .maskSecondaryFn : []
        return event
    }

    @Test func middleClickIgnoredWhenOff() {
        let manager = HotkeyManager()
        var downs = 0
        manager.onHotkeyDown = { downs += 1 }
        #expect(!manager.handle(mouse(.otherMouseDown), type: .otherMouseDown))
        #expect(downs == 0)
    }

    @Test func middleClickDownAndUpFireHotkeyAndSwallow() {
        let manager = HotkeyManager()
        manager.middleMouseEnabled = true
        var downs = 0
        var ups = 0
        manager.onHotkeyDown = { downs += 1 }
        manager.onHotkeyUp = { _ in ups += 1 }
        #expect(manager.handle(mouse(.otherMouseDown), type: .otherMouseDown))
        #expect(downs == 1 && ups == 0)
        #expect(manager.handle(mouse(.otherMouseUp), type: .otherMouseUp))
        #expect(downs == 1 && ups == 1)
    }

    @Test func otherButtonsPassThrough() {
        let manager = HotkeyManager()
        manager.middleMouseEnabled = true
        var downs = 0
        manager.onHotkeyDown = { downs += 1 }
        // Button 3 (back button) is not the scroll wheel.
        let back = mouse(.otherMouseDown, button: CGMouseButton(rawValue: 3)!)
        #expect(!manager.handle(back, type: .otherMouseDown))
        #expect(downs == 0)
    }

    @Test func keyboardKeyStillWorksAlongside() {
        let manager = HotkeyManager()
        manager.middleMouseEnabled = true
        var downs = 0
        var ups = 0
        manager.onHotkeyDown = { downs += 1 }
        manager.onHotkeyUp = { _ in ups += 1 }
        _ = manager.handle(fn(down: true), type: .flagsChanged)
        _ = manager.handle(fn(down: false), type: .flagsChanged)
        #expect(downs == 1 && ups == 1)
    }

    @Test func keyReleaseDoesNotEndMiddlePress() {
        let manager = HotkeyManager()
        manager.middleMouseEnabled = true
        var downs = 0
        var ups = 0
        manager.onHotkeyDown = { downs += 1 }
        manager.onHotkeyUp = { _ in ups += 1 }
        _ = manager.handle(mouse(.otherMouseDown), type: .otherMouseDown)
        _ = manager.handle(fn(down: true), type: .flagsChanged)
        _ = manager.handle(fn(down: false), type: .flagsChanged)
        #expect(downs == 1 && ups == 0) // press still owned by the mouse
        _ = manager.handle(mouse(.otherMouseUp), type: .otherMouseUp)
        #expect(ups == 1)
    }

    @Test func middleClickDuringKeyHoldIsSwallowedButDoesNotRestart() {
        let manager = HotkeyManager()
        manager.middleMouseEnabled = true
        var downs = 0
        var ups = 0
        manager.onHotkeyDown = { downs += 1 }
        manager.onHotkeyUp = { _ in ups += 1 }
        _ = manager.handle(fn(down: true), type: .flagsChanged)
        #expect(manager.handle(mouse(.otherMouseDown), type: .otherMouseDown))
        #expect(manager.handle(mouse(.otherMouseUp), type: .otherMouseUp))
        #expect(downs == 1 && ups == 0) // key press unaffected
        _ = manager.handle(fn(down: false), type: .flagsChanged)
        #expect(ups == 1)
    }
}
