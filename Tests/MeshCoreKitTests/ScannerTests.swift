import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

private func firstRadio(
    _ stream: AsyncStream<DiscoveredMeshCoreRadio>, timeout: Duration = .seconds(5)
) async -> DiscoveredMeshCoreRadio? {
    await withTaskGroup(of: DiscoveredMeshCoreRadio?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// A powered-on central whose scan emits exactly `results`, then stays open.
private func scanningCentral(_ results: [DiscoveredPeripheral]) -> BluetoothCentralClient {
    var central = BluetoothCentralClient.testValue
    central.state = { AsyncStream { $0.yield(.poweredOn) } }
    central.scan = { _, _ in
        AsyncStream { continuation in
            for result in results { continuation.yield(result) }
        }
    }
    return central
}

private func discovered(name: String?, advertised: String?, rssi: Int = -50) -> DiscoveredPeripheral {
    DiscoveredPeripheral(
        peripheral: Peripheral(id: UUID(), name: name, state: .disconnected),
        advertisementData: AdvertisementData(localName: advertised),
        rssi: rssi
    )
}

struct ScannerFakeCentralTests {
    @Test func scanFiltersOnTheServiceUUID() async {
        let captured = LockIsolated<[String]?>(nil)
        let called = LockIsolated(false)
        var central = BluetoothCentralClient.testValue
        central.state = { AsyncStream { $0.yield(.poweredOn) } }
        central.scan = { services, _ in
            captured.setValue(services?.map(\.uuidString))
            called.setValue(true)
            return AsyncStream { _ in }
        }
        let consumer = Task { for await _ in MeshCoreScanner.scan(central: central) {} }
        let scanned = await waitUntil { called.value }
        consumer.cancel()
        #expect(scanned)
        #expect(captured.value == [MeshCoreGATT.serviceUUID.uuidString])
    }

    @Test func scanKeepsOnlyNamesStartingMeshCore() async {
        let yes = discovered(name: nil, advertised: "MeshCore-Ell", rssi: -40)
        let wrongName = discovered(name: nil, advertised: "NUS-Thermometer")
        let noName = discovered(name: nil, advertised: nil)
        // Order matters: the keeper comes last, so reaching it proves the others were skipped.
        let central = scanningCentral([wrongName, noName, yes])
        let radio = await firstRadio(MeshCoreScanner.scan(central: central))
        #expect(radio == DiscoveredMeshCoreRadio(id: yes.peripheral.id, name: "MeshCore-Ell", rssi: -40))
    }

    @Test func nameFallsBackToThePeripheralNameWhenNotAdvertised() async {
        let radio = discovered(name: "MeshCore-Periph", advertised: nil)
        let found = await firstRadio(MeshCoreScanner.scan(central: scanningCentral([radio])))
        #expect(found?.id == radio.peripheral.id)
        #expect(found?.name == "MeshCore-Periph")
    }

    @Test func cancellingTheConsumerEndsTheUnderlyingScan() async {
        let started = LockIsolated(false)
        let terminated = LockIsolated(false)
        var central = BluetoothCentralClient.testValue
        central.state = { AsyncStream { $0.yield(.poweredOn) } }
        central.scan = { _, _ in
            started.setValue(true)
            return AsyncStream { continuation in
                continuation.onTermination = { _ in terminated.setValue(true) }
            }
        }
        let consumer = Task { for await _ in MeshCoreScanner.scan(central: central) {} }
        let didStart = await waitUntil { started.value }
        #expect(didStart)
        consumer.cancel()
        let ended = await waitUntil(timeout: .seconds(2)) { terminated.value }
        #expect(ended)
    }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct ScannerTests {
        /// Live FCB client against CBM: a scan issued while powered off must wait —
        /// CoreBluetooth silently drops a scan issued before .poweredOn.
        @Test func scanWaitsForPoweredOnThenYieldsTheMockRadio() async {
            let radio = await makeMockRadio(initialState: .poweredOff)
            let stream = MeshCoreScanner.scan(central: radio.central)
            let found = await withTaskGroup(of: DiscoveredMeshCoreRadio?.self) { group in
                group.addTask { await firstRadio(stream, timeout: .seconds(5)) }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(50))
                    CBMCentralManagerMock.simulatePowerOn()
                    return nil
                }
                var result: DiscoveredMeshCoreRadio?
                for await value in group where value != nil { result = value }
                return result
            }
            #expect(found?.id == radio.id)
            #expect(found?.name == "MeshCore-Mock")
        }
    }
}
