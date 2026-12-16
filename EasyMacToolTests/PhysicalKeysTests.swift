import Foundation
import Testing
@testable import EasyMacTool

@Suite("Per-keyboard physical mappings")
struct PhysicalKeysTests {
    private typealias Pair = PhysicalKeyPair
    private let caps = PhysicalKeyPair(src: 0x700000039, dst: 0x700000029)
    private let other = PhysicalKeyPair(src: 0x700000004, dst: 0x700000005)
    private let media = PhysicalKeyPair(src: 0xC000000E9, dst: 0xC000000EA)

    @Test func encodesUsagePageAndReversesOnlySwaps() throws {
        var rule = PhysicalKeyRule(from: 57, to: 41, swap: false)
        #expect(try Pair.expand([rule]) == [caps])
        rule.swap = true
        let expected = [caps, Pair(src: caps.dst, dst: caps.src)]
        #expect(try Pair.expand([rule]) == expected)
        #expect(try Pair.decode(expected.map(\.property)) == expected)
        let data = try JSONEncoder().encode([rule])
        #expect(try JSONDecoder().decode([PhysicalKeyRule].self, from: data) == [rule])
    }

    @Test func rejectsDuplicatesChainsAndInvalidUsages() {
        let rule = PhysicalKeyRule(from: 57, to: 41, swap: true)
        for invalid in [rule, PhysicalKeyRule(from: 41, to: 42, swap: false),
                        PhysicalKeyRule(from: 7, to: 7, swap: false),
                        PhysicalKeyRule(from: -1, to: 7, swap: false),
                        PhysicalKeyRule(from: 4, to: 256, swap: false)] {
            #expect((try? Pair.expand([rule, invalid])) == nil)
        }
    }

    @Test func onlyAnExplicitSuccessfulNullReadAllowsAnAbsentValue() throws {
        #expect((try? Pair.decode(nil)) == nil)
        #expect(try Pair.decode(nil, confirmedEmpty: true).isEmpty)
        let output = "RegistryID  Key  Value\n100000abf  UserKeyMapping  (null)\n"
        #expect(Pair.confirmsEmpty(output, registryID: 0x100000abf))
        #expect(!Pair.confirmsEmpty(output, registryID: 0x100000abc))
        #expect(!Pair.confirmsEmpty(output + output, registryID: 0x100000abf))
        #expect(!Pair.confirmsEmpty("(null)", registryID: 0x100000abf))
        #expect(!Pair.confirmsEmpty("100000abf UserKeyMapping (", registryID: 0x100000abf))
    }

    @Test func rejectsUnreadableOrLossyProperties() throws {
        var extra = caps.property
        extra["UnknownRuleProperty"] = 1
        for value: Any in ["(null)" as Any, [extra], [caps.property, caps.property],
                            [[Pair.sourceKey: 4]], [[Pair.sourceKey: -1, Pair.destinationKey: 4]],
                            [[Pair.sourceKey: true, Pair.destinationKey: false]]] {
            #expect((try? Pair.decode(value, confirmedEmpty: true)) == nil)
        }
        #expect(try Pair.decode([media.property, other.property]) == [media, other])
    }

    @Test func restoreKeepsThirdPartyEntriesIncludingLaterAdditions() throws {
        let installed = try Pair.merge(current: [other], owned: [], requested: [caps])
        #expect(installed == [other, caps])
        let restored = try Pair.merge(current: installed + [media], owned: [caps], requested: [])
        #expect(restored == [other, media])
    }

    @Test func refusesToAdoptSharedMappingsOrOverwriteChangedRules() {
        #expect((try? Pair.merge(current: [caps], owned: [], requested: [caps])) == nil)
        #expect((try? Pair.merge(current: [other], owned: [caps], requested: [])) == nil)
        let changed = Pair(src: caps.src, dst: other.dst)
        #expect((try? Pair.merge(current: [changed], owned: [caps], requested: [])) == nil)
        #expect((try? Pair.merge(current: [changed], owned: [], requested: [other])) == nil)
    }
}
