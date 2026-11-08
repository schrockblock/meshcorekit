import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

/// Raw notifications built by hand from MyMesh.cpp, for frames the mock only
/// produces through a sync.
private enum Raw {
    /// RESP_CODE_CHANNEL_DATA_RECV (:609-627).
    static func channelData(index: UInt8, payload: Data) -> Data {
        var d = Data([0x1B, 40, 0, 0, index, 0, 0xFF, 0xFF, UInt8(payload.count)])
        d.append(payload)
        return d
    }
    /// RESP_CODE_CONTACT_MSG_RECV_V3 (:440-467), text from 16.
    static func contactMessage(_ text: String) -> Data {
        var d = Data([0x10, 40, 0, 0])
        d.append(MockMeshCoreDevice.aliceKey.prefix(6))
        d.append(contentsOf: [0xFF, 0, 0, 0, 0, 0])
        d.append(Data(text.utf8))
        return d
    }
    /// RESP_CODE_CHANNEL_MSG_RECV_V3 (:558-583), text from 11.
    static func channelMessage(_ text: String) -> Data {
        var d = Data([0x11, 40, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        d.append(Data(text.utf8))
        return d
    }
    /// RESP_CODE_BATT_AND_STORAGE (:1517-1527), 3700 mV.
    static let battery = Data([0x0C, 0x74, 0x0E, 12, 0, 0, 0, 0, 1, 0, 0])
}

/// Paths that end before a handshake completes: a closure-built central whose
/// connect never returns, so the session sits in `.connecting` with a radio set.
struct SessionCommandGateTests {
    private func connectingSession() async -> (MeshCoreSession, Task<Void, Never>) {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let gate = AsyncGate()
        let session = MeshCoreSession(central: fakeCentral(radio: id, log: log, connect: { await gate.wait() }),
                                      clock: ContinuousClock(), appName: "test")
        let events = session.events()
        let connecting = Task { await session.connect(radio: id) }
        _ = await collect(events) { $0.connectionState == .connecting }
        _ = await waitUntil { log.value.contains("connect") }
        return (session, connecting)
    }

    @Test func requestBeforeConnectThrowsNotConnected() async {
        let (session, connecting) = await connectingSession()
        let call = Outcome.start {
            try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
        }
        #expect(await call.wait(timeout: .seconds(2)))
        #expect(call.error == .notConnected)
        await session.disconnect()
        await connecting.value
    }

    @Test func sendChannelDataBeforeConnectThrowsNotConnected() async {
        let (session, connecting) = await connectingSession()
        let call = Outcome.start {
            try await session.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: Data([0xAA]))
        }
        #expect(await call.wait(timeout: .seconds(2)))
        #expect(call.error == .notConnected)
        await session.disconnect()
        await connecting.value
    }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct SessionCommandTests {
        /// Connects and returns once configured.
        private func connected(clock: any Clock<Duration> = ContinuousClock(), fwVer: UInt8 = 13,
                               wrap: (BluetoothCentralClient) -> BluetoothCentralClient = { $0 }) async -> SessionHarness {
            let h = await makeSessionHarness(clock: clock, fwVer: fwVer, wrap: wrap)
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (_, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            await connecting.value
            return h
        }

        private func written(_ h: SessionHarness, code: UInt8) -> Bool {
            h.device.receivedFrames.contains { $0.first == code }
        }

        // MARK: request

        @Test func requestReturnsCollectedFramesEndingWithUntil() async throws {
            let h = await connected()
            let frames = try await h.session.request(MeshCoreCommand.getContacts(), collecting: [0x02, 0x03],
                                                     until: [0x04], timeout: .seconds(5))
            #expect(frames.count == 5)
            #expect(frames.first == .contactStart(count: 3))
            #expect(frames.dropFirst().prefix(3).allSatisfy { if case .contact = $0 { true } else { false } })
            #expect(frames.last == .contactEnd)
            await h.session.disconnect()
        }

        @Test func requestOmitsFramesItWasNotAskedFor() async throws {
            let h = await connected()
            let frames = try await h.session.request(MeshCoreCommand.getContacts(), collecting: [],
                                                     until: [0x04], timeout: .seconds(5))
            #expect(frames == [.contactEnd])
            await h.session.disconnect()
        }

        @Test func requestListsAnErrorWhenAskedFor() async throws {
            let h = await connected()
            h.device.errorReplies[0x14] = 4
            let frames = try await h.session.request(MeshCoreCommand.getBattery(), collecting: [],
                                                     until: [0x0C, 0x01], timeout: .seconds(5))
            #expect(frames == [.error(code: 4)])
            await h.session.disconnect()
        }

        @Test func requestTimesOutAfterSilence() async {
            let clock = TestClock<Duration>()
            let h = await connected(clock: clock)
            h.device.silentCommands = [0x14]
            let session = h.session
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            #expect(await waitForSleep(clock))
            await clock.advance(by: .milliseconds(4900))
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!call.isDone)
            await clock.advance(by: .milliseconds(200))
            #expect(await call.wait(timeout: .seconds(2)))
            #expect(call.error == .timedOut)
            await h.session.disconnect()
        }

        @Test func requestTimeoutRestartsOnEveryCollectedFrame() async {
            let clock = TestClock<Duration>()
            let h = await connected(clock: clock)
            h.device.silentCommands = [0x14]
            let session = h.session
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [0x7D], until: [0x7C],
                                          timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            #expect(await waitForSleep(clock))
            for _ in 0..<2 {
                await clock.advance(by: .seconds(4))   // to 4 s, then 8 s
                let events = h.session.events()
                h.device.injectRawFrame(Data([0x7D]))
                _ = await collect(events) { $0.frameValue == .unknown(code: 0x7D) }
                // The re-armed timer's sleep must register before the clock moves again.
                try? await Task.sleep(for: .milliseconds(100))
            }
            await clock.advance(by: .milliseconds(900))   // 8.9 s
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!call.isDone)
            await clock.advance(by: .milliseconds(4200))   // 13.1 s
            #expect(await call.wait(timeout: .seconds(2)))
            #expect(call.error == .timedOut)
            await h.session.disconnect()
        }

        @Test func messageFramesNeverSatisfyARequest() async {
            let clock = TestClock<Duration>()
            let h = await connected(clock: clock)
            h.device.silentCommands = [0x14]
            let session = h.session
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [0x1B, 0x10, 0x11],
                                          until: [0x1B, 0x10, 0x11], timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            #expect(await waitForSleep(clock))
            let events = h.session.events()
            h.device.injectRawFrame(Raw.channelData(index: 1, payload: Data([0xAB])))
            h.device.injectRawFrame(Raw.contactMessage("dm"))
            h.device.injectRawFrame(Raw.channelMessage("chan"))
            let (seen, matched) = await collect(events) {
                if case .channelMsgRecvV3? = $0.frameValue { true } else { false }
            }
            #expect(matched)
            #expect(seen.compactMap(\.frameValue).count == 3)
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!call.isDone)
            await clock.advance(by: .milliseconds(5100))
            #expect(await call.wait(timeout: .seconds(2)))
            #expect(call.error == .timedOut)
            await h.session.disconnect()
        }

        @Test func channelDataArrivingDuringACommandDoesNotStallIt() async {
            // Never advanced: a stalled request would wait forever.
            let h = await connected(clock: TestClock<Duration>())
            h.device.silentCommands = [0x14]
            let session = h.session
            let events = h.session.events()
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C, 0x01],
                                          timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            let payload = Data([0x01, 0x02])
            h.device.injectRawFrame(Raw.channelData(index: 2, payload: payload))
            h.device.injectRawFrame(Raw.battery)
            #expect(await call.wait(timeout: .seconds(3)))
            #expect(call.value == [.battery(millivolts: 3700)])
            let typed = MeshCoreEvent.channelData(channelIndex: 2, dataType: 0xFFFF, payload: payload)
            let (_, matched) = await collect(events, timeout: .seconds(2)) { $0 == typed }
            #expect(matched)
            await h.session.disconnect()
        }

        /// Review Focus 5: a `0x83` pushed between contacts. The drain waits for the
        /// whole burst, then runs.
        @Test func msgWaitingDuringContactBurstLosesNothing() async {
            let h = await connected()
            h.device.pushMsgWaitingDuringContacts = true
            h.device.enqueueDirectMessage(fromPrefix: MockMeshCoreDevice.aliceKey.prefix(6), text: "queued")
            let before = h.device.receivedFrames.count
            let events = h.session.events()
            let session = h.session
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getContacts(), collecting: [0x02, 0x03], until: [0x04],
                                          timeout: .seconds(5))
            }
            #expect(await call.wait(timeout: .seconds(5)))
            let contacts = (call.value ?? []).filter { if case .contact = $0 { true } else { false } }
            #expect(contacts.count == 3)
            #expect(call.value?.last == .contactEnd)
            let (_, delivered) = await collect(events) {
                if case .contactMsgRecvV3(_, _, _, "queued")? = $0.frameValue { true } else { false }
            }
            #expect(delivered)
            let codes = h.device.receivedFrames.dropFirst(before).compactMap(\.first)
            let contactsAt = codes.firstIndex(of: 0x04)
            let firstSyncAt = codes.firstIndex(of: 0x0A)
            #expect(contactsAt != nil && firstSyncAt != nil)
            if let contactsAt, let firstSyncAt { #expect(contactsAt < firstSyncAt) }
            await h.session.disconnect()
        }

        // MARK: One command at a time

        /// Review Focus 1: a reply notification beats FCB's write completion.
        @Test func replyBeforeWriteCompletionHoldsTheSlotUntilTheWriteReturns() async {
            let gate = AsyncGate()
            let h = await connected(wrap: { gatedWrites($0, code: 0x14, gate: gate) })
            let session = h.session
            let events = h.session.events()
            let a = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            let (_, replied) = await collect(events) { $0.frameValue == .battery(millivolts: 3700) }
            #expect(replied)
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!a.isDone)
            let b = Outcome.start {
                try await session.request(MeshCoreCommand.deviceQuery(), collecting: [], until: [0x0D], timeout: .seconds(5))
            }
            try? await Task.sleep(for: .milliseconds(300))
            #expect(h.device.receivedFrames.filter { $0.first == 0x16 }.count == 1)   // the handshake's only
            await gate.open()
            #expect(await a.wait(timeout: .seconds(3)))
            #expect(a.value == [.battery(millivolts: 3700)])
            #expect(await b.wait(timeout: .seconds(3)))
            #expect(h.device.receivedFrames.filter { $0.first == 0x16 }.count == 2)
            if case .deviceInfo? = b.value?.last {} else { Issue.record("B got \(String(describing: b.result))") }
            await h.session.disconnect()
        }

        /// Controller ruling 4: a silence timeout fails the caller but keeps the
        /// slot until FCB's write returns.
        @Test func timeoutBeforeWriteCompletionHoldsTheSlotUntilTheWriteReturns() async {
            let gate = AsyncGate()
            let clock = TestClock<Duration>()
            let h = await connected(clock: clock, wrap: { gatedWrites($0, code: 0x14, gate: gate) })
            h.device.silentCommands = [0x14]
            let session = h.session
            let a = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            #expect(await waitForSleep(clock))
            await clock.advance(by: .milliseconds(5100))
            #expect(await a.wait(timeout: .seconds(2)))
            #expect(a.error == .timedOut)
            let b = Outcome.start {
                try await session.request(MeshCoreCommand.deviceQuery(), collecting: [], until: [0x0D], timeout: .seconds(5))
            }
            try? await Task.sleep(for: .milliseconds(300))
            #expect(h.device.receivedFrames.filter { $0.first == 0x16 }.count == 1)   // the handshake's only
            await gate.open()
            #expect(await b.wait(timeout: .seconds(3)))
            #expect(h.device.receivedFrames.filter { $0.first == 0x16 }.count == 2)
            if case .deviceInfo? = b.value?.last {} else { Issue.record("B got \(String(describing: b.result))") }
            await h.session.disconnect()
        }

        @Test func concurrentSendsAllComplete() async {
            let h = await connected()
            let session = h.session
            let payloads = (0..<8).map { Data([0xC0, UInt8($0)]) }
            let calls = payloads.map { payload in
                Outcome.start { try await session.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: payload) }
            }
            #expect(await waitUntil(timeout: .seconds(10)) { calls.allSatisfy(\.isDone) })
            #expect(calls.allSatisfy { $0.value != nil })
            let sent = h.device.receivedFrames.filter { $0.first == 0x3E }
            let expected = payloads.map { MeshCoreCommand.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: $0) }
            #expect(sent.count == 8)
            #expect(Set(sent) == Set(expected))
            await h.session.disconnect()
        }

        // MARK: Frame limit

        @Test func frameOfOneSeventyThreeBytesIsWritten() async throws {
            let h = await connected()
            let frame = MeshCoreCommand.sendChannelText(channelIndex: 0, timestamp: 0,
                                                        text: String(repeating: "a", count: 166))
            #expect(frame.count == 173)
            _ = try await h.session.request(frame, collecting: [], until: [0x00, 0x01], timeout: .seconds(5))
            #expect(h.device.receivedFrames.last?.count == 173)
            await h.session.disconnect()
        }

        @Test func frameOfOneSeventyFourBytesThrowsAndWritesNothing() async {
            let h = await connected()
            let writes = LockIsolated(0)
            h.device.onWrite = { _ in writes.withValue { $0 += 1 } }
            let frame = MeshCoreCommand.sendChannelText(channelIndex: 0, timestamp: 0,
                                                        text: String(repeating: "a", count: 167))
            #expect(frame.count == 174)
            await #expect(throws: MeshCoreSessionError.frameTooLarge) {
                try await h.session.request(frame, collecting: [], until: [0x00, 0x01], timeout: .seconds(5))
            }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(writes.value == 0)
            h.device.onWrite = nil
            await h.session.disconnect()
        }

        @Test func frameLargerThanTheLinkMaximumThrows() async {
            let h = await connected(wrap: { base in
                var client = base
                client.maximumWriteValueLength = { _, _ in 20 }
                return client
            })
            let writes = LockIsolated(0)
            h.device.onWrite = { _ in writes.withValue { $0 += 1 } }
            let frame = MeshCoreCommand.sendChannelText(channelIndex: 0, timestamp: 0, text: String(repeating: "a", count: 14))
            #expect(frame.count == 21)
            await #expect(throws: MeshCoreSessionError.frameTooLarge) {
                try await h.session.request(frame, collecting: [], until: [0x00, 0x01], timeout: .seconds(5))
            }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(writes.value == 0)
            h.device.onWrite = nil
            await h.session.disconnect()
        }

        @Test func disconnectMidRequestThrowsNotConnectedPromptly() async {
            let h = await connected()
            h.device.silentCommands = [0x14]
            let session = h.session
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(30))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            await h.session.disconnect()
            #expect(await call.wait(timeout: .seconds(3)))
            #expect(call.error == .notConnected)
        }

        // MARK: sendChannelData

        @Test func sendChannelDataWritesExactBytes() async throws {
            let h = await connected()
            try await h.session.sendChannelData(channelIndex: 2, dataType: 0xFFFF, payload: Data([0xAA]))
            #expect(h.device.receivedFrames.last == Data([0x3E, 0x02, 0xFF, 0xFF, 0xFF, 0xAA]))
            await h.session.disconnect()
        }

        @Test func sendChannelDataMapsTheRadioErrorCode() async {
            let h = await connected()
            h.device.errorReplies[0x3E] = 3
            await #expect(throws: MeshCoreSessionError.radioError(code: 3)) {
                try await h.session.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: Data([0xAA]))
            }
            await h.session.disconnect()
        }

        @Test func sendChannelDataAtTheFirmwareLimits() async throws {
            let h = await connected()
            try await h.session.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: Data(repeating: 1, count: 165))
            await #expect(throws: MeshCoreSessionError.radioError(code: 6)) {
                try await h.session.sendChannelData(channelIndex: 1, dataType: 0xFFFF,
                                                    payload: Data(repeating: 1, count: 166))
            }
            let writtenBefore = h.device.receivedFrames.count
            await #expect(throws: MeshCoreSessionError.frameTooLarge) {
                try await h.session.sendChannelData(channelIndex: 1, dataType: 0xFFFF,
                                                    payload: Data(repeating: 1, count: 169))
            }
            #expect(h.device.receivedFrames.count == writtenBefore)
            await h.session.disconnect()
        }

        @Test func sendChannelDataBelowFirmwareElevenThrowsWithoutWriting() async throws {
            let old = await connected(fwVer: 10)
            await #expect(throws: MeshCoreSessionError.firmwareTooOld) {
                try await old.session.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: Data([0xAA]))
            }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!written(old, code: 0x3E))
            await old.session.disconnect()

            let eleven = await connected(fwVer: 11)
            try await eleven.session.sendChannelData(channelIndex: 1, dataType: 0xFFFF, payload: Data([0xAA]))
            #expect(written(eleven, code: 0x3E))
            await eleven.session.disconnect()
        }

        // MARK: Channel slots

        @Test func channelsReturnsEverySlot() async throws {
            let h = await connected()
            let slots = try await h.session.channels()
            #expect(slots.count == 8)
            #expect(slots.first == MeshCoreChannel(index: 0, name: "Public", secret: MeshCoreGATT.publicChannelSecret))
            #expect(slots.dropFirst().first == MeshCoreChannel(index: 1, name: "", secret: Data(repeating: 0, count: 16)))
            await h.session.disconnect()
        }

        @Test func setChannelThenChannelsRoundTrips() async throws {
            let h = await connected()
            let secret = Data((0..<16).map { UInt8($0 + 0x10) })
            try await h.session.setChannel(index: 3, name: "RNSTunnel", secret: secret)
            let slots = try await h.session.channels()
            #expect(slots.count == 8)
            #expect(slots.dropFirst(3).first == MeshCoreChannel(index: 3, name: "RNSTunnel", secret: secret))
            await h.session.disconnect()
        }

        @Test func clearingASlotWritesEmptyNameAndZeroSecret() async throws {
            let h = await connected()
            h.device.channelSlots[2] = MeshCoreChannel(index: 2, name: "Old", secret: Data(repeating: 7, count: 16))
            let zeros = Data(repeating: 0, count: 16)
            try await h.session.setChannel(index: 2, name: "", secret: zeros)
            #expect(h.device.receivedFrames.last == MeshCoreCommand.setChannel(index: 2, name: "", secret: zeros))
            #expect(h.device.channelSlots[2] == MeshCoreChannel(index: 2, name: "", secret: zeros))
            await h.session.disconnect()
        }

        @Test func setChannelRejectsAWrongSecretLengthWithoutWriting() async {
            let h = await connected()
            await #expect(throws: MeshCoreSessionError.radioError(code: nil)) {
                try await h.session.setChannel(index: 3, name: "Wide", secret: Data(repeating: 1, count: 32))
            }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!written(h, code: 0x20))
            await h.session.disconnect()
        }

        /// Controller ruling 3: a terminator that does not decode ends the exchange
        /// with nothing collected. A typed method throws; it never returns a default.
        @Test func undecodableTerminatorThrows() async {
            let h = await connected()
            let device = h.device
            device.silentCommands = [0x1F]
            device.onWrite = { data in
                // A CHANNEL_INFO cut off after the index: does not decode.
                if data.first == 0x1F { device.injectRawFrame(Data([0x12, data.dropFirst().first ?? 0])) }
            }
            await #expect(throws: MeshCoreSessionError.radioError(code: nil)) {
                try await h.session.channels()
            }
            device.onWrite = nil
            await h.session.disconnect()
        }

        /// A late CHANNEL_INFO from an earlier, timed-out `getChannel(3)` answers
        /// `getChannel(0)`. `channels()` throws instead of listing slot 3 as slot 0.
        @Test func channelReplyForTheWrongIndexThrows() async {
            let h = await connected()
            let device = h.device
            device.silentCommands = [0x1F]
            device.onWrite = { data in
                guard data.first == 0x1F else { return }
                // RESP_CODE_CHANNEL_INFO (MyMesh.cpp:1756-1763) for slot 3, whatever was asked.
                var reply = Data([0x12, 3])
                reply.append(Data("Other".utf8))
                reply.append(Data(repeating: 0, count: 32 - 5))
                reply.append(Data(repeating: 0x33, count: 16))
                device.injectRawFrame(reply)
            }
            let session = h.session
            let call = Outcome.start { try await session.channels() }
            #expect(await call.wait(timeout: .seconds(3)))
            #expect(call.error == .radioError(code: nil))
            #expect(call.value == nil)
            device.onWrite = nil
            await h.session.disconnect()
        }
    }
}
