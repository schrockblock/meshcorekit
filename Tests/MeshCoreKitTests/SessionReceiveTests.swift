import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

extension CBMBackedTests {
    @Suite @MainActor
    struct SessionReceiveTests {
        nonisolated static let alicePrefix = MockMeshCoreDevice.aliceKey.prefix(6)

        /// Connects and waits for `.configured`. Returns the harness with a fresh
        /// event stream subscribed after configured.
        private func connected(clock: any Clock<Duration> = ContinuousClock()) async -> SessionHarness {
            let h = await makeSessionHarness(clock: clock)
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (_, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            await connecting.value
            return h
        }

        private func syncCount(_ h: SessionHarness) -> Int {
            h.device.receivedFrames.filter { $0 == MeshCoreCommand.syncNextMessage() }.count
        }

        @Test func queuedMessagesDrainBeforeConfigured() async {
            let h = await makeSessionHarness()
            h.device.enqueueDirectMessage(fromPrefix: Self.alicePrefix, text: "dm")
            h.device.enqueueChannelMessageForTest("chan", channelIndex: 0)
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (seen, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            let frames = seen.compactMap(\.frameValue)
            #expect(frames.contains { $0.text == "dm" })
            #expect(frames.contains { $0.text == "chan" })
            try? await Task.sleep(for: .milliseconds(300))
            #expect(syncCount(h) == 3)
            await h.session.disconnect()
        }

        /// THE audit bug: a sync answered `0x1B` was not an answer, so the handshake
        /// stalled until its timeout.
        @Test func queuedChannelDataDoesNotStallTheHandshake() async {
            // Never advanced: a stalled step waits forever, not for a timeout.
            let h = await makeSessionHarness(clock: TestClock<Duration>())
            let payload = Data([0x52, 0x4E, 0x53])
            h.device.enqueueChannelData(payload, channelIndex: 3)
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (seen, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            #expect(seen.contains(.channelData(channelIndex: 3, dataType: 0xFFFF, payload: payload)))
            await h.session.disconnect()
            await connecting.value
        }

        @Test func msgWaitingPushDrainsUntilNoMoreMessages() async {
            let h = await connected()
            let before = syncCount(h)
            for text in ["one", "two", "three"] {
                h.device.enqueueDirectMessage(fromPrefix: Self.alicePrefix, text: text)
            }
            let events = h.session.events()
            h.device.injectMsgWaiting()
            let (seen, matched) = await collect(events) { $0.frameValue?.text == "three" }
            #expect(matched)
            #expect(seen.compactMap(\.frameValue).compactMap(\.text) == ["one", "two", "three"])
            let device = h.device
            _ = await waitUntil { device.receivedFrames.filter { $0 == Data([0x0A]) }.count >= before + 4 }
            try? await Task.sleep(for: .milliseconds(300))
            #expect(syncCount(h) - before == 4)
            await h.session.disconnect()
        }

        @Test func channelDataPushEmitsFrameThenChannelData() async {
            let h = await connected()
            let payload = Data([0xDE, 0xAD])
            let events = h.session.events()
            h.device.injectChannelData(payload, channelIndex: 1, dataType: 0x0102)
            let typed = MeshCoreEvent.channelData(channelIndex: 1, dataType: 0x0102, payload: payload)
            let (seen, matched) = await collect(events) { $0 == typed }
            #expect(matched)
            let frame = MeshCoreEvent.frame(.channelDataRecv(channelIndex: 1, dataType: 0x0102, payload: payload))
            #expect(Array(seen.suffix(2)) == [frame, typed])
            await h.session.disconnect()
        }

        @Test func rawDataPushEmitsFrameThenRawDataAndNoSync() async {
            let h = await connected()
            let before = syncCount(h)
            let payload = Data([0x01, 0x02, 0x03])
            let events = h.session.events()
            h.device.injectRawData(payload)
            let (seen, matched) = await collect(events) { $0 == .rawData(payload: payload) }
            #expect(matched)
            #expect(Array(seen.suffix(2)) == [.frame(.rawData(payload: payload)), .rawData(payload: payload)])
            try? await Task.sleep(for: .milliseconds(300))
            #expect(syncCount(h) == before)
            await h.session.disconnect()
        }

        @Test func textMessagesAreFrameOnly() async {
            let h = await connected()
            let before = syncCount(h)
            h.device.enqueueDirectMessage(fromPrefix: Self.alicePrefix, text: "dm")
            let events = h.session.events()
            h.device.injectChannelText("chan", channelIndex: 0)
            let device = h.device
            // Two messages, then the 0x0A that ends the drain.
            _ = await waitUntil { device.receivedFrames.filter { $0 == Data([0x0A]) }.count >= before + 3 }
            let (seen, _) = await collect(events, timeout: .milliseconds(500)) { _ in false }
            let texts = seen.compactMap(\.frameValue).compactMap(\.text)
            #expect(texts == ["dm", "chan"])
            #expect(!seen.contains { $0.isTyped })
            await h.session.disconnect()
        }

        @Test func otherPushesEmitFrameAndNothingElse() async {
            let h = await connected()
            let before = syncCount(h)
            let events = h.session.events()
            h.device.injectRawFrame(Data([0x88, 0x01, 0x02]))
            let (seen, _) = await collect(events, timeout: .milliseconds(500)) { _ in false }
            #expect(seen.filter { $0.connectionState == nil } == [.frame(.unknown(code: 0x88))])
            #expect(syncCount(h) == before)
            await h.session.disconnect()
        }

        @Test func garbageFrameIsSkippedAndTheDrainContinues() async {
            let h = await connected()
            let events = h.session.events()
            // A contact frame cut off after two bytes: does not decode.
            h.device.injectRawFrame(Data([0x03, 0x01]))
            h.device.injectChannelText("after", channelIndex: 0)
            let (_, matched) = await collect(events) { $0.frameValue?.text == "after" }
            #expect(matched)
            await h.session.disconnect()
        }

        /// Review Focus 3: a truncated message frame answers a sync. It does not
        /// decode, but it still ends the step, so the drain moves on.
        @Test func malformedMessageFrameDuringDrainDoesNotStall() async {
            // Never advanced: a stalled step would wait forever, not 5 s.
            let h = await connected(clock: TestClock<Duration>())
            let payload = Data([0x0F, 0x0E])
            h.device.enqueueRawReply(Data([0x1B, 0x00, 0x00, 0x00]))
            h.device.enqueueChannelData(payload, channelIndex: 2)
            let events = h.session.events()
            h.device.injectMsgWaiting()
            let typed = MeshCoreEvent.channelData(channelIndex: 2, dataType: 0xFFFF, payload: payload)
            let (_, matched) = await collect(events) { $0 == typed }
            #expect(matched)
            await h.session.disconnect()
        }

        /// A `0x83` arriving while a drain holds the lock is remembered: the drain
        /// syncs again after its `0x0A`. The mock serves the second message only on
        /// that extra sync, as firmware would for a message queued after the
        /// drain's last read.
        @Test func msgWaitingDuringADrainIsNotDropped() async {
            let h = await connected()
            let base = syncCount(h)
            let device = h.device
            let syncs = LockIsolated(0)
            device.onWrite = { data in
                guard data == Data([0x0A]) else { return }
                let n = syncs.withValue { count -> Int in
                    count += 1
                    return count
                }
                // Sync 1 serves "first", sync 2 answers 0x0A; sync 3 only happens
                // if the push sent during sync 1 was not dropped.
                if n == 1 { device.injectMsgWaiting() }
                if n == 3 { device.enqueueDirectMessage(fromPrefix: Self.alicePrefix, text: "second") }
            }
            device.enqueueDirectMessage(fromPrefix: Self.alicePrefix, text: "first")
            let events = h.session.events()
            device.injectMsgWaiting()
            let (seen, matched) = await collect(events) { $0.frameValue?.text == "second" }
            #expect(matched)
            #expect(seen.compactMap(\.frameValue).compactMap(\.text) == ["first", "second"])
            #expect(syncCount(h) > base)
            device.onWrite = nil
            await h.session.disconnect()
        }

        /// A `0x83` during the handshake (here, on its last sync) is drained after
        /// `.configured`. The mock serves the message on the sync that drain sends.
        @Test func msgWaitingDuringHandshakeIsDrainedAfterConfigured() async {
            let h = await makeSessionHarness()
            let device = h.device
            let syncs = LockIsolated(0)
            device.onWrite = { data in
                guard data == Data([0x0A]) else { return }
                let n = syncs.withValue { count -> Int in
                    count += 1
                    return count
                }
                // Sync 1 is the handshake's only (and last) sync.
                if n == 1 { device.injectMsgWaiting() }
                if n == 2 { device.enqueueDirectMessage(fromPrefix: Self.alicePrefix, text: "late") }
            }
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (seen, matched) = await collect(events) { $0.frameValue?.text == "late" }
            #expect(matched)
            let configuredAt = seen.firstIndex { $0.isConfigured }
            let lateAt = seen.firstIndex { $0.frameValue?.text == "late" }
            #expect(configuredAt != nil)
            if let configuredAt, let lateAt { #expect(configuredAt < lateAt) }
            device.onWrite = nil
            await h.session.disconnect()
        }

        @Test func emptyNotificationIsIgnored() async {
            let h = await connected()
            let events = h.session.events()
            h.device.injectRawFrame(Data())
            h.device.injectChannelText("after", channelIndex: 0)
            let (_, matched) = await collect(events) { $0.frameValue?.text == "after" }
            #expect(matched)
            await h.session.disconnect()
        }
    }
}

private extension MeshCoreFrame {
    /// The text of a received DM or channel message.
    var text: String? {
        switch self {
        case .contactMsgRecvV3(_, _, _, let text), .channelMsgRecvV3(_, _, _, let text): return text
        default: return nil
        }
    }
}

private extension MeshCoreEvent {
    var isTyped: Bool {
        switch self {
        case .channelData, .rawData: return true
        default: return false
        }
    }
}
