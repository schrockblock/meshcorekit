@preconcurrency import CoreBluetooth
import FCBComposable
import Foundation
import os

/// One MeshCore companion radio over BLE (Nordic UART): APP_START handshake,
/// command exchanges, reconnect. Ported from MeshtasticKit's `MeshtasticSession`.
/// Connects ONLY via `retrievePeripherals`; it never scans (FCB has one scan per
/// process, and scanning belongs to `MeshCoreScanner`).
public actor MeshCoreSession {
    /// The `.disconnected(reason:)` a radio reporting firmware code below 3 ends in.
    public static let firmwareTooOldReason = "firmware too old"
    static let maxFrameLength = 173
    /// Silence bound for the typed commands.
    static let commandTimeout: Duration = .seconds(5)
    /// Firmware below this code has no `CMD_SEND_CHANNEL_DATA` (added in companion v1.15.0).
    static let channelDataFirmware: UInt8 = 11
    /// Message frames go to events only; `request` never collects or ends on them.
    static let messageCodes: Set<UInt8> = [0x10, 0x11, 0x1B]
    static let maxBackoff: Duration = .seconds(30)
    static let handshakeTimeout: Duration = .seconds(30)
    /// A sync step ends on ANY non-push reply. Firmware formats a queued message
    /// at receive time with `app_target_ver`, which is 0 from boot (MyMesh.cpp:907)
    /// until a DEVICE_QUERY sets it (:1057), so messages heard after a reboot sit
    /// in the queue as legacy `0x07`/`0x08` frames (:443-449, :561-567). Waiting
    /// for a known code would stall on each. `0x0A` alone ends the drain.
    static let syncStepEnd = Set<UInt8>(0x00..<0x80)
    /// Silence bound for one steady-state sync step (the handshake's steps are
    /// bounded by `handshakeTimeout` instead).
    static let syncStepTimeout: Duration = .seconds(5)

    /// Held strongly: FCB's notification streams do not keep the client alive.
    private let central: BluetoothCentralClient
    private let clock: any Clock<Duration>
    private let appName: String
    private let logger = Logger(subsystem: "MeshCoreKit", category: "MeshCoreSession")
    private nonisolated let hub = EventHub()

    /// Bumped by every `connect`/`disconnect`. Attempts and the reconnect loop
    /// re-check it after every await (FCB continuations ignore task cancellation),
    /// so work begun for a superseded link can never emit state or touch BLE for
    /// the current one.
    private var epoch: UInt64 = 0
    private var radioID: UUID?
    private var attemptTask: Task<Void, any Error>?
    /// The attempt `runAttempt` is waiting on. Its outcome is SESSION-owned: the
    /// attempt task, the handshake timeout, the adapter leaving `.poweredOn`, or
    /// teardown, whichever comes first, resolves it. An attempt that lost the race
    /// is abandoned: its id no longer matches, so every `check` in it throws and
    /// it can never emit state or touch BLE again.
    private var attemptSeq: UInt64 = 0
    private var currentAttempt: UInt64 = 0
    /// The last attempt whose `waitForPoweredOn` returned (see `adapterLeftPoweredOn`).
    private var attemptPassedPowerGate: UInt64 = 0
    private var attemptOutcome: CheckedContinuation<Result<Void, any Error>, Never>?
    private var notificationTask: Task<Void, Never>?
    /// Bumped whenever a notification loop starts or stops, so a notification a
    /// cancelled loop already handed to the actor is dropped.
    private var notificationLink: UInt64 = 0
    private var reconnectTask: Task<Void, Never>?
    /// Watches a configured link for its loss (see `startDisconnectWatch`).
    private var disconnectWatchTask: Task<Void, Never>?

    /// FIFO command slot. FCB holds one pending write per characteristic and a
    /// second write fails the first, so every write goes through here. The slot
    /// covers the write AND its reply.
    private var slotInUse = false
    /// Each waiter is resumed with the generation the slot was handed over in.
    private var slotWaiters: [CheckedContinuation<UInt64, any Error>] = []
    /// Tests only (internal, via `@testable`): commands queued for the slot.
    var slotWaiterCount: Int { slotWaiters.count }
    /// Bumped by `resetSlot()` on every link teardown. A holder that never
    /// returns must not hold the slot for the next link; a stale holder that does
    /// return releases nothing.
    private var slotGeneration: UInt64 = 0
    /// The exchange the slot holder is waiting on. Its completion is
    /// SESSION-owned: write and terminating reply both seen, an FCB write error,
    /// a silence timeout, or teardown (`.notConnected`), whichever comes first.
    /// A late FCB result carries an old `seq` and is ignored.
    private var exchangeSeq: UInt64 = 0
    private var inFlight: InFlightExchange?
    /// The exchange whose FCB write has not returned yet. An exchange that ends
    /// before its write returns (a silence timeout) keeps the slot until it does:
    /// the next command's write would otherwise replace FCB's pending continuation.
    private var writePending: UInt64?
    /// The slot generation to release once `writePending`'s write returns.
    private var releaseOnWriteReturn: (seq: UInt64, generation: UInt64)?
    /// Bumped every time a silence timer is armed, so a timer that was replaced
    /// (or cancelled just as it fired) does nothing.
    private var timerSeq: UInt64 = 0
    /// The last completed handshake's radio, for the firmware gate.
    private var radioInfo: MeshCoreRadioInfo?

    /// Drain lock, held by the handshake and by each steady-state drain. A `0x83`
    /// that arrives while it is held sets `drainRequested` instead of starting a
    /// second drain; the holder syncs again before releasing. `drainGeneration`
    /// is bumped on every claim, so a stale holder releases nothing.
    private var isDraining = false
    private var drainRequested = false
    private var drainGeneration: UInt64 = 0

    private struct InFlightExchange {
        let seq: UInt64
        let collecting: Set<UInt8>
        let until: Set<UInt8>
        let timeout: Duration?
        let completion: CheckedContinuation<[MeshCoreFrame], any Error>
        var frames: [MeshCoreFrame] = []
        var writeReturned = false
        var replyEnded = false
        var timer: Task<Void, Never>?
    }

    public init(central: BluetoothCentralClient,
                clock: any Clock<Duration> = ContinuousClock(),
                appName: String) {
        self.central = central
        self.clock = clock
        self.appName = appName
    }

    // MARK: - Events

    /// Multi-subscriber. Registration is synchronous, so a stream created before
    /// `connect` sees every event of that connect. The current connection state
    /// is replayed first; nothing else is buffered for late subscribers.
    public nonisolated func events() -> AsyncStream<MeshCoreEvent> { hub.subscribe() }

    private var connectionState: MeshCoreConnectionState { hub.connection }
    private func setState(_ state: MeshCoreConnectionState) { hub.setConnection(state) }
    private func emit(_ event: MeshCoreEvent) { hub.emit(event) }

    // MARK: - Connect / disconnect

    /// Connects via `retrievePeripherals` (never scans, including on reconnect),
    /// superseding any current link. Always emits `.connecting` first. Returns once
    /// the first attempt resolves: `.connected` + `.configured` emitted, or a
    /// failure state emitted. CoreBluetooth connects do not time out, so for an
    /// out-of-range radio this suspends until it appears or `disconnect()` is called.
    public func connect(radio: UUID) async {
        epoch &+= 1
        let myEpoch = epoch
        // Before any await: even a connect superseded at once has emitted it.
        setState(.connecting)
        await tearDownLink()
        guard myEpoch == epoch else { return }
        radioID = radio
        let outcome = await runAttempt(radio: radio, epoch: myEpoch)
        guard myEpoch == epoch else { return }
        switch outcome {
        case .connected, .superseded:
            return
        case .terminal(let reason):
            logger.error("connect attempt failed for good: \(reason, privacy: .public)")
            radioID = nil
            setState(.disconnected(reason: reason))
        case .retryable(let reason):
            logger.error("connect attempt failed: \(reason, privacy: .public)")
            scheduleReconnect(radio: radio, epoch: myEpoch)
        }
    }

    public func disconnect() async {
        epoch &+= 1
        let myEpoch = epoch
        await tearDownLink()
        guard myEpoch == epoch else { return }
        setState(.disconnected(reason: nil))
    }

    /// Cancels the current link's tasks and drops its BLE connection. Callers bump
    /// `epoch` first, so nothing cancelled here can emit afterwards.
    private func tearDownLink() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        disconnectWatchTask?.cancel()
        disconnectWatchTask = nil
        // A stuck attempt (an FCB op that never resolves) would otherwise keep
        // connect() suspended forever: resolve it as superseded.
        abortAttempt(nil, CancellationError())
        attemptTask?.cancel()
        attemptTask = nil
        stopNotificationLoop()
        resetSlot()
        let old = radioID
        radioID = nil
        if let old { try? await central.disconnect(old) }
    }

    private enum AttemptOutcome {
        case connected, superseded, terminal(String), retryable(String)
    }

    /// A cause retrying cannot fix: the session ends `.disconnected(reason:)`.
    private struct TerminalFailure: Error {
        let reason: String
    }

    /// The handshake did not finish within `handshakeTimeout`.
    private struct HandshakeTimedOut: Error {}
    /// The adapter left `.poweredOn` mid-attempt (iOS reports a power-off as a
    /// state change only; the session ends the attempt itself instead of waiting on FCB).
    private struct AdapterLeftPoweredOn: Error {}
    /// The radio answered a handshake step with something other than its reply. Retryable.
    private struct HandshakeRejected: Error, CustomStringConvertible {
        let step: String
        let reply: MeshCoreFrame?
        var description: String { "\(step) answered \(reply.map { String(describing: $0) } ?? "nothing")" }
    }

    /// Runs one attempt in its own task, so `disconnect()` can cancel the parts
    /// that do honor cancellation (the powered-on wait), and waits on the
    /// session-owned outcome rather than on the task itself.
    private func runAttempt(radio: UUID, epoch myEpoch: UInt64) async -> AttemptOutcome {
        attemptSeq &+= 1
        let id = attemptSeq
        currentAttempt = id
        let task = Task { try await self.attemptConnect(radio: radio, epoch: myEpoch, attempt: id) }
        attemptTask = task
        let powerWatch = startAttemptPowerWatch(attempt: id)
        let result: Result<Void, any Error> = await withCheckedContinuation { outcome in
            attemptOutcome = outcome
            Task {   // actor-isolated: resolves on the session
                let finished = await task.result
                self.resolveAttempt(id, finished)
            }
        }
        powerWatch.cancel()
        if attemptTask == task { attemptTask = nil }
        switch result {
        case .success:
            return .connected
        case .failure(let error):
            guard myEpoch == epoch, !(error is CancellationError) else { return .superseded }
            // Terminal or not, drop whatever link the attempt got: a radio whose
            // firmware is too old is connected and subscribed by then.
            stopNotificationLoop()
            resetSlot()
            try? await central.disconnect(radio)
            guard myEpoch == epoch else { return .superseded }
            if let terminal = error as? TerminalFailure { return .terminal(terminal.reason) }
            return .retryable(String(describing: error))
        }
    }

    /// The attempt task finished (either way). Ignored if the attempt was already
    /// resolved by a timeout, a power-off or teardown.
    private func resolveAttempt(_ id: UInt64, _ result: Result<Void, any Error>) {
        guard id == currentAttempt, let outcome = attemptOutcome else { return }
        attemptOutcome = nil
        outcome.resume(returning: result)
    }

    /// Fails attempt `id` (any current attempt when nil) now, abandoning whatever
    /// FCB call it is suspended in.
    private func abortAttempt(_ id: UInt64?, _ error: any Error) {
        guard let outcome = attemptOutcome, id == nil || id == currentAttempt else { return }
        attemptOutcome = nil
        currentAttempt = 0
        attemptTask?.cancel()
        outcome.resume(returning: .failure(error))
    }

    /// Watches the adapter for the whole attempt: once it has been `.poweredOn`,
    /// leaving that state while still `.connecting`/`.configuring` fails the
    /// attempt (retryably). After `.configured` the disconnect watch takes over.
    private func startAttemptPowerWatch(attempt id: UInt64) -> Task<Void, Never> {
        let states = central.state()
        return Task { [weak self] in
            var sawPoweredOn = false
            for await state in states {
                if state == .poweredOn {
                    sawPoweredOn = true
                } else if await self?.adapterLeftPoweredOn(attempt: id, watchSawPoweredOn: sawPoweredOn) ?? true {
                    return
                }
            }
        }
    }

    /// FCB registers the watch's state stream asynchronously, so a power-off just
    /// after `waitForPoweredOn` returned can arrive as the stream's REPLAY: the
    /// watch then never saw `.poweredOn` itself. The attempt having passed its
    /// powered-on gate counts as "was powered on". Returns whether the watch is done.
    private func adapterLeftPoweredOn(attempt id: UInt64, watchSawPoweredOn: Bool) -> Bool {
        guard watchSawPoweredOn || attemptPassedPowerGate == id else { return false }
        guard connectionState == .connecting || connectionState == .configuring else { return true }
        logger.error("adapter left poweredOn during a connect attempt")
        abortAttempt(id, AdapterLeftPoweredOn())
        return true
    }

    private func check(_ myEpoch: UInt64, attempt: UInt64) throws {
        if myEpoch != epoch || attempt != currentAttempt || Task.isCancelled { throw CancellationError() }
    }

    private func attemptConnect(radio: UUID, epoch myEpoch: UInt64, attempt: UInt64) async throws {
        try check(myEpoch, attempt: attempt)
        // connect() already emitted it for its first attempt; reconnect attempts emit it here.
        if connectionState != .connecting { setState(.connecting) }
        try await waitForPoweredOn(epoch: myEpoch, attempt: attempt)
        attemptPassedPowerGate = attempt
        // Subscribe now, so FCB's (asynchronous) registration is done long before
        // the handshake ends; a later subscription could miss an immediate drop.
        let linkEvents = central.events()
        // retrievePeripherals (not scan) is the only way this session finds a radio. It also
        // re-stores the live peripheral object in FCB, replacing one CoreBluetooth invalidated
        // in a power cycle.
        let known = await central.retrievePeripherals([radio])
        try check(myEpoch, attempt: attempt)
        guard known.contains(where: { $0.id == radio }) else {
            throw TerminalFailure(reason: "radio not found")
        }
        // One notice per step, so a device log shows which step an attempt stalls in
        // (connect has no timeout of its own: it waits for an out-of-range radio).
        logger.notice("attempt \(attempt): connecting")
        _ = try await central.connect(radio, ConnectOptions?.none)
        try check(myEpoch, attempt: attempt)
        logger.notice("attempt \(attempt): connected, discovering services")
        _ = try await central.discoverServices(radio, [MeshCoreGATT.serviceUUID])
        try check(myEpoch, attempt: attempt)
        logger.notice("attempt \(attempt): discovering characteristics")
        _ = try await central.discoverCharacteristics(
            radio, MeshCoreGATT.serviceUUID, [MeshCoreGATT.rxUUID, MeshCoreGATT.txUUID]
        )
        try check(myEpoch, attempt: attempt)
        // Take the stream BEFORE enabling notify: FCB registers it before
        // `notifications(...)` returns, so no reply is lost.
        let notifications = central.notifications(radio, MeshCoreGATT.txUUID)
        logger.notice("attempt \(attempt): subscribing to TX")
        try await central.setNotify(true, radio, MeshCoreGATT.txUUID)
        try check(myEpoch, attempt: attempt)
        // The handshake holds the drain lock from before the first notification,
        // so a `0x83` during it is remembered, not drained concurrently.
        isDraining = true
        drainRequested = false
        drainGeneration &+= 1
        let claimed = drainGeneration
        startNotificationLoop(notifications)

        setState(.configuring)
        let timeout = startHandshakeTimeout(epoch: myEpoch, attempt: attempt)
        defer { timeout.cancel() }
        let info: MeshCoreRadioInfo
        do {
            info = try await handshake(epoch: myEpoch, attempt: attempt)
            try check(myEpoch, attempt: attempt)
        } catch {
            if drainGeneration == claimed { isDraining = false }
            throw error
        }
        isDraining = false
        logger.notice("attempt \(attempt): configured")
        radioInfo = info
        setState(.connected)
        emit(.configured(info))
        startDisconnectWatch(radio: radio, epoch: myEpoch, events: linkEvents)
        // A `0x83` during the handshake may name a message queued after the
        // handshake's last sync: drain once more. Only then, so the handshake's
        // write sequence stays fixed.
        if drainRequested { requestDrain() }
    }

    /// `APP_START` → `DEVICE_QUERY` → set time (any reply) → sync until `0x0A`.
    /// Contacts and channels are not fetched here.
    private func handshake(epoch myEpoch: UInt64, attempt: UInt64) async throws -> MeshCoreRadioInfo {
        let appStart = try await exchange(MeshCoreCommand.appStart(appName: appName),
                                          collecting: [], until: [0x05, 0x01], timeout: nil)
        try check(myEpoch, attempt: attempt)
        guard case .selfInfo(let publicKey, let name, let frequencyKHz, let bandwidthHz,
                             let spreadingFactor, let codingRate)? = appStart.last else {
            throw HandshakeRejected(step: "APP_START", reply: appStart.last)
        }

        let query = try await exchange(MeshCoreCommand.deviceQuery(),
                                       collecting: [], until: [0x0D, 0x01], timeout: nil)
        try check(myEpoch, attempt: attempt)
        guard case .deviceInfo(let firmwareCode, let maxChannels, _)? = query.last else {
            throw HandshakeRejected(step: "DEVICE_QUERY", reply: query.last)
        }
        guard firmwareCode >= 3 else { throw TerminalFailure(reason: Self.firmwareTooOldReason) }

        // Firmware answers `01 06` when the radio's clock is ahead of ours: not fatal.
        let now = UInt32(clamping: Int64(Date().timeIntervalSince1970))
        let setTime = try await exchange(MeshCoreCommand.setDeviceTime(now),
                                         collecting: [], until: [0x00, 0x01], timeout: nil)
        try check(myEpoch, attempt: attempt)
        if case .error(let code)? = setTime.last {
            logger.notice("set time refused (code \(code.map(String.init) ?? "none", privacy: .public)), continuing")
        }

        while true {
            let reply = try await exchange(MeshCoreCommand.syncNextMessage(),
                                           collecting: [], until: Self.syncStepEnd, timeout: nil)
            try check(myEpoch, attempt: attempt)
            if case .noMoreMsgs? = reply.last { break }
        }

        return MeshCoreRadioInfo(publicKey: publicKey, name: name, frequencyKHz: frequencyKHz,
                                 bandwidthHz: bandwidthHz, spreadingFactor: spreadingFactor,
                                 codingRate: codingRate, firmwareCode: firmwareCode, maxChannels: maxChannels)
    }

    /// CoreBluetooth silently drops commands issued before `.poweredOn`, and
    /// `retrievePeripherals` returns [] until then, so wait. FCB's state stream
    /// replays the current state, so this returns at once when already on.
    private func waitForPoweredOn(epoch myEpoch: UInt64, attempt: UInt64) async throws {
        var reportedOff = false
        for await state in central.state() {
            try check(myEpoch, attempt: attempt)
            switch state {
            case .poweredOn:
                return
            case .poweredOff:
                if !reportedOff {
                    reportedOff = true
                    emit(.adapterUnavailable(.poweredOff))
                }
            case .unauthorized:
                emit(.adapterUnavailable(.unauthorized))
                throw TerminalFailure(reason: "unauthorized")
            case .unsupported:
                emit(.adapterUnavailable(.unsupported))
                throw TerminalFailure(reason: "unsupported")
            default:
                continue   // .unknown / .resetting: CoreBluetooth is still settling
            }
        }
        throw CancellationError()   // the stream only ends when this task is cancelled
    }

    // MARK: - Commands

    /// Generic command primitive. Takes the command slot, so it cannot interleave
    /// with the drain or another command. Writes `frame` and returns every reply
    /// whose code is in `collecting`, ending with the first whose code is in
    /// `until`. Message frames (`0x10`, `0x11`, `0x1B`) always go to events instead.
    /// `timeout` is silence: it restarts on every collected frame. A `01` reply is
    /// not special: list `0x01` in `until` and inspect it.
    public func request(_ frame: Data, collecting: Set<UInt8>, until: Set<UInt8>,
                        timeout: Duration) async throws -> [MeshCoreFrame] {
        try requireConnected()
        return try await exchange(frame, collecting: collecting.subtracting(Self.messageCodes),
                                  until: until.subtracting(Self.messageCodes), timeout: timeout)
    }

    /// Returns when the radio replies OK (queued, not transmitted).
    public func sendChannelData(channelIndex: UInt8, dataType: UInt16, payload: Data) async throws {
        try requireConnected()
        guard let info = radioInfo, info.firmwareCode >= Self.channelDataFirmware else {
            throw MeshCoreSessionError.firmwareTooOld
        }
        let frame = MeshCoreCommand.sendChannelData(channelIndex: channelIndex, dataType: dataType, payload: payload)
        try Self.expectOK(try await exchange(frame, collecting: [], until: [0x00, 0x01],
                                             timeout: Self.commandTimeout))
    }

    /// Every slot below DEVICE_INFO's `max_channels`, empty ones included (name
    /// "", zero secret). One exchange per slot.
    public func channels() async throws -> [MeshCoreChannel] {
        try requireConnected()
        let count = radioInfo?.maxChannels ?? 0
        var result: [MeshCoreChannel] = []
        for index in 0..<count {
            let reply = try await exchange(MeshCoreCommand.getChannel(index: index), collecting: [],
                                           until: [0x12, 0x01], timeout: Self.commandTimeout)
            switch reply.last {
            case .channelInfo(let replyIndex, let name, let secret)?:
                // A late reply to an earlier, timed-out getChannel can answer this
                // one. Fail loudly rather than list a slot under the wrong index.
                guard replyIndex == index else { throw MeshCoreSessionError.radioError(code: nil) }
                result.append(MeshCoreChannel(index: index, name: name, secret: secret))
            case .error(let code)?:
                throw MeshCoreSessionError.radioError(code: code)
            default:
                throw MeshCoreSessionError.radioError(code: nil)   // no or undecodable terminator
            }
        }
        return result
    }

    /// Stores `name` and a 16-byte `secret` in slot `index`. An empty name and a
    /// zero secret clear the slot. Any other secret length throws
    /// `.radioError(code: nil)` without writing.
    public func setChannel(index: UInt8, name: String, secret: Data) async throws {
        try requireConnected()
        guard secret.count == 16 else { throw MeshCoreSessionError.radioError(code: nil) }
        try Self.expectOK(try await exchange(MeshCoreCommand.setChannel(index: index, name: name, secret: secret),
                                             collecting: [], until: [0x00, 0x01], timeout: Self.commandTimeout))
    }

    private func requireConnected() throws {
        guard connectionState == .connected else { throw MeshCoreSessionError.notConnected }
    }

    /// `00` succeeds, `01` is the radio's error. Anything else, including a
    /// terminator that did not decode (the exchange then ends with nothing), throws.
    private static func expectOK(_ reply: [MeshCoreFrame]) throws {
        switch reply.last {
        case .ok?: return
        case .error(let code)?: throw MeshCoreSessionError.radioError(code: code)
        default: throw MeshCoreSessionError.radioError(code: nil)
        }
    }

    // MARK: - Command slot

    /// Takes the FIFO slot, writes `frame`, ends on a reply whose first byte is in `until`.
    /// `timeout` nil: bounded only by the 30 s handshake timer. Checks, in order:
    /// a link, then the 173-byte limit, then the link's write maximum.
    private func exchange(_ frame: Data, collecting: Set<UInt8>, until: Set<UInt8>,
                          timeout: Duration?) async throws -> [MeshCoreFrame] {
        guard let radio = radioID else { throw MeshCoreSessionError.notConnected }
        guard frame.count <= Self.maxFrameLength else { throw MeshCoreSessionError.frameTooLarge }
        if frame.count > 20 {
            let maximum = await central.maximumWriteValueLength(radio, .withResponse)
            guard maximum >= frame.count else { throw MeshCoreSessionError.frameTooLarge }
        }
        let generation = try await acquireSlot()
        exchangeSeq &+= 1
        let seq = exchangeSeq
        writePending = seq
        defer { exchangeEnded(seq, generation: generation) }
        let central = self.central
        return try await withCheckedThrowingContinuation { (completion: CheckedContinuation<[MeshCoreFrame], any Error>) in
            // Installed before the write starts, so a reply that beats FCB's write
            // completion is still caught.
            inFlight = InFlightExchange(seq: seq, collecting: collecting, until: until,
                                        timeout: timeout, completion: completion)
            armExchangeTimer(seq)
            Task {   // actor-isolated: completes on the session
                let result: Result<Void, any Error>
                do {
                    try await central.writeValue(frame, radio, MeshCoreGATT.rxUUID, .withResponse)
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                self.writeReturned(seq, result)
            }
        }
    }

    /// Exchange `seq` resumed its caller. The slot goes to the next waiter now if
    /// its write has returned, else when it does (see `writePending`).
    private func exchangeEnded(_ seq: UInt64, generation: UInt64) {
        if writePending == seq {
            releaseOnWriteReturn = (seq, generation)
        } else {
            releaseSlot(generation)
        }
    }

    /// FCB answered the write of exchange `seq`. Frees a slot held only for this
    /// write; otherwise ignored if the exchange already ended.
    private func writeReturned(_ seq: UInt64, _ result: Result<Void, any Error>) {
        if writePending == seq {
            writePending = nil
            if let held = releaseOnWriteReturn, held.seq == seq {
                releaseOnWriteReturn = nil
                releaseSlot(held.generation)
            }
        }
        guard var exchange = inFlight, exchange.seq == seq else { return }
        if case .failure(let error) = result {
            finishExchange(.failure(error))
            return
        }
        exchange.writeReturned = true
        inFlight = exchange
        if exchange.replyEnded { finishExchange(.success(exchange.frames)) }
    }

    /// A non-push reply. Collected if asked for; ends the exchange's reply side if
    /// its code is in `until`. Anything unasked for is dropped. `frame` nil: the
    /// reply did not decode. It still ends the reply side (nothing is collected),
    /// so a truncated reply costs one answer, not a timeout.
    private func offerReply(_ frame: MeshCoreFrame?, code: UInt8) {
        guard var exchange = inFlight, !exchange.replyEnded else { return }
        let ends = exchange.until.contains(code)
        guard ends || exchange.collecting.contains(code) else { return }
        if let frame { exchange.frames.append(frame) }
        if ends { exchange.replyEnded = true }
        inFlight = exchange
        if ends {
            if exchange.writeReturned { finishExchange(.success(exchange.frames)) }
        } else {
            armExchangeTimer(exchange.seq)
        }
    }

    /// (Re)starts the in-flight exchange's silence timer, if it has a timeout.
    private func armExchangeTimer(_ seq: UInt64) {
        guard var exchange = inFlight, exchange.seq == seq, let timeout = exchange.timeout else { return }
        exchange.timer?.cancel()
        timerSeq &+= 1
        let timer = timerSeq
        let clock = self.clock
        exchange.timer = Task { [weak self] in
            do {
                try await clock.sleep(for: timeout)
            } catch {
                return
            }
            await self?.exchangeTimedOut(seq, timer: timer)
        }
        inFlight = exchange
    }

    /// Fails the caller. The slot stays held until the write returns (`exchangeEnded`).
    /// Both checks are needed: handshake exchanges arm no timer, so `timerSeq`
    /// alone cannot tell a stale timer from the current exchange's.
    private func exchangeTimedOut(_ seq: UInt64, timer: UInt64) {
        guard inFlight?.seq == seq, timer == timerSeq else { return }
        finishExchange(.failure(MeshCoreSessionError.timedOut))
    }

    private func finishExchange(_ result: Result<[MeshCoreFrame], any Error>) {
        guard let exchange = inFlight else { return }
        inFlight = nil
        exchange.timer?.cancel()
        exchange.completion.resume(with: result)
    }

    /// Returns the generation the slot was acquired in. A queued waiter is either
    /// thrown `notConnected` by teardown, or handed the slot together with the
    /// generation it was handed in. If a teardown lands between that hand-off and
    /// the waiter resuming, the generations differ and the waiter throws
    /// `notConnected` too: its slot was already freed.
    private func acquireSlot() async throws -> UInt64 {
        guard slotInUse else {
            slotInUse = true
            return slotGeneration
        }
        let handedIn = try await withCheckedThrowingContinuation { slotWaiters.append($0) }
        guard handedIn == slotGeneration else { throw MeshCoreSessionError.notConnected }
        return handedIn
    }

    /// Hands the slot straight to the next waiter (it stays in use), stamped with
    /// the current generation. A holder from an older generation releases nothing.
    private func releaseSlot(_ generation: UInt64) {
        guard generation == slotGeneration else { return }
        if slotWaiters.isEmpty {
            slotInUse = false
        } else {
            slotWaiters.removeFirst().resume(returning: slotGeneration)
        }
    }

    /// Link teardown: fail the in-flight exchange now (FCB may never resume its
    /// write, and its reply may never come), free the slot, fail every waiter.
    private func resetSlot() {
        finishExchange(.failure(MeshCoreSessionError.notConnected))
        writePending = nil
        releaseOnWriteReturn = nil
        slotGeneration &+= 1
        slotInUse = false
        let waiters = slotWaiters
        slotWaiters = []
        for waiter in waiters { waiter.resume(throwing: MeshCoreSessionError.notConnected) }
    }

    // MARK: - Notifications

    private func startNotificationLoop(_ notifications: AsyncThrowingStream<Data, any Error>) {
        stopNotificationLoop()
        let link = notificationLink
        notificationTask = Task { [weak self] in
            do {
                for try await data in notifications {
                    await self?.deliver(data, link: link)
                }
            } catch {
                await self?.logNotificationsEnded(error)
            }
        }
    }

    private func stopNotificationLoop() {
        notificationTask?.cancel()
        notificationTask = nil
        notificationLink &+= 1
    }

    private func deliver(_ data: Data, link: UInt64) {
        guard link == notificationLink else { return }
        handleNotification(data)
    }

    private func logNotificationsEnded(_ error: any Error) {
        logger.error("TX notification stream ended: \(String(describing: error), privacy: .public)")
    }

    /// Every decoded frame goes out as `.frame` first, then any typed event derived
    /// from it. Pushes (`>= 0x80`) never answer a command; everything else is
    /// offered to the in-flight exchange, even when it does not decode.
    private func handleNotification(_ data: Data) {
        guard let code = data.first else { return }
        let frame: MeshCoreFrame
        do {
            frame = try MeshCoreFrame.decode(data)
        } catch {
            logger.error("dropping undecodable frame, code \(code, privacy: .public), \(data.count) bytes")
            if code < 0x80 { offerReply(nil, code: code) }
            return
        }
        emit(.frame(frame))
        switch frame {
        case .channelDataRecv(let channelIndex, let dataType, let payload):
            emit(.channelData(channelIndex: channelIndex, dataType: dataType, payload: payload))
        case .rawData(let payload):
            emit(.rawData(payload: payload))
        default:
            break
        }
        guard code < 0x80 else {
            if case .msgWaiting = frame { requestDrain() }
            return
        }
        offerReply(frame, code: code)
    }

    // MARK: - Sync drain

    /// A `0x83` (or a handshake that saw one): drain now, or, if the lock is held,
    /// make its holder sync again before releasing it. Never dropped: the holder
    /// may already have read past the message this push announces.
    private func requestDrain() {
        guard !isDraining else {
            drainRequested = true
            return
        }
        isDraining = true
        drainRequested = false
        drainGeneration &+= 1
        let claimed = drainGeneration
        let myEpoch = epoch
        Task { await self.drainSteady(epoch: myEpoch, claimed: claimed) }
    }

    /// Syncs until `0x0A` (again if a `0x83` arrived meanwhile). Each step is its
    /// own exchange, so the slot is released between steps and a long queue cannot
    /// starve a send. Any non-push reply answers a step. Stops on a failed or
    /// timed-out step (leaving `drainRequested` as it is), on an epoch change, or
    /// when a newer claim took the lock.
    private func drainSteady(epoch myEpoch: UInt64, claimed: UInt64) async {
        defer { if drainGeneration == claimed { isDraining = false } }
        while myEpoch == epoch, drainGeneration == claimed {
            let reply: [MeshCoreFrame]
            do {
                reply = try await exchange(MeshCoreCommand.syncNextMessage(), collecting: [],
                                           until: Self.syncStepEnd, timeout: Self.syncStepTimeout)
            } catch {
                logger.error("sync step failed during drain: \(String(describing: error), privacy: .public)")
                return
            }
            guard myEpoch == epoch, drainGeneration == claimed else { return }
            if case .noMoreMsgs? = reply.last {
                guard drainRequested else { return }
                drainRequested = false
            }
        }
    }

    // MARK: - Reconnect

    /// FCB's `events()` is process-global: only THIS radio's didDisconnect counts.
    /// A non-poweredOn state counts too: iOS sends no didDisconnect on power-off.
    private func startDisconnectWatch(radio: UUID, epoch myEpoch: UInt64, events: AsyncStream<CentralEvent>) {
        disconnectWatchTask?.cancel()
        disconnectWatchTask = Task { [weak self] in
            for await event in events {
                switch event {
                case .didDisconnect(let peripheral, _) where peripheral.id == radio:
                    await self?.handleLinkLost(radio: radio, epoch: myEpoch)
                    return
                case .didUpdateState(let state) where state != .poweredOn:
                    await self?.handleLinkLost(radio: radio, epoch: myEpoch)
                    return
                default:
                    continue
                }
            }
        }
    }

    /// The configured link is gone. Its notification loop, command slot and drain
    /// lock belong to it: a power-off fails no FCB op and sends no didDisconnect,
    /// so a write in flight now may never return and must not hold the slot (or
    /// the drain lock) for the next link.
    private func handleLinkLost(radio: UUID, epoch myEpoch: UInt64) {
        guard myEpoch == epoch, connectionState == .connected else { return }
        logger.error("link lost, reconnecting")
        disconnectWatchTask = nil
        stopNotificationLoop()
        resetSlot()
        isDraining = false
        drainRequested = false
        drainGeneration &+= 1
        scheduleReconnect(radio: radio, epoch: myEpoch)
    }

    private func scheduleReconnect(radio: UUID, epoch myEpoch: UInt64) {
        setState(.reconnecting(attempt: 1))
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            await self?.reconnectLoop(radio: radio, epoch: myEpoch)
        }
    }

    /// Capped exponential backoff (1 s, 2 s, 4 s, 8 s, 16 s, then 30 s forever)
    /// on the injected clock, until an attempt connects, a terminal cause appears,
    /// or connect/disconnect bumps the epoch. Never scans: attempts retrieve.
    private func reconnectLoop(radio: UUID, epoch myEpoch: UInt64) async {
        var delay: Duration = .seconds(1)
        var attempt = 1
        while myEpoch == epoch {
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            guard myEpoch == epoch else { return }
            switch await runAttempt(radio: radio, epoch: myEpoch) {
            case .connected, .superseded:
                return
            case .terminal(let reason):
                logger.error("reconnect attempt \(attempt) failed for good: \(reason, privacy: .public)")
                radioID = nil
                setState(.disconnected(reason: reason))
                return
            case .retryable(let reason):
                logger.error("reconnect attempt \(attempt) failed: \(reason, privacy: .public)")
                delay = min(delay * 2, Self.maxBackoff)
                attempt += 1
                setState(.reconnecting(attempt: attempt))
            }
        }
    }

    /// No completed handshake within `handshakeTimeout` on the injected clock: the
    /// session fails the attempt itself (retryably), abandoning the in-flight
    /// exchange; `runAttempt`'s failure path then drops the BLE link and the
    /// caller enters backoff. Cancelled by `attemptConnect`'s defer when the
    /// handshake ends.
    private func startHandshakeTimeout(epoch myEpoch: UInt64, attempt: UInt64) -> Task<Void, Never> {
        let clock = self.clock
        return Task { [weak self] in
            do {
                try await clock.sleep(for: Self.handshakeTimeout)
            } catch {
                return
            }
            await self?.handshakeTimedOut(epoch: myEpoch, attempt: attempt)
        }
    }

    private func handshakeTimedOut(epoch myEpoch: UInt64, attempt: UInt64) {
        guard myEpoch == epoch, connectionState == .configuring else { return }
        logger.error("handshake timed out")
        abortAttempt(attempt, HandshakeTimedOut())
    }
}
