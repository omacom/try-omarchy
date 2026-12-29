import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

private final class HostPowerSleepObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tryomarchy.native.fido-power")
    private let onWillSleep: (@escaping () -> Void) -> Void
    private var rootPort: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let lock = NSLock()
    private var stopped = false

    init(onWillSleep: @escaping (@escaping () -> Void) -> Void) {
        self.onWillSleep = onWillSleep
        let context = Unmanaged.passUnretained(self).toOpaque()
        var port: IONotificationPortRef?
        var object: io_object_t = 0
        let root = IORegisterForSystemPower(context, &port, { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let observer = Unmanaged<HostPowerSleepObserver>.fromOpaque(refcon).takeUnretainedValue()
            observer.handle(messageType: messageType, messageArgument: messageArgument)
        }, &object)
        guard root != 0, let port else { return }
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
        // IOPM message codes: kIOMessageCanSystemSleep (0xe0000270), kIOMessageSystemWillSleep (0xe0000280).
        let canSystemSleep: natural_t = 0xe000_0270
        let systemWillSleep: natural_t = 0xe000_0280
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
        }
    }
}

private func makeWakePipe() -> (read: Int32, write: Int32) {
    var fds: [Int32] = [-1, -1]
    guard Darwin.pipe(&fds) == 0 else { return (-1, -1) }
    for fd in fds {
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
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
    private var disconnectRequested = false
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
         openDevice: @escaping DeviceOpener) throws {
        self.descriptor = descriptor
        self.processAlive = processAlive
        self.now = now
        self.observeSystemSleep = observeSystemSleep
        self.openDevice = openDevice
        let pipe = makeWakePipe()
        self.wakeRead = pipe.read
        self.wakeWrite = pipe.write
        var noSignal: Int32 = 1
        guard fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(descriptor)
            self.descriptor = -1
            if wakeRead >= 0 { Darwin.close(wakeRead); wakeRead = -1 }
            if wakeWrite >= 0 { Darwin.close(wakeWrite); wakeWrite = -1 }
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
        let waiters = pendingSleepWaiters
        pendingSleepWaiters.removeAll()
        stateLock.unlock()
        for waiter in waiters { waiter.signal() }
        signalWakePipe(writeFD)
    }

    func disconnectForRemoval() {
        stateLock.lock()
        disconnectRequested = true
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    private var hasStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func enqueueReport(_ report: [UInt8]) {
        stateLock.lock()
        pendingReports.append(report)
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    private func enqueueFailure(_ error: Error) {
        stateLock.lock()
        if pendingFailure == nil { pendingFailure = error }
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
    }

    private func requestSleepRelease(acknowledge: @escaping () -> Void) {
        let semaphore = DispatchSemaphore(value: 0)
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            acknowledge()
            return
        }
        pendingSleepWaiters.append(semaphore)
        let writeFD = wakeWrite
        stateLock.unlock()
        signalWakePipe(writeFD)
        _ = semaphore.wait(timeout: .now() + .milliseconds(500))
        acknowledge()
    }

    private enum InboxOutcome {
        case keepRunning
        case disconnect
    }

    private func drainInbox() throws -> InboxOutcome {
        drainWakePipe(wakeRead)
        stateLock.lock()
        let shouldDisconnect = disconnectRequested
        let sleepWaiters = pendingSleepWaiters
        pendingSleepWaiters.removeAll()
        let reports = pendingReports
        pendingReports.removeAll()
        let failure = pendingFailure
        pendingFailure = nil
        stateLock.unlock()

        if !sleepWaiters.isEmpty {
            release("the Mac is going to sleep", notifyGuest: true)
            flushOutputNonBlocking()
            for waiter in sleepWaiters { waiter.signal() }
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
        let sleepObserver: HostPowerSleepObserver? = observeSystemSleep
            ? HostPowerSleepObserver { [weak self] acknowledge in
                guard let self else { acknowledge(); return }
                self.requestSleepRelease(acknowledge: acknowledge)
            }
            : nil
        defer {
            sleepObserver?.stop()
            let negotiated = session != nil
            session?.close()
            session = nil
            leaseDeadline = nil
            if negotiated, output.bytes.isEmpty, descriptor >= 0 {
                let goodbye = FIDOFrame.bye.bytes
                _ = goodbye.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
            }
            stateLock.lock()
            let waiters = pendingSleepWaiters
            pendingSleepWaiters.removeAll()
            stateLock.unlock()
            for waiter in waiters { waiter.signal() }
            if descriptor >= 0 {
                Darwin.close(descriptor)
                descriptor = -1
            }
        }
        var reader = FIDOFrameReader()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !hasStopped, processAlive() {
            if case .disconnect = try drainInbox() { return }
            if let leaseDeadline, now() >= leaseDeadline {
                release("the guest stopped renewing its lease", notifyGuest: true)
            }
            var events = [
                pollfd(fd: descriptor, events: Int16(POLLIN | (output.bytes.isEmpty ? 0 : POLLOUT)), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
            ]
            let count: nfds_t = wakeRead >= 0 ? 2 : 1
            let result = Darwin.poll(&events, count, 200)
            if result < 0 {
                if errno == EINTR { continue }
                throw HelperError.io("cannot poll the FIDO channel")
            }
            if count == 2, events[1].revents & Int16(POLLIN) != 0 {
                if case .disconnect = try drainInbox() { return }
            }
            if events[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return }
            if events[0].revents & Int16(POLLIN) != 0 {
                let readCount = Darwin.read(descriptor, &chunk, chunk.count)
                if readCount == 0 { try reader.finish(); return }
                if readCount > 0 {
                    for frame in try reader.feed(Array(chunk[0..<readCount])) {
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
                throw HelperError.io("FIDO guest is reconnecting too quickly")
            }
            release("the guest reconnected", notifyGuest: false)
        } else {
            cleanNegotiations.removeAll { instant >= $0.advanced(by: Self.cleanBurstWindow) }
            guard cleanNegotiations.count < Self.cleanBurstLimit else {
                throw HelperError.io("FIDO guest is acquiring the key too quickly")
            }
            cleanNegotiations.append(instant)
        }
        let next = FIDOForwardingSession { [weak self] in
            guard let self else { throw HelperError.io("FIDO bridge stopped") }
            return try self.openDevice({ [weak self] report in
                self?.enqueueReport(report)
            }, { [weak self] in
                self?.enqueueFailure(FIDODeviceOpenError.absent)
            })
        }
        session = next
        lastNegotiation = instant
        do {
            if let response = try next.receive(hello) { try output.append(response) }
        } catch {
            session = nil
            leaseDeadline = nil
            throw error
        }
        leaseDeadline = now().advanced(by: Self.lease)
        fputs("[fido-bridge] The selected FIDO interface belongs to this VM while in use.\n", stderr)
    }

    private func release(_ reason: String, notifyGuest: Bool) {
        guard let session else { return }
        session.close()
        self.session = nil
        leaseDeadline = nil
        stateLock.lock()
        pendingReports.removeAll()
        stateLock.unlock()
        if notifyGuest { try? output.append(.bye) }
        fputs("[fido-bridge] Released the FIDO interface: \(reason).\n", stderr)
    }
}

final class NativeFIDOSupervisor: @unchecked Sendable {
    typealias WatcherStarter = (@escaping @Sendable () -> Void) -> () -> Void

    private let processAlive: () -> Bool
    private let isPresent: () -> Bool
    private let connect: () throws -> Int32
    private let openDevice: NativeFIDOBridge.DeviceOpener
    private let now: () -> ContinuousClock.Instant
    private let observeSystemSleep: Bool
    private let startWatcher: WatcherStarter
    private let busyBackoffMilliseconds: Int32
    private let lock = NSLock()
    private var stopped = false
    private var activeBridge: NativeFIDOBridge?
    private var wakeRead: Int32
    private var wakeWrite: Int32

    convenience init(targetPID: pid_t, socketPath: String, selector: FIDODeviceSelector) throws {
        guard getuid() != 0,
              let identity = KernelProcessIdentity.capture(processIdentifier: targetPID),
              identity.isQEMUSystemProcess else {
            throw HelperError.io("FIDO forwarding needs a normal Mac user and a QEMU system process")
        }
        self.init(
            processAlive: { identity.isStillRunning },
            isPresent: { HostFIDODevices.isPresent(selector: selector) },
            connect: { try NativeBridgeSocket.connectSecure(path: socketPath, label: "FIDO bridge") },
            observeSystemSleep: true,
            startWatcher: { onChange in
                let watcher = HostFIDODeviceWatcher(onChange: onChange)
                return { watcher.stop() }
            },
            openDevice: { received, failed in
                try HostFIDODevices.open(selector: selector, received: received, failed: failed)
            }
        )
    }

    init(
        processAlive: @escaping () -> Bool,
        isPresent: @escaping () -> Bool,
        connect: @escaping () throws -> Int32,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        observeSystemSleep: Bool = false,
        busyBackoffMilliseconds: Int32 = 1000,
        startWatcher: @escaping WatcherStarter = { _ in {} },
        openDevice: @escaping NativeFIDOBridge.DeviceOpener
    ) {
        self.processAlive = processAlive
        self.isPresent = isPresent
        self.connect = connect
        self.now = now
        self.observeSystemSleep = observeSystemSleep
        self.busyBackoffMilliseconds = busyBackoffMilliseconds
        self.startWatcher = startWatcher
        self.openDevice = openDevice
        let pipe = makeWakePipe()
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

    private var hasStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func run() throws {
        let stopWatcher = startWatcher { [weak self] in
            self?.handlePresenceChange()
        }
        defer { stopWatcher() }
        var loggedWaiting = false
        while !hasStopped, processAlive() {
            guard isPresent() else {
                if !loggedWaiting {
                    fputs("[fido-bridge] Waiting for the selected FIDO security key.\n", stderr)
                    loggedWaiting = true
                }
                waitInterruptibly(milliseconds: 200, wakeOnPresent: true)
                continue
            }
            loggedWaiting = false
            let descriptor: Int32
            do {
                descriptor = try connect()
            } catch {
                guard !hasStopped, processAlive() else { return }
                throw error
            }
            let bridge = try NativeFIDOBridge(
                descriptor: descriptor,
                processAlive: { [weak self] in self?.processAlive() ?? false },
                now: now,
                observeSystemSleep: observeSystemSleep,
                openDevice: openDevice
            )
            lock.lock()
            let alreadyStopped = stopped
            if !alreadyStopped { activeBridge = bridge }
            lock.unlock()
            if alreadyStopped {
                bridge.stop()
                return
            }
            // Re-check after installing activeBridge so a removal right before this point isn't missed.
            if !isPresent() { bridge.disconnectForRemoval() }
            defer {
                lock.lock()
                if activeBridge === bridge { activeBridge = nil }
                lock.unlock()
            }
            do {
                try bridge.run()
                if !hasStopped, processAlive(), isPresent() {
                    waitInterruptibly(milliseconds: 200, wakeOnPresent: false)
                }
            } catch FIDODeviceOpenError.busy {
                fputs("[fido-bridge] Selected FIDO key is in use on the Mac; waiting before retrying.\n", stderr)
                waitInterruptibly(milliseconds: busyBackoffMilliseconds, wakeOnPresent: false)
            } catch FIDODeviceOpenError.absent {
                fputs("[fido-bridge] Selected FIDO key was disconnected; waiting for it to return.\n", stderr)
                waitInterruptibly(milliseconds: 200, wakeOnPresent: true)
            } catch FIDODeviceOpenError.unsupported {
                fputs("[fido-bridge] Selected FIDO interface has an unsupported report layout.\n", stderr)
                waitInterruptibly(milliseconds: busyBackoffMilliseconds, wakeOnPresent: false)
            }
        }
    }

    private func handlePresenceChange() {
        lock.lock()
        let bridge = activeBridge
        let writeFD = wakeWrite
        lock.unlock()
        if let bridge, !isPresent() {
            bridge.disconnectForRemoval()
        }
        signalWakePipe(writeFD)
    }

    private func waitInterruptibly(milliseconds: Int32, wakeOnPresent: Bool) {
        guard milliseconds > 0, wakeRead >= 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(milliseconds)))
        while !hasStopped, processAlive() {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let remainingMs = Int32(remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000)
            guard remainingMs > 0 else { break }
            var event = pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)
            let result = Darwin.poll(&event, 1, min(remainingMs, 200))
            if result > 0, event.revents & Int16(POLLIN) != 0 {
                drainWakePipe(wakeRead)
                if hasStopped || (wakeOnPresent && isPresent()) { return }
            }
        }
    }
}
