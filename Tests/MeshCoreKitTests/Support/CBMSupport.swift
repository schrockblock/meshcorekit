import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

/// Parent suite for ALL tests touching CoreBluetoothMock's process-global
/// simulation. `.serialized` is inherited by nested suites, so no two
/// CBM-backed tests run concurrently. Nest via `extension CBMBackedTests`.
@Suite(.serialized) struct CBMBackedTests {}

/// One simulated MeshCore radio plus the LIVE FCB client (`mocked()`), which
/// drives it through CoreBluetoothMock — the real FCB actor, not a hand mock.
struct MockRadio {
    let id: UUID
    let device: MockMeshCoreDevice
    let spec: CBMPeripheralSpec
    let central: BluetoothCentralClient
}

/// Resets the CBM simulation and stands up one mock radio (plus `extra` specs).
/// With `initialState: .poweredOn` it waits until the central reports power-on.
@MainActor
func makeMockRadio(
    id: UUID = UUID(),
    device: MockMeshCoreDevice = MockMeshCoreDevice(now: { Date(timeIntervalSince1970: 2_000_000_000) }),
    initialState: CBMManagerState = .poweredOn,
    extra: [CBMPeripheralSpec] = []
) async -> MockRadio {
    CBMCentralManagerMock.tearDownSimulation()
    CBMCentralManagerMock.simulateInitialState(initialState)
    let spec = device.makeSpec(identifier: id)
    CBMCentralManagerMock.simulatePeripherals([spec] + extra)
    let central = BluetoothCentralClient.mocked()
    if initialState == .poweredOn { await waitUntilPoweredOn(central) }
    return MockRadio(id: id, device: device, spec: spec, central: central)
}

/// Polls FCB's replaying state stream until the mock manager reports power-on.
func waitUntilPoweredOn(_ central: BluetoothCentralClient) async {
    for _ in 0..<200 {
        var iterator = central.state().makeAsyncIterator()
        if await iterator.next() == .poweredOn { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Connects, discovers and subscribes TX by hand (no session) so the mock is
/// tested alone. Returns the TX notification stream, subscribed before notify
/// is enabled so nothing is missed.
func rawConnect(_ radio: MockRadio) async throws -> AsyncThrowingStream<Data, any Error> {
    _ = await radio.central.retrievePeripherals([radio.id])
    _ = try await radio.central.connect(radio.id, ConnectOptions?.none)
    _ = try await radio.central.discoverServices(radio.id, [MeshCoreGATT.serviceUUID])
    _ = try await radio.central.discoverCharacteristics(
        radio.id, MeshCoreGATT.serviceUUID, [MeshCoreGATT.rxUUID, MeshCoreGATT.txUUID]
    )
    let notifications = radio.central.notifications(radio.id, MeshCoreGATT.txUUID)
    try await radio.central.setNotify(true, radio.id, MeshCoreGATT.txUUID)
    return notifications
}

func rawWrite(_ bytes: Data, _ radio: MockRadio) async throws {
    try await radio.central.writeValue(bytes, radio.id, MeshCoreGATT.rxUUID, .withResponse)
}

/// The next `count` notifications as raw bytes, or fewer if `timeout` passes first.
/// A timeout cancels the iteration, which ends the stream: only time out once per stream.
func rawCollect(_ notifications: AsyncThrowingStream<Data, any Error>, count: Int,
                timeout: Duration = .seconds(5)) async -> [Data] {
    await withTaskGroup(of: [Data]?.self) { group in
        group.addTask {
            var frames: [Data] = []
            do {
                for try await data in notifications {
                    frames.append(data)
                    if frames.count >= count { break }
                }
            } catch {}
            return frames
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? []
    }
}
