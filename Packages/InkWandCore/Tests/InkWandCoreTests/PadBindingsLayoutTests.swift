import Foundation
import XCTest
@testable import InkWandCore

final class PadBindingsLayoutTests: XCTestCase {
    // MARK: - Layout tables

    func testGermanDefaultsMatchKritaShortcutsOnQwertz() {
        let map = PadBindingMap.default(for: .de)

        XCTAssertEqual(map.layout, .de)
        XCTAssertEqual(map.binding(for: .undo), KeyStroke(keyCodes: [29, 21]))
        XCTAssertEqual(map.binding(for: .redo), KeyStroke(keyCodes: [29, 42, 21]))
        XCTAssertEqual(map.binding(for: .brushSmaller), KeyStroke(keyCodes: [100, 9]))
        XCTAssertEqual(map.binding(for: .brushLarger), KeyStroke(keyCodes: [100, 10]))
        XCTAssertEqual(map.binding(for: .opacityLower), KeyStroke(keyCodes: [23]))
        XCTAssertEqual(map.binding(for: .opacityHigher), KeyStroke(keyCodes: [24]))
        XCTAssertEqual(map.binding(for: .panBegan), KeyStroke(keyCodes: [57], hold: true))
        XCTAssertEqual(map.binding(for: .panEnded), KeyStroke(keyCodes: [57], hold: true))
    }

    func testUSDefaultsAreUnchanged() {
        let map = PadBindingMap.default(for: .us)

        XCTAssertEqual(map.layout, .us)
        XCTAssertEqual(map.binding(for: .undo), KeyStroke(keyCodes: [29, 44]))
        XCTAssertEqual(map.binding(for: .redo), KeyStroke(keyCodes: [29, 42, 44]))
        XCTAssertEqual(map.binding(for: .brushSmaller), KeyStroke(keyCodes: [26]))
        XCTAssertEqual(map.binding(for: .brushLarger), KeyStroke(keyCodes: [27]))
        XCTAssertEqual(map.binding(for: .opacityLower), KeyStroke(keyCodes: [23]))
        XCTAssertEqual(map.binding(for: .opacityHigher), KeyStroke(keyCodes: [24]))
        XCTAssertEqual(map.binding(for: .panBegan), KeyStroke(keyCodes: [57], hold: true))
        XCTAssertEqual(map.binding(for: .panEnded), KeyStroke(keyCodes: [57], hold: true))

        // The historical default must stay the US map.
        XCTAssertEqual(PadBindingMap.default, map)
    }

    func testGermanKeycodesStayWithinThePadAllowedRange() throws {
        // UInputPadDevice validates against LinuxInput.keyEsc...LinuxInput.keyMicMute (1...248).
        XCTAssertNoThrow(try PadBindingMap.default(for: .de).validating(allowedKeyCodes: 1...248))
        XCTAssertNoThrow(try PadBindingMap.default(for: .us).validating(allowedKeyCodes: 1...248))
    }

    // MARK: - Detection

    func testDetectPrefersExplicitOverride() {
        let layout = KeyboardLayout.detect(
            environment: ["INKWAND_KEYBOARD_LAYOUT": "de", "XKB_DEFAULT_LAYOUT": "us"],
            localectlStatus: { "   X11 Layout: us" },
            setxkbmapQuery: { "layout:     us" }
        )
        XCTAssertEqual(layout, .de)
    }

    func testDetectReadsFirstXKBDefaultLayout() {
        let layout = KeyboardLayout.detect(
            environment: ["XKB_DEFAULT_LAYOUT": "de,us"],
            localectlStatus: { "   X11 Layout: us" },
            setxkbmapQuery: { "layout:     us" }
        )
        XCTAssertEqual(layout, .de)
    }

    func testDetectParsesLocalectlStatus() {
        let status = """
        System Locale: LANG=de_DE.UTF-8
            VC Keymap: de
           X11 Layout: de
            X11 Model: pc105
        """
        let layout = KeyboardLayout.detect(
            environment: [:],
            localectlStatus: { status },
            setxkbmapQuery: { "layout:     us" }
        )
        XCTAssertEqual(layout, .de)
    }

    func testDetectParsesSetxkbmapQuery() {
        let query = """
        rules:      evdev
        model:      pc105
        layout:     de
        """
        let layout = KeyboardLayout.detect(
            environment: [:],
            localectlStatus: { nil },
            setxkbmapQuery: { query }
        )
        XCTAssertEqual(layout, .de)
    }

    func testDetectFallsBackToUSOnGarbage() {
        let layout = KeyboardLayout.detect(
            environment: ["XKB_DEFAULT_LAYOUT": "", "INKWAND_KEYBOARD_LAYOUT": "garbage"],
            localectlStatus: { "System Locale: LANG=fr_FR.UTF-8\n    VC Keymap: fr\n   X11 Layout: fr" },
            setxkbmapQuery: { "not a query at all" }
        )
        XCTAssertEqual(layout, .us)
    }

    func testParseIdentifier() {
        XCTAssertEqual(KeyboardLayout.parseIdentifier("de"), .de)
        XCTAssertEqual(KeyboardLayout.parseIdentifier("DE"), .de)
        XCTAssertEqual(KeyboardLayout.parseIdentifier("de-DE"), .de)
        XCTAssertEqual(KeyboardLayout.parseIdentifier("de_DE.UTF-8"), .de)
        XCTAssertEqual(KeyboardLayout.parseIdentifier("de,us"), .de)
        XCTAssertEqual(KeyboardLayout.parseIdentifier("us"), .us)
        XCTAssertNil(KeyboardLayout.parseIdentifier(""))
        XCTAssertNil(KeyboardLayout.parseIdentifier("   "))
        XCTAssertNil(KeyboardLayout.parseIdentifier(nil))
        XCTAssertNil(KeyboardLayout.parseIdentifier("en-US"))
        XCTAssertNil(KeyboardLayout.parseIdentifier("fr"))
    }

    func testOptionParsingIgnoresRelatedLines() {
        XCTAssertNil(KeyboardLayout.parseLocalectlStatus("   VC Keymap: de\nSystem Locale: LANG=de_DE.UTF-8"))
        XCTAssertNil(KeyboardLayout.parseSetxkbmapQuery("rules:  evdev\nmodel:  pc105"))
        XCTAssertEqual(KeyboardLayout.parseLocalectlStatus("X11 Layout: de"), .de)
        XCTAssertEqual(KeyboardLayout.parseSetxkbmapQuery("layout: de"), .de)
    }

    // MARK: - Persistence

    func testFreshStoreAdoptsDetectedLayout() throws {
        let directory = try temporaryDirectory()

        let german = try PadBindingStore(url: directory.appendingPathComponent("de.json"), detectedLayout: .de)
        XCTAssertEqual(german.load(), PadBindingMap.default(for: .de))

        let american = try PadBindingStore(url: directory.appendingPathComponent("us.json"), detectedLayout: .us)
        XCTAssertEqual(american.load(), .default)
    }

    func testStorePersistsLayoutAcrossSaves() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("bindings.json")
        let store = try PadBindingStore(url: url, detectedLayout: .de)

        try store.save(PadBindingMap.default(for: .de))

        let reloaded = try PadBindingStore(url: url, detectedLayout: .de)
        XCTAssertEqual(reloaded.load().layout, .de)
        XCTAssertEqual(reloaded.load(), PadBindingMap.default(for: .de))

        XCTAssertEqual(try PadBindingStore(url: url, detectedLayout: .us).load(), PadBindingMap.default(for: .us))
    }

    func testFreshStorePersistsResolvedLayout() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("bindings.json")
        _ = try PadBindingStore(url: url, detectedLayout: .de)

        // The layout must survive a restart even if the user never overrides a binding.
        let decoded = try JSONDecoder().decode(PadBindingMap.self, from: try Data(contentsOf: url))
        XCTAssertEqual(decoded, PadBindingMap.default(for: .de))
    }

    func testLegacyJSONWithoutLayoutDecodes() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("bindings.json")
        try legacyUSDefaultsJSON().write(to: url)

        // Same machine as the file was written on: keep the stored map.
        let store = try PadBindingStore(url: url, detectedLayout: .us)
        XCTAssertEqual(store.load().layout, .us)
        XCTAssertEqual(store.load().bindings, PadBindingMap.default(for: .us).bindings)
    }

    func testLayoutChangeRebuildsDefaultsFromLegacyFile() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("bindings.json")
        try legacyUSDefaultsJSON().write(to: url)

        // The file predates layouts and holds plain US defaults, so a German machine
        // must rebuild them instead of keeping the broken US keycodes.
        let store = try PadBindingStore(url: url, detectedLayout: .de)
        XCTAssertEqual(store.load().layout, .de)
        XCTAssertEqual(store.load(), PadBindingMap.default(for: .de))
    }

    func testLayoutChangeKeepsExplicitOverrides() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("bindings.json")

        var custom = PadBindingMap.default(for: .us)
        custom.bindings[.undo] = KeyStroke(keyCodes: [1, 2, 3])
        custom.bindings[.opacityHigher] = KeyStroke(keyCodes: [9])
        try custom.validating(allowedKeyCodes: 1...248)
        try PadBindingStore(url: url, detectedLayout: .us).save(custom)

        let migrated = try PadBindingStore(url: url, detectedLayout: .de).load()
        XCTAssertEqual(migrated.layout, .de)
        XCTAssertEqual(migrated.binding(for: .undo), KeyStroke(keyCodes: [1, 2, 3]))
        XCTAssertEqual(migrated.binding(for: .opacityHigher), KeyStroke(keyCodes: [9]))
        XCTAssertEqual(migrated.binding(for: .redo), PadBindingMap.default(for: .de).binding(for: .redo))
        XCTAssertEqual(migrated.binding(for: .brushSmaller), PadBindingMap.default(for: .de).binding(for: .brushSmaller))
    }

    func testResetUsesStoresLayout() throws {
        let directory = try temporaryDirectory()
        let store = try PadBindingStore(url: directory.appendingPathComponent("bindings.json"), detectedLayout: .de)

        var custom = store.load()
        custom.bindings[.undo] = KeyStroke(keyCodes: [7])
        try store.save(custom)
        try store.reset()

        XCTAssertEqual(store.load(), PadBindingMap.default(for: .de))
    }

    func testCorruptStoreFileFallsBackToDetectedLayout() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("bindings.json")
        try Data("not json".utf8).write(to: url)

        let store = try PadBindingStore(url: url, detectedLayout: .de)
        XCTAssertEqual(store.load(), PadBindingMap.default(for: .de))
    }

    func testBindingMapJSONRoundTripPreservesLayout() throws {
        let encoded = try JSONEncoder().encode(PadBindingMap.default(for: .de))
        let decoded = try JSONDecoder().decode(PadBindingMap.self, from: encoded)
        XCTAssertEqual(decoded, PadBindingMap.default(for: .de))
    }

    // MARK: - Fixtures

    /// Mirrors the JSON the store wrote before layouts existed: no `layout` key and the
    /// action dictionary encoded as `[key, value, key, value, ...]` by JSONEncoder.
    private func legacyUSDefaultsJSON() -> Data {
        let entries: [(action: String, keyCodes: [Int32], hold: Bool)] = [
            ("undo", [29, 44], false),
            ("redo", [29, 42, 44], false),
            ("brushSmaller", [26], false),
            ("brushLarger", [27], false),
            ("opacityLower", [23], false),
            ("opacityHigher", [24], false),
            ("panBegan", [57], true),
            ("panEnded", [57], true),
        ]
        let body = entries.map { entry in
            let codes = entry.keyCodes.map(String.init).joined(separator: ",")
            return "\"\(entry.action)\",{\"keyCodes\":[\(codes)],\"hold\":\(entry.hold)}"
        }
        return Data("{\"bindings\":[\(body.joined(separator: ","))]}".utf8)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
