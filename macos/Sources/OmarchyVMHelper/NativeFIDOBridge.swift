import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

private final class HostPowerSleepObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tryomarchy.native.fido-power")
    private let onWillSleep: (@escaping () -> Void) -> Void
    private let onDidWake: () -> Void
    private var rootPort: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let lock = NSLock()
    private var stopped = false

    init?(onWillSleep: @escaping (@escaping () -> Void) -> Void, onDidWake: @escaping () -> Void) {
        self.onWillSleep = onWillSleep
        self.onDidWake = onDidWake
        let context = Unmanaged.passUnretained(self).toOpaque()
        var port: IONotificationPortRef?
        var object: io_object_t = 0
        let root = IORegisterForSystemPower(context, &port, { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let observer = Unmanaged<HostPowerSleepObserver>.fromOpaque(refcon).takeUnretainedValue()
            observer.handle(messageType: messageType, messageArgument: messageArgument)
        }, &object)
        guard root != 0, let port else {
            if object != 0 { IODeregisterForSystemPower(&object) }
            if let port { IONotificationPortDestroy(port) }
            if root != 0 { IOServiceClose(root) }
            return nil
        }
        rootPort = root
        notificationPort = port
        notifier = object
        IONotificationPortSetDispatchQueue(port, queue)
    }

    deinit {
        stop()
    }

    func stop() {
        queue.sync {
            lock.lock()
            guard !stopped else {
                lock.unlock()
                return
            }
            stopped = true
            lock.unlock()
            if notifier != 0 {
                IODeregisterForSystemPower(&notifier)
                notifier = 0
            }
            if let port = notificationPort {
                IONotificationPortDestroy(port)
                notificationPort = nil
            }
            if rootPort != 0 {
                IOServiceClose(rootPort)
                rootPort = 0
            }
        }
    }

    private func handle(messageType: natural_t, messageArgument: UnsafeMutableRawPointer?) {
        let notificationID = Int(bitPattern: messageArgument)
        // IOPM messages: CanSystemSleep (0x270), SystemWillSleep (0x280), WillNotSleep (0x290), HasPoweredOn (0x300).
        let canSystemSleep: natural_t = 0xe000_0270
        let systemWillSleep: natural_t = 0xe000_0280
        let systemWillNotSleep: natural_t = 0xe000_0290
        let systemHasPoweredOn: natural_t = 0xe000_0300
        guard rootPort != 0 else { return }
        if messageType == canSystemSleep {
            IOAllowPowerChange(rootPort, notificationID)
        } else if messageType == systemWillSleep {
            let port = rootPort
            var acknowledged = false
            let acknowledge = {
                guard !acknowledged else { return }
                acknowledged = true
                IOAllowPowerChange(port, notificationID)
            }
            onWillSleep(acknowledge)
        } else if messageType == systemWillNotSleep || messageType == systemHasPoweredOn {
            onDidWake()
        }
    }
}

private func makeWakePipe() throws -> (read: Int32, write: Int32) {
    var fds: [Int32] = [-1, -1]
    guard Darwin.pipe(&fds) == 0 else {
        throw HelperError.io("cannot create FIDO wake pipe")
    }
    for fd in fds {
        let fdFlags = fcntl(fd, F_GETFD)
        let flFlags = fcntl(fd, F_GETFL)
        guard fdFlags >= 0, flFlags >= 0,
              fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, flFlags | O_NONBLOCK) == 0 else {
            Darwin.close(fds[0])
            Darwin.close(fds[1])
            throw HelperError.io("cannot configure FIDO wake pipe")
        }
    }
    return (fds[0], fds[1])
}

private func signalWakePipe(_ fd: Int32) {
    guard fd >= 0 else { return }
    var byte: UInt8 = 1
    _ = Darwin.write(fd, &byte, 1)
}

private func drainWakePipe(_ fd: Int32) {
    guard fd >= 0 else { return }
    var scratch = [UInt8](repeating: 0, count: 64)
    while Darwin.read(fd, &scratch, scratch.count) > 0 {}
}

final class NativeFIDOBridge: @unchecked Sendable {
    typealias DeviceOpener = (@escaping ([UInt8]) -> Void, @escaping () -> Void) throws -> FIDOReportDevice

    private var descriptor: Int32
    private var wakeRead: Int32
    private var wakeWrite: Int32
    private let processAlive: () -> Bool
    private let openDevice: DeviceOpener
    private let now: () -> ContinuousClock.Instant
    private let observeSystemSleep: Bool
    private let stateLock = NSLock()
    private var stopped = false
    private var finished = false
    private var disconnectRequested = false
    private var hostSleeping = false
    private var activeGeneration: UInt64 = 0
    private var pendingReports: [[UInt8]] = []
    private var pendingFailure: Error?
    private var pendingSleepWaiters: [DispatchSemaphore] = []
    private var output = FIDOOutputBuffer()
    private var session: FIDOForwardingSession?
    private var leaseDeadline: ContinuousClock.Instant?
    private var lastNegotiation: ContinuousClock.Instant?
    private var cleanNegotiations: [ContinuousClock.Instant] = []
    private static let lease = Duration.seconds(10)
    private static let cleanBurstWindow = Duration.seconds(5)
    private static let cleanBurstLimit = 20
    private static let maxPendingReports = 256

    convenience init(targetPID: pid_t, socketPath: String, registryID: UInt64) throws {
        try self.init(targetPID: targetPID, socketPath: socketPath, selector: .registryID(registryID))
    }

    convenience init(targetPID: pid_t, socketPath: String, selector: FIDODeviceSelector) throws {
        guard getuid() != 0,
              let identity = KernelProcessIdentity.capture(processIdentifier: targetPID),
              identity.isQEMUSystemProcess else {
            throw HelperError.io("FIDO forwarding needs a normal Mac user and a QEMU system process")
        }
        let descriptor = try NativeBridgeSocket.connectSecure(path: socketPath, label: "FIDO bridge")
        try self.init(
            descriptor: descriptor,
            processAlive: { identity.isStillRunning },
            observeSystemSleep: true,
            openDevice: { received, failed in
                try HostFIDODevices.open(selector: selector, received: received, failed: failed)
            }
        )
    }

    init(descriptor: Int32, processAlive: @escaping () -> Bool,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
         observeSystemSleep: Bool = false,
         initialHostSleeping: Bool = false,
         openDevice: @escaping DeviceOpener) throws {
        self.descriptor = descriptor
        self.processAlive = processAlive
        self.now = now
        self.observeSystemSleep = observeSystemSleep
        self.hostSleeping = initialHostSleeping
        self.openDevice = openDevice
        do {
            let pipe = try makeWakePipe()
            self.wakeRead = pipe.read
            self.wakeWrite = pipe.write
        } catch {
            Darwin.close(descriptor)
            self.descriptor = -1
            throw error
        }
        var noSignal: Int32 = 1
        guard fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(descriptor)
            self.descriptor = -1
            Darwin.close(wakeRead); wakeRead = -1
            Darwin.close(wakeWrite); wakeWrite = -1
            throw HelperError.io("cannot configure the FIDO channel")
        }
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
        if wakeRead >= 0 { Darwin.close(wakeRead) }
        if wakeWrite >= 0 { Darwin.close(wakeWrite) }
    }

    func stop() {
        stateLock.lock()
        stopped = true
        let writeFD = wakeWrite
        stateLock.unlock()
        // Wait for run()'s defer to close the physical device before signaling sleep waiters.
        signalWakePipe(writeFD)
    }

    func disconnectForRemoval() {
        stateLock.lock()
        disconnectRequested = true
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    /// Exposed for sleep/wake unit tests without registering an IOPM power domain.
    func beginSystemSleepForTesting(acknowledge: @escaping () -> Void) {
        requestSleepRelease(acknowledge: acknowledge)
    }

    func endSystemSleepForTesting() {
        handleSystemWake()
    }

    private var hasStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private var isHostSleeping: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return hostSleeping
    }

    private func enqueueReport(_ report: [UInt8], generation: UInt64) {
        stateLock.lock()
        guard generation == activeGeneration else {
            stateLock.unlock()
            return
        }
        if pendingReports.count >= Self.maxPendingReports {
            if pendingFailure == nil {
                pendingFailure = HelperError.io("FIDO peer is not draining its reports")
            }
        } else {
            pendingReports.append(report)
        }
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    private func enqueueFailure(_ error: Error, generation: UInt64) {
        stateLock.lock()
        guard generation == activeGeneration else {
            stateLock.unlock()
            return
        }
        if pendingFailure == nil { pendingFailure = error }
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    func requestSleepRelease(acknowledge: @escaping () -> Void) {
        let semaphore = DispatchSemaphore(value: 0)
        stateLock.lock()
        hostSleeping = true
        if finished || (stopped && descriptor < 0) {
            stateLock.unlock()
            acknowledge()
            return
        }
        pendingSleepWaiters.append(semaphore)
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
        _ = semaphore.wait(timeout: .now() + .seconds(2))
        acknowledge()
    }

    func handleSystemWake() {
        stateLock.lock()
        hostSleeping = false
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    private enum InboxOutcome {
        case keepRunning
        case disconnect
    }

    private func drainInbox() throws -> InboxOutcome {
        drainWakePipe(wakeRead)
        stateLock.lock()
        let shouldDisconnect = disconnectRequested
        let sleeping = hostSleeping
        let sleepWaiters = pendingSleepWaiters
        pendingSleepWaiters.removeAll()
        let reports = pendingReports
        pendingReports.removeAll()
        let failure = pendingFailure
        pendingFailure = nil
        stateLock.unlock()

        if sleeping || !sleepWaiters.isEmpty {
            release("the Mac is going to sleep", notifyGuest: true)
            flushOutputNonBlocking()
            for waiter in sleepWaiters { waiter.signal() }
            if shouldDisconnect { return .disconnect }
            return .keepRunning
        }
        if shouldDisconnect {
            return .disconnect
        }
        if let failure {
            throw failure
        }
        for report in reports {
            if let frame = try session?.receivedReport(report) {
                try output.append(frame)
            }
        }
        return .keepRunning
    }

    private func checkLeaseExpiry() {
        if let leaseDeadline, now() >= leaseDeadline {
            release("the guest stopped renewing its lease", notifyGuest: true)
        }
    }

    private func flushOutputNonBlocking() {
        while !output.bytes.isEmpty, descriptor >= 0 {
            let count = output.bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                output.consume(count)
            } else {
                break
            }
        }
    }

    func run() throws {
        let sleepObserver: HostPowerSleepObserver?
        if observeSystemSleep {
            guard let observer = HostPowerSleepObserver(
                onWillSleep: { [weak self] acknowledge in
                    guard let self else { acknowledge(); return }
                    self.requestSleepRelease(acknowledge: acknowledge)
                },
                onDidWake: { [weak self] in
                    self?.handleSystemWake()
                }
            ) else {
                fputs("[fido-bridge] Could not observe Mac sleep events; refusing FIDO forwarding without sleep protection.\n", stderr)
                throw HelperError.io("cannot observe Mac sleep events for FIDO forwarding")
            }
            sleepObserver = observer
        } else {
            sleepObserver = nil
        }
        defer {
            let negotiated = session != nil
            stateLock.lock()
            activeGeneration &+= 1
            pendingReports.removeAll()
            pendingFailure = nil
            stateLock.unlock()
            session?.close()
            session = nil
            leaseDeadline = nil
            if negotiated, output.bytes.isEmpty, descriptor >= 0 {
                let goodbye = FIDOFrame.bye.bytes
                _ = goodbye.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
            }
            if descriptor >= 0 {
                Darwin.close(descriptor)
                descriptor = -1
            }
            // Release sleep waiters after the physical key is closed, then stop the observer.
            stateLock.lock()
            finished = true
            let waiters = pendingSleepWaiters
            pendingSleepWaiters.removeAll()
            stateLock.unlock()
            for waiter in waiters { waiter.signal() }
            sleepObserver?.stop()
        }
        var reader = FIDOFrameReader()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !hasStopped, processAlive() {
            if case .disconnect = try drainInbox() { return }
            checkLeaseExpiry()
            var events = [
                pollfd(fd: descriptor, events: Int16(POLLIN | (output.bytes.isEmpty ? 0 : POLLOUT)), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
            ]
            let result = Darwin.poll(&events, 2, 200)
            if result < 0 {
                if errno == EINTR { continue }
                throw HelperError.io("cannot poll the FIDO channel")
            }
            if events[1].revents & Int16(POLLIN) != 0 {
                if case .disconnect = try drainInbox() { return }
            }
            checkLeaseExpiry()
            if events[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return }
            if events[0].revents & Int16(POLLIN) != 0 {
                let readCount = Darwin.read(descriptor, &chunk, chunk.count)
                if readCount == 0 { try reader.finish(); return }
                if readCount > 0 {
                    for frame in try reader.feed(Array(chunk[0..<readCount])) {
                        if hasStopped { return }
                        if case .disconnect = try drainInbox() { return }
                        checkLeaseExpiry()
                        try receive(frame)
                        if case .disconnect = try drainInbox() { return }
                    }
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    throw HelperError.io("cannot read the FIDO channel")
                }
            }
            if events[0].revents & Int16(POLLOUT) != 0, !output.bytes.isEmpty {
                let sent = output.bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
                if sent > 0 { output.consume(sent) }
                else if sent == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    throw HelperError.io("cannot write the FIDO channel")
                }
            }
        }
    }

    private func receive(_ frame: FIDOFrame) throws {
        if case .hello = frame {
            guard !hasStopped else { return }
            guard !isHostSleeping else { throw FIDODeviceOpenError.hostSleeping }
            try negotiate(frame)
            return
        }
        guard let session else {
            switch frame {
            case .ping, .report, .bye: return
            default: throw HelperError.io("FIDO guest must negotiate before device access")
            }
        }
        if let response = try session.receive(frame) { try output.append(response) }
        if session.isClosed {
            release("the guest released it", notifyGuest: false)
        } else {
            leaseDeadline = now().advanced(by: Self.lease)
        }
    }

    private func negotiate(_ hello: FIDOFrame) throws {
        let instant = now()
        if session != nil {
            if let lastNegotiation, instant < lastNegotiation.advanced(by: .seconds(1)) {
                throw FIDODeviceOpenError.busy
            }
            release("the guest reconnected", notifyGuest: false)
        } else {
            cleanNegotiations.removeAll { instant >= $0.advanced(by: Self.cleanBurstWindow) }
            guard cleanNegotiations.count < Self.cleanBurstLimit else {
                throw FIDODeviceOpenError.busy
            }
            cleanNegotiations.append(instant)
        }
        stateLock.lock()
        activeGeneration &+= 1
        let generation = activeGeneration
        pendingReports.removeAll()
        pendingFailure = nil
        stateLock.unlock()
        let next = FIDOForwardingSession { [weak self] in
            guard let self else { throw HelperError.io("FIDO bridge stopped") }
            return try self.openDevice({ [weak self] report in
                self?.enqueueReport(report, generation: generation)
            }, { [weak self] in
                self?.enqueueFailure(FIDODeviceOpenError.absent, generation: generation)
            })
        }
        session = next
        lastNegotiation = instant
        do {
            if let response = try next.receive(hello) { try output.append(response) }
        } catch {
            stateLock.lock()
            if activeGeneration == generation {
                activeGeneration &+= 1
                pendingReports.removeAll()
                pendingFailure = nil
            }
            stateLock.unlock()
            session = nil
            leaseDeadline = nil
            throw error
        }
        leaseDeadline = now().advanced(by: Self.lease)
        fputs("[fido-bridge] The selected FIDO interface belongs to this VM while in use.\n", stderr)
    }

    private func release(_ reason: String, notifyGuest: Bool) {
        guard let session else { return }
        stateLock.lock()
        activeGeneration &+= 1
        pendingReports.removeAll()
        pendingFailure = nil
        stateLock.unlock()
        session.close()
        self.session = nil
        leaseDeadline = nil
        if notifyGuest { try? output.append(.bye) }
        fputs("[fido-bridge] Released the FIDO interface: \(reason).\n", stderr)
    }
}

final class NativeFIDOSupervisor: @unchecked Sendable {
    typealias WatcherStarter = (@escaping @Sendable () -> Void) -> () -> Void
    typealias SleepObserverStarter = (
        _ onWillSleep: @escaping (@escaping () -> Void) -> Void,
        _ onDidWake: @escaping () -> Void
    ) -> (() -> Void)?
    typealias AttachmentDeviceOpener = (_ expectedRegistryID: UInt64, _ received: @escaping ([UInt8]) -> Void, _ failed: @escaping () -> Void) throws -> FIDOReportDevice

    private let selector: FIDODeviceSelector
    private let processAlive: () -> Bool
    private let matchDevice: () -> FIDODeviceMatchStatus
    private let connect: () throws -> Int32
    private let openDevice: AttachmentDeviceOpener
    private let now: () -> ContinuousClock.Instant
    private let observeSystemSleep: Bool
    private let startSleepObserver: SleepObserverStarter
    private let startWatcher: WatcherStarter
    private let onAmbiguousSerial: () -> Bool
    private let busyBackoffMilliseconds: Int32
    private let absentPollMilliseconds: Int32
    private let lock = NSLock()
    private var stopped = false
    private var hostSleeping = false
    private var activeBridge: NativeFIDOBridge?
    private var activeRegistryID: UInt64?
    private var ambiguousSerialObserved = false
    private var ambiguousSerialPersisted = false
    private var wakeRead: Int32
    private var wakeWrite: Int32

    static func defaultSleepObserverStarter(
        onWillSleep: @escaping (@escaping () -> Void) -> Void,
        onDidWake: @escaping () -> Void
    ) -> (() -> Void)? {
        guard let observer = HostPowerSleepObserver(onWillSleep: onWillSleep, onDidWake: onDidWake) else {
            return nil
        }
        return { observer.stop() }
    }

    convenience init(
        targetPID: pid_t,
        socketPath: String,
        selector: FIDODeviceSelector,
        initiallyAmbiguousLocked: Bool = false,
        initiallyAmbiguousPersisted: Bool = false,
        onAmbiguousSerial: @escaping () -> Bool = { true }
    ) throws {
        guard getuid() != 0,
              let identity = KernelProcessIdentity.capture(processIdentifier: targetPID),
              identity.isQEMUSystemProcess else {
            throw HelperError.io("FIDO forwarding needs a normal Mac user and a QEMU system process")
        }
        try self.init(
            selector: selector,
            processAlive: { identity.isStillRunning },
            matchDevice: { HostFIDODevices.match(selector: selector) },
            connect: { try NativeBridgeSocket.connectSecure(path: socketPath, label: "FIDO bridge") },
            observeSystemSleep: true,
            startWatcher: { onChange in
                let watcher = HostFIDODeviceWatcher(onChange: onChange)
                return { watcher.stop() }
            },
            initiallyAmbiguousLocked: initiallyAmbiguousLocked,
            initiallyAmbiguousPersisted: initiallyAmbiguousPersisted,
            onAmbiguousSerial: onAmbiguousSerial,
            openDevice: { expectedRegistryID, received, failed in
                try HostFIDODevices.open(
                    selector: selector,
                    expectedRegistryID: expectedRegistryID,
                    received: received,
                    failed: failed
                )
            }
        )
    }

    init(
        selector: FIDODeviceSelector,
        processAlive: @escaping () -> Bool,
        matchDevice: @escaping () -> FIDODeviceMatchStatus,
        connect: @escaping () throws -> Int32,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        observeSystemSleep: Bool = false,
        startSleepObserver: @escaping SleepObserverStarter = NativeFIDOSupervisor.defaultSleepObserverStarter,
        busyBackoffMilliseconds: Int32 = 1000,
        absentPollMilliseconds: Int32 = 2000,
        startWatcher: @escaping WatcherStarter = { _ in {} },
        initiallyAmbiguousLocked: Bool = false,
        initiallyAmbiguousPersisted: Bool = false,
        onAmbiguousSerial: @escaping () -> Bool = { true },
        openDevice: @escaping AttachmentDeviceOpener
    ) throws {
        self.selector = selector
        self.processAlive = processAlive
        self.matchDevice = matchDevice
        self.connect = connect
        self.now = now
        self.observeSystemSleep = observeSystemSleep
        self.startSleepObserver = startSleepObserver
        self.busyBackoffMilliseconds = busyBackoffMilliseconds
        self.absentPollMilliseconds = absentPollMilliseconds
        self.startWatcher = startWatcher
        self.ambiguousSerialObserved = initiallyAmbiguousLocked && selector.isSerialSelector
        self.ambiguousSerialPersisted = self.ambiguousSerialObserved && initiallyAmbiguousPersisted
        self.onAmbiguousSerial = onAmbiguousSerial
        self.openDevice = openDevice
        let pipe = try makeWakePipe()
        self.wakeRead = pipe.read
        self.wakeWrite = pipe.write
    }

    deinit {
        if wakeRead >= 0 { Darwin.close(wakeRead) }
        if wakeWrite >= 0 { Darwin.close(wakeWrite) }
    }

    func stop() {
        lock.lock()
        stopped = true
        let bridge = activeBridge
        let writeFD = wakeWrite
        lock.unlock()
        bridge?.stop()
        signalWakePipe(writeFD)
    }

    func handleSystemSleep(acknowledge: @escaping () -> Void) {
        lock.lock()
        hostSleeping = true
        let bridge = activeBridge
        let writeFD = wakeWrite
        lock.unlock()
        signalWakePipe(writeFD)
        if let bridge {
            bridge.requestSleepRelease(acknowledge: acknowledge)
        } else {
            acknowledge()
        }
    }

    func handleSystemWake() {
        lock.lock()
        hostSleeping = false
        let bridge = activeBridge
        let writeFD = wakeWrite
        lock.unlock()
        bridge?.handleSystemWake()
        signalWakePipe(writeFD)
    }

    private var hasStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private var isHostSleeping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hostSleeping
    }

    private func markAmbiguousAndPersistIfNeeded() {
        guard selector.isSerialSelector else { return }
        lock.lock()
        ambiguousSerialObserved = true
        let needsPersist = !ambiguousSerialPersisted
        lock.unlock()
        if needsPersist, onAmbiguousSerial() {
            lock.lock()
            ambiguousSerialPersisted = true
            lock.unlock()
        }
    }

    private func evaluatePresence() -> FIDODeviceMatchStatus {
        let status = matchDevice()
        lock.lock()
        let alreadyAmbiguous = ambiguousSerialObserved
        let needsPersist = alreadyAmbiguous && !ambiguousSerialPersisted
        lock.unlock()
        if case .ambiguous = status {
            markAmbiguousAndPersistIfNeeded()
            if selector.isSerialSelector { return .ambiguous }
        } else if needsPersist {
            markAmbiguousAndPersistIfNeeded()
        }
        if alreadyAmbiguous { return .ambiguous }
        return status
    }

    func run() throws {
        let stopSleepObserver: (() -> Void)?
        if observeSystemSleep {
            guard let stop = startSleepObserver(
                { [weak self] acknowledge in
                    guard let self else { acknowledge(); return }
                    self.handleSystemSleep(acknowledge: acknowledge)
                },
                { [weak self] in
                    self?.handleSystemWake()
                }
            ) else {
                fputs("[fido-bridge] Could not observe Mac sleep events; refusing FIDO forwarding without sleep protection.\n", stderr)
                throw HelperError.io("cannot observe Mac sleep events for FIDO forwarding")
            }
            stopSleepObserver = stop
        } else {
            stopSleepObserver = nil
        }
        defer { stopSleepObserver?() }
        let stopWatcher = startWatcher { [weak self] in
            self?.handlePresenceChange()
        }
        defer { stopWatcher() }
        var loggedState: String?
        while !hasStopped, processAlive() {
            if isHostSleeping {
                waitInterruptibly(milliseconds: absentPollMilliseconds, wakeOnPresent: false, wakeOnAwake: true)
                continue
            }
            let status = evaluatePresence()
            guard case .connected(let matched) = status else {
                let message: String
                switch status {
                case .ambiguous:
                    message = "[fido-bridge] Multiple keys share the saved serial; refusing automatic forwarding until reselected.\n"
                case .unsupported:
                    message = "[fido-bridge] Selected FIDO interface has an unsupported report layout.\n"
                case .absent, .connected:
                    message = "[fido-bridge] Waiting for the selected FIDO security key.\n"
                }
                if loggedState != message {
                    fputs(message, stderr)
                    loggedState = message
                }
                waitInterruptibly(milliseconds: absentPollMilliseconds, wakeOnPresent: true)
                continue
            }
            loggedState = nil
            let descriptor: Int32
            do {
                descriptor = try connect()
            } catch {
                guard !hasStopped, processAlive() else { return }
                throw error
            }
            let expectedRegistryID = matched.registryID
            let bridge = try NativeFIDOBridge(
                descriptor: descriptor,
                processAlive: { [weak self] in self?.processAlive() ?? false },
                now: now,
                observeSystemSleep: false,
                initialHostSleeping: isHostSleeping,
                openDevice: { [self] received, failed in
                    guard !self.isHostSleeping else { throw FIDODeviceOpenError.hostSleeping }
                    guard self.evaluatePresence().connectedDevice?.registryID == expectedRegistryID else {
                        throw FIDODeviceOpenError.absent
                    }
                    return try self.openDevice(expectedRegistryID, received, failed)
                }
            )
            lock.lock()
            let alreadyStopped = stopped
            let sleepingNow = hostSleeping
            if !alreadyStopped && !sleepingNow {
                activeBridge = bridge
                activeRegistryID = matched.registryID
            }
            lock.unlock()
            if alreadyStopped {
                bridge.stop()
                return
            }
            if sleepingNow {
                bridge.stop()
                continue
            }
            // Re-check after installing activeBridge so a removal or rapid replug isn't missed.
            if evaluatePresence().connectedDevice?.registryID != matched.registryID {
                bridge.disconnectForRemoval()
            }
            defer {
                lock.lock()
                if activeBridge === bridge {
                    activeBridge = nil
                    activeRegistryID = nil
                }
                lock.unlock()
            }
            do {
                try bridge.run()
                if !hasStopped, processAlive(), !isHostSleeping, evaluatePresence().connectedDevice != nil {
                    waitInterruptibly(milliseconds: 200, wakeOnPresent: false)
                }
            } catch FIDODeviceOpenError.busy {
                fputs("[fido-bridge] Selected FIDO key is in use on the Mac; waiting before retrying.\n", stderr)
                waitInterruptibly(milliseconds: busyBackoffMilliseconds, wakeOnPresent: false)
            } catch FIDODeviceOpenError.io(let message) {
                fputs("[fido-bridge] FIDO I/O failed: \(message). Waiting before retrying.\n", stderr)
                waitInterruptibly(milliseconds: busyBackoffMilliseconds, wakeOnPresent: false)
            } catch FIDODeviceOpenError.hostSleeping {
                fputs("[fido-bridge] Deferred FIDO acquisition while the Mac is going to sleep.\n", stderr)
                waitInterruptibly(milliseconds: absentPollMilliseconds, wakeOnPresent: false, wakeOnAwake: true)
            } catch FIDODeviceOpenError.absent {
                fputs("[fido-bridge] Selected FIDO key was disconnected; waiting for it to return.\n", stderr)
                waitInterruptibly(milliseconds: 200, wakeOnPresent: true)
            } catch FIDODeviceOpenError.ambiguous {
                markAmbiguousAndPersistIfNeeded()
                waitInterruptibly(milliseconds: busyBackoffMilliseconds, wakeOnPresent: false)
            } catch FIDODeviceOpenError.unsupported {
                fputs("[fido-bridge] Selected FIDO interface has an unsupported report layout.\n", stderr)
                waitInterruptibly(milliseconds: busyBackoffMilliseconds, wakeOnPresent: false)
            }
        }
    }

    private func handlePresenceChange() {
        let status = evaluatePresence()
        lock.lock()
        let bridge = activeBridge
        let expectedID = activeRegistryID
        let writeFD = wakeWrite
        lock.unlock()
        if let bridge {
            if status.connectedDevice?.registryID != expectedID {
                bridge.disconnectForRemoval()
            }
        }
        signalWakePipe(writeFD)
    }

    private func waitInterruptibly(milliseconds: Int32, wakeOnPresent: Bool, wakeOnAwake: Bool = false) {
        guard milliseconds > 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(milliseconds)))
        while !hasStopped, processAlive() {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let remainingMs = Int32(remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000)
            guard remainingMs > 0 else { break }
            var event = pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)
            let result = Darwin.poll(&event, 1, min(remainingMs, 200))
            if result > 0, event.revents & Int16(POLLIN) != 0 {
                drainWakePipe(wakeRead)
                if hasStopped { return }
                if wakeOnAwake, !isHostSleeping { return }
                if wakeOnPresent, !isHostSleeping, evaluatePresence().connectedDevice != nil { return }
            }
        }
    }
}
