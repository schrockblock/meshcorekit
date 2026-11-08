import Foundation

public enum MeshCoreFrameError: Error, Equatable, Sendable {
    case decodeFailed
}

/// Pure MeshCore companion-protocol codec. No BLE, no actor, no dependency
/// beyond Foundation. All multi-byte integers little-endian; strings UTF-8;
/// one frame per BLE write/notification (no length prefix). Wire truth is the
/// firmware source: MeshCore `examples/companion_radio/MyMesh.cpp` at
/// companion-v1.18.0 (81dbae5). Where a protocol reference document disagrees
/// with that file, the firmware wins.
public enum MeshCoreCommand {
    /// 0x01, byte1 0x03 (requested version), 6 reserved spaces, then app name.
    public static func appStart(appName: String) -> Data {
        var d = Data([0x01, 0x03])
        d.append(Data(repeating: 0x20, count: 6))
        d.append(Data(appName.utf8))
        return d
    }
    /// 0x16 0x03.
    public static func deviceQuery() -> Data { Data([0x16, 0x03]) }
    /// 0x06 + 4-byte LE unix seconds.
    public static func setDeviceTime(_ unixSeconds: UInt32) -> Data {
        var d = Data([0x06]); d.appendLE(unixSeconds); return d
    }
    /// 0x04 (no lastmod filter — full fetch).
    public static func getContacts() -> Data { Data([0x04]) }
    /// 0x1F + 1-byte index.
    public static func getChannel(index: UInt8) -> Data { Data([0x1F, index]) }
    /// 0x02, txt_type 0x00, attempt 0, 4-byte LE ts, 6-byte dest key prefix, text.
    /// Firmware reads only the first 6 key bytes, then the text.
    public static func sendDirectText(destKey: Data, timestamp: UInt32, text: String) -> Data {
        var d = Data([0x02, 0x00, 0x00]); d.appendLE(timestamp)
        d.append(destKey.prefix(6)); d.append(Data(text.utf8)); return d
    }
    /// 0x3E, channel index, 0xFF (flood path), 2-byte LE data type, payload.
    public static func sendChannelData(channelIndex: UInt8, dataType: UInt16, payload: Data) -> Data {
        var d = Data([0x3E, channelIndex, 0xFF])
        d.append(UInt8(dataType & 0xFF)); d.append(UInt8(dataType >> 8))
        d.append(payload); return d
    }
    /// 0x20, index, 32-byte null-padded name (at most 31 bytes, cut on a
    /// character boundary so a terminator remains), 16-byte secret.
    public static func setChannel(index: UInt8, name: String, secret: Data) -> Data {
        var nameBytes = Data()
        for ch in name {
            let next = Data(String(ch).utf8)
            if nameBytes.count + next.count > 31 { break }
            nameBytes.append(next)
        }
        var d = Data([0x20, index])
        d.append(nameBytes)
        d.append(Data(repeating: 0, count: 32 - nameBytes.count))
        d.append(secret)
        return d
    }
    /// 0x03, reserved 0x00, 1-byte channel index, 4-byte LE ts, text.
    public static func sendChannelText(channelIndex: UInt8, timestamp: UInt32, text: String) -> Data {
        var d = Data([0x03, 0x00, channelIndex]); d.appendLE(timestamp)
        d.append(Data(text.utf8)); return d
    }
    /// 0x0A.
    public static func syncNextMessage() -> Data { Data([0x0A]) }
    /// 0x14.
    public static func getBattery() -> Data { Data([0x14]) }
}

public struct MeshCoreContact: Equatable, Sendable {
    public let publicKey: Data
    public let type: UInt8
    public let advName: String
    public let lastAdvert: UInt32
    public init(publicKey: Data, type: UInt8, advName: String, lastAdvert: UInt32) {
        self.publicKey = publicKey
        self.type = type
        self.advName = advName
        self.lastAdvert = lastAdvert
    }
}

public enum MeshCoreFrame: Equatable, Sendable {
    case ok
    case error(code: UInt8?)
    case contactStart(count: UInt32)
    case contact(MeshCoreContact)
    case contactEnd
    case selfInfo(publicKey: Data, name: String, frequencyKHz: UInt32, bandwidthHz: UInt32, spreadingFactor: UInt8, codingRate: UInt8)
    case msgSent(routeFlag: UInt8, expectedAck: UInt32, suggestedTimeoutMs: UInt32)
    case noMoreMsgs
    case battery(millivolts: UInt16)
    case deviceInfo(fwVer: UInt8, maxChannels: UInt8, ver: String)
    case contactMsgRecvV3(prefix: Data, txtType: UInt8, senderTimestamp: UInt32, text: String)
    case channelMsgRecvV3(channelIndex: UInt8, txtType: UInt8, senderTimestamp: UInt32, text: String)
    case channelInfo(index: UInt8, name: String, secret: Data)
    case advert(publicKey: Data)
    case sendConfirmed(ack: UInt32)
    case msgWaiting
    case newAdvert(MeshCoreContact)
    case contactDeleted
    case channelDataRecv(channelIndex: UInt8, dataType: UInt16, payload: Data)
    case rawData(payload: Data)
    case unknown(code: UInt8)

    public static func decode(_ data: Data) throws -> MeshCoreFrame {
        guard let code = data.first else { throw MeshCoreFrameError.decodeFailed }
        let b = [UInt8](data)  // 0-based indexing; b[0] == code
        switch code {
        case 0x00: return .ok
        case 0x01: return .error(code: b.count >= 2 ? b[1] : nil)
        case 0x04: return .contactEnd
        case 0x0A: return .noMoreMsgs
        case 0x83: return .msgWaiting
        case 0x8F: return .contactDeleted
        case 0x02:
            guard b.count >= 5 else { throw MeshCoreFrameError.decodeFailed }
            return .contactStart(count: le32(b, 1))
        case 0x05:
            // MyMesh.cpp:1085-1116: code adv_type tx max_tx | key(32) at 4 | lat lon at 36, 40 |
            // multi_acks loc_policy telemetry manual_add | freq_khz at 48 | bw_hz at 52 | sf 56 | cr 57 | name.
            guard b.count >= 58 else { throw MeshCoreFrameError.decodeFailed }
            return .selfInfo(
                publicKey: Data(b[4..<36]),
                name: decodeString(Array(b[58...])),
                frequencyKHz: le32(b, 48),
                bandwidthHz: le32(b, 52),
                spreadingFactor: b[56],
                codingRate: b[57])
        case 0x06:
            guard b.count >= 10 else { throw MeshCoreFrameError.decodeFailed }
            return .msgSent(routeFlag: b[1], expectedAck: le32(b, 2), suggestedTimeoutMs: le32(b, 6))
        case 0x0C:
            guard b.count >= 3 else { throw MeshCoreFrameError.decodeFailed }
            return .battery(millivolts: le16(b, 1))
        case 0x0D:
            guard b.count >= 2 else { throw MeshCoreFrameError.decodeFailed }
            let fwVer = b[1]
            if fwVer < 3 { return .deviceInfo(fwVer: fwVer, maxChannels: 0, ver: "") }
            guard b.count >= 80 else { throw MeshCoreFrameError.decodeFailed }
            let maxChannels = b[3]
            let ver = decodeFixed(b, 60, 20)
            return .deviceInfo(fwVer: fwVer, maxChannels: maxChannels, ver: ver)
        case 0x03, 0x8A:
            let contact = try decodeContact(b)
            return code == 0x03 ? .contact(contact) : .newAdvert(contact)
        case 0x10:
            guard b.count >= 16 else { throw MeshCoreFrameError.decodeFailed }
            let prefix = Data(b[4..<10])
            let txtType = b[11]
            let ts = le32(b, 12)
            let textStart = txtType == 2 ? 20 : 16
            guard b.count >= textStart else { throw MeshCoreFrameError.decodeFailed }
            let text = decodeString(Array(b[textStart...]))
            return .contactMsgRecvV3(prefix: prefix, txtType: txtType, senderTimestamp: ts, text: text)
        case 0x11:
            guard b.count >= 11 else { throw MeshCoreFrameError.decodeFailed }
            let channelIdx = b[4]
            let txtType = b[6]
            let ts = le32(b, 7)
            let text = b.count > 11 ? decodeString(Array(b[11...])) : ""
            return .channelMsgRecvV3(channelIndex: channelIdx, txtType: txtType, senderTimestamp: ts, text: text)
        case 0x12:
            guard b.count >= 50 else { throw MeshCoreFrameError.decodeFailed }
            let name = decodeFixed(b, 2, 32)
            let secret = Data(b[34..<50])
            return .channelInfo(index: b[1], name: name, secret: secret)
        case 0x80:
            guard b.count >= 33 else { throw MeshCoreFrameError.decodeFailed }
            return .advert(publicKey: Data(b[1..<33]))
        case 0x82:
            guard b.count >= 5 else { throw MeshCoreFrameError.decodeFailed }
            return .sendConfirmed(ack: le32(b, 1))
        case 0x1B:
            // MyMesh.cpp:610-626: code snr 2 reserved | chan at 4 | path at 5 | type LE at 6 | len at 8 | payload from 9.
            guard b.count >= 9 else { throw MeshCoreFrameError.decodeFailed }
            let len = Int(b[8])
            guard b.count >= 9 + len else { throw MeshCoreFrameError.decodeFailed }
            return .channelDataRecv(channelIndex: b[4], dataType: le16(b, 6), payload: Data(b[9..<(9 + len)]))
        case 0x84:
            // MyMesh.cpp:838-842: code snr rssi | path | payload from 4.
            guard b.count >= 4 else { throw MeshCoreFrameError.decodeFailed }
            return .rawData(payload: Data(b[4...]))
        default:
            return .unknown(code: code)
        }
    }

    // Contact struct: pubkey(32) type(1) flags(1) out_path_len(1) out_path(64)
    // adv_name(32) last_advert(4) [+ lat(4) lon(4) lastmod(4)]. Require through
    // last_advert (byte 135). Payload starts at b[1].
    private static func decodeContact(_ b: [UInt8]) throws -> MeshCoreContact {
        guard b.count >= 136 else { throw MeshCoreFrameError.decodeFailed }
        let key = Data(b[1..<33])
        let type = b[33]
        let advName = decodeFixed(b, 100, 32)
        let lastAdvert = le32(b, 132)
        return MeshCoreContact(publicKey: key, type: type, advName: advName, lastAdvert: lastAdvert)
    }

    private static func le16(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }
    private static func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }
    /// Null-terminated (or run-to-end) UTF-8 from a byte slice.
    private static func decodeString(_ bytes: [UInt8]) -> String {
        let trimmed = bytes.prefix { $0 != 0x00 }
        return String(decoding: trimmed, as: UTF8.self)
    }
    /// Fixed-width null-padded UTF-8 field starting at offset for width bytes.
    private static func decodeFixed(_ b: [UInt8], _ offset: Int, _ width: Int) -> String {
        let end = min(offset + width, b.count)
        guard offset < end else { return "" }
        return decodeString(Array(b[offset..<end]))
    }
}

private extension Data {
    mutating func appendLE(_ v: UInt32) {
        append(UInt8(v & 0xFF))
        append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF))
        append(UInt8((v >> 24) & 0xFF))
    }
}
