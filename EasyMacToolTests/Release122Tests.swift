import AppKit
import Testing
@testable import EasyMacTool

@Suite("启动、双滚轮和数据迁移")
struct Release122Tests {
    @Test func sliderNeverProbesOurPopupOrLooksThroughIt() {
        let rect = CGRect(x: -200, y: 10, width: 160, height: 190)
        func window(_ pid: Int) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowBounds as String: rect.dictionaryRepresentation]
        }
        let own = window(50), external = window(61), point = CGPoint(x: -100, y: 12)
        #expect(MouseSlider.externalOwner(at: point, in: [own, external], ownPID: 50) == nil)
        #expect(MouseSlider.externalOwner(at: point, in: [external, own], ownPID: 50) == 61)
        #expect(MouseSlider.externalOwner(at: .zero, in: [external], ownPID: 50) == nil)
    }

    @Test @MainActor func folderMappingIsValidatedAndRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("访达 test-\(UUID())")
        try AppData.create(url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("file.txt")
        try Data().write(to: file)
        #expect(ActionDispatcher.folderURL(file.path) == nil)
        #expect(ActionDispatcher.folderURL("https://example.com") == nil)
        #expect(ActionDispatcher.folderURL(url.path)?.path == url.path)
        #expect(!MouseRule(action: .openFolder).valid)
        let rule = MouseRule(button: 5, action: .openFolder, app: url.path)
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [rule]))
        let decoded = try MouseConfiguration.decode(JSONEncoder().encode(config))
        #expect(decoded.resolve("").rules == [rule])
        let router = InputRouter(deliver: { fired in #expect(fired == rule) })
        router.configure(decoded, profile: decoded.resolve(""))
        router.vendor(5, down: true, point: .zero, flags: [])
        router.vendor(5, down: false, point: .zero, flags: [])
        #expect(router.health.stats.matches == 1)
    }

    @Test func independentWheelsMatchExactSides() throws {
        var profile = ScrollProfile()
        profile.enabled = true
        profile.smooth = false
        profile.accelerated = false
        profile.speed = 1
        let left = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | ModifierBits.leftControl)
        let right = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | ModifierBits.rightControl)
        profile.horizontalModifier = left.rawValue
        profile.thumb.vertical = right.rawValue
        profile.thumb.gain = CGEventFlags.maskCommand.rawValue
        profile.thumb.multiplier = 4
        var output = [CGEvent]()
        let engine = ScrollEngine(post: { output.append($0) })
        func check(_ y: Int32, _ x: Int32, _ flags: CGEventFlags, _ wantY: Int64, _ wantX: Int64) throws {
            let e = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                         wheel1: y, wheel2: x, wheel3: 0))
            e.flags = flags
            #expect(engine.handle(e, profile: profile))
            let last = try #require(output.last)
            #expect(last.getIntegerValueField(.scrollWheelEventDeltaAxis1) == wantY)
            #expect(last.getIntegerValueField(.scrollWheelEventDeltaAxis2) == wantX)
        }
        try check(1, 0, left, 0, 1)
        try check(1, 0, right, 1, 0)
        try check(0, 1, left, 0, 1)
        try check(0, 1, right, 1, 0)
        try check(1, 0, .maskCommand, 1, 0)
        try check(0, 1, .maskCommand, 0, 4)
    }

    @Test func oldGainStartsSharedAndCanThenBeEditedSeparately() throws {
        var value = MouseConfiguration()
        value.global.scroll.gainModifier = CGEventFlags.maskControl.rawValue
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        var profile = try #require(json["global"] as? [String: Any])
        var scroll = try #require(profile["scroll"] as? [String: Any])
        scroll.removeValue(forKey: "sideKeys")
        profile["scroll"] = scroll
        json["global"] = profile
        var migrated = try MouseConfiguration.decode(JSONSerialization.data(withJSONObject: json))
        migrated.global.scroll.gainModifier = 0
        #expect(migrated.global.scroll.thumb.gain == CGEventFlags.maskControl.rawValue)
        #expect(try MouseConfiguration.decode(JSONEncoder().encode(migrated)) == migrated)
    }

    @Test func verifiedMigrationAndManualModuleReset() throws {
        let suite = "EasyMacTool.Migration.\(UUID())"
        let legacy = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            legacy.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try AppData.create(root)
        let data = try JSONEncoder().encode(MouseConfiguration(enabled: true))
        legacy.set(data, forKey: "input.settings.v2")
        legacy.set("未迁移", forKey: "NSWindow Frame settings")
        legacy.set(true, forKey: "pinShowsBorder")
        try data.write(to: root.appendingPathComponent("input.json"))
        let store = ModuleStore(root: root, legacy: legacy, domain: suite)
        #expect(store.migrationError == nil)
        #expect(legacy.object(forKey: "input.settings.v2") == nil)
        #expect(legacy.string(forKey: "NSWindow Frame settings") == "未迁移")
        #expect(store.data(forKey: "input.settings.v2") == data)
        #expect(try Data(contentsOf: root.appendingPathComponent("MouseKeyboard/input.json")) == data)
        #expect(try Data(contentsOf: root.appendingPathComponent("Backups/Pre-1.2.2/input.json")) == data)
        #expect(store.bool(forKey: "pinShowsBorder"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("Capture"))
        let reset = ModuleStore(root: root, legacy: legacy, domain: suite)
        #expect(!reset.bool(forKey: "pinShowsBorder"))
        #expect(reset.data(forKey: "input.settings.v2") == data)
    }

    @Test func failedMigrationRetainsPreferences() throws {
        let suite = "EasyMacTool.Migration.\(UUID())"
        let legacy = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            legacy.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try Data().write(to: root)
        legacy.set(true, forKey: "pinShowsBorder")
        let store = ModuleStore(root: root, legacy: legacy, domain: suite)
        #expect(store.migrationError != nil)
        #expect(store.bool(forKey: "pinShowsBorder"))
        #expect(legacy.bool(forKey: "pinShowsBorder"))
    }

    @MainActor @Test func nearestTextWinsWhenHitPaddingOverlaps() {
        _ = NSApplication.shared
        let view = OCRLineSelectionOverlayView(imageSize: CGSize(width: 200, height: 100))
        view.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        let a = CGRect(x: 0.1, y: 0.52, width: 0.2, height: 0.1)
        let b = CGRect(x: 0.1, y: 0.40, width: 0.2, height: 0.1)
        view.lines = [
            RecognizedTextLine(text: "上", boundingBox: a, tokens: [.init(text: "上", boundingBox: a)]),
            RecognizedTextLine(text: "下", boundingBox: b, tokens: [.init(text: "下", boundingBox: b)])
        ]
        view.showsLineBoxes = true
        let upper = CGPoint(x: 21, y: 52.5)
        view.select(from: upper, to: upper)
        #expect(view.selectedText == "上")
        let lower = CGPoint(x: 19, y: 49.5)
        view.select(from: lower, to: lower)
        #expect(view.selectedText == "下")
        #expect(!view.hasText(at: CGPoint(x: 93, y: 44)))
    }
}
