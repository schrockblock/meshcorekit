import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

private func failingConnect(_ id: UUID) -> @Sendable () async throws -> Void {
    { throw BluetoothError.connectionFailed(peripheralID: id, underlying: nil) }
}

/// RESP_CODE_BATT_AND_STORAGE (MyMesh.cpp:1517-1527), 3700 mV.
private let batteryReply = Data([0x0C, 0x74, 0x0E, 12, 0, 0, 0, 0, 1, 0, 0])

private extension MeshCoreEvent {
    var isReconnecting: Bool {
        if case .reconnecting? = connectionState { return true }
        return false
    }
}

/// Backoff and epoch races on a closure-built central (CBM cannot fail or hold a
/// connect deterministically). None of these reach a completed handshake.
struct SessionBackoffTests {
    @Test func firstAttemptFailureEntersBackoffInsteadOfStopping() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let clock = TestClock()   // holds the loop in its first sleep
        let session = MeshCoreSession(central: fakeCentral(radio: id, log: log, connect: failingConnect(id)),
                                      clock: clock, appName: "test")
        let events = session.events()
        await session.connect(radio: id)
        let (seen, matched) = await collect(events, timeout: .seconds(2)) { $0.connectionState == .reconnecting(attempt: 1) }
        await session.disconnect()
        #expect(matched)
        #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil), .connecting, .reconnecting(attempt: 1)])
    }

    @Test func backoffDoublesFromOneSecondAndCapsAtThirty() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let clock = SleepRecordingClock()
        let session = MeshCoreSession(central: fakeCentral(radio: id, log: log, connect: failingConnect(id)),
                                      clock: clock, appName: "test")
        await session.connect(radio: id)
        let reached = await waitUntil(timeout: .seconds(5)) { clock.sleeps.value.count >= 7 }
        await session.disconnect()
        #expect(reached)
        #expect(Array(clock.sleeps.value.prefix(7)) == [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
    }

    @Test func reconnectingCountsAttemptsUpFromOne() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let session = MeshCoreSession(central: fakeCentral(radio: id, log: log, connect: failingConnect(id)),
                                      clock: SleepRecordingClock(), appName: "test")
        let events = session.events()
        await session.connect(radio: id)
        let (seen, matched) = await collect(events) { $0.connectionState == .reconnecting(attempt: 3) }
        await session.disconnect()
        #expect(matched)
        let attempts = seen.compactMap { event -> Int? in
            if case .reconnecting(let n)? = event.connectionState { return n }
            return nil
        }
        #expect(attempts == [1, 2, 3])
    }

    @Test func attemptResolvingAfterDisconnectStaysDisconnected() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let gate = AsyncGate()
        let central = fakeCentral(radio: id, log: log, connect: {
            await gate.wait()
            throw BluetoothError.connectionFailed(peripheralID: id, underlying: nil)
        })
        let session = MeshCoreSession(central: central, clock: TestClock(), appName: "test")
        let connecting = Task { await session.connect(radio: id) }
        let started = await waitUntil { log.value.contains("connect") }
        #expect(started)
        await session.disconnect()
        let after = session.events()
        await gate.open()
        await connecting.value
        let (seen, _) = await collect(after, timeout: .milliseconds(500)) { _ in false }
        #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil)])
    }

    /// A backoff loop whose sleep ends after `disconnect()` + `connect()` must not
    /// run an attempt: it would replace the new connect's attempt and strand it.
    @Test func backoffLoopFromAnOldConnectCannotTakeOverANewOne() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let gate = AsyncGate()
        let calls = LockIsolated(0)
        let central = fakeCentral(radio: id, log: log, connect: {
            let n = calls.withValue { count -> Int in count += 1; return count }
            if n == 1 { throw BluetoothError.connectionFailed(peripheralID: id, underlying: nil) }
            await gate.wait()
        })
        let clock = TestClock()
        let session = MeshCoreSession(central: central, clock: clock, appName: "test")
        await session.connect(radio: id)            // attempt 1 fails: the loop sleeps 1 s
        #expect(await waitForSleep(clock))
        await session.disconnect()
        let after = session.events()
        let second = Outcome.start { await session.connect(radio: id) }
        #expect(await waitUntil { calls.value == 2 })   // the new connect is held in its BLE connect
        await clock.advance(by: .seconds(1))        // the old loop's sleep would end now
        try? await Task.sleep(for: .milliseconds(100))
        await gate.open()
        let (_, configuring) = await collect(after, timeout: .seconds(2)) { $0 == .connection(.configuring) }
        #expect(configuring)
        await session.disconnect()
        #expect(await second.wait(timeout: .seconds(2)))   // not stranded
    }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct SessionReconnectTests {
        /// Connects and returns once configured.
        private func connected(clock: any Clock<Duration> = ContinuousClock(), extra: [CBMPeripheralSpec] = [],
                               wrap: (BluetoothCentralClient) -> BluetoothCentralClient = { $0 }) async -> SessionHarness {
            let h = await makeSessionHarness(clock: clock, extra: extra, wrap: wrap)
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (_, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            await connecting.value
            return h
        }

        @Test func unexpectedDisconnectReconnectsViaRetrieveAndNeverScans() async {
            let h = await connected()
            h.log.setValue([])
            let events = h.session.events()
            h.radio.spec.simulateDisconnection()
            let (seen, matched) = await collect(events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(matched)
            #expect(seen.contains { $0.connectionState == .reconnecting(attempt: 1) })
            #expect(h.log.value.contains("retrievePeripherals"))
            #expect(!h.log.value.contains("scan"))
            await h.session.disconnect()
        }

        @Test func reconnectReemitsConfiguredWithTheRadiosCurrentParameters() async {
            let h = await connected()
            h.device.frequencyKHz = 869_525
            h.device.bandwidthHz = 125_000
            h.device.spreadingFactor = 11
            h.device.codingRate = 8
            let events = h.session.events()
            h.radio.spec.simulateDisconnection()
            let (seen, matched) = await collect(events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(matched)
            let info = seen.last?.configuredInfo
            #expect(info?.frequencyKHz == 869_525)
            #expect(info?.bandwidthHz == 125_000)
            #expect(info?.spreadingFactor == 11)
            #expect(info?.codingRate == 8)
            await h.session.disconnect()
        }

        @Test func anotherPeripheralsDisconnectIsIgnored() async throws {
            let otherID = UUID()
            let otherSpec = MockMeshCoreDevice().makeSpec(identifier: otherID)
            let h = await connected(extra: [otherSpec])
            _ = await h.radio.central.retrievePeripherals([otherID])
            _ = try await h.radio.central.connect(otherID, ConnectOptions?.none)
            let quiet = h.session.events()
            otherSpec.simulateDisconnection()
            let (seen, _) = await collect(quiet, timeout: .seconds(1)) { _ in false }
            #expect(!seen.contains { $0.isReconnecting })
            // The watch is alive: our own radio's drop IS seen.
            let loud = h.session.events()
            h.radio.spec.simulateDisconnection()
            let (_, sawReconnect) = await collect(loud) { $0.connectionState == .reconnecting(attempt: 1) }
            #expect(sawReconnect)
            await h.session.disconnect()
        }

        @Test func disconnectDuringBackoffStaysDisconnected() async {
            let clock = TestClock()
            let h = await connected(clock: clock)
            let watching = h.session.events()
            h.radio.spec.simulateDisconnection()
            let (_, sawReconnecting) = await collect(watching) { $0.connectionState == .reconnecting(attempt: 1) }
            #expect(sawReconnecting)
            #expect(await waitForSleep(clock))   // the loop is in its first backoff sleep
            await h.session.disconnect()
            let later = h.session.events()
            for _ in 0..<5 {
                await clock.advance(by: .seconds(30))
                try? await Task.sleep(for: .milliseconds(100))
            }
            let (seen, _) = await collect(later, timeout: .milliseconds(200)) { _ in false }
            #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil)])
        }

        /// iOS (and CBM) report a power-off as a state change only, with no
        /// didDisconnect. The session must not depend on FCB failing anything.
        @Test func powerCycleWhileConnectedReconnectsAndReportsAdapter() async {
            let h = await connected()
            let off = h.session.events()
            CBMCentralManagerMock.simulatePowerOff()
            let (seenOff, sawUnavailable) = await collect(off) { $0.isAdapterUnavailable }
            #expect(sawUnavailable)
            #expect(seenOff.contains { $0.connectionState == .reconnecting(attempt: 1) })
            #expect(seenOff.filter(\.isAdapterUnavailable) == [.adapterUnavailable(.poweredOff)])
            let on = h.session.events()
            CBMCentralManagerMock.simulatePowerOn()
            let (_, reconfigured) = await collect(on, timeout: .seconds(10)) { $0.isConfigured }
            #expect(reconfigured)
            await h.session.disconnect()
        }

        /// A radio that never answers APP_START: still `.configuring` at 29.9 s on
        /// the TestClock, backing off by 30.1 s.
        @Test func handshakeWithoutAReplyTimesOutAtThirtySecondsIntoBackoff() async {
            let clock = TestClock()
            let h = await makeSessionHarness(clock: clock)
            h.device.silentCommands = [0x01]
            let events = h.session.events()
            let connecting = Task { await h.session.connect(radio: h.radio.id) }
            let (_, configuring) = await collect(events) { $0 == .connection(.configuring) }
            #expect(configuring)
            #expect(await waitForSleep(clock))   // the handshake timeout's sleep
            await clock.advance(by: .milliseconds(29_900))
            try? await Task.sleep(for: .milliseconds(100))
            let (atDeadline, _) = await collect(h.session.events(), timeout: .seconds(1)) { _ in true }
            #expect(atDeadline.first == .connection(.configuring))
            let after = h.session.events()
            await clock.advance(by: .milliseconds(200))
            let (_, backedOff) = await collect(after) { $0 == .connection(.reconnecting(attempt: 1)) }
            #expect(backedOff)
            await h.session.disconnect()
            await connecting.value
        }

        @Test func commandInFlightAtLinkLossThrowsNotConnected() async {
            let clock = TestClock()   // the command's 5 s timeout never fires on its own
            let h = await connected(clock: clock)
            h.device.silentCommands = [0x14]
            let session = h.session
            let call = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            h.radio.spec.simulateDisconnection()
            #expect(await call.wait(timeout: .seconds(3)))
            #expect(call.error == .notConnected)
            await h.session.disconnect()
        }

        @Test func commandQueuedAtLinkLossThrowsNotConnected() async {
            let clock = TestClock()
            let h = await connected(clock: clock)
            h.device.silentCommands = [0x14]
            let session = h.session
            let first = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            let device = h.device
            #expect(await waitUntil { device.receivedFrames.contains { $0.first == 0x14 } })
            let queued = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            try? await Task.sleep(for: .milliseconds(200))   // let it queue behind the first
            #expect(!queued.isDone)
            #expect(device.receivedFrames.filter { $0.first == 0x14 }.count == 1)
            h.radio.spec.simulateDisconnection()
            #expect(await first.wait(timeout: .seconds(3)))
            #expect(await queued.wait(timeout: .seconds(3)))
            #expect(first.error == .notConnected)
            #expect(queued.error == .notConnected)
            await h.session.disconnect()
        }

        /// The old link's battery write returns (failing) only after the drop and a
        /// reconnect, while the new link's own battery request is in flight. That
        /// late result is not the new exchange's.
        @Test func staleWriteResultFromAnOldLinkIsIgnored() async {
            let gate = AsyncGate()
            let batteryWrites = LockIsolated(0)
            let h = await connected { base in
                var client = base
                client.writeValue = { data, id, characteristic, type in
                    try await base.writeValue(data, id, characteristic, type)
                    guard data.first == 0x14 else { return }
                    let n = batteryWrites.withValue { count -> Int in count += 1; return count }
                    if n == 1 {
                        await gate.wait()
                        throw BluetoothError.operationCancelled
                    }
                }
                return client
            }
            let session = h.session
            let old = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            #expect(await waitUntil { batteryWrites.value == 1 })
            let events = h.session.events()
            h.radio.spec.simulateDisconnection()
            let (_, reconfigured) = await collect(events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(reconfigured)
            #expect(old.error == .notConnected)

            h.device.silentCommands = [0x14]
            let current = Outcome.start {
                try await session.request(MeshCoreCommand.getBattery(), collecting: [], until: [0x0C], timeout: .seconds(5))
            }
            #expect(await waitUntil { batteryWrites.value == 2 })
            await gate.open()                          // the old link's write fails, late
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!current.isDone)
            h.device.injectRawFrame(batteryReply)
            #expect(await current.wait(timeout: .seconds(2)))
            #expect(current.value?.count == 1)
            await h.session.disconnect()
        }

        @Test func firmwareBelowThreeDiscoveredOnReconnectStops() async {
            let clock = TestClock()
            let h = await connected(clock: clock)
            h.device.fwVer = 2
            let events = h.session.events()
            h.radio.spec.simulateDisconnection()
            let (_, sawReconnecting) = await collect(events) { $0.connectionState == .reconnecting(attempt: 1) }
            #expect(sawReconnecting)
            #expect(await waitForSleep(clock))
            let after = h.session.events()
            await clock.advance(by: .seconds(1))
            let (seen, stopped) = await collect(after) {
                $0.connectionState == .disconnected(reason: MeshCoreSession.firmwareTooOldReason)
            }
            #expect(stopped)
            #expect(!seen.contains { $0.connectionState == .reconnecting(attempt: 2) })
            let connects = h.log.value.filter { $0 == "connect" }.count
            let quiet = h.session.events()
            await clock.advance(by: .seconds(60))
            let (later, _) = await collect(quiet, timeout: .milliseconds(300)) { _ in false }
            #expect(later.compactMap(\.connectionState) == [.disconnected(reason: MeshCoreSession.firmwareTooOldReason)])
            #expect(h.log.value.filter { $0 == "connect" }.count == connects)
        }
    }
}
