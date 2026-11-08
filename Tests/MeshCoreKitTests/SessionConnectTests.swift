import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

struct SessionReplayTests {
    @Test func eventsReplayDisconnectedBeforeAnyConnect() async {
        let session = MeshCoreSession(central: .testValue, appName: "test")
        let (events, matched) = await collect(session.events(), timeout: .seconds(2)) { _ in true }
        #expect(matched)
        #expect(events.first?.connectionState == .disconnected(reason: nil))
    }

    @Test func unauthorizedAdapterIsTerminalAndNeverConnects() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let session = MeshCoreSession(central: fakeCentral(radio: id, state: .unauthorized, log: log, connect: {}),
                                      clock: ContinuousClock(), appName: "test")
        let events = session.events()
        let connecting = Task { await session.connect(radio: id) }
        let (seen, matched) = await collect(events) { $0.connectionState == .disconnected(reason: "unauthorized") }
        #expect(matched)
        #expect(seen.filter(\.isAdapterUnavailable) == [.adapterUnavailable(.unauthorized)])
        #expect(!log.value.contains("connect"))
        await session.disconnect()
        connecting.cancel()
    }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct SessionConnectTests {
        static let expectedInfo = MeshCoreRadioInfo(
            publicKey: MockMeshCoreDevice.selfKey, name: "MockCore", frequencyKHz: 915_000, bandwidthHz: 250_000,
            spreadingFactor: 10, codingRate: 5, firmwareCode: 13, maxChannels: 8)

        @Test func connectRunsTheHandshakeInOrderAndEmitsConfigured() async {
            let h = await makeSessionHarness()
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (seen, matched) = await collect(events) { $0.isConfigured }
            #expect(matched)
            #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil), .connecting, .configuring, .connected])
            #expect(seen.last == .configured(Self.expectedInfo))
            #expect(Array(h.device.receivedFrames.map(\.first).prefix(4)) == [0x01, 0x16, 0x06, 0x0A])
            await h.session.disconnect()
        }

        @Test func appStartCarriesTheAppName() async {
            let h = await makeSessionHarness()
            await h.session.connect(radio: h.radio.id)
            #expect(h.device.receivedFrames.first == MeshCoreCommand.appStart(appName: "test"))
            await h.session.disconnect()
        }

        @Test func handshakeFetchesNeitherContactsNorChannels() async {
            let h = await makeSessionHarness()
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (_, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            let codes = h.device.receivedFrames.compactMap(\.first)
            #expect(!codes.contains(0x04))
            #expect(!codes.contains(0x1F))
            await h.session.disconnect()
        }

        @Test func setTimeWaitsForItsReplyBeforeTheDrain() async {
            let h = await makeSessionHarness(clock: TestClock<Duration>())
            h.device.silentCommands = [0x06]
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (_, configuring) = await collect(events) { $0.connectionState == .configuring }
            #expect(configuring)
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x06 } })
            try? await Task.sleep(for: .milliseconds(300))
            #expect(!h.device.receivedFrames.contains { $0.first == 0x0A })
            await h.session.disconnect()
            await connecting.value
        }

        @Test func setTimeSendsTheCurrentTime() async {
            let h = await makeSessionHarness()
            await h.session.connect(radio: h.radio.id)
            let setTime = h.device.receivedFrames.first { $0.first == 0x06 }
            #expect(setTime?.count == 5)
            if let bytes = setTime.map([UInt8].init), bytes.count == 5 {
                let sent = UInt32(bytes[1]) | UInt32(bytes[2]) << 8 | UInt32(bytes[3]) << 16 | UInt32(bytes[4]) << 24
                #expect(abs(Double(sent) - Date().timeIntervalSince1970) < 5)
            }
            await h.session.disconnect()
        }

        @Test func radioClockAheadStillConfigures() async {
            let h = await makeSessionHarness()
            h.device.rtcSeconds = .max
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (seen, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            // On the first attempt: a retry after a refused set time would also end configured.
            #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil), .connecting, .configuring, .connected])
            await h.session.disconnect()
        }

        @Test func connectRetrievesThePeripheralFirstAndNeverScans() async {
            let h = await makeSessionHarness()
            await h.session.connect(radio: h.radio.id)
            #expect(h.log.value.first == "retrievePeripherals")
            #expect(!h.log.value.contains("scan"))
            await h.session.disconnect()
        }

        @Test func connectToAnUnknownRadioEndsDisconnectedRadioNotFound() async {
            let h = await makeSessionHarness()
            let stranger = UUID()
            let events = h.session.events()
            await h.session.connect(radio: stranger)
            let (seen, matched) = await collect(events) { $0.connectionState == .disconnected(reason: "radio not found") }
            #expect(matched)
            #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil), .connecting, .disconnected(reason: "radio not found")])
            #expect(!h.log.value.contains("connect"))
        }

        @Test func connectWhilePoweredOffWaitsThenConnects() async {
            let h = await makeSessionHarness(initialState: .poweredOff)
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (seenOff, sawUnavailable) = await collect(events) { $0.isAdapterUnavailable }
            #expect(sawUnavailable)
            #expect(seenOff.filter(\.isAdapterUnavailable) == [.adapterUnavailable(.poweredOff)])
            let after = h.session.events()
            CBMCentralManagerMock.simulatePowerOn()
            let (_, configured) = await collect(after, timeout: .seconds(10)) { $0.isConfigured }
            #expect(configured)
            await h.session.disconnect()
            await connecting.value
        }

        @Test func disconnectDropsTheLinkAndReportsDisconnectedWithNilReason() async {
            let h = await makeSessionHarness()
            await h.session.connect(radio: h.radio.id)
            await h.session.disconnect()
            let (seen, _) = await collect(h.session.events(), timeout: .seconds(1)) { _ in true }
            #expect(seen.first?.connectionState == .disconnected(reason: nil))
            let stillConnected = await h.radio.central.retrieveConnected([MeshCoreGATT.serviceUUID])
            #expect(!stillConnected.map(\.id).contains(h.radio.id))
        }

        @Test func firmwareBelowThreeEndsDisconnectedAndDoesNotRetry() async {
            let h = await makeSessionHarness(fwVer: 2)
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (_, matched) = await collect(events) {
                $0.connectionState == .disconnected(reason: MeshCoreSession.firmwareTooOldReason)
            }
            #expect(matched)
            try? await Task.sleep(for: .milliseconds(1500))
            #expect(h.log.value.filter { $0 == "retrievePeripherals" }.count == 1)
            await h.session.disconnect()
        }

        @Test func firmwareTenStillConfigures() async {
            let h = await makeSessionHarness(fwVer: 10)
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (seen, matched) = await collect(events) { $0.isConfigured }
            #expect(matched)
            #expect(seen.last?.configuredInfo?.firmwareCode == 10)
            await h.session.disconnect()
        }

        @Test func errorReplyToAppStartIsRetryable() async {
            let h = await makeSessionHarness()
            h.device.errorReplies = [0x01: 1]
            let events = h.session.events()
            await h.session.connect(radio: h.radio.id)
            let (seen, matched) = await collect(events) {
                $0.connectionState == .reconnecting(attempt: 1)
            }
            #expect(matched)
            #expect(!seen.contains { $0.connectionState?.isDisconnectedWithReason == true })
            await h.session.disconnect()
        }

        /// A radio rebooted with no app connected queues messages in the legacy v2
        /// layout (`app_target_ver` 0, MyMesh.cpp:443-449). A sync answered with one
        /// is an answered step: the drain syncs again instead of stalling.
        @Test func legacyMessageFrameDuringHandshakeDrainDoesNotStall() async {
            // Never advanced: a stalled step would wait forever, not for the 30 s timeout.
            let h = await makeSessionHarness(clock: TestClock<Duration>())
            // 0x07 CONTACT_MSG_RECV (v2): prefix(6), path_len, txt_type, ts(4), text.
            var legacy = Data([0x07])
            legacy.append(MockMeshCoreDevice.aliceKey.prefix(6))
            legacy.append(contentsOf: [0xFF, 0x00, 0x00, 0xF1, 0x53, 0x65])
            legacy.append(Data("old".utf8))
            h.device.enqueueRawReply(legacy)
            h.device.enqueueDirectMessage(fromPrefix: MockMeshCoreDevice.aliceKey.prefix(6), text: "after")
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (seen, configured) = await collect(events, timeout: .seconds(3)) { $0.isConfigured }
            #expect(configured)
            let frames = seen.compactMap(\.frameValue)
            #expect(frames.contains(.unknown(code: 0x07)))
            #expect(frames.contains {
                if case .contactMsgRecvV3(_, _, _, "after") = $0 { return true }
                return false
            })
            await h.session.disconnect()
            await connecting.value
        }
    }
}

private extension MeshCoreConnectionState {
    var isDisconnectedWithReason: Bool {
        if case .disconnected(let reason) = self { return reason != nil }
        return false
    }
}
