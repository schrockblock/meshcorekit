import Foundation
import Testing
@testable import MeshCoreKit

@Suite struct MeshCoreFrameTests {
    // MARK: - Encoders (byte-exact, transcribed from the reference)

    @Test func appStartEncodesVersionReservedAndName() {
        let d = MeshCoreCommand.appStart(appName: "mccli")
        #expect([UInt8](d) == [0x01,0x03,0x20,0x20,0x20,0x20,0x20,0x20,0x6D,0x63,0x63,0x6C,0x69])
    }
    @Test func deviceQueryEncodes() {
        #expect([UInt8](MeshCoreCommand.deviceQuery()) == [0x16,0x03])
    }
    @Test func setDeviceTimeEncodesLE() {
        #expect([UInt8](MeshCoreCommand.setDeviceTime(0x11223344)) == [0x06,0x44,0x33,0x22,0x11])
    }
    @Test func getContactsEncodes() {
        #expect([UInt8](MeshCoreCommand.getContacts()) == [0x04])
    }
    @Test func getChannelEncodesIndex() {
        #expect([UInt8](MeshCoreCommand.getChannel(index: 0)) == [0x1F,0x00])
    }
    @Test func sendDirectTextEncodesFullFrame() {
        let key = Data((0..<32).map { UInt8($0) })
        let d = MeshCoreCommand.sendDirectText(destKey: key, timestamp: 0x11223344, text: "hi")
        let expected: [UInt8] = [0x02,0x00,0x00,0x44,0x33,0x22,0x11, 0x00,0x01,0x02,0x03,0x04,0x05, 0x68,0x69]
        #expect([UInt8](d) == expected)
        #expect(d.count == 15)
    }
    @Test func sendChannelDataEncodesAFloodFrame() {
        let d = MeshCoreCommand.sendChannelData(channelIndex: 2, dataType: 0x1234, payload: Data([0xAA, 0xBB]))
        #expect([UInt8](d) == [0x3E, 0x02, 0xFF, 0x34, 0x12, 0xAA, 0xBB])
    }
    @Test func setChannelEncodesFiftyBytes() {
        let secret = Data((0..<16).map { UInt8(0xA0 + $0) })
        let d = MeshCoreCommand.setChannel(index: 3, name: "Public", secret: secret)
        let b = [UInt8](d)
        #expect(b.count == 50)
        guard b.count == 50 else { return }
        #expect(b[0] == 0x20)
        #expect(b[1] == 3)
        #expect(Array(b[2..<8]) == Array("Public".utf8))
        #expect(Array(b[8..<34]) == [UInt8](repeating: 0, count: 26))
        #expect(Data(b[34..<50]) == secret)
    }
    @Test func setChannelKeepsLongNamesToThirtyOneBytesOnACharacterBoundary() {
        let name = String(repeating: "a", count: 30) + "é"
        #expect(name.utf8.count == 32)
        let d = MeshCoreCommand.setChannel(index: 0, name: name, secret: Data(repeating: 0x11, count: 16))
        let b = [UInt8](d)
        #expect(b.count == 50)
        guard b.count == 50 else { return }
        #expect(Array(b[2..<32]) == [UInt8](repeating: 0x61, count: 30))
        #expect(b[32] == 0)
        #expect(b[33] == 0)
        let nameField = b[2..<33].prefix(while: { $0 != 0 })
        #expect(String(bytes: nameField, encoding: .utf8) == String(repeating: "a", count: 30))
        #expect(Data(b[34..<50]) == Data(repeating: 0x11, count: 16))
    }
    @Test func sendChannelTextEncodesFrame() {
        let d = MeshCoreCommand.sendChannelText(channelIndex: 0, timestamp: 0x11223344, text: "gm")
        #expect([UInt8](d) == [0x03,0x00,0x00,0x44,0x33,0x22,0x11,0x67,0x6D])
    }
    @Test func syncAndBatteryEncode() {
        #expect([UInt8](MeshCoreCommand.syncNextMessage()) == [0x0A])
        #expect([UInt8](MeshCoreCommand.getBattery()) == [0x14])
    }

    // MARK: - Decoders (hand-built frames → expected values)

    @Test func decodesSingleByteFrames() throws {
        #expect(try MeshCoreFrame.decode(Data([0x00])) == .ok)
        #expect(try MeshCoreFrame.decode(Data([0x01])) == .error(code: nil))
        #expect(try MeshCoreFrame.decode(Data([0x04])) == .contactEnd)
        #expect(try MeshCoreFrame.decode(Data([0x0A])) == .noMoreMsgs)
        #expect(try MeshCoreFrame.decode(Data([0x83])) == .msgWaiting)
        #expect(try MeshCoreFrame.decode(Data([0x8F])) == .contactDeleted)
    }
    @Test func decodesErrorCode() throws {
        #expect(try MeshCoreFrame.decode(Data([0x01, 0x03])) == .error(code: 3))
    }
    @Test func decodesChannelDataRecv() throws {
        let f = try MeshCoreFrame.decode(Data([0x1B,0xF0,0x00,0x00,0x03,0xFF,0xFF,0xFF,0x02,0xAB,0xCD]))
        #expect(f == .channelDataRecv(channelIndex: 3, dataType: 0xFFFF, payload: Data([0xAB, 0xCD])))
    }
    @Test func channelDataRecvWithZeroLengthHasAnEmptyPayload() throws {
        let f = try MeshCoreFrame.decode(Data([0x1B,0xF0,0x00,0x00,0x03,0xFF,0x34,0x12,0x00]))
        #expect(f == .channelDataRecv(channelIndex: 3, dataType: 0x1234, payload: Data()))
    }
    @Test func channelDataRecvShorterThanItsHeaderThrows() {
        #expect(throws: MeshCoreFrameError.decodeFailed) {
            _ = try MeshCoreFrame.decode(Data([0x1B,0xF0,0x00,0x00,0x03,0xFF,0xFF,0xFF]))
        }
    }
    @Test func channelDataRecvLengthBeyondTheFrameThrows() {
        #expect(throws: MeshCoreFrameError.decodeFailed) {
            _ = try MeshCoreFrame.decode(Data([0x1B,0xF0,0x00,0x00,0x03,0xFF,0xFF,0xFF,0x05,0xAB]))
        }
    }
    @Test func decodesRawData() throws {
        let f = try MeshCoreFrame.decode(Data([0x84,0xF0,0xC4,0xFF,0x01,0x02]))
        #expect(f == .rawData(payload: Data([0x01, 0x02])))
    }
    @Test func rawDataShorterThanItsHeaderThrows() {
        #expect(throws: MeshCoreFrameError.decodeFailed) {
            _ = try MeshCoreFrame.decode(Data([0x84,0xF0,0xC4]))
        }
    }
    @Test func decodesContactStartCount() throws {
        let f = try MeshCoreFrame.decode(Data([0x02,0x03,0x00,0x00,0x00]))
        #expect(f == .contactStart(count: 3))
    }
    /// MyMesh.cpp:1085-1116, companion-v1.18.0. Coordinates are non-zero so a wrong offset shows.
    static let firmwareSelfInfo: Data = {
        var b: [UInt8] = [0x05, 0x01, 22, 22]           // code, ADV_TYPE_CHAT, tx, max_tx
        b += (0..<32).map { UInt8(0x40 + $0) }          // pub_key at 4
        b += [0xC0, 0xE1, 0x4F, 0x02]                   // lat at 36
        b += [0x80, 0x1A, 0xB8, 0xF8]                   // lon at 40
        b += [1, 0, 0, 0]                               // multi_acks, loc_policy, telemetry, manual_add
        b += [0x38, 0xF6, 0x0D, 0x00]                   // freq_khz 915000 at 48
        b += [0x90, 0xD0, 0x03, 0x00]                   // bw_hz 250000 at 52
        b += [10, 5]                                    // sf at 56, cr at 57
        b += Array("Ell's T-Deck".utf8)                 // name from 58, no terminator
        return Data(b)
    }()

    @Test func selfInfoReadsTheKeyAtByteFourAndTheNameAtByteFiftyEight() throws {
        guard case .selfInfo(let key, let name, _, _, _, _) = try MeshCoreFrame.decode(Self.firmwareSelfInfo)
        else { Issue.record("not selfInfo"); return }
        #expect(key == Data((0..<32).map { UInt8(0x40 + $0) }))
        #expect(name == "Ell's T-Deck")
    }

    @Test func selfInfoReadsTheLoRaParameters() throws {
        guard case .selfInfo(_, _, let freq, let bw, let sf, let cr) = try MeshCoreFrame.decode(Self.firmwareSelfInfo)
        else { Issue.record("not selfInfo"); return }
        #expect(freq == 915_000)
        #expect(bw == 250_000)
        #expect(sf == 10)
        #expect(cr == 5)
    }

    @Test func selfInfoOfFiftyEightBytesHasAnEmptyName() throws {
        guard case .selfInfo(let key, let name, _, _, _, _) = try MeshCoreFrame.decode(Self.firmwareSelfInfo.prefix(58))
        else { Issue.record("not selfInfo"); return }
        #expect(key == Data((0..<32).map { UInt8(0x40 + $0) }))
        #expect(name == "")
    }

    @Test func selfInfoOfFiftySevenBytesThrows() {
        #expect(throws: MeshCoreFrameError.decodeFailed) {
            _ = try MeshCoreFrame.decode(Self.firmwareSelfInfo.prefix(57))
        }
    }
    @Test func decodesMsgSentAckAndTimeout() throws {
        // route_flag 0, expected_ack DE AD BE EF (LE), timeout 5000 (0x1388) LE
        let f = try MeshCoreFrame.decode(Data([0x06,0x00,0xEF,0xBE,0xAD,0xDE,0x88,0x13,0x00,0x00]))
        #expect(f == .msgSent(routeFlag: 0, expectedAck: 0xDEADBEEF, suggestedTimeoutMs: 5000))
    }
    @Test func decodesBatteryMillivolts() throws {
        let f = try MeshCoreFrame.decode(Data([0x0C,0x74,0x0E]))  // 3700 mV LE
        #expect(f == .battery(millivolts: 3700))
    }
    @Test func decodesDeviceInfoV3() throws {
        var bytes = [UInt8](repeating: 0, count: 80)
        bytes[0] = 0x0D
        bytes[1] = 13          // fw_ver
        bytes[3] = 8           // max_channels
        let verBytes = Array("1.16.0".utf8)
        for (i, byte) in verBytes.enumerated() { bytes[60 + i] = byte }
        let f = try MeshCoreFrame.decode(Data(bytes))
        #expect(f == .deviceInfo(fwVer: 13, maxChannels: 8, ver: "1.16.0"))
    }
    @Test func decodesDeviceInfoBelowV3AsSingleByte() throws {
        let f = try MeshCoreFrame.decode(Data([0x0D, 0x02]))  // fw_ver 2
        #expect(f == .deviceInfo(fwVer: 2, maxChannels: 0, ver: ""))
    }
    @Test func decodesContactFullLayout() throws {
        var bytes = [UInt8](repeating: 0, count: 136)
        bytes[0] = 0x03
        for i in 0..<32 { bytes[1 + i] = UInt8(0xA0 + i) }  // pubkey
        bytes[33] = 1  // type CHAT
        let name = Array("Alice".utf8)
        for (i, byte) in name.enumerated() { bytes[100 + i] = byte }
        // last_advert LE: 0x12345678 → bytes [0x78, 0x56, 0x34, 0x12]
        bytes[132] = 0x78; bytes[133] = 0x56; bytes[134] = 0x34; bytes[135] = 0x12
        let f = try MeshCoreFrame.decode(Data(bytes))
        let key = Data((0..<32).map { UInt8(0xA0 + $0) })
        #expect(f == .contact(MeshCoreContact(publicKey: key, type: 1, advName: "Alice", lastAdvert: 0x12345678)))
    }
    @Test func decodesNewAdvertAsContactStruct() throws {
        var bytes = [UInt8](repeating: 0, count: 136)
        bytes[0] = 0x8A
        for i in 0..<32 { bytes[1 + i] = UInt8(0xC0) }
        bytes[33] = 1
        let f = try MeshCoreFrame.decode(Data(bytes))
        #expect(f == .newAdvert(MeshCoreContact(publicKey: Data(repeating: 0xC0, count: 32), type: 1, advName: "", lastAdvert: 0)))
    }
    @Test func decodesContactMsgV3PlainText() throws {
        var bytes: [UInt8] = [0x10, 0x00, 0x00, 0x00]  // code, snr, 2 reserved
        bytes += [0x01,0x02,0x03,0x04,0x05,0x06]        // prefix (6)
        bytes += [0xFF]                                  // path_len
        bytes += [0x00]                                  // txt_type plain
        bytes += [0x00,0x00,0x00,0x00]                   // sender_ts 0
        bytes += Array("hey".utf8)
        let f = try MeshCoreFrame.decode(Data(bytes))
        #expect(f == .contactMsgRecvV3(prefix: Data([0x01,0x02,0x03,0x04,0x05,0x06]), txtType: 0, senderTimestamp: 0, text: "hey"))
    }
    @Test func decodesContactMsgV3SignedSkipsSignature() throws {
        var bytes: [UInt8] = [0x10, 0x00, 0x00, 0x00]
        bytes += [0x0A,0x0B,0x0C,0x0D,0x0E,0x0F]        // prefix
        bytes += [0xFF]                                  // path_len
        bytes += [0x02]                                  // txt_type signed
        bytes += [0x00,0x00,0x00,0x00]                   // sender_ts
        bytes += [0xDE,0xAD,0xBE,0xEF]                   // signature (skipped)
        bytes += Array("signed".utf8)
        let f = try MeshCoreFrame.decode(Data(bytes))
        #expect(f == .contactMsgRecvV3(prefix: Data([0x0A,0x0B,0x0C,0x0D,0x0E,0x0F]), txtType: 2, senderTimestamp: 0, text: "signed"))
    }
    @Test func decodesChannelMsgV3() throws {
        var bytes: [UInt8] = [0x11, 0x00, 0x00, 0x00]  // code, snr, 2 reserved
        bytes += [0x00]                                  // channel_idx 0
        bytes += [0xFF]                                  // path_len
        bytes += [0x00]                                  // txt_type
        bytes += [0x00,0x00,0x00,0x00]                   // sender_ts
        bytes += Array("Alice: hi".utf8)
        let f = try MeshCoreFrame.decode(Data(bytes))
        #expect(f == .channelMsgRecvV3(channelIndex: 0, txtType: 0, senderTimestamp: 0, text: "Alice: hi"))
    }
    @Test func decodesChannelInfoNameAndSecret() throws {
        var bytes = [UInt8](repeating: 0, count: 50)
        bytes[0] = 0x12
        bytes[1] = 0  // index
        let name = Array("Public".utf8)
        for (i, byte) in name.enumerated() { bytes[2 + i] = byte }
        let secret: [UInt8] = [0x8b,0x33,0x87,0xe9,0xc5,0xcd,0xea,0x6a,0xc9,0xe5,0xed,0xba,0xa1,0x15,0xcd,0x72]
        for (i, byte) in secret.enumerated() { bytes[34 + i] = byte }
        let f = try MeshCoreFrame.decode(Data(bytes))
        #expect(f == .channelInfo(index: 0, name: "Public", secret: Data(secret)))
    }
    @Test func decodesAdvertKey() throws {
        var bytes: [UInt8] = [0x80]
        bytes += (0..<32).map { _ in UInt8(0x11) }
        #expect(try MeshCoreFrame.decode(Data(bytes)) == .advert(publicKey: Data(repeating: 0x11, count: 32)))
    }
    @Test func decodesSendConfirmedAck() throws {
        let f = try MeshCoreFrame.decode(Data([0x82,0xEF,0xBE,0xAD,0xDE,0x00,0x00,0x00,0x00]))
        #expect(f == .sendConfirmed(ack: 0xDEADBEEF))
    }
    @Test func unknownCodePassesThrough() throws {
        #expect(try MeshCoreFrame.decode(Data([0x7E])) == .unknown(code: 0x7E))
    }
    @Test func emptyFrameThrowsDecodeFailed() {
        #expect(throws: MeshCoreFrameError.decodeFailed) { _ = try MeshCoreFrame.decode(Data()) }
    }
    @Test func truncatedSelfInfoThrows() {
        #expect(throws: MeshCoreFrameError.decodeFailed) { _ = try MeshCoreFrame.decode(Data([0x05, 0x01, 0x02])) }
    }
    @Test func truncatedContactThrows() {
        #expect(throws: MeshCoreFrameError.decodeFailed) { _ = try MeshCoreFrame.decode(Data([0x03, 0x01])) }
    }
    @Test func truncatedDeviceInfoV3Throws() {
        // fw_ver 13 but frame too short for the full layout.
        #expect(throws: MeshCoreFrameError.decodeFailed) { _ = try MeshCoreFrame.decode(Data([0x0D, 13, 0, 8])) }
    }
}
