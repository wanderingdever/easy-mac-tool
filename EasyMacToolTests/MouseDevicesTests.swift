import Testing
@testable import EasyMacTool

@Suite("HID++ mouse report codec")
struct MouseDevicesTests {
    @Test func longReportAndLookup() {
        let lookup = MouseHID.packet(255, 0, 0, 11, MouseHID.Feature.controls.lookup)
        #expect(lookup.count == 20)
        #expect(Array(lookup.prefix(6)) == [0x11, 255, 0, 11, 0x1B, 4])
        let request = MouseHID.packet(255, 9, 3, 10, [0, 0xC3, 3, 0, 0])
        #expect(request[3] == 0x3A)
        var echo = request
        echo[1] = 0
        #expect(MouseHID.matches(echo, request: request))
        echo[1] = 1
        #expect(!MouseHID.matches(echo, request: request))
        echo[1] = 255
        echo[3] = 0x3B
        #expect(!MouseHID.matches(echo, request: request))
        #expect(!MouseHID.matches([], request: request))
        #expect(!MouseHID.matches(echo, request: []))
        let error = MouseHID.packet(255, 255, 0, 9, [0x3A, 2])
        #expect(MouseHID.matches(error, request: request))
    }

    @Test func gestureNotifications() {
        let down = MouseHID.packet(255, 7, 0, 0, [0, 0x53, 0, 0xC3])
        let up = MouseHID.packet(255, 7, 0, 0, [0, 0x53])
        #expect(MouseHID.gesturePressed(down, index: 7) == true)
        #expect(MouseHID.gesturePressed(up, index: 7) == false)
        #expect(MouseHID.gesturePressed(down, index: 8) == nil)
        #expect(MouseHID.gesturePressed([], index: 7) == nil)
        let reply = MouseHID.packet(255, 7, 0, 1, [0, 0xC3])
        #expect(MouseHID.gesturePressed(reply, index: 7) == nil)
    }

    @Test func dpiList() {
        #expect(MouseHID.dpiValues([0, 0, 200, 0xE0, 50, 1, 94, 0, 0]) == [200, 250, 300, 350])
        #expect(MouseHID.dpiValues([0, 0, 200, 0xE0, 0, 1, 94]).isEmpty)
        #expect(MouseHID.dpiValues([0, 0, 200, 0xE0, 10]).isEmpty)
        #expect(MouseHID.dpiValues([0, 0, 200, 0, 100]).isEmpty)
        #expect(MouseHID.dpiValues([0, 0, 200, 1, 144]) == [200, 400])
    }

    @Test func chooseOnlyAdvertisedDivertableControls() {
        let c3: [UInt8] = [0, 0xC3, 0, 0, 0x20]
        let d0: [UInt8] = [0, 0xD0, 0, 0, 0x20]
        #expect(MouseHID.gestureCID([d0, c3]) == 0xC3)
        #expect(MouseHID.gestureCID([[0, 0xC3, 0, 0, 0], d0]) == 0xD0)
        #expect(MouseHID.gestureCID([[0, 0xC3], [1, 0xD0, 0, 0, 0x20]]) == nil)
        let down = MouseHID.packet(0, 9, 0, 0, [0, 0xD0])
        #expect(MouseHID.gesturePressed(down, index: 9, cid: 0xD0) == true)
        #expect(MouseHID.gesturePressed(down, index: 9, cid: 0xC3) == false)
    }

    @Test func rateMasksAndPressureBounds() {
        #expect(MouseHID.rateCodes([0x85, 0], extended: false) == [1, 3, 8])
        #expect(MouseHID.rateCodes([0xFF, 0x4B], extended: true) == [0, 1, 3, 6])
        #expect(MouseHID.rateCodes([], extended: true).isEmpty)
        #expect(MouseHID.forceRange([0, 1, 0, 50, 1, 20, 0, 10]) == 10...276)
        #expect(MouseHID.forceRange([0, 0, 0, 50, 1, 20, 0, 10]) == nil)
        #expect(MouseHID.forceRange([0, 1, 0, 50, 0, 10, 1, 20]) == nil)
    }

    @Test func lightingKeepsDelaysAndUnrelatedBits() {
        let snapshot: [UInt8] = [1, 11, 40, 0, 0, 2, 1, 2, 3, 4, 5, 6]
        #expect(MouseHID.backlightWrite(snapshot, mode: 3, level: 7) == [1, 27, 255, 7, 1, 2, 3, 4, 5, 6])
        #expect(MouseHID.backlightWrite(snapshot, mode: -1, level: 2) == [0, 11, 255, 0, 1, 2, 3, 4, 5, 6])
        #expect(MouseHID.backlightWrite(snapshot, mode: 2, level: 2) == nil)
        #expect(MouseHID.backlightWrite([], mode: 2, level: 2) == nil)
    }
}
