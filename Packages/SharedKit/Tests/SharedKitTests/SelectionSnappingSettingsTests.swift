import CapsoTestSupport
import SharedKit
import Testing

@Suite("Selection snapping settings")
struct SelectionSnappingSettingsTests {
    @Test("Missing or unknown modes default to windows and content", arguments: [nil, "unknown"])
    func defaultsToWindowsAndContent(stored: String?) throws {
        try withIsolatedUserDefaults(prefix: "test.selectionSnapping.default") { defaults in
            defaults.set(stored, forKey: "selectionSnapping")
            #expect(AppSettings(defaults: defaults).selectionSnapping == .windowsAndContent)
        }
    }

    @Test("Each selection snapping mode survives a settings reload")
    func persistsModeChanges() throws {
        try withIsolatedAppSettings(prefix: "test.selectionSnapping.persist") { settings, defaults in
            for mode in SelectionSnappingMode.allCases {
                settings.selectionSnapping = mode
                #expect(AppSettings(defaults: defaults).selectionSnapping == mode)
            }
        }
    }
}
