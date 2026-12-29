import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

private final class HostUSBPowerObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tryomarchy.native.usb-power")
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
            let observer = Unmanaged<HostUSBPowerObserver>.fromOpaque(refcon).takeUnretainedValue()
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
            guard !stopped else { lock.unlock(); return }
            stopped = true
            lock.unlock()
            if notifier != 0 { IODeregisterForSystemPower(&notifier); notifier = 0 }
            if let port = notificationPort { IONotificationPortDestroy(port); notificationPort = nil }
            if rootPort != 0 { IOServiceClose(rootPort); rootPort = 0 }
        }
    }

    private func handle(messageType: natural_t, messageArgument: UnsafeMutableRawPointer?) {
        let notificationID = Int(bitPattern: messageArgument)
        let canSystemSleep: natural_t = 0xe000_0270
        let systemWillSleep: natural_t = 0xe000_0280
        let systemWillNotSleep: natural_t = 0xe000_0290
        let systemHasPoweredOn: natural_t = 0xe000_0300

        lock.lock()
        let active = !stopped
        let port = rootPort
        lock.unlock()
        guard active, port != 0 else { return }

        if messageType == canSystemSleep {
            IOAllowPowerChange(port, notificationID)
        } else if messageType == systemWillSleep {
            onWillSleep { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let p = self.rootPort
                let stillActive = !self.stopped
                self.lock.unlock()
                if stillActive, p != 0 { IOAllowPowerChange(p, notificationID) }
            }
        } else if messageType == systemWillNotSleep || messageType == systemHasPoweredOn {
            onDidWake()
        }
    }
}

/// Manages out-of-process USB redirection for one running VM. Watches the live
/// control file for runtime device changes, watches IOKit for hotplug/replug,
/// releases the device cleanly before Mac sleep, and routes macOS-managed
/// devices through the approved SMAppService USB helper daemon.
final class NativeUSBBridge: @unchecked Sendable {
    private let qemuPID: pid_t
    private let appPID: pid_t
    private let socketPath: String
    private let controlURL: URL
    private let statusURL: URL
    private let ambiguityURL: URL
    private let vmRootPath: String?
    private let layout: USBServiceLayout
    private let processAlive: () -> Bool
    private let lock = NSLock()
    private var stopped = false
    private var hostSleeping = false
    private var sleepAckWaiters: [DispatchSemaphore] = []
    private var wakePipeRead: Int32 = -1
    private var wakePipeWrite: Int32 = -1
    private var activeProcess: Process?
    private var activeTarget: USBDeviceIdentity?
    private var activeChildLocation: Int?
    private var currentControl: USBControlPayload = .disabled
    private var blockedUntilReplugGeneration: UInt64?
    private var ambiguousLockedGeneration: [String: UInt64] = [:]
    private var wakeCooldownUntil: ContinuousClock.Instant?

    convenience init(
        targetPID: pid_t,
        socketPath: String,
        controlPath: String,
        statusPath: String,
        appPID: pid_t,
        vmRootPath: String?
    ) throws {
        guard getuid() != 0,
              let identity = KernelProcessIdentity.capture(processIdentifier: targetPID),
              identity.isQEMUSystemProcess else {
            throw HelperError.io("USB redirection needs a normal Mac user and a QEMU system process")
        }
        try self.init(
            qemuPID: targetPID,
            appPID: appPID,
            socketPath: socketPath,
            controlURL: URL(fileURLWithPath: controlPath),
            statusURL: URL(fileURLWithPath: statusPath),
            vmRootPath: vmRootPath,
            layout: USBServiceLayout(bundle: .main),
            processAlive: { identity.isStillRunning }
        )
    }

    init(
        qemuPID: pid_t,
        appPID: pid_t,
        socketPath: String,
        controlURL: URL,
        statusURL: URL,
        vmRootPath: String?,
        layout: USBServiceLayout,
        processAlive: @escaping () -> Bool
    ) throws {
        self.qemuPID = qemuPID
        self.appPID = appPID
        self.socketPath = socketPath
        self.controlURL = controlURL
        self.statusURL = statusURL
        self.ambiguityURL = controlURL.deletingLastPathComponent().appendingPathComponent("usb-ambiguous.json")
        self.vmRootPath = vmRootPath
        self.layout = layout
        self.processAlive = processAlive
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            throw HelperError.io("cannot create USB bridge wake pipe")
        }
        for fd in fds {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
                Darwin.close(fds[0]); Darwin.close(fds[1])
                throw HelperError.io("cannot configure USB bridge wake pipe")
            }
        }
        self.wakePipeRead = fds[0]
        self.wakePipeWrite = fds[1]
    }

    deinit {
        if wakePipeRead >= 0 { Darwin.close(wakePipeRead) }
        if wakePipeWrite >= 0 { Darwin.close(wakePipeWrite) }
    }

    func stop() {
        lock.lock()
        stopped = true
        let child = activeProcess
        let writeFD = wakePipeWrite
        lock.unlock()
        terminateChild(child)
        signalWake(writeFD)
    }

    private func signalWake(_ fd: Int32) {
        guard fd >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(fd, &byte, 1)
    }

    private func drainWake() {
        guard wakePipeRead >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64)
        while Darwin.read(wakePipeRead, &buf, buf.count) > 0 {}
    }

    private var hasStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private var isHostSleeping: Bool {
        lock.lock(); defer { lock.unlock() }
        return hostSleeping
    }

    private func handleSystemSleep(acknowledge: @escaping () -> Void) {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        hostSleeping = true
        let alreadyStopped = stopped
        if !alreadyStopped {
            sleepAckWaiters.append(sem)
        }
        let writeFD = wakePipeWrite
        lock.unlock()
        if alreadyStopped {
            acknowledge()
            return
        }
        signalWake(writeFD)
        // macOS allows up to 30 s for sleep acknowledgement; 12 s exceeds both
        // child termination (5 s) and daemon cleanup (4 s) so release completes first.
        _ = sem.wait(timeout: .now() + .seconds(12))
        acknowledge()
    }

    private func handleSystemWake() {
        lock.lock()
        hostSleeping = false
        wakeCooldownUntil = ContinuousClock.now.advanced(by: .milliseconds(1500))
        let writeFD = wakePipeWrite
        lock.unlock()
        signalWake(writeFD)
    }

    private func isInWakeCooldown() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let cooldown = wakeCooldownUntil else { return false }
        if ContinuousClock.now < cooldown { return true }
        wakeCooldownUntil = nil
        return false
    }

    private func recordAmbiguity(selector: String, generation: UInt64) {
        ambiguousLockedGeneration[selector] = generation
        try? USBPrivateJSONFile.write(USBAmbiguityMarker(selector: selector, generation: generation), to: ambiguityURL)
        if let vmRootPath, !vmRootPath.isEmpty {
            let rootURL = URL(fileURLWithPath: vmRootPath)
            let settings = LauncherSettingsFile.vmSettings(legacy: nil, legacyIsWritable: false, adoptsLegacy: { false }) { rootURL }
            let store = USBDevicePreferenceStore(storage: settings)
            _ = try? store.recordAmbiguousIfMatching(selector: selector)
        }
    }

    private func isAmbiguityLocked(selector: String, generation: UInt64) -> Bool {
        if let lockedGen = ambiguousLockedGeneration[selector], lockedGen == generation {
            return true
        }
        return false
    }

    private func writeStatus(_ status: USBLiveStatus) {
        try? USBPrivateJSONFile.write(status, to: statusURL)
    }

    private func terminateChild(_ child: Process?) {
        guard let child, child.isRunning else { return }
        child.terminate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while child.isRunning && ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
        }
    }

    private func stopActiveChild() {
        lock.lock()
        let child = activeProcess
        activeProcess = nil
        activeTarget = nil
        activeChildLocation = nil
        lock.unlock()
        terminateChild(child)
    }

    func run() throws {
        guard let powerObserver = HostUSBPowerObserver(
            onWillSleep: { [weak self] acknowledge in
                guard let self else { acknowledge(); return }
                self.handleSystemSleep(acknowledge: acknowledge)
            },
            onDidWake: { [weak self] in
                self?.handleSystemWake()
            }
        ) else {
            fputs("[usb-bridge] Could not observe Mac sleep events; refusing USB forwarding.\n", stderr)
            throw HelperError.io("cannot observe Mac sleep events for USB forwarding")
        }
        defer {
            stopActiveChild()
            writeStatus(.idle)
            lock.lock()
            let waiters = sleepAckWaiters
            sleepAckWaiters.removeAll()
            lock.unlock()
            for waiter in waiters { waiter.signal() }
            powerObserver.stop()
        }

        let watcher = HostUSBDeviceWatcher { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let writeFD = self.wakePipeWrite
            self.lock.unlock()
            self.signalWake(writeFD)
        }
        defer { watcher.stop() }

        if let marker = USBPrivateJSONFile.read(USBAmbiguityMarker.self, from: ambiguityURL) {
            ambiguousLockedGeneration[marker.selector] = marker.generation
        }

        writeStatus(.idle)

        while !hasStopped, processAlive() {
            drainWake()
            if isHostSleeping {
                stopActiveChild()
                lock.lock()
                let waiters = sleepAckWaiters
                sleepAckWaiters.removeAll()
                lock.unlock()
                for waiter in waiters { waiter.signal() }
                waitInterruptibly(milliseconds: 500)
                continue
            }

            let control = USBPrivateJSONFile.read(USBControlPayload.self, from: controlURL) ?? .disabled
            if control != currentControl {
                // An explicit new generation from the user clears any prior ambiguity lock.
                if let sel = control.selector,
                   let lockedGen = ambiguousLockedGeneration[sel],
                   control.generation > lockedGen {
                    ambiguousLockedGeneration.removeValue(forKey: sel)
                    unlink(ambiguityURL.path)
                }
                currentControl = control
                blockedUntilReplugGeneration = nil
                stopActiveChild()
            }

            guard control.isEnabled,
                  let rawSelector = control.selector,
                  let desired = USBPassthroughPolicy.parseWireSelector(rawSelector) else {
                stopActiveChild()
                writeStatus(.idle)
                waitInterruptibly(milliseconds: 250)
                continue
            }

            if isAmbiguityLocked(selector: rawSelector, generation: control.generation) {
                stopActiveChild()
                writeStatus(USBLiveStatus(
                    state: .ambiguous,
                    detail: "More than one device shared this serial number. Choose the device again.",
                    deviceName: control.name
                ))
                waitInterruptibly(milliseconds: 500)
                continue
            }

            if isInWakeCooldown() {
                waitInterruptibly(milliseconds: 250)
                continue
            }

            let connected = HostUSBDevices.connected(vmStoragePath: vmRootPath)
            let match = USBPassthroughPolicy.match(desired, from: connected)
            switch match {
            case .ambiguous:
                if desired.survivesAnyPort {
                    recordAmbiguity(selector: rawSelector, generation: control.generation)
                }
                stopActiveChild()
                writeStatus(USBLiveStatus(
                    state: .ambiguous,
                    detail: "More than one matching USB device is connected. Choose the specific device again.",
                    deviceName: control.name
                ))
                waitInterruptibly(milliseconds: 500)
                continue
            case .blocked(let reason):
                stopActiveChild()
                writeStatus(USBLiveStatus(state: .blocked, detail: reason, deviceName: control.name))
                waitInterruptibly(milliseconds: 500)
                continue
            case .unsafeLocation:
                stopActiveChild()
                writeStatus(USBLiveStatus(
                    state: .error,
                    detail: "The saved USB port is invalid. Choose the device again.",
                    deviceName: control.name
                ))
                waitInterruptibly(milliseconds: 500)
                continue
            case .absent:
                stopActiveChild()
                blockedUntilReplugGeneration = nil
                writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: control.name))
                waitInterruptibly(milliseconds: 500)
                continue
            case .connected(let matched):
                if blockedUntilReplugGeneration == control.generation {
                    waitInterruptibly(milliseconds: 500)
                    continue
                }
                guard let locationId = matched.locationId else {
                    waitInterruptibly(milliseconds: 500)
                    continue
                }
                if let child = activeProcess, child.isRunning, activeChildLocation == locationId {
                    waitInterruptibly(milliseconds: 250)
                    continue
                }
                stopActiveChild()
                attachDevice(matched, desired: desired, rawSelector: rawSelector, locationId: locationId, control: control)
            }
        }
    }

    private func attachDevice(
        _ device: USBDeviceIdentity,
        desired: USBDeviceIdentity,
        rawSelector: String,
        locationId: Int,
        control: USBControlPayload
    ) {
        let displayName = control.name?.isEmpty == false ? control.name! : device.displayName
        writeStatus(USBLiveStatus(state: .connecting, detail: nil, deviceName: displayName))

        // Try unprivileged fast path first (works immediately for driverless devices).
        if let serverURL = layout.server {
            let outcome = runUnprivilegedServer(
                serverURL: serverURL,
                device: device,
                desired: desired,
                rawSelector: rawSelector,
                controlGeneration: control.generation,
                locationId: locationId,
                displayName: displayName
            )
            switch outcome {
            case .running:
                return
            case .needsHelper:
                break
            case .volumeBusy(let msg):
                blockedUntilReplugGeneration = control.generation
                writeStatus(USBLiveStatus(state: .volumeBusy, detail: msg, deviceName: displayName))
                return
            case .blocked(let msg):
                blockedUntilReplugGeneration = control.generation
                writeStatus(USBLiveStatus(state: .blocked, detail: msg, deviceName: displayName))
                return
            case .busy(let msg):
                writeStatus(USBLiveStatus(state: .busy, detail: msg, deviceName: displayName))
                waitInterruptibly(milliseconds: 1000)
                return
            case .absent:
                writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: displayName))
                return
            case .failed(let msg):
                writeStatus(USBLiveStatus(state: .error, detail: msg, deviceName: displayName))
                waitInterruptibly(milliseconds: 1000)
                return
            }
        }

        // Device is owned by a macOS kernel driver: route through the approved SMAppService USB helper.
        guard let clientURL = layout.client, let resourcesURL = layout.resources else {
            blockedUntilReplugGeneration = control.generation
            writeStatus(USBLiveStatus(
                state: .needsHelper,
                detail: "This device is managed by macOS and requires the USB helper.",
                deviceName: displayName
            ))
            return
        }
        if let problem = USBServiceCheck.run(client: clientURL, resources: resourcesURL) {
            writeStatus(USBLiveStatus(
                state: .needsHelper,
                detail: problem,
                deviceName: displayName
            ))
            waitInterruptibly(milliseconds: 1000)
            return
        }

        let helperOutcome = runPrivilegedClient(
            clientURL: clientURL,
            device: device,
            locationId: locationId,
            displayName: displayName
        )
        switch helperOutcome {
        case .running:
            return
        case .volumeBusy(let msg):
            blockedUntilReplugGeneration = control.generation
            writeStatus(USBLiveStatus(state: .volumeBusy, detail: msg, deviceName: displayName))
        case .blocked(let msg):
            blockedUntilReplugGeneration = control.generation
            writeStatus(USBLiveStatus(state: .blocked, detail: msg, deviceName: displayName))
        case .needsHelper:
            writeStatus(USBLiveStatus(
                state: .needsHelper,
                detail: "Approve the USB helper in System Settings → Login Items & Extensions.",
                deviceName: displayName
            ))
            waitInterruptibly(milliseconds: 1000)
        case .busy(let msg):
            writeStatus(USBLiveStatus(state: .busy, detail: msg, deviceName: displayName))
            waitInterruptibly(milliseconds: 2000)
        case .absent:
            writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: displayName))
        case .failed(let msg):
            writeStatus(USBLiveStatus(state: .error, detail: msg, deviceName: displayName))
            waitInterruptibly(milliseconds: 1000)
        }
    }

    private enum AttachOutcome {
        case running
        case needsHelper
        case volumeBusy(String)
        case blocked(String)
        case busy(String)
        case absent
        case failed(String)
    }

    private func connectQEMUSocket() -> Int32? {
        guard let fd = try? NativeBridgeSocket.connectSecure(path: socketPath, label: "USB redirection") else {
            return nil
        }
        var peerPID: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &length) == 0,
              peerPID == qemuPID else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func moveFDAboveFour(_ fd: Int32) -> Int32? {
        guard fd >= 0 else { return nil }
        if fd >= 5 { return fd }
        let moved = fcntl(fd, F_DUPFD_CLOEXEC, 5)
        Darwin.close(fd)
        return moved >= 0 ? moved : nil
    }

    private func reapChild(_ pid: pid_t) -> Int32 {
        kill(pid, SIGTERM)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var status: Int32 = 0
        while ContinuousClock.now < deadline {
            if waitpid(pid, &status, WNOHANG) != 0 { return status }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if waitpid(pid, &status, WNOHANG) == 0 {
            kill(pid, SIGKILL)
            _ = waitpid(pid, &status, 0)
        }
        return status
    }

    private static func serialSpec(for device: USBDeviceIdentity) -> String {
        guard let serial = USBDeviceIdentity.validSerial(device.serialNumber) else { return "none" }
        let hex = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
        return "hex:\(hex)"
    }

    private func runUnprivilegedServer(
        serverURL: URL,
        device: USBDeviceIdentity,
        desired: USBDeviceIdentity,
        rawSelector: String,
        controlGeneration: UInt64,
        locationId: Int,
        displayName: String
    ) -> AttachOutcome {
        guard let rawQemuFD = connectQEMUSocket() else {
            return .failed("Could not connect to QEMU’s USB redirection channel.")
        }
        var statusPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&statusPipe) == 0 else {
            Darwin.close(rawQemuFD)
            return .failed("Could not create USB status pipe.")
        }
        defer { Darwin.close(statusPipe[0]) }

        // Move both child-bound FDs above 4 first so dup2(..., 3) can never clobber statusPipe[1].
        guard let qemuFD = moveFDAboveFour(rawQemuFD) else {
            Darwin.close(statusPipe[1])
            return .failed("Could not prepare USB channel descriptor.")
        }
        guard let statusWriteFD = moveFDAboveFour(statusPipe[1]) else {
            Darwin.close(qemuFD)
            return .failed("Could not prepare USB status descriptor.")
        }

        // Foundation Process closes extra FDs above 2 unless inherited; spawn
        // omarchy-usb-server directly with posix_spawn so FD 3 and FD 4 stay explicit.
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, qemuFD, 3)
        posix_spawn_file_actions_adddup2(&fileActions, statusWriteFD, 4)
        posix_spawn_file_actions_addclose(&fileActions, qemuFD)
        posix_spawn_file_actions_addclose(&fileActions, statusWriteFD)
        posix_spawn_file_actions_addclose(&fileActions, statusPipe[0])

        var argvStrings = [
            serverURL.path,
            "--fd", "3",
            "--status-fd", "4",
            "--vid", String(format: "0x%04x", device.vendorId),
            "--pid", String(format: "0x%04x", device.productId),
            "--location", String(format: "0x%08x", UInt32(truncatingIfNeeded: locationId)),
            "--owner-pid", "\(getpid())",
            "--qemu-pid", "\(qemuPID)",
            "--serial", Self.serialSpec(for: device),
            "--detach", "0",
        ]
        if let vmRootPath, !vmRootPath.isEmpty {
            argvStrings += ["--vm-root", vmRootPath]
        }
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { for ptr in cArgs { free(ptr) } }
        var envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { for ptr in envp { free(ptr) } }

        var childPID: pid_t = 0
        let spawnErr = posix_spawn(&childPID, serverURL.path, &fileActions, nil, &cArgs, &envp)
        Darwin.close(qemuFD)
        Darwin.close(statusWriteFD)
        guard spawnErr == 0, childPID > 0 else {
            return .failed("Could not start USB server.")
        }

        let firstLine = readFirstStatusLine(fd: statusPipe[0], timeoutSeconds: 10)
        if firstLine == "STATUS:ATTACHED" {
            writeStatus(USBLiveStatus(state: .attached, detail: nil, deviceName: displayName))
            let handle = ChildProcessWatcher(pid: childPID, readFD: dup(statusPipe[0])) { [weak self] line in
                guard let self else { return }
                if line == "STATUS:DISCONNECTED" {
                    self.writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: displayName))
                }
                self.lock.lock()
                let fd = self.wakePipeWrite
                self.lock.unlock()
                self.signalWake(fd)
            }
            monitorChild(
                pid: childPID,
                watcher: handle,
                desired: desired,
                rawSelector: rawSelector,
                controlGeneration: controlGeneration,
                locationId: locationId
            )
            return .running
        }

        let status = reapChild(childPID)
        return classifyStatus(line: firstLine, exitStatus: WIFEXITED(status) ? WEXITSTATUS(status) : 1)
    }

    private func runPrivilegedClient(
        clientURL: URL,
        device: USBDeviceIdentity,
        locationId: Int,
        displayName: String
    ) -> AttachOutcome {
        let process = Process()
        process.executableURL = clientURL
        var args = [
            "run",
            socketPath,
            String(format: "0x%04x", device.vendorId),
            String(format: "0x%04x", device.productId),
            String(format: "0x%08x", UInt32(truncatingIfNeeded: locationId)),
            "\(qemuPID)",
            "\(appPID)",
            Self.serialSpec(for: device),
        ]
        if let vmRootPath, !vmRootPath.isEmpty { args.append(vmRootPath) }
        process.arguments = args
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return .failed("Could not start USB helper client: \(error.localizedDescription)")
        }

        lock.lock()
        activeProcess = process
        activeTarget = device
        activeChildLocation = locationId
        lock.unlock()

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let firstLine = readFirstStatusLine(fd: readFD, timeoutSeconds: 15)
        if firstLine == "STATUS:ATTACHED" {
            writeStatus(USBLiveStatus(state: .attached, detail: nil, deviceName: displayName))
            // Drain both pipes asynchronously so neither pipe buffer can ever stall the client.
            DispatchQueue.global(qos: .utility).async {
                _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard let self else { return }
                self.lock.lock()
                let writeFD = self.wakePipeWrite
                self.lock.unlock()
                self.signalWake(writeFD)
            }
            return .running
        }

        terminateChild(process)
        lock.lock()
        if activeProcess === process {
            activeProcess = nil
            activeTarget = nil
            activeChildLocation = nil
        }
        lock.unlock()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: errData.prefix(2_048), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let firstLine {
            return classifyStatus(line: firstLine, exitStatus: process.terminationStatus)
        }
        if errText.contains("different USB device") || errText.contains("not connected at that port") {
            return .absent
        }
        if errText.contains("another Omarchy VM") {
            return .busy(errText)
        }
        if errText.contains("System Settings") || errText.contains("not authorized") || errText.contains("unavailable") {
            return .needsHelper
        }
        return .failed(errText.isEmpty ? "Could not attach the USB device." : errText)
    }

    private func monitorChild(
        pid: pid_t,
        watcher: ChildProcessWatcher,
        desired: USBDeviceIdentity,
        rawSelector: String,
        controlGeneration: UInt64,
        locationId: Int
    ) {
        defer {
            _ = reapChild(pid)
            watcher.stop()
        }
        while !hasStopped, processAlive() {
            if isHostSleeping { break }
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) != 0 { break }
            let latest = USBPrivateJSONFile.read(USBControlPayload.self, from: controlURL) ?? .disabled
            if latest != currentControl { break }
            let connected = HostUSBDevices.connected(vmStoragePath: vmRootPath)
            let match = USBPassthroughPolicy.match(desired, from: connected)
            if match == .ambiguous && desired.survivesAnyPort {
                // Record ambiguity before child teardown so a transient duplicate cannot slip past.
                recordAmbiguity(selector: rawSelector, generation: controlGeneration)
                break
            }
            guard case .connected(let matched) = match,
                  matched.locationId == locationId else { break }
            waitInterruptibly(milliseconds: 250)
        }
    }

    private func readFirstStatusLine(fd: Int32, timeoutSeconds: Int) -> String? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        var accumulated = Data()
        while !hasStopped, !isHostSleeping, ContinuousClock.now < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 100)
            if rc > 0 {
                var byte: UInt8 = 0
                let n = Darwin.read(fd, &byte, 1)
                if n <= 0 { break }
                if byte == UInt8(ascii: "\n") {
                    return String(data: accumulated, encoding: .utf8)
                }
                accumulated.append(byte)
                if accumulated.count > 1024 { break }
            } else if rc < 0 && errno != EINTR {
                break
            }
        }
        return accumulated.isEmpty ? nil : String(data: accumulated, encoding: .utf8)
    }

    private func classifyStatus(line: String?, exitStatus: Int32) -> AttachOutcome {
        if let line {
            if line == "STATUS:NEEDS_HELPER" { return .needsHelper }
            if line == "STATUS:ABSENT" || line == "STATUS:DISCONNECTED" { return .absent }
            if line == "STATUS:BUSY" { return .busy("The USB device is in use by another Mac app.") }
            if line.hasPrefix("STATUS:VOLUME_BUSY:") {
                return .volumeBusy(String(line.dropFirst("STATUS:VOLUME_BUSY:".count)))
            }
            if line.hasPrefix("STATUS:BLOCKED:") {
                return .blocked(String(line.dropFirst("STATUS:BLOCKED:".count)))
            }
            if line.hasPrefix("STATUS:ERROR:") {
                return .failed(String(line.dropFirst("STATUS:ERROR:".count)))
            }
        }
        switch exitStatus {
        case 70: return .absent
        case 71: return .blocked("This USB device cannot be shared with Omarchy.")
        case 75: return .needsHelper
        case 76: return .volumeBusy("Close files or apps using this drive on your Mac, then try again.")
        case 77: return .busy("The USB device is in use by another Mac app.")
        default: return .failed("Could not attach the USB device.")
        }
    }

    private func waitInterruptibly(milliseconds: Int32) {
        guard milliseconds > 0, wakePipeRead >= 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(milliseconds)))
        while !hasStopped, processAlive() {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let remainingMs = Int32(remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000)
            guard remainingMs > 0 else { break }
            var pfd = pollfd(fd: wakePipeRead, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, min(remainingMs, 150))
            if rc > 0, pfd.revents & Int16(POLLIN) != 0 {
                drainWake()
                return
            }
        }
    }
}

private final class ChildProcessWatcher: @unchecked Sendable {
    private let readFD: Int32
    private let lock = NSLock()
    private var closed = false

    init(pid: pid_t, readFD: Int32, onLine: @escaping @Sendable (String) -> Void) {
        _ = pid
        self.readFD = readFD
        guard readFD >= 0 else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            var byte: UInt8 = 0
            while Darwin.read(readFD, &byte, 1) == 1 {
                if byte == UInt8(ascii: "\n") {
                    if let line = String(data: buffer, encoding: .utf8) { onLine(line) }
                    buffer.removeAll(keepingCapacity: true)
                } else if buffer.count < 1024 {
                    buffer.append(byte)
                }
            }
            self?.closeFD()
        }
    }

    func stop() {
        closeFD()
    }

    private func closeFD() {
        lock.lock()
        let shouldClose = !closed && readFD >= 0
        closed = true
        lock.unlock()
        if shouldClose { Darwin.close(readFD) }
    }
}

private func WIFEXITED(_ status: Int32) -> Bool {
    (status & 0x7f) == 0
}

private func WEXITSTATUS(_ status: Int32) -> Int32 {
    (status >> 8) & 0xff
}
