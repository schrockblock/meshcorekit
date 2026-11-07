import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

/// The mock's frames, pinned to a fixture, and the decoder checked against what
/// `meshcore_py` (pinned at c5ffc38) parsed from that fixture. Regenerate with
/// `UPDATE_MESHCORE_FIXTURES=1 swift test --filter fixtureFileMatchesTheMock`, then
/// `scripts/parse-with-meshcore-py.py` (see its header).
@Suite struct ParserCrossCheckTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")
    private static let framesURL = fixtures.appendingPathComponent("mock-frames.json")
    private static let parsedURL = fixtures.appendingPathComponent("mock-frames-parsed.json")

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func bytes(fromHex hex: String) -> Data? {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func leHex(_ v: UInt32) -> String {
        hex(Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]))
    }

    private static func loadEntries(_ url: URL) throws -> [[String: Any]] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try #require(object as? [[String: Any]])
    }

    @Test func fixtureFileMatchesTheMock() throws {
        let catalogue = MockMeshCoreDevice.catalogue().map { ["name": $0.name, "hex": Self.hex($0.bytes)] }
        if ProcessInfo.processInfo.environment["UPDATE_MESHCORE_FIXTURES"] == "1" {
            let data = try JSONSerialization.data(withJSONObject: catalogue, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(at: Self.fixtures, withIntermediateDirectories: true)
            try (data + Data("\n".utf8)).write(to: Self.framesURL)
            Issue.record("""
                fixture rewritten: \(Self.framesURL.path). Re-run scripts/parse-with-meshcore-py.py \
                to regenerate mock-frames-parsed.json, then run the tests without UPDATE_MESHCORE_FIXTURES.
                """)
            return
        }
        let fixture = try Self.loadEntries(Self.framesURL).map { entry in
            ["name": entry["name"] as? String ?? "", "hex": entry["hex"] as? String ?? ""]
        }
        #expect(fixture == catalogue)
    }

    @Test func decoderAgreesWithMeshCorePy() throws {
        let frames = try Self.loadEntries(Self.framesURL)
        let parsed = try Self.loadEntries(Self.parsedURL)
        #expect(parsed.map { $0["name"] as? String } == frames.map { $0["name"] as? String })
        let hexByName = Dictionary(uniqueKeysWithValues: frames.compactMap { entry -> (String, String)? in
            guard let name = entry["name"] as? String, let hex = entry["hex"] as? String else { return nil }
            return (name, hex)
        })
        for entry in parsed {
            let name = try #require(entry["name"] as? String)
            let event = try #require(entry["event"] as? String)
            let fields = try #require(entry["fields"] as? [String: Any])
            let hex = try #require(hexByName[name])
            #expect(entry["hex"] as? String == hex, "\(name): parsed JSON is stale, re-run the script")
            let frame = try MeshCoreFrame.decode(try #require(Self.bytes(fromHex: hex)))
            Self.check(name: name, event: event, fields: fields, frame: frame)
        }
    }

    private static func int(_ fields: [String: Any], _ key: String) -> Int? {
        (fields[key] as? NSNumber)?.intValue
    }

    private static func double(_ fields: [String: Any], _ key: String) -> Double? {
        (fields[key] as? NSNumber)?.doubleValue
    }

    private static func string(_ fields: [String: Any], _ key: String) -> String? {
        fields[key] as? String
    }

    private static func check(name: String, event: String, fields f: [String: Any], frame: MeshCoreFrame) {
        let context = Comment(rawValue: "\(name): \(frame) vs \(event) \(f)")
        switch frame {
        case let .selfInfo(publicKey, frameName, frequencyKHz, bandwidthHz, spreadingFactor, codingRate):
            #expect(event == "SELF_INFO", context)
            #expect(string(f, "public_key") == hex(publicKey), context)
            #expect(string(f, "name") == frameName, context)
            #expect(double(f, "radio_freq").map { UInt32(($0 * 1000).rounded()) } == frequencyKHz, context)
            #expect(double(f, "radio_bw").map { UInt32(($0 * 1000).rounded()) } == bandwidthHz, context)
            #expect(int(f, "radio_sf") == Int(spreadingFactor), context)
            #expect(int(f, "radio_cr") == Int(codingRate), context)
        case let .deviceInfo(fwVer, maxChannels, ver):
            #expect(event == "DEVICE_INFO", context)
            #expect(int(f, "fw ver") == Int(fwVer), context)
            #expect(int(f, "max_channels") == Int(maxChannels), context)
            #expect(string(f, "ver") == ver, context)
        case .contact(let contact), .newAdvert(let contact):
            if case .contact = frame { #expect(event == "NEXT_CONTACT", context) } else { #expect(event == "NEW_CONTACT", context) }
            #expect(string(f, "public_key") == hex(contact.publicKey), context)
            #expect(int(f, "type") == Int(contact.type), context)
            #expect(string(f, "adv_name") == contact.advName, context)
            #expect(int(f, "last_advert") == Int(contact.lastAdvert), context)
        case let .channelInfo(index, channelName, secret):
            #expect(event == "CHANNEL_INFO", context)
            #expect(int(f, "channel_idx") == Int(index), context)
            #expect(string(f, "channel_name") == channelName, context)
            #expect(string(f, "channel_secret") == hex(secret), context)
        case let .msgSent(routeFlag, expectedAck, suggestedTimeoutMs):
            #expect(event == "MSG_SENT", context)
            #expect(int(f, "type") == Int(routeFlag), context)
            #expect(string(f, "expected_ack") == leHex(expectedAck), context)
            #expect(int(f, "suggested_timeout") == Int(suggestedTimeoutMs), context)
        case let .contactMsgRecvV3(prefix, txtType, senderTimestamp, text):
            #expect(event == "CONTACT_MSG_RECV", context)
            #expect(string(f, "pubkey_prefix") == hex(prefix), context)
            #expect(int(f, "txt_type") == Int(txtType), context)
            #expect(int(f, "sender_timestamp") == Int(senderTimestamp), context)
            #expect(string(f, "text") == text, context)
        case let .channelMsgRecvV3(channelIndex, txtType, senderTimestamp, text):
            #expect(event == "CHANNEL_MSG_RECV", context)
            #expect(int(f, "channel_idx") == Int(channelIndex), context)
            #expect(int(f, "txt_type") == Int(txtType), context)
            #expect(int(f, "sender_timestamp") == Int(senderTimestamp), context)
            #expect(string(f, "text") == text, context)
        case let .channelDataRecv(channelIndex, dataType, payload):
            #expect(event == "CHANNEL_DATA_RECV", context)
            #expect(int(f, "channel_idx") == Int(channelIndex), context)
            #expect(int(f, "data_type") == Int(dataType), context)
            #expect(string(f, "payload") == hex(payload), context)
        case .rawData(let payload):
            #expect(event == "RAW_DATA", context)
            #expect(string(f, "payload") == hex(payload), context)
        case .sendConfirmed(let ack):
            #expect(event == "ACK", context)
            #expect(string(f, "code") == leHex(ack), context)
        case .battery(let millivolts):
            #expect(event == "BATTERY", context)
            #expect(int(f, "level") == Int(millivolts), context)
        case .ok:
            #expect(event == "OK", context)
        case .error(let code):
            #expect(event == "ERROR", context)
            #expect(int(f, "error_code") == code.map(Int.init), context)
        default:
            Issue.record("\(name): no cross-check mapping for \(frame)")
        }
    }
}
