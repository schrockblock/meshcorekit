import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import MeshCoreKit
import MeshCoreMock
import Testing

// MARK: Event predicates (MeshCoreEvent is Equatable: assert with `==`; these only
// pick events out of a stream)

extension MeshCoreEvent {
    var connectionState: MeshCoreConnectionState? {
        if case .connection(let state) = self { return state }
        return nil
    }
    var isConfigured: Bool {
        if case .configured = self { return true }
        return false
    }
    var configuredInfo: MeshCoreRadioInfo? {
        if case .configured(let info) = self { return info }
        return nil
    }
    var frameValue: MeshCoreFrame? {
        if case .frame(let frame) = self { return frame }
        return nil
    }
    var isAdapterUnavailable: Bool {
        if case .adapterUnavailable = self { return true }
        return false
    }
}

// MARK: Collection

/// Iterates `stream` until `stop` matches (inclusive) or `timeout` (real time)
/// passes. Returns everything seen and whether `stop` matched. CONSUMES the
/// stream: a later collect needs a fresh `session.events()` created BEFORE the
/// action whose events it should see.
func collect(_ stream: AsyncStream<MeshCoreEvent>, timeout: Duration = .seconds(5),
             until stop: @escaping @Sendable (MeshCoreEvent) -> Bool) async -> (events: [MeshCoreEvent], matched: Bool) {
    let box = LockIsolated<[MeshCoreEvent]>([])
    let matched = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await event in stream {
                box.withValue { $0.append(event) }
                if stop(event) { return true }
            }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
    return (box.value, matched)
}

/// Polls `condition` every 10 ms until true or `timeout` (real time).
func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

// MARK: Centrals

/// Wraps a LIVE central, logging "scan" / "retrievePeripherals" / "connect" calls
/// in order; every call still reaches the real FCB actor.
func recording(_ base: BluetoothCentralClient, into log: LockIsolated<[String]>) -> BluetoothCentralClient {
    var client = base
    client.scan = { services, options in
        log.withValue { $0.append("scan") }
        return base.scan(services, options)
    }
    client.retrievePeripherals = { ids in
        log.withValue { $0.append("retrievePeripherals") }
        return await base.retrievePeripherals(ids)
    }
    client.connect = { id, options in
        log.withValue { $0.append("connect") }
        return try await base.connect(id, options)
    }
    return client
}

/// Wraps a LIVE central: a write whose first byte is `code` reaches the mock at
/// once (so its reply arrives), but the call does not return until `gate` opens.
/// Models a reply notification beating FCB's write completion.
func gatedWrites(_ base: BluetoothCentralClient, code: UInt8, gate: AsyncGate) -> BluetoothCentralClient {
    var client = base
    client.writeValue = { data, id, characteristic, type in
        try await base.writeValue(data, id, characteristic, type)
        if data.first == code { await gate.wait() }
    }
    return client
}

/// A closure-backed central for paths CoreBluetoothMock cannot drive
/// deterministically (adapter authorization, failing or gated connects, backoff
/// timing). Every endpoint the session can touch is set. It NEVER completes a
/// handshake (no notification ever arrives), so use it only for paths that end
/// before `.configuring` completes.
func fakeCentral(radio: UUID, state: CBManagerState = .poweredOn, log: LockIsolated<[String]>,
                 connect: @escaping @Sendable () async throws -> Void) -> BluetoothCentralClient {
    BluetoothCentralClient(
        state: { AsyncStream { $0.yield(state) } },
        authorization: { .allowedAlways },
        scan: { _, _ in
            log.withValue { $0.append("scan") }
            return .never
        },
        stopScan: {},
        connect: { id, _ in
            log.withValue { $0.append("connect") }
            try await connect()
            return Peripheral(id: id, name: "Fake", state: .connected)
        },
        disconnect: { _ in log.withValue { $0.append("disconnect") } },
        retrievePeripherals: { ids in
            log.withValue { $0.append("retrievePeripherals") }
            return ids.filter { $0 == radio }.map { Peripheral(id: $0, name: "Fake", state: .disconnected) }
        },
        retrieveConnected: { _ in [] },
        discoverServices: { _, _ in [] },
        discoverCharacteristics: { _, _, _ in [] },
        readValue: { _, _ in Data() },
        writeValue: { _, _, _, _ in },
        setNotify: { _, _, _ in },
        maximumWriteValueLength: { _, _ in 512 },
        notifications: { _, _ in AsyncThrowingStream { _ in } },
        openL2CAPChannel: { _, _ in throw BluetoothError.l2capNotSupported },
        events: { AsyncStream { _ in } },
        canSendWriteWithoutResponse: { _ in true }
    )
}

// MARK: Harness

/// A mock radio + a MeshCoreSession over the LIVE FCB mocked client, with call logging.
struct SessionHarness {
    let radio: MockRadio
    let session: MeshCoreSession
    let log: LockIsolated<[String]>
    var device: MockMeshCoreDevice { radio.device }
}

/// Default clock is the REAL `ContinuousClock`, never `ImmediateClock`: the session's
/// 30 s handshake timeout sleeps on the injected clock, and an ImmediateClock would
/// fire it at once and kill every handshake. Backoff then costs 1 s of real time in
/// reconnect tests; pass a `TestClock` to step time explicitly.
@MainActor
func makeSessionHarness(
    id: UUID = UUID(),
    clock: any Clock<Duration> = ContinuousClock(),
    fwVer: UInt8 = 13,
    initialState: CBMManagerState = .poweredOn,
    extra: [CBMPeripheralSpec] = [],
    wrap: (BluetoothCentralClient) -> BluetoothCentralClient = { $0 }
) async -> SessionHarness {
    let device = MockMeshCoreDevice(now: { Date(timeIntervalSince1970: 2_000_000_000) }, fwVer: fwVer)
    let radio = await makeMockRadio(id: id, device: device, initialState: initialState, extra: extra)
    let log = LockIsolated<[String]>([])
    let session = MeshCoreSession(central: wrap(recording(radio.central, into: log)), clock: clock, appName: "test")
    return SessionHarness(radio: radio, session: session, log: log)
}

/// Polls until `clock` has a pending sleep (or `timeout`, real time, passes).
func waitForSleep(_ clock: TestClock<Duration>, timeout: Duration = .seconds(5)) async -> Bool {
    let real = ContinuousClock()
    let deadline = real.now.advanced(by: timeout)
    while real.now < deadline {
        do {
            try await clock.checkSuspension()
        } catch {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// The outcome of a call started in an unstructured task, polled by tests that
/// must bound a call that may never return (a task group would wait for it).
final class Outcome<Value: Sendable>: Sendable {
    private let box = LockIsolated<Result<Value, any Error>?>(nil)
    init() {}
    func set(_ result: Result<Value, any Error>) { box.setValue(result) }
    var result: Result<Value, any Error>? { box.value }
    var isDone: Bool { box.value != nil }
    var error: MeshCoreSessionError? {
        guard case .failure(let error)? = box.value else { return nil }
        return error as? MeshCoreSessionError
    }
    var value: Value? {
        guard case .success(let value)? = box.value else { return nil }
        return value
    }

    /// Runs `body` in an unstructured task, recording its result.
    static func start(_ body: @escaping @Sendable () async throws -> Value) -> Outcome {
        let outcome = Outcome()
        Task {
            do {
                outcome.set(.success(try await body()))
            } catch {
                outcome.set(.failure(error))
            }
        }
        return outcome
    }

    /// Waits up to `timeout` (real time) for the call to finish.
    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        await waitUntil(timeout: timeout) { self.isDone }
    }
}

// MARK: Clocks and gates

/// Records every requested sleep and returns at once. `now` never advances, so a
/// `sleep(for: d)` arrives as a deadline offset of exactly `d`.
struct SleepRecordingClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    let sleeps = LockIsolated<[Duration]>([])
    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        sleeps.withValue { $0.append(deadline.offset) }
        await Task.yield()
    }
}

/// Suspends `wait()` callers until `open()`.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
