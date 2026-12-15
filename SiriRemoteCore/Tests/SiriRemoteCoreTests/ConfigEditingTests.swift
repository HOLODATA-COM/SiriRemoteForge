import XCTest
@testable import SiriRemoteCore

/// Tests for the value-semantic config mutators the editor uses (`setBinding`, `addMode`,
/// `removeMode`, `setInherits`, `setAppProfile`, `withSettingsUpdated`). The key invariant: every
/// mutator's output must still LOAD — `ConfigLoader.load(ConfigWriter.serialize(c))` must succeed —
/// so a UI edit can never write a config that the app then rejects.
final class ConfigEditingTests: XCTestCase {

    private func load(_ json: String) throws -> Config { try ConfigLoader.load(json) }

    private func base() throws -> Config {
        try load("""
        { "settings": { "defaultMode": "global" },
          "appProfiles": { "com.apple.Music": "music", "default": "global" },
          "modes": {
            "global": {},
            "music":  { "inherits": "global" },
            "child":  { "inherits": "music" }
          } }
        """)
    }

    /// A mutator result must survive a serialize → load round-trip (never produce an invalid config).
    private func assertReloads(_ c: Config, _ msg: String = "", file: StaticString = #filePath, line: UInt = #line) {
        do { _ = try ConfigLoader.load(try ConfigWriter.serialize(c)) }
        catch { XCTFail("mutated config failed to reload: \(error) \(msg)", file: file, line: line) }
    }

    func testSetBindingCreatesMissingModeInheritingDefault() throws {
        let c = try base().setBinding("ring.up", to: .keystroke(keys: "up"), inMode: "newapp")
        XCTAssertEqual(c.modes["newapp"]?.inherits, "global")
        XCTAssertEqual(c.modes["newapp"]?.bindings["ring.up"], .keystroke(keys: "up"))
        assertReloads(c)
    }

    func testSetBindingNilRemoves() throws {
        var c = try base().setBinding("ring.up", to: .media(key: "playpause"), inMode: "global")
        XCTAssertNotNil(c.modes["global"]?.bindings["ring.up"])
        c = c.setBinding("ring.up", to: nil, inMode: "global")
        XCTAssertNil(c.modes["global"]?.bindings["ring.up"])
        assertReloads(c)
    }

    func testRemoveModeReparentsDanglingInherits() throws {
        // Removing "music" must not leave "child" inheriting a mode that no longer exists.
        let c = try base().removeMode("music")
        XCTAssertNil(c.modes["music"])
        XCTAssertNil(c.modes["child"]?.inherits, "child should be re-parented to nil, not left dangling")
        XCTAssertNil(c.appProfiles["com.apple.Music"], "appProfiles pointing at the removed mode are dropped")
        assertReloads(c, "removeMode output must still load")
    }

    func testRemoveModeRefusesToRemoveDefault() throws {
        let c = try base().removeMode("global")
        XCTAssertNotNil(c.modes["global"], "the default mode must not be removable")
        assertReloads(c)
    }

    func testAddAndRemoveOrderedLayerStayValid() throws {
        var c = try base().addLayer(id: "EDIT", name: "Editing", color: "orange",
                                    inherits: "global")
        XCTAssertEqual(c.settings.layers.map(\.id), ["BASE", "EDIT"])
        XCTAssertEqual(c.settings.layers[1].name, "Editing")
        XCTAssertEqual(c.modes["EDIT"]?.inherits, "global")
        assertReloads(c)

        c = c.removeMode("EDIT")
        XCTAssertEqual(c.settings.layers.map(\.id), ["BASE"])
        XCTAssertNil(c.modes["EDIT"])
        assertReloads(c)
    }

    func testAddLayerHonoursTenLayerLimit() throws {
        var c = try base()
        for i in 1...9 {
            c = c.addLayer(id: "L\(i)", name: nil, color: nil, inherits: "global")
        }
        XCTAssertEqual(c.settings.layers.count, 10)
        let unchanged = c.addLayer(id: "L10", name: nil, color: nil, inherits: "global")
        XCTAssertEqual(unchanged, c)
        XCTAssertNil(unchanged.modes["L10"])
        assertReloads(unchanged)
    }

    func testWithSettingsUpdatedRoundTrips() throws {
        let c = try base().withSettingsUpdated { s in
            s.cursorSpeed = 2.5
            s.holdThreshold = 0.8
            s.findCursorEnabled = false
        }
        XCTAssertEqual(c.settings.cursorSpeed, 2.5)
        XCTAssertEqual(c.settings.holdThreshold, 0.8)
        XCTAssertEqual(c.settings.findCursorEnabled, false)
        XCTAssertEqual(c.settings.defaultMode, "global", "untouched fields are preserved")
        // The written value must survive a serialize → load round-trip.
        let reloaded = try ConfigLoader.load(try ConfigWriter.serialize(c))
        XCTAssertEqual(reloaded.settings.cursorSpeed, 2.5)
        XCTAssertEqual(reloaded, c)
    }

    func testAddingAppCreatesVisibleProfileAndReopensItWithoutLosingShortcuts() throws {
        let id = "com.apple.Notes"
        let original = try base()
        let edit = try XCTUnwrap(original.addingAppProfile(bundleID: " \(id) "))
        let saved = try ConfigLoader.load(ConfigWriter.serialize(edit.config))
        XCTAssertEqual(saved.appProfiles[id], edit.mode)
        XCTAssertEqual(saved.modes[edit.mode]?.inherits, original.defaultModeName)
        XCTAssertEqual(Set(saved.appProfileModeNames).subtracting(original.appProfileModeNames), [edit.mode])
        let custom = saved.setBinding("ring.up", to: .keystroke(keys: "cmd+n"), inMode: edit.mode)
        let again = try XCTUnwrap(custom.addingAppProfile(bundleID: id))
        XCTAssertEqual(again.config, custom)
        XCTAssertEqual(again.mode, edit.mode)
        assertReloads(again.config)
    }

    func testReaddingAppLinkedToEffectiveDefaultRepairsOnlyThatApp() throws {
        let original = try base()
            .setAppProfile(bundleID: "default", mode: "music")
            .setAppProfile(bundleID: "com.apple.Notes", mode: "music")
        let edit = try XCTUnwrap(original.addingAppProfile(bundleID: "com.apple.Notes"))
        XCTAssertNotEqual(edit.mode, "music")
        XCTAssertEqual(edit.config.modes[edit.mode]?.inherits, "music")
        XCTAssertEqual(edit.config.defaultModeName, "music")
        XCTAssertEqual(edit.config.appProfiles["com.apple.Music"], "music")
        assertReloads(edit.config)
    }

    func testExplicitSharingAndSplittingPreserveExistingBindings() throws {
        let original = try base().addMode("web", inherits: "global")
            .setBinding("ring.up", to: .keystroke(keys: "up"), inMode: "web")
            .setAppProfile(bundleID: "com.apple.Safari", mode: "web")
        let id = "com.google.Chrome"
        let shared = try XCTUnwrap(original.addingAppProfile(bundleID: id, sharing: "web"))
        XCTAssertEqual(shared.config.appsByMode["web"], ["com.apple.Safari", id])
        XCTAssertEqual(shared.config.modes, original.modes)
        let split = try XCTUnwrap(shared.config.addingAppProfile(bundleID: id))
        XCTAssertNotEqual(split.mode, "web")
        XCTAssertEqual(split.config.modes[split.mode], original.modes["web"])
        XCTAssertEqual(split.config.appProfiles["com.apple.Safari"], "web")
        let changed = split.config.setBinding("ring.up", to: nil, inMode: split.mode)
        XCTAssertEqual(changed.modes["web"], original.modes["web"])
        assertReloads(changed)
    }

    func testAddingAppDoesNotTakeOverLayerOrExistingMode() throws {
        let original = try base()
            .addLayer(id: "app.com.apple.Notes", inherits: "global")
            .addMode("app.com.apple.Notes-2", inherits: "global")
            .setBinding("button.tv", to: .layer("app.com.apple.Notes-3"), inMode: "global")
        let edit = try XCTUnwrap(original.addingAppProfile(bundleID: "com.apple.Notes"))
        XCTAssertEqual(edit.mode, "app.com.apple.Notes-4")
        XCTAssertTrue(edit.config.appProfileModeNames.contains(edit.mode))
        XCTAssertFalse(edit.config.appProfileModeNames.contains("app.com.apple.Notes"))
        XCTAssertEqual(edit.config.settings.layers, original.settings.layers)
        XCTAssertEqual(edit.config.modes.filter { $0.key != edit.mode }, original.modes)
        XCTAssertNil(original.addingAppProfile(bundleID: "x", sharing: "app.com.apple.Notes"))
        XCTAssertNil(original.addingAppProfile(bundleID: "x", sharing: "missing"))
        assertReloads(edit.config)
    }

    func testInvalidAppCannotOverwriteDefaultOrCreateInvisibleEntry() throws {
        let original = try base()
        for invalid in ["", " \n", " default ", "DEFAULT", "Notes App", "a\nb"] {
            XCTAssertNil(original.addingAppProfile(bundleID: invalid))
            XCTAssertNil(original.addingAppProfile(bundleID: invalid, sharing: "music"))
        }
    }

    func testSetAppProfileAddAndRemove() throws {
        var c = try base().setAppProfile(bundleID: "com.google.Chrome", mode: "global")
        XCTAssertEqual(c.appProfiles["com.google.Chrome"], "global")
        c = c.setAppProfile(bundleID: "com.google.Chrome", mode: nil)
        XCTAssertNil(c.appProfiles["com.google.Chrome"])
        assertReloads(c)
    }
}
