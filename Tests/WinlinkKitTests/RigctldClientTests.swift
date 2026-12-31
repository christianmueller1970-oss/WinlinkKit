// Scripted rigctld dialogs over a pipe transport (no real daemon).
import Foundation
import Testing

@testable import WinlinkKit

/// A scripted rigctld: reads one command line, replies with the next
/// canned response.
private actor FakeRigctld {
    let transport: PipeTransport
    private var buffer = [UInt8]()

    init(_ transport: PipeTransport) {
        self.transport = transport
    }

    /// Awaits one command line from the client.
    func readCommand() async throws -> String {
        while true {
            if let idx = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[..<idx], as: UTF8.self)
                buffer.removeSubrange(...idx)
                return line
            }
            let chunk = try await transport.read()
            if chunk.isEmpty { throw WinlinkError.connectionClosed }
            buffer.append(contentsOf: chunk)
        }
    }

    func reply(_ line: String) async {
        await transport.write(Data((line + "\n").utf8))
    }
}

@Suite struct RigctldClientTests {
    private func makePair() async -> (RigctldClient, FakeRigctld) {
        let (clientEnd, serverEnd) = await PipeTransport.pair()
        return (RigctldClient(transport: clientEnd), FakeRigctld(serverEnd))
    }

    @Test func setPTTSendsSetPttAndAcceptsRPRT0() async throws {
        let (client, rigctld) = await makePair()

        async let call: Void = client.setPTT(true)
        #expect(try await rigctld.readCommand() == "\\set_ptt 1")
        await rigctld.reply("RPRT 0")
        try await call

        async let off: Void = client.setPTT(false)
        #expect(try await rigctld.readCommand() == "\\set_ptt 0")
        await rigctld.reply("RPRT 0")
        try await off
    }

    /// Kenwood's `TX` (from `\set_ptt 1`) takes the modulation from the
    /// microphone; modem audio needs `TX1`, i.e. `\set_ptt 3`.
    @Test func setPTTUsesDataPTTForKenwoodModels() async throws {
        for model in [2031, 2037, 2039, 2041] {
            let (client, rigctld) = await makePair()
            await client.setHamlibModel(model)

            async let on: Void = client.setPTT(true)
            #expect(try await rigctld.readCommand() == "\\set_ptt 3")
            await rigctld.reply("RPRT 0")
            try await on

            async let off: Void = client.setPTT(false)
            #expect(try await rigctld.readCommand() == "\\set_ptt 0")
            await rigctld.reply("RPRT 0")
            try await off
        }
    }

    /// Icom reads only `1` as transmit — a `3` would unkey. Every model
    /// outside the list, and an unknown one, keeps the plain value.
    @Test func setPTTKeepsPlainPTTForOtherModels() async throws {
        // IC-705, IC-7300, FT-991, TS-2000, TS-480, Dummy
        for model in [3085, 3073, 1035, 2014, 2028, 1] {
            #expect(RigctldClient.pttValue(on: true, hamlibModel: model) == 1)
            #expect(RigctldClient.pttValue(on: false, hamlibModel: model) == 0)
        }
        #expect(RigctldClient.pttValue(on: true, hamlibModel: nil) == 1)
        #expect(RigctldClient.dataPTTModels == [2031, 2037, 2039, 2041])

        let (client, rigctld) = await makePair()
        await client.setHamlibModel(3085)
        async let on: Void = client.setPTT(true)
        #expect(try await rigctld.readCommand() == "\\set_ptt 1")
        await rigctld.reply("RPRT 0")
        try await on

        // Forgetting the model returns to the plain value.
        await client.setHamlibModel(2031)
        await client.setHamlibModel(nil)
        async let again: Void = client.setPTT(true)
        #expect(try await rigctld.readCommand() == "\\set_ptt 1")
        await rigctld.reply("RPRT 0")
        try await again
    }

    @Test func setPTTThrowsOnNonZeroRPRT() async throws {
        let (client, rigctld) = await makePair()

        let call = Task { try await client.setPTT(true) }
        _ = try await rigctld.readCommand()
        await rigctld.reply("RPRT -1")
        await #expect(throws: WinlinkError.self) { try await call.value }
    }

    @Test(arguments: [("0", false), ("1", true), ("2", true), ("3", true)])
    func pttParsesAllHamlibVariants(reply: String, expected: Bool) async throws {
        let (client, rigctld) = await makePair()

        async let call = client.ptt()
        #expect(try await rigctld.readCommand() == "t")
        await rigctld.reply(reply)
        #expect(try await call == expected)
    }

    @Test func frequencyRoundTrip() async throws {
        let (client, rigctld) = await makePair()

        async let get = client.frequency()
        #expect(try await rigctld.readCommand() == "\\get_freq")
        await rigctld.reply("7050000")
        #expect(try await get == 7_050_000)

        async let set: Void = client.setFrequency(10_144_400)
        #expect(try await rigctld.readCommand() == "\\set_freq 10144400")
        await rigctld.reply("RPRT 0")
        try await set
    }

    @Test func malformedFrequencyReplyThrows() async throws {
        let (client, rigctld) = await makePair()

        let get = Task { try await client.frequency() }
        _ = try await rigctld.readCommand()
        await rigctld.reply("Frequency: 7050000")  // extended format we don't speak
        await #expect(throws: WinlinkError.self) { try await get.value }
    }

    @Test func silentDaemonTimesOutInsteadOfHanging() async throws {
        let (client, rigctld) = await makePair()

        let call = Task { try await client.setPTT(true) }
        _ = try await rigctld.readCommand()
        // No reply at all — the client must give up on its own.
        await #expect(throws: WinlinkError.timeout("No reply from rigctld")) {
            try await call.value
        }
    }

    @Test func crlfLineEndingsAreAccepted() async throws {
        let (client, rigctld) = await makePair()

        async let get = client.frequency()
        _ = try await rigctld.readCommand()
        await rigctld.transport.write(Data("7050000\r\n".utf8))
        #expect(try await get == 7_050_000)
    }

    // MARK: - Mode

    @Test func setModeSendsNameAndPassband() async throws {
        let (client, rigctld) = await makePair()

        async let call: Void = client.setMode(.dataUSB)
        #expect(try await rigctld.readCommand() == "\\set_mode PKTUSB 0")
        await rigctld.reply("RPRT 0")
        try await call
    }

    @Test func setModeThrowsOnNonZeroRPRT() async throws {
        let (client, rigctld) = await makePair()

        let call = Task { try await client.setMode(.usb) }
        _ = try await rigctld.readCommand()
        await rigctld.reply("RPRT -9")
        await #expect(throws: WinlinkError.self) { try await call.value }
    }

    /// `\get_mode` answers with two lines where everything else answers
    /// with one. Both have to be consumed.
    @Test func modeReadsBothReplyLines() async throws {
        let (client, rigctld) = await makePair()

        async let call = client.mode()
        #expect(try await rigctld.readCommand() == "\\get_mode")
        await rigctld.reply("PKTUSB")
        await rigctld.reply("3000")
        let mode = try await call
        #expect(mode.name == "PKTUSB")
        #expect(mode.passbandHz == 3000)
    }

    /// The regression this pair of lines invites: if the passband line
    /// stayed in the queue, the *next* command would read it as its own
    /// reply and every answer after that would be off by one.
    @Test func modeDoesNotDesynchroniseTheNextCommand() async throws {
        let (client, rigctld) = await makePair()

        async let first = client.mode()
        _ = try await rigctld.readCommand()
        await rigctld.reply("USB")
        await rigctld.reply("2400")
        _ = try await first

        async let second = client.frequency()
        #expect(try await rigctld.readCommand() == "\\get_freq")
        await rigctld.reply("14109200")
        #expect(try await second == 14_109_200)
    }

    /// A poll and a PTT command issued at the same time must not read
    /// each other's replies: the second command goes out only after
    /// the first one — including both `\get_mode` lines — is answered.
    @Test func concurrentCommandsAreSerialised() async throws {
        let (client, rigctld) = await makePair()

        let mode = Task { try await client.mode() }
        #expect(try await rigctld.readCommand() == "\\get_mode")
        let ptt = Task { try await client.setPTT(true) }
        let freq = Task { try await client.frequency() }
        try await Task.sleep(for: .milliseconds(50))
        await rigctld.reply("PKTUSB")
        await rigctld.reply("3000")
        #expect(try await mode.value == RigctldClient.Mode(name: "PKTUSB", passbandHz: 3000))

        // The two queued commands arrive one at a time, in either order.
        for _ in 0..<2 {
            let cmd = try await rigctld.readCommand()
            await rigctld.reply(cmd == "\\get_freq" ? "3611500" : "RPRT 0")
        }
        try await ptt.value
        #expect(try await freq.value == 3_611_500)
    }

    /// A failed `\get_mode` sends RPRT and no passband line — waiting
    /// for a second line would hang until the timeout.
    @Test func modeThrowsOnRPRTWithoutHangingOnASecondLine() async throws {
        let (client, rigctld) = await makePair()

        let call = Task { try await client.mode() }
        _ = try await rigctld.readCommand()
        await rigctld.reply("RPRT -11")
        await #expect(throws: WinlinkError.self) { try await call.value }
    }

    // MARK: - Messwerte

    @Test func levelReadsByName() async throws {
        let (client, rigctld) = await makePair()

        async let call = client.level("SWR")
        #expect(try await rigctld.readCommand() == "\\get_level SWR")
        await rigctld.reply("1.400000")
        #expect(try await call == 1.4)
    }

    @Test func alcClampsToZeroAndOne() async throws {
        let (client, rigctld) = await makePair()

        async let low = client.alc()
        _ = try await rigctld.readCommand()
        await rigctld.reply("-0.010000")
        #expect(try await low == 0)

        async let high = client.alc()
        _ = try await rigctld.readCommand()
        await rigctld.reply("1.500000")
        #expect(try await high == 1)
    }

    @Test func powerWattsReadsTheMeter() async throws {
        let (client, rigctld) = await makePair()

        async let call = client.powerWatts()
        #expect(try await rigctld.readCommand() == "\\get_level RFPOWER_METER_WATTS")
        await rigctld.reply("10.200000")
        #expect(try await call == 10.2)
    }

    /// Ein Geraet, das den Level nicht kennt, antwortet mit RPRT -11.
    /// Der Aufrufer soll das als «meldet es nicht» behandeln, nicht als
    /// Fehlschlag der Verbindung — deshalb muss es sauber werfen.
    @Test func unknownLevelThrows() async throws {
        let (client, rigctld) = await makePair()

        let call = Task { try await client.alc() }
        _ = try await rigctld.readCommand()
        await rigctld.reply("RPRT -11")
        await #expect(throws: WinlinkError.self) { try await call.value }
    }
}
