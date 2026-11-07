@preconcurrency import CoreBluetoothMock
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

private func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
}

/// Writes one command and returns the first reply's bytes.
private func exchange(_ command: Data, _ radio: MockRadio,
                      _ notifications: AsyncThrowingStream<Data, any Error>) async throws -> [UInt8] {
    async let collected = rawCollect(notifications, count: 1)
    try await rawWrite(command, radio)
    return (await collected).first.map { [UInt8]($0) } ?? []
}

private func decoded(_ frames: [Data]) -> [MeshCoreFrame] {
    frames.compactMap { try? MeshCoreFrame.decode($0) }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct MockRadioTests {
        // MARK: Moved from Meshtastified's MeshCoreMockTransportTests

        @Test func appStartYieldsSelfInfo() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 1)
            try await rawWrite(MeshCoreCommand.appStart(appName: "mccli"), radio)
            let frames = decoded(await collected)
            #expect(frames.first == .selfInfo(publicKey: MockMeshCoreDevice.selfKey, name: "MockCore",
                                              frequencyKHz: 915_000, bandwidthHz: 250_000,
                                              spreadingFactor: 10, codingRate: 5))
        }

        @Test func deviceQueryYieldsDeviceInfoV13() async throws {
            let radio = await makeMockRadio(device: MockMeshCoreDevice(fwVer: 13))
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 1)
            try await rawWrite(MeshCoreCommand.deviceQuery(), radio)
            let frames = decoded(await collected)
            #expect(frames.first == .deviceInfo(fwVer: 13, maxChannels: 8, ver: "1.16.0"))
        }

        @Test func deviceQueryBelowV3YieldsSingleByteInfo() async throws {
            let radio = await makeMockRadio(device: MockMeshCoreDevice(fwVer: 2))
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 1)
            try await rawWrite(MeshCoreCommand.deviceQuery(), radio)
            let frames = decoded(await collected)
            #expect(frames.first == .deviceInfo(fwVer: 2, maxChannels: 0, ver: ""))
        }

        @Test func getContactsYieldsStartThreeContactsEnd() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 5)
            try await rawWrite(MeshCoreCommand.getContacts(), radio)
            let frames = decoded(await collected)
            #expect(frames.first == .contactStart(count: 3))
            #expect(frames.last == .contactEnd, "\(frames)")
            let contacts = frames.compactMap { f -> MeshCoreContact? in
                if case .contact(let c) = f { return c }
                return nil
            }
            #expect(contacts.count == 3)
            #expect(contacts.contains { $0.advName == "Alice" && $0.publicKey == MockMeshCoreDevice.aliceKey && $0.type == 1 })
        }

        @Test func getChannelZeroYieldsPublicSecret() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 1)
            try await rawWrite(MeshCoreCommand.getChannel(index: 0), radio)
            let frames = decoded(await collected)
            #expect(frames.first == .channelInfo(index: 0, name: "Public", secret: MeshCoreGATT.publicChannelSecret))
        }

        @Test func directSendYieldsMsgSentThenConfirmed() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 2)
            let key = MockMeshCoreDevice.aliceKey
            try await rawWrite(MeshCoreCommand.sendDirectText(destKey: key, timestamp: 0, text: "hi"), radio)
            let frames = decoded(await collected)
            // Deterministic ack = first 4 bytes of aliceKey (0xB0 repeated) LE.
            let expectedAck: UInt32 = 0xB0B0B0B0
            #expect(frames.first == .msgSent(routeFlag: 0, expectedAck: expectedAck, suggestedTimeoutMs: 5000))
            #expect(frames.contains(.sendConfirmed(ack: expectedAck)))
        }

        // MARK: New, byte-level against firmware layouts

        @Test func selfInfoIsAtTheFirmwareLayout() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let raw = try await exchange(MeshCoreCommand.appStart(appName: "mccli"), radio, notifications)
            #expect(raw.count == 66)
            guard raw.count >= 58 else { return }
            #expect(raw[0] == 0x05)
            #expect(Data(raw[4..<36]) == MockMeshCoreDevice.selfKey)
            #expect(le32(raw, 48) == 915_000)
            #expect(le32(raw, 52) == 250_000)
            #expect(raw[56] == 10)
            #expect(raw[57] == 5)
            #expect(String(decoding: raw[58...], as: UTF8.self) == "MockCore")
        }

        @Test func setTimeRepliesOkOrIllegalArgWhenTheClockIsAhead() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            #expect(try await exchange(MeshCoreCommand.setDeviceTime(1_000), radio, notifications) == [0x00])
            radio.device.rtcSeconds = 2_000
            #expect(try await exchange(MeshCoreCommand.setDeviceTime(1_000), radio, notifications) == [0x01, 0x06])
        }

        @Test func sendChannelDataRepliesOkAndIsRecorded() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frame = MeshCoreCommand.sendChannelData(channelIndex: 0, dataType: 0xFFFF, payload: Data([1, 2, 3]))
            #expect(try await exchange(frame, radio, notifications) == [0x00])
            #expect(radio.device.receivedFrames.last == frame)
        }

        @Test func sendChannelDataOverOneSixtyFiveIsIllegal() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let fits = MeshCoreCommand.sendChannelData(channelIndex: 0, dataType: 0xFFFF, payload: Data(repeating: 7, count: 165))
            let over = MeshCoreCommand.sendChannelData(channelIndex: 0, dataType: 0xFFFF, payload: Data(repeating: 7, count: 166))
            #expect(try await exchange(fits, radio, notifications) == [0x00])
            #expect(try await exchange(over, radio, notifications) == [0x01, 0x06])
        }

        @Test func sendChannelDataTypeZeroIsIllegal() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frame = MeshCoreCommand.sendChannelData(channelIndex: 0, dataType: 0x0000, payload: Data([1]))
            #expect(try await exchange(frame, radio, notifications) == [0x01, 0x06])
        }

        @Test func sendChannelDataToABadSlotIsNotFound() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frame = MeshCoreCommand.sendChannelData(channelIndex: 200, dataType: 0xFFFF, payload: Data([1]))
            #expect(try await exchange(frame, radio, notifications) == [0x01, 0x02])
        }

        @Test func setChannelThenGetChannelRoundTrips() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let secret = Data((0..<16).map { UInt8($0 + 0x40) })
            let set = MeshCoreCommand.setChannel(index: 3, name: "Tunnel", secret: secret)
            #expect(try await exchange(set, radio, notifications) == [0x00])
            let raw = try await exchange(MeshCoreCommand.getChannel(index: 3), radio, notifications)
            #expect((try? MeshCoreFrame.decode(Data(raw))) == .channelInfo(index: 3, name: "Tunnel", secret: secret))
        }

        @Test func getChannelPastTheLastSlotIsNotFound() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            #expect(try await exchange(MeshCoreCommand.getChannel(index: 8), radio, notifications) == [0x01, 0x02])
        }

        @Test func injectedChannelDataPushesThenSyncServesThenEnds() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let push = rawCollect(notifications, count: 1)
            radio.device.injectChannelData(Data([0xCA, 0xFE]), channelIndex: 2, dataType: 0x0102)
            #expect((await push).map { [UInt8]($0) } == [[0x83]])
            let served = try await exchange(MeshCoreCommand.syncNextMessage(), radio, notifications)
            #expect(served.first == 0x1B)
            #expect((try? MeshCoreFrame.decode(Data(served))) ==
                    .channelDataRecv(channelIndex: 2, dataType: 0x0102, payload: Data([0xCA, 0xFE])))
            #expect(try await exchange(MeshCoreCommand.syncNextMessage(), radio, notifications) == [0x0A])
        }

        @Test func injectedRawDataPushesEightyFour() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let push = rawCollect(notifications, count: 1)
            radio.device.injectRawData(Data([0x01, 0x02, 0x03]))
            let raw = (await push).first.map { [UInt8]($0) } ?? []
            #expect(raw.count == 7)
            guard raw.count == 7 else { return }
            #expect(raw[0] == 0x84)
            #expect(raw[3] == 0xFF)
            #expect(Array(raw[4...]) == [0x01, 0x02, 0x03])
        }

        @Test func directTextIsReadAfterTheSixBytePrefix() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frame = MeshCoreCommand.sendDirectText(destKey: MockMeshCoreDevice.aliceKey, timestamp: 0, text: "hi")
            let reply = try await exchange(frame, radio, notifications)
            #expect(reply.first == 0x06)
            #expect(radio.device.receivedDirectTexts.last == "hi")
        }

        @Test func directTextToAnUnknownPrefixIsNotFound() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frame = MeshCoreCommand.sendDirectText(destKey: Data(repeating: 0x5A, count: 32), timestamp: 0, text: "hi")
            #expect(try await exchange(frame, radio, notifications) == [0x01, 0x02])
        }

        @Test func unknownCommandIsUnsupported() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            #expect(try await exchange(Data([0x7E]), radio, notifications) == [0x01, 0x01])
        }

        @Test func silentCommandGetsNoReply() async throws {
            let radio = await makeMockRadio()
            radio.device.silentCommands = [0x14]
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 1)
            try await rawWrite(MeshCoreCommand.getBattery(), radio)
            try await Task.sleep(for: .milliseconds(300))
            try await rawWrite(MeshCoreCommand.deviceQuery(), radio)
            // The first notification after 300 ms of silence answers the second command.
            #expect((await collected).first?.first == 0x0D)
            #expect(radio.device.receivedFrames == [MeshCoreCommand.getBattery(), MeshCoreCommand.deviceQuery()])
        }
    }
}
