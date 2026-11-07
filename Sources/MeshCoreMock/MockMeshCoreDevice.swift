@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation
import MeshCoreKit

/// A scripted MeshCore companion radio implemented as a CoreBluetoothMock
/// peripheral, speaking companion frames over the NUS RX (write) / TX (notify)
/// contract.
///
/// Every frame layout and every reply below is transcribed from firmware
/// `companion-v1.18.0` (`81dbae5`), `examples/companion_radio/MyMesh.cpp`, not
/// from the decoder: the comments cite the lines. `scripts/parse-with-meshcore-py.py`
/// cross-checks `catalogue()` against `meshcore_py`'s parser.
///
/// Not modelled: the offline queue's eviction at 16, the contacts `since` filter,
/// the contacts iterator's busy state, direct (non-flood) paths on `0x3E`, and
/// text types other than plain on `0x02` and `0x03`. The kit uses none of them.
public final class MockMeshCoreDevice: @unchecked Sendable {
    public static let selfKey = Data(repeating: 0xA0, count: 32)
    public static let aliceKey = Data(repeating: 0xB0, count: 32)
    public static let unreachableKey = Data(repeating: 0xC0, count: 32)
    static let repeaterKey = Data(repeating: 0xD0, count: 32)

    public struct QueuedMessage: Sendable {
        public enum Kind: Sendable {
            case direct(prefix: Data)
            case channel(index: UInt8)
            case channelData(index: UInt8, dataType: UInt16, payload: Data)
            /// Served by the next sync exactly as given.
            case rawReply(Data)
        }
        public let kind: Kind
        public let text: String
        public init(kind: Kind, text: String = "") { self.kind = kind; self.text = text }
    }

    private let delegate: Delegate

    public init(now: @escaping () -> Date = Date.init, fwVer: UInt8 = 13,
                queuedMessages: [QueuedMessage] = [], name: String = "MockCore",
                frequencyKHz: UInt32 = 915_000, bandwidthHz: UInt32 = 250_000,
                spreadingFactor: UInt8 = 10, codingRate: UInt8 = 5) {
        let state = Delegate.State(
            fwVer: fwVer, name: name, frequencyKHz: frequencyKHz, bandwidthHz: bandwidthHz,
            spreadingFactor: spreadingFactor, codingRate: codingRate, queue: queuedMessages)
        self.delegate = Delegate(now: now, state: state)
    }

    // MARK: - Configuration (each read on the next command that uses it)

    /// Firmware code in DEVICE_INFO. Real v1.18.0 firmware reports 14.
    public var fwVer: UInt8 {
        get { delegate.withState { $0.fwVer } }
        set { delegate.withState { $0.fwVer = newValue } }
    }
    public var frequencyKHz: UInt32 {
        get { delegate.withState { $0.frequencyKHz } }
        set { delegate.withState { $0.frequencyKHz = newValue } }
    }
    public var bandwidthHz: UInt32 {
        get { delegate.withState { $0.bandwidthHz } }
        set { delegate.withState { $0.bandwidthHz = newValue } }
    }
    public var spreadingFactor: UInt8 {
        get { delegate.withState { $0.spreadingFactor } }
        set { delegate.withState { $0.spreadingFactor = newValue } }
    }
    public var codingRate: UInt8 {
        get { delegate.withState { $0.codingRate } }
        set { delegate.withState { $0.codingRate = newValue } }
    }
    /// Eight slots like the DEVICE_INFO `max_channels` the mock reports. Slot 0 is
    /// Public; the rest are empty (name "", zero secret), which firmware still serves.
    public var channelSlots: [MeshCoreChannel] {
        get { delegate.withState { $0.channelSlots } }
        set { delegate.withState { $0.channelSlots = newValue } }
    }
    /// Opcodes the mock records but never answers.
    public var silentCommands: Set<UInt8> {
        get { delegate.withState { $0.silentCommands } }
        set { delegate.withState { $0.silentCommands = newValue } }
    }
    /// Opcode -> error code: the opcode is answered `[0x01, code]` instead.
    public var errorReplies: [UInt8: UInt8] {
        get { delegate.withState { $0.errorReplies } }
        set { delegate.withState { $0.errorReplies = newValue } }
    }
    /// The radio's clock. Set time earlier than this answers `ERR 6`. At 0 every
    /// set time succeeds. Not advanced by a successful set time.
    public var rtcSeconds: UInt32 {
        get { delegate.withState { $0.rtcSeconds } }
        set { delegate.withState { $0.rtcSeconds = newValue } }
    }
    /// Wait between `0x06` (sent) and `0x82` (send confirmed) for a DM.
    public var confirmDelay: Duration {
        get { delegate.withState { $0.confirmDelay } }
        set { delegate.withState { $0.confirmDelay = newValue } }
    }
    /// Pushes `0x83` between the first and second contact of a `0x04` burst.
    public var pushMsgWaitingDuringContacts: Bool {
        get { delegate.withState { $0.pushMsgWaitingDuringContacts } }
        set { delegate.withState { $0.pushMsgWaitingDuringContacts = newValue } }
    }
    /// Called synchronously inside each RX write request, after the write is
    /// recorded and before it is answered.
    public var onWrite: (@Sendable (Data) -> Void)? {
        get { delegate.withState { $0.onWrite } }
        set { delegate.withState { $0.onWrite = newValue } }
    }

    // MARK: - Observation

    /// Every RX write, in arrival order, answered or not.
    public var receivedFrames: [Data] { delegate.withState { $0.receivedFrames } }
    /// Text of every accepted `0x02` DM, read from byte 13.
    public var receivedDirectTexts: [String] { delegate.withState { $0.receivedDirectTexts } }
    /// Text of every `0x03` channel message, read from byte 7.
    public var receivedChannelTexts: [String] { delegate.withState { $0.receivedChannelTexts } }

    // MARK: - Spec

    public func makeSpec(identifier: UUID) -> CBMPeripheralSpec {
        let rx = CBMCharacteristicMock(type: CBMUUID(string: MeshCoreGATT.rxUUID.uuidString), properties: [.write])
        let tx = CBMCharacteristicMock(type: CBMUUID(string: MeshCoreGATT.txUUID.uuidString), properties: [.notify])
        delegate.txCharacteristic = tx
        let service = CBMServiceMock(
            type: CBMUUID(string: MeshCoreGATT.serviceUUID.uuidString),
            primary: true,
            characteristics: rx, tx
        )
        let spec = CBMPeripheralSpec
            .simulatePeripheral(identifier: identifier, proximity: .near)
            .advertising(advertisementData: [
                CBMAdvertisementDataLocalNameKey: "MeshCore-Mock",
                CBMAdvertisementDataServiceUUIDsKey: [CBMUUID(string: MeshCoreGATT.serviceUUID.uuidString)],
                CBMAdvertisementDataIsConnectable: true as NSNumber,
            ], withInterval: 0.05)
            .connectable(name: "MeshCore-Mock", services: [service], delegate: delegate, connectionInterval: 0.01, mtu: 512)
            .allowForRetrieval()
            .build()
        delegate.spec = spec
        return spec
    }

    // MARK: - Traffic from the mesh

    /// Queues a channel text and pushes `0x83`, as `onChannelMessageRecv` does (`MyMesh.cpp:583-589`).
    public func injectChannelText(_ text: String, channelIndex: UInt8 = 0) {
        delegate.enqueue(QueuedMessage(kind: .channel(index: channelIndex), text: text))
        delegate.notify([FirmwareFrames.msgWaiting()])
    }
    /// Pushes `0x83` alone.
    public func injectMsgWaiting() { delegate.notify([FirmwareFrames.msgWaiting()]) }
    /// Queues a DM without a push.
    public func enqueueDirectMessage(fromPrefix: Data, text: String) {
        delegate.enqueue(QueuedMessage(kind: .direct(prefix: fromPrefix), text: text))
    }
    /// Queues a channel text WITHOUT pushing `0x83` (unlike `injectChannelText`),
    /// so a test can fire the push separately.
    public func enqueueChannelMessageForTest(_ text: String, channelIndex: UInt8) {
        delegate.enqueue(QueuedMessage(kind: .channel(index: channelIndex), text: text))
    }
    /// Queues a `0x1B` and pushes `0x83`, as `onChannelDataRecv` does (`MyMesh.cpp:627-633`).
    public func injectChannelData(_ payload: Data, channelIndex: UInt8, dataType: UInt16 = 0xFFFF) {
        enqueueChannelData(payload, channelIndex: channelIndex, dataType: dataType)
        delegate.notify([FirmwareFrames.msgWaiting()])
    }
    /// Queues a `0x1B` without a push.
    public func enqueueChannelData(_ payload: Data, channelIndex: UInt8, dataType: UInt16 = 0xFFFF) {
        delegate.enqueue(QueuedMessage(kind: .channelData(index: channelIndex, dataType: dataType, payload: payload)))
    }
    /// Queues bytes the next sync serves as they are.
    public func enqueueRawReply(_ bytes: Data) {
        delegate.enqueue(QueuedMessage(kind: .rawReply(bytes)))
    }
    /// Pushes `0x84` immediately: raw data is never queued (`MyMesh.cpp:845-849`).
    public func injectRawData(_ payload: Data) {
        delegate.notify([FirmwareFrames.rawData(payload: payload)])
    }
    /// Notifies bytes as they are.
    public func injectRawFrame(_ bytes: Data) { delegate.notify([bytes]) }

    // MARK: - Catalogue

    /// One frame per builder, at fixed values, built by the same functions that
    /// answer commands. `ParserCrossCheckTests` pins it to `Fixtures/mock-frames.json`.
    public static func catalogue() -> [(name: String, bytes: Data)] {
        let ts: UInt32 = 1_700_000_000
        let ack: UInt32 = 0x0403_0201
        return [
            ("selfInfo", FirmwareFrames.selfInfo(publicKey: selfKey, name: "MockCore", frequencyKHz: 915_000,
                                                bandwidthHz: 250_000, spreadingFactor: 10, codingRate: 5)),
            ("deviceInfo", FirmwareFrames.deviceInfo(fwVer: 13)),
            ("contact", FirmwareFrames.contact(code: 0x03, key: aliceKey, type: 1, name: "Alice", lastAdvert: ts - 60)),
            ("newAdvert", FirmwareFrames.contact(code: 0x8A, key: repeaterKey, type: 2, name: "Rep1", lastAdvert: ts - 180)),
            ("channelInfo", FirmwareFrames.channelInfo(index: 0, name: "Public", secret: MeshCoreGATT.publicChannelSecret)),
            ("msgSent", FirmwareFrames.msgSent(ack: ack)),
            ("contactMsgV3", FirmwareFrames.contactMsgV3(prefix: aliceKey, timestamp: ts, text: "hello")),
            ("channelMsgV3", FirmwareFrames.channelMsgV3(index: 0, timestamp: ts, text: "Alice: hey all")),
            ("channelData", FirmwareFrames.channelDataRecv(index: 1, dataType: 0x0102, payload: Data([0xDE, 0xAD, 0xBE, 0xEF]))),
            ("rawData", FirmwareFrames.rawData(payload: Data([0x01, 0x02, 0x03]))),
            ("sendConfirmed", FirmwareFrames.sendConfirmed(ack: ack, tripMs: 1200)),
            ("battery", FirmwareFrames.battery(millivolts: 3700)),
            ("ok", FirmwareFrames.ok()),
            ("error", FirmwareFrames.error(FirmwareFrames.errNotFound)),
        ]
    }

    // MARK: - Spec delegate

    final class Delegate: CBMPeripheralSpecDelegate, @unchecked Sendable {
        struct State {
            var fwVer: UInt8
            var name: String
            var frequencyKHz: UInt32
            var bandwidthHz: UInt32
            var spreadingFactor: UInt8
            var codingRate: UInt8
            var queue: [QueuedMessage]
            var channelSlots: [MeshCoreChannel] = (0..<8).map { index in
                index == 0
                    ? MeshCoreChannel(index: 0, name: "Public", secret: MeshCoreGATT.publicChannelSecret)
                    : MeshCoreChannel(index: UInt8(index), name: "", secret: Data(repeating: 0, count: 16))
            }
            var silentCommands: Set<UInt8> = []
            var errorReplies: [UInt8: UInt8] = [:]
            var rtcSeconds: UInt32 = 0
            var confirmDelay: Duration = .milliseconds(50)
            var pushMsgWaitingDuringContacts = false
            var onWrite: (@Sendable (Data) -> Void)?
            var receivedFrames: [Data] = []
            var receivedDirectTexts: [String] = []
            var receivedChannelTexts: [String] = []
        }

        private struct Reply {
            var frames: [Data] = []
            var confirm: (ack: UInt32, delay: Duration)?
        }

        private let lock = NSLock()
        private var state: State
        private let now: () -> Date
        var txCharacteristic: CBMCharacteristicMock?
        weak var spec: CBMPeripheralSpec?

        init(now: @escaping () -> Date, state: State) {
            self.now = now
            self.state = state
        }

        /// Explicit lock/unlock: `NSLock.withLock` is macOS 14+, and this package's floor is macOS 13.
        func withState<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        func enqueue(_ message: QueuedMessage) { withState { $0.queue.append(message) } }

        /// Called outside the lock: CBM may call back into the delegate.
        func notify(_ frames: [Data]) {
            guard let tx = txCharacteristic, let spec else { return }
            for frame in frames { spec.simulateValueUpdate(frame, for: tx) }
        }

        // MARK: CBMPeripheralSpecDelegate

        func peripheral(_ peripheral: CBMPeripheralSpec,
                        didReceiveWriteRequestFor characteristic: CBMCharacteristicMock,
                        data: Data) -> Result<Void, any Error> {
            guard characteristic.uuid.uuidString == MeshCoreGATT.rxUUID.uuidString, !data.isEmpty else {
                return .success(())
            }
            let onWrite = withState { state -> (@Sendable (Data) -> Void)? in
                state.receivedFrames.append(data)
                return state.onWrite
            }
            onWrite?(data)
            let timestamp = UInt32(now().timeIntervalSince1970)
            let reply = withState { state in Self.reply(to: [UInt8](data), state: &state, timestamp: timestamp) }
            notify(reply.frames)
            if let confirm = reply.confirm { scheduleConfirm(ack: confirm.ack, delay: confirm.delay) }
            return .success(())
        }

        func peripheral(_ peripheral: CBMPeripheralSpec,
                        didReceiveSetNotifyRequest enabled: Bool,
                        for characteristic: CBMCharacteristicMock) -> Result<Void, any Error> {
            .success(())
        }

        // MARK: Command handling, MyMesh::handleCmdFrame (MyMesh.cpp:1055-2063)

        private static func reply(to b: [UInt8], state: inout State, timestamp: UInt32) -> Reply {
            let code = b[0]
            if state.silentCommands.contains(code) { return Reply() }
            if let err = state.errorReplies[code] { return Reply(frames: [FirmwareFrames.error(err)]) }
            let unsupported = Reply(frames: [FirmwareFrames.error(FirmwareFrames.errUnsupported)])
            switch code {
            case 0x01:
                // CMD_APP_START, needs len >= 8 (:1076-1077), else it falls through to :2060.
                guard b.count >= 8 else { return unsupported }
                return Reply(frames: [FirmwareFrames.selfInfo(
                    publicKey: MockMeshCoreDevice.selfKey, name: state.name, frequencyKHz: state.frequencyKHz,
                    bandwidthHz: state.bandwidthHz, spreadingFactor: state.spreadingFactor, codingRate: state.codingRate)])
            case 0x16:
                // CMD_DEVICE_QUERY, needs len >= 2 (:1056).
                guard b.count >= 2 else { return unsupported }
                return Reply(frames: [FirmwareFrames.deviceInfo(fwVer: state.fwVer)])
            case 0x06:
                // CMD_SET_DEVICE_TIME (:1287-1296): OK when secs >= the radio's clock, else ERR ILLEGAL_ARG.
                guard b.count >= 5 else { return unsupported }
                let secs = le32(b, 1)
                return Reply(frames: [secs >= state.rtcSeconds ? FirmwareFrames.ok()
                                                               : FirmwareFrames.error(FirmwareFrames.errIllegalArg)])
            case 0x02:
                return sendDirectText(b, state: &state)
            case 0x03:
                // CMD_SEND_CHANNEL_TXT_MSG (:1178-1197): txt_type, channel_idx, ts(4), text from 7.
                state.receivedChannelTexts.append(b.count > 7 ? String(decoding: b[7...], as: UTF8.self) : "")
                return Reply(frames: [FirmwareFrames.ok()])
            case 0x3E:
                return sendChannelData(b, state: state)
            case 0x04:
                // CMD_GET_CONTACTS (:1238-1258) then the iterator in checkSerialInterface (:2392-2409).
                let contacts = mockContacts(timestamp: timestamp)
                var frames = [FirmwareFrames.contactsStart(count: UInt32(contacts.count))]
                for (offset, contact) in contacts.enumerated() {
                    frames.append(FirmwareFrames.contact(code: 0x03, key: contact.key, type: contact.type,
                                                         name: contact.name, lastAdvert: contact.lastAdvert))
                    if offset == 0 && state.pushMsgWaitingDuringContacts { frames.append(FirmwareFrames.msgWaiting()) }
                }
                frames.append(FirmwareFrames.endOfContacts(lastmod: contacts.map(\.lastAdvert).max() ?? 0))
                return Reply(frames: frames)
            case 0x0A:
                // CMD_SYNC_NEXT_MESSAGE (:1415-1423): next queued frame, or NO_MORE_MESSAGES.
                guard !state.queue.isEmpty else { return Reply(frames: [FirmwareFrames.noMoreMessages()]) }
                let message = state.queue.removeFirst()
                switch message.kind {
                case .direct(let prefix):
                    return Reply(frames: [FirmwareFrames.contactMsgV3(prefix: prefix, timestamp: timestamp, text: message.text)])
                case .channel(let index):
                    return Reply(frames: [FirmwareFrames.channelMsgV3(index: index, timestamp: timestamp, text: message.text)])
                case .channelData(let index, let dataType, let payload):
                    return Reply(frames: [FirmwareFrames.channelDataRecv(index: index, dataType: dataType, payload: payload)])
                case .rawReply(let bytes):
                    return Reply(frames: [bytes])
                }
            case 0x14:
                return Reply(frames: [FirmwareFrames.battery(millivolts: 3700)])
            case 0x1F:
                // CMD_GET_CHANNEL (:1752-1766): any slot below max_channels, even an empty one; else ERR NOT_FOUND.
                guard b.count >= 2 else { return unsupported }
                let index = Int(b[1])
                guard index < state.channelSlots.count else {
                    return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errNotFound)])
                }
                let slot = state.channelSlots[index]
                return Reply(frames: [FirmwareFrames.channelInfo(index: b[1], name: slot.name, secret: slot.secret)])
            case 0x20:
                // CMD_SET_CHANNEL (:1767-1780): 66+ bytes (256-bit secret) is unsupported; 50+ stores
                // name (32, null-padded) and 16-byte secret; a bad slot is NOT_FOUND. Shorter: :2060.
                guard b.count < 2 + 32 + 32 else { return unsupported }
                guard b.count >= 2 + 32 + 16 else { return unsupported }
                let index = Int(b[1])
                guard index < state.channelSlots.count else {
                    return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errNotFound)])
                }
                let nameBytes = b[2..<34].prefix { $0 != 0 }
                state.channelSlots[index] = MeshCoreChannel(
                    index: b[1], name: String(decoding: nameBytes, as: UTF8.self), secret: Data(b[34..<50]))
                return Reply(frames: [FirmwareFrames.ok()])
            default:
                return unsupported  // :2060
            }
        }

        /// CMD_SEND_TXT_MSG (:1132-1177): len >= 14 or it falls through to :2060; a 6-byte key
        /// prefix at 7 (:1139-1141), text from 13 (:1143). Unknown prefix: ERR NOT_FOUND (:1174-1176).
        /// The ack is the prefix's first 4 bytes LE, not firmware's hash, so tests can predict it.
        private static func sendDirectText(_ b: [UInt8], state: inout State) -> Reply {
            guard b.count >= 14 else { return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errUnsupported)]) }
            let prefix = Data(b[7..<13])
            let known = [MockMeshCoreDevice.aliceKey, MockMeshCoreDevice.unreachableKey, MockMeshCoreDevice.repeaterKey]
            guard known.contains(where: { $0.prefix(6) == prefix }) else {
                return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errNotFound)])
            }
            state.receivedDirectTexts.append(String(decoding: b[13...], as: UTF8.self))
            let ack = le32(b, 7)
            let confirm: (ack: UInt32, delay: Duration)? =
                prefix == MockMeshCoreDevice.unreachableKey.prefix(6) ? nil : (ack, state.confirmDelay)
            return Reply(frames: [FirmwareFrames.msgSent(ack: ack)], confirm: confirm)
        }

        /// CMD_SEND_CHANNEL_DATA (:1198-1237). Only the flood path (0xFF), which is all the kit sends.
        private static func sendChannelData(_ b: [UInt8], state: State) -> Reply {
            guard b.count >= 4 else { return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errIllegalArg)]) }  // :1199-1202
            let index = Int(b[1])
            let dataType = UInt16(b[3]) | (UInt16(b.count > 4 ? b[4] : 0) << 8)  // :1220
            let payloadCount = max(b.count - 5, 0)  // :1223
            if index >= state.channelSlots.count {
                return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errNotFound)])  // :1226-1227
            }
            if dataType == FirmwareFrames.dataTypeReserved {
                return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errIllegalArg)])  // :1228-1229
            }
            if payloadCount > FirmwareFrames.maxGroupDataLength {
                return Reply(frames: [FirmwareFrames.error(FirmwareFrames.errIllegalArg)])  // :1230-1232
            }
            return Reply(frames: [FirmwareFrames.ok()])  // :1233-1234
        }

        private static func mockContacts(timestamp: UInt32) -> [(key: Data, type: UInt8, name: String, lastAdvert: UInt32)] {
            [
                (MockMeshCoreDevice.aliceKey, 1, "Alice", timestamp &- 60),
                (MockMeshCoreDevice.unreachableKey, 1, "Ghost", timestamp &- 120),
                (MockMeshCoreDevice.repeaterKey, 2, "Rep1", timestamp &- 180),
            ]
        }

        private func scheduleConfirm(ack: UInt32, delay: Duration) {
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                self?.notify([FirmwareFrames.sendConfirmed(ack: ack, tripMs: 0)])
            }
        }
    }
}

// MARK: - Frame builders, transcribed from MyMesh.cpp

enum FirmwareFrames {
    static let errUnsupported: UInt8 = 1   // ERR_CODE_UNSUPPORTED_CMD, MyMesh.cpp:135
    static let errNotFound: UInt8 = 2      // ERR_CODE_NOT_FOUND, :136
    static let errIllegalArg: UInt8 = 6    // ERR_CODE_ILLEGAL_ARG, :140
    static let dataTypeReserved: UInt16 = 0x0000  // DATA_TYPE_RESERVED, TxtDataHelpers.h:11
    static let maxGroupDataLength = 165    // MAX_GROUP_DATA_LENGTH, MeshCore.h:14, :20-21
    static let txPower: UInt8 = 20         // LORA_TX_POWER and MAX_LORA_TX_POWER, MyMesh.h:50-55

    /// writeOKFrame: `[0x00]`.
    static func ok() -> Data { Data([0x00]) }
    /// writeErrFrame (MyMesh.cpp:158-163): `[0x01, code]`.
    static func error(_ code: UInt8) -> Data { Data([0x01, code]) }
    /// PUSH_CODE_MSG_WAITING (:470-472).
    static func msgWaiting() -> Data { Data([0x83]) }
    /// RESP_CODE_NO_MORE_MESSAGES (:1421-1422).
    static func noMoreMessages() -> Data { Data([0x0A]) }

    /// RESP_CODE_SELF_INFO (:1085-1117): code, adv_type, tx_power, max_tx_power, key(32) at 4,
    /// lat(4) lon(4) at 36, multi_acks loc_policy telemetry manual_add at 44, freq_khz at 48,
    /// bw_hz at 52, sf 56, cr 57, name (no terminator) from 58.
    static func selfInfo(publicKey: Data, name: String, frequencyKHz: UInt32, bandwidthHz: UInt32,
                         spreadingFactor: UInt8, codingRate: UInt8) -> Data {
        var d = Data([0x05, 1, txPower, txPower])   // ADV_TYPE_CHAT (AdvertDataHelpers.h:8)
        d.append(publicKey)
        d.appendLE(UInt32(0)); d.appendLE(UInt32(0))   // lat, lon
        d.append(contentsOf: [0, 0, 0, 0])              // multi_acks, advert_loc_policy, telemetry, manual_add
        d.appendLE(frequencyKHz)
        d.appendLE(bandwidthHz)
        d.append(spreadingFactor)
        d.append(codingRate)
        d.append(Data(name.utf8))
        return d
    }

    /// RESP_CODE_DEVICE_INFO (:1060-1075): code, fw code, MAX_CONTACTS/2 (MyMesh.h:58 is 100),
    /// MAX_GROUP_CHANNELS, ble_pin(4), build date(12), manufacturer(40), version(20),
    /// repeat (v9+), path_hash_mode (v10+). 82 bytes.
    /// `fwVer < 3` answers `[0x0D, fwVer]`: that comes from the old protocol reference, not
    /// firmware (v1.18.0 always sends the full frame), and is kept for the old tests.
    static func deviceInfo(fwVer: UInt8) -> Data {
        if fwVer < 3 { return Data([0x0D, fwVer]) }
        var d = Data([0x0D, fwVer, 50, 8])
        d.append(Data(repeating: 0, count: 4))
        d.append(fixed("mockbuild", 12))
        d.append(fixed("MockModel", 40))
        d.append(fixed("1.16.0", 20))
        d.append(0)   // repeat off
        d.append(0)   // path_hash_mode
        return d
    }

    /// RESP_CODE_CONTACTS_START (:1248-1252): code, total count LE32.
    static func contactsStart(count: UInt32) -> Data {
        var d = Data([0x02]); d.appendLE(count); return d
    }

    /// writeContactRespFrame (:171-192), code 0x03 (RESP_CODE_CONTACT) or 0x8A (PUSH_CODE_NEW_ADVERT):
    /// key(32), type, flags, out_path_len, out_path(64), name(32), last_advert, lat, lon, lastmod.
    /// lastmod equals last_advert: the iterator only sends contacts with lastmod > 0 (:2397).
    static func contact(code: UInt8, key: Data, type: UInt8, name: String, lastAdvert: UInt32) -> Data {
        var d = Data([code]); d.append(key)
        d.append(type)
        d.append(0)                                   // flags
        d.append(0xFF)                                // out_path_len: unknown, flood
        d.append(Data(repeating: 0, count: 64))       // out_path, MAX_PATH_SIZE
        d.append(fixed(name, 32))
        d.appendLE(lastAdvert)
        d.appendLE(UInt32(0))                         // gps_lat
        d.appendLE(UInt32(0))                         // gps_lon
        d.appendLE(lastAdvert)                        // lastmod
        return d
    }

    /// RESP_CODE_END_OF_CONTACTS (:2404-2407): code, most recent lastmod LE32.
    static func endOfContacts(lastmod: UInt32) -> Data {
        var d = Data([0x04]); d.appendLE(lastmod); return d
    }

    /// RESP_CODE_CHANNEL_INFO (:1756-1763): code, index, name(32), secret(16).
    static func channelInfo(index: UInt8, name: String, secret: Data) -> Data {
        var d = Data([0x12, index])
        d.append(fixed(name, 32))
        d.append(secret.prefix(16))
        if secret.count < 16 { d.append(Data(repeating: 0, count: 16 - secret.count)) }
        return d
    }

    /// RESP_CODE_SENT (:1167-1171): code, flood flag (0: direct), expected ack, est timeout. 10 bytes.
    static func msgSent(ack: UInt32) -> Data {
        var d = Data([0x06, 0x00]); d.appendLE(ack); d.appendLE(UInt32(5000)); return d
    }

    /// PUSH_CODE_SEND_CONFIRMED (:426-430): code, ack, trip time. 9 bytes.
    static func sendConfirmed(ack: UInt32, tripMs: UInt32) -> Data {
        var d = Data([0x82]); d.appendLE(ack); d.appendLE(tripMs); return d
    }

    /// RESP_CODE_BATT_AND_STORAGE (:1517-1527): code, mV LE16, used kB LE32, total kB LE32. 11 bytes.
    static func battery(millivolts: UInt16) -> Data {
        var d = Data([0x0C]); d.appendLE16(millivolts); d.appendLE(UInt32(12)); d.appendLE(UInt32(256)); return d
    }

    /// RESP_CODE_CONTACT_MSG_RECV_V3 (:440-467): code, snr*4, 2 reserved, prefix(6) at 4,
    /// path_len at 10 (0xFF: direct route), txt_type 0 at 11, sender ts at 12, text from 16.
    static func contactMsgV3(prefix: Data, timestamp: UInt32, text: String) -> Data {
        var d = Data([0x10, snrByte, 0, 0]); d.append(prefix.prefix(6))
        d.append(0xFF)
        d.append(0)
        d.appendLE(timestamp)
        d.append(Data(text.utf8))
        return d
    }

    /// RESP_CODE_CHANNEL_MSG_RECV_V3 (:558-583): code, snr*4, 2 reserved, channel idx at 4,
    /// path_len at 5 (channel messages flood: hop count, 0 here), txt_type 0 at 6, ts at 7, text from 11.
    static func channelMsgV3(index: UInt8, timestamp: UInt32, text: String) -> Data {
        var d = Data([0x11, snrByte, 0, 0, index, 0, 0])
        d.appendLE(timestamp)
        d.append(Data(text.utf8))
        return d
    }

    /// RESP_CODE_CHANNEL_DATA_RECV (:609-627): code, snr*4, 2 reserved, channel idx at 4,
    /// path_len at 5 (flood: hop count, 0 here), data type LE at 6-7, length at 8, payload from 9.
    static func channelDataRecv(index: UInt8, dataType: UInt16, payload: Data) -> Data {
        var d = Data([0x1B, snrByte, 0, 0, index, 0])
        d.appendLE16(dataType)
        d.append(UInt8(truncatingIfNeeded: payload.count))
        d.append(payload)
        return d
    }

    /// PUSH_CODE_RAW_DATA (:837-843): code, snr*4, rssi, 0xFF reserved, payload from 4.
    static func rawData(payload: Data) -> Data {
        var d = Data([0x84, snrByte, rssiByte, 0xFF]); d.append(payload); return d
    }

    /// 10 dB as firmware writes it, `(int8_t)(snr * 4)`.
    private static let snrByte: UInt8 = 40
    /// -60 dBm as firmware writes it, `(int8_t)rssi`.
    private static let rssiByte = UInt8(bitPattern: -60)

    private static func fixed(_ s: String, _ width: Int) -> Data {
        var d = Data(s.utf8.prefix(width))
        if d.count < width { d.append(Data(repeating: 0, count: width - d.count)) }
        return d
    }
}

private func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
}

private extension Data {
    mutating func appendLE(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 24) & 0xFF))
    }
    mutating func appendLE16(_ v: UInt16) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
    }
}
