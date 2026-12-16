import Testing
@testable import EasyMacTool

@Suite("Receiver pairing protocol")
struct ReceiverPairingTests {
    @Test func refusesFullOrSpentReceiver() {
        for family in ReceiverPairing.Family.allCases {
            for (count, cycles) in [(UInt8(6),UInt8(0)), (UInt8(1),UInt8(5))] {
                var p = ReceiverPairing(family)
                let sent = p.receive([16,255,129,2,0,count,cycles])
                #expect(sent.isEmpty)
                #expect(p.state == .done)
            }
        }
    }

    @Test func unifyingUsesAutomaticSlotAndRestoresFlags() {
        var p = ReceiverPairing(.unifying)
        let read = p.receive([16,255,129,2,0,2,0])
        #expect(read == [[16,255,129,0,0,0,0]])
        let flags = p.receive([16,255,129,0,1,4,8])
        #expect(flags == [[16,255,128,0,1,13,8]])
        let start = p.receive([16,255,128,0,0,0,0])
        #expect(start == [[16,255,128,178,1,0,30]])
        let commands = p.stop()
        #expect(commands == [[16,255,128,178,2,0,0],[16,255,128,0,1,4,8]])
        let second = p.stop()
        #expect(second.isEmpty)
    }

    @Test func boltMatchesFragmentsAndRequiresConfirmation() {
        var p = ReceiverPairing(.bolt)
        _ = p.receive([16,255,129,2,0,1,0])
        let start = p.receive([16,255,129,0,0,9,0])
        #expect(start == [[16,255,128,192,30,1,0]])
        var data: [UInt8] = [17,255,79,1,0,0,0,2,0,0,1,2,3,4,5,6,0,0,0,0]
        _ = p.receive(data)
        data = [17,255,79,2,0,1,2,77,88,0,0,0,0,0,0,0,0,0,0,0]
        _ = p.receive(data)
        #expect(p.state == .searching)
        data[3] = 1
        let discovered = p.receive(data)
        #expect(discovered.isEmpty)
        #expect(p.state == .confirm)
        let pair = p.confirm()
        #expect(pair == [[17,255,130,193,1,0,1,2,3,4,5,6,0,10,0,0,0,0,0,0]])
        let duplicate = p.confirm()
        #expect(duplicate.isEmpty)
        _ = p.receive([17,255,77,0,48,48,48,48,48,49,0,0,0,0,0,0,0,0,0,0])
        #expect(p.prompt.contains("左 · 右"))
        let verify = p.receive([17,255,84,2,0,0,0,0,0,0,0,2,0,0,0,0,0,0,0,0])
        #expect(verify == [ReceiverPairing.countRequest])
        #expect(p.prompt.isEmpty)
        _ = p.receive([16,255,129,2,0,2,0])
        #expect(p.state == .done)
        #expect(p.message.contains("已确认新增"))
    }

    @Test func rejectsUnrelatedOrMalformedReports() {
        #expect(ReceiverPairing.normalize([16,1,129,2,0,0,0], id: 16) == nil)
        #expect(ReceiverPairing.normalize([255,129,2,0,0,0], id: 16) == [16,255,129,2,0,0,0])
        var p = ReceiverPairing(.bolt)
        for length in 0...50 {
            let result = p.receive([UInt8](repeating: 0, count: length))
            #expect(result.isEmpty)
        }
        #expect(p.state == .count)
    }
}
