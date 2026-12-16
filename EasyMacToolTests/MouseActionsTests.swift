import CoreGraphics
import Foundation
import Testing
@testable import EasyMacTool

@Suite("Mouse action catalog")
struct MouseActionsTests {
    @Test func customShortcutsPreserveKeyZeroAndModifiers() throws {
        let shortcut = MouseRule(button: 5, trigger: .left, action: .shortcut, key: 0, flags: 1 << 20)
        let restored = try JSONDecoder().decode(MouseRule.self, from: JSONEncoder().encode(shortcut))
        #expect(restored == shortcut)
        #expect(restored.valid)
        #expect(!MouseRule(action: .shortcut, key: .max).valid)
        #expect(!MouseRule(action: .launch, app: "  ").valid)
    }

    @Test func thumbRulesIncludeChordsButIgnoreInvalidAndDisabledBindings() {
        var config = MouseConfiguration()
        config.global.rules = [MouseRule(button: 5, enabled: false), MouseRule(button: 5, trigger: .key),
                               MouseRule(button: 5, action: .launch)]
        #expect(!config.hasThumbRules)
        config.exceptions = [InputProfile(bundle: "Example", rules: [MouseRule(button: 3, chord: 5)])]
        #expect(config.hasThumbRules)
        config.exceptions[0].disabled = true
        #expect(!config.hasThumbRules)
    }

    @Test func actionsHaveUniqueNamesAndStableStorage() throws {
        let actions = MouseAction.allCases
        #expect(Set(actions.map(\.title)).count == actions.count)
        #expect(!actions.contains { $0.title.isEmpty })
        let data = try JSONEncoder().encode(actions)
        #expect(try JSONDecoder().decode([MouseAction].self, from: data) == actions)
        #expect(try JSONDecoder().decode(MouseAction.self, from: Data("\"switcher\"".utf8)) == .switcher)
    }
}

extension MouseActionsTests {
    @Test func oldRightSwipeMigratesOnceWithoutChangingOtherRules() throws {
        let right = MouseRule(button: 5, trigger: .right, action: .switcher, repeating: true)
        let others = [
            MouseRule(button: 5, action: .switcher),
            MouseRule(button: 5, trigger: .up, action: .missionControl),
            MouseRule(button: 5, trigger: .down, action: .minimize),
            MouseRule(button: 5, trigger: .left, action: .launch, app: "Finder"),
            MouseRule(button: 5, chord: 3, trigger: .right, action: .switcher),
            MouseRule(button: 4, trigger: .right, action: .switcher)
        ]
        var config = MouseConfiguration(enabled: true, global: InputProfile(rules: others + [right]),
                                        exceptions: [InputProfile(bundle: "example", rules: [right])])
        let migrated = config.migrateThumbSwipe()
        #expect(migrated)
        let repeated = config.migrateThumbSwipe()
        #expect(!repeated)
        let saved = try MouseConfiguration.decode(JSONEncoder().encode(config))
        #expect(Array(saved.global.rules.dropLast()) == others)
        #expect(saved.exceptions.first?.rules == [right])
        let rule = try #require(saved.global.rules.last)
        #expect(rule.switchesApplications && !rule.repeating && rule.id == right.id)
        let thumb = saved.resolve("").rules.filter { $0.button == 5 && $0.chord == nil }
        var gesture = MouseGesture(button: 5, rules: thumb, origin: .zero, began: 0)
        #expect(gesture.move(35, 0, threshold: 28) == rule)
        #expect(gesture.move(200, 0, threshold: 28) == nil)
    }

    @Test @MainActor func missionControlOpensLauncherAndOnlyFallsBackOnFailure() async {
        var launches = [URL]()
        var fallbackCount = 0
        await ActionDispatcher.showMissionControl(launch: { launches.append($0) }, fallback: { fallbackCount += 1 })
        #expect(launches.map(\.path) == ["/System/Applications/Mission Control.app"])
        #expect(fallbackCount == 0)
        await ActionDispatcher.showMissionControl(launch: { _ in throw CocoaError(.fileNoSuchFile) },
                                                  fallback: { fallbackCount += 1 })
        #expect(fallbackCount == 1)
    }

    @Test @MainActor func systemSwitchingPostsBalancedTaggedEvents() {
        for chord in [ActionDispatcher.SystemChord.appSwitch, .missionControl] {
            var sent = [CGEvent]()
            var failures = [String]()
            ActionDispatcher.postSystemChord(chord, allowed: true, held: [], send: { sent.append($0) },
                                             failure: { failures.append($0) })
            #expect(failures.isEmpty)
            let expected: [Int64] = chord == .appSwitch ? [55,48,48,55] : [59,126,126,59]
            #expect(sent.map { $0.getIntegerValueField(.keyboardEventKeycode) } == expected)
            #expect(sent.map(\.type) == [.flagsChanged,.keyDown,.keyUp,.flagsChanged])
            #expect(sent.map(\.flags) == [chord.modifier,chord.modifier,chord.modifier,[]])
            #expect(sent.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticMarker })
            #expect(chord.events(held: chord.modifier).map(\.type) == [.keyDown,.keyUp])
            sent.removeAll()
            ActionDispatcher.postSystemChord(chord, allowed: false, held: [], send: { sent.append($0) },
                                             failure: { failures.append($0) })
            #expect(sent.isEmpty && failures.count == 1)
        }
    }

    @Test @MainActor func panelClickWaitsForSelectionWithoutChangingKeyboardRelease() throws {
        let keyboard = ShortcutConfig.defaults
        let mouse = try #require(HotkeyManager.mousePanelShortcut(keyboard))
        #expect(mouse.releaseBehavior == .hold)
        #expect(mouse.id == keyboard[0].id)
        #expect(keyboard[0].releaseBehavior == .focus)
        #expect(HotkeyManager.mousePanelShortcut([]) == nil)
    }
}
