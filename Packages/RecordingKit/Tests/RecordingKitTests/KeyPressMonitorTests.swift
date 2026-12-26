import AppKit
import Testing
@testable import RecordingKit

@Suite("KeyPressMonitor generation guard")
struct KeyPressMonitorTests {
    private func makeKeyEvent(
        type: NSEvent.EventType = .keyDown,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = "a",
        isARepeat: Bool = false,
        keyCode: UInt16 = 0
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isARepeat,
            keyCode: keyCode
        ))
    }

    @Test("drops stale generation key events and ignores events after stop")
    @MainActor
    func generationGuardFiltersStaleEvents() throws {
        final class Box: @unchecked Sendable {
            var values: [String] = []
        }
        let monitor = KeyPressMonitor()
        let emitted = Box()
        monitor.onKeyDisplayDetailed = { label, _ in
            emitted.values.append(label)
        }

        monitor.start()
        let firstGen: UInt64 = 1
        defer { monitor.stop() }

        let keyEvent = try makeKeyEvent()

        // Stale generation is dropped.
        monitor.emit(from: keyEvent, generation: firstGen &- 1)
        #expect(emitted.values.isEmpty)

        // Matching generation is delivered.
        monitor.emit(from: keyEvent, generation: firstGen)
        #expect(emitted.values.count == 1)

        // After stop, previous generation is dropped.
        monitor.stop()
        monitor.emit(from: keyEvent, generation: firstGen)
        #expect(emitted.values.count == 1)
    }

    @Test("drops non-keyDown events and key-repeat events")
    @MainActor
    func filtersNonKeyDownAndKeyRepeatEvents() throws {
        final class Box: @unchecked Sendable {
            var values: [String] = []
        }
        let monitor = KeyPressMonitor()
        let emitted = Box()
        monitor.onKeyDisplayDetailed = { label, _ in
            emitted.values.append(label)
        }

        monitor.start()
        let activeGen: UInt64 = 1
        defer { monitor.stop() }

        let flagsChangedEvent = try makeKeyEvent(type: .flagsChanged, modifiers: [.command], characters: "", keyCode: 55)
        let keyUpEvent = try makeKeyEvent(type: .keyUp)
        let repeatKeyDownEvent = try makeKeyEvent(isARepeat: true)

        monitor.emit(from: flagsChangedEvent, generation: activeGen)
        monitor.emit(from: keyUpEvent, generation: activeGen)
        monitor.emit(from: repeatKeyDownEvent, generation: activeGen)
        #expect(emitted.values.isEmpty)

        // Confirm a normal non-repeat .keyDown still emits on the same generation.
        let normalKeyDown = try makeKeyEvent()
        monitor.emit(from: normalKeyDown, generation: activeGen)
        #expect(emitted.values.count == 1)
    }
}
