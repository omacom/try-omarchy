import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

enum GuestUSBEjectResult: Equatable {
    case ejected
    case busy(mount: String?)
    case partial(String)
    case pending
    case unavailable(String)
}

/// Coordinates Mac sleep/wake ordering between `VMRunSession` (QMP pause/resume)
/// and `NativeUSBBridge` so guest USB storage eject always completes while
/// Linux vCPUs are still running.
enum USBSleepCoordinator {
    static let socketName = "usb-sleep.sock"

    @discardableResult
    static func notifySleep(socketPath: String, timeoutSeconds: Double = 22) -> Bool {
        sendCommand("sleep\n", expectedReply: "done", socketPath: socketPath, timeoutSeconds: timeoutSeconds)
    }

    @discardableResult
    static func notifyWake(socketPath: String, timeoutSeconds: Double = 2) -> Bool {
        sendCommand("wake\n", expectedReply: "ok", socketPath: socketPath, timeoutSeconds: timeoutSeconds)
    }

    private static func sendCommand(
        _ command: String,
        expectedReply: String,
        socketPath: String,
        timeoutSeconds: Double
    ) -> Bool {
        let dir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        guard let fd = try? NativeBridgeSocket.connectSecure(path: socketPath, label: "USB sleep") else {
            // Only treat a missing sleep socket as benign when no USB bridge is active in this run dir.
            return !USBControlPayload.isBridgeActive(in: dir)
        }
        defer { Darwin.close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(max(100, Int(timeoutSeconds * 1000))))
        let bytes = Array(command.utf8)
        var offset = 0
        while offset < bytes.count {
            let remainingMs = remainingMilliseconds(until: deadline)
            guard remainingMs > 0 else { return false }
            let n = bytes.withUnsafeBufferPointer {
                Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset)
            }
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if Darwin.poll(&pfd, 1, min(remainingMs, 100)) < 0 && errno != EINTR { return false }
                continue
            }
            return false
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 64)
        while ContinuousClock.now < deadline {
            let remainingMs = remainingMilliseconds(until: deadline)
            guard remainingMs > 0 else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, min(remainingMs, 100))
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                return false
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                response.append(contentsOf: chunk.prefix(n))
                if let nl = response.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(data: response.prefix(upTo: nl), encoding: .utf8)
                    return line == expectedReply
                }
                if response.count > 64 { return false }
            } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else {
                return false
            }
        }
        return false
    }

    private static func remainingMilliseconds(until deadline: ContinuousClock.Instant) -> Int32 {
        let duration = ContinuousClock.now.duration(to: deadline)
        let ms = duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
        return Int32(max(0, min(ms, Int64(Int32.max))))
    }
}

final class USBSleepListener: @unchecked Sendable {
    private let socketPath: String
    private let stopPipeRead: Int32
    private let stopPipeWrite: Int32
    private let stopLock = NSLock()
    private var stopped = false
    private let finished = DispatchSemaphore(value: 0)

    init?(
        socketPath: String,
        expectedPeerPID: pid_t?,
        onSleep: @escaping @Sendable () -> Bool,
        onWake: @escaping @Sendable () -> Void
    ) {
        self.socketPath = socketPath
        let pathBytes = Array(socketPath.utf8)
        var addr = sockaddr_un()
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { return nil }
        guard fcntl(listenFD, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL) | O_NONBLOCK) == 0 else {
            Darwin.close(listenFD)
            return nil
        }
        unlink(socketPath)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            buf.copyBytes(from: pathBytes)
        }
        let offset = MemoryLayout.offset(of: \sockaddr_un.sun_path) ?? 0
        let length = socklen_t(offset + pathBytes.count + 1)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, length)
            }
        }
        guard bound == 0,
              chmod(socketPath, 0o600) == 0,
              Darwin.listen(listenFD, 8) == 0 else {
            Darwin.close(listenFD)
            unlink(socketPath)
            return nil
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            Darwin.close(listenFD)
            unlink(socketPath)
            return nil
        }
        for fd in pipeFDs {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        self.stopPipeRead = pipeFDs[0]
        self.stopPipeWrite = pipeFDs[1]

        let wakeRead = pipeFDs[0]
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                Darwin.close(listenFD)
                unlink(socketPath)
                self.finished.signal()
            }
            while true {
                var pfds = [
                    pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
                ]
                let rc = Darwin.poll(&pfds, 2, 250)
                if rc < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if (pfds[1].revents & Int16(POLLIN)) != 0 { break }
                guard (pfds[0].revents & Int16(POLLIN)) != 0 else { continue }
                let conn = Darwin.accept(listenFD, nil, nil)
                guard conn >= 0 else { continue }
                _ = fcntl(conn, F_SETFD, FD_CLOEXEC)
                var noSigPipe: Int32 = 1
                _ = setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                Self.handleClient(conn, expectedPeerPID: expectedPeerPID, onSleep: onSleep, onWake: onWake)
                Darwin.close(conn)
            }
        }
    }

    deinit {
        stop()
        if stopPipeRead >= 0 { Darwin.close(stopPipeRead) }
        if stopPipeWrite >= 0 { Darwin.close(stopPipeWrite) }
    }

    func stop() {
        stopLock.lock()
        let shouldStop = !stopped
        stopped = true
        let fd = stopPipeWrite
        stopLock.unlock()
        guard shouldStop else { return }
        if fd >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(fd, &byte, 1)
        }
        _ = finished.wait(timeout: .now() + .seconds(2))
    }

    private static func handleClient(
        _ fd: Int32,
        expectedPeerPID: pid_t?,
        onSleep: () -> Bool,
        onWake: () -> Void
    ) {
        if let expectedPeerPID, expectedPeerPID > 1 {
            var peerPID: pid_t = 0
            var len = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &len) == 0,
                  peerPID == expectedPeerPID else { return }
        }
        var line = Data()
        var byte: UInt8 = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while ContinuousClock.now < deadline, line.count < 32 {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 100)
            if rc <= 0 { continue }
            let n = Darwin.read(fd, &byte, 1)
            if n <= 0 { break }
            if byte == UInt8(ascii: "\n") { break }
            line.append(byte)
        }
        guard let cmd = String(data: line, encoding: .utf8) else { return }
        if cmd == "sleep" {
            let reply = onSleep() ? "done\n" : "incomplete\n"
            _ = reply.withCString { Darwin.write(fd, $0, strlen($0)) }
        } else if cmd == "wake" {
            onWake()
            let reply = "ok\n"
            _ = reply.withCString { Darwin.write(fd, $0, strlen($0)) }
        }
    }
}

/// Talks to `try-omarchy-usb-eject.service` over QEMU's `dev.tryomarchy.usb`
/// virtio-serial Unix socket. Guest responses are treated as untrusted input.
final class GuestUSBEjectClient: @unchecked Sendable {
    private struct EjectTarget: Equatable {
        let vid: Int
        let pid: Int
        let serial: String?
    }

    private enum ReadLineOutcome {
        case line(String)
        case timedOut
        case failed
    }

    private static let maxLineBytes = 4096
    private let socketPath: String
    private let expectedPeerPID: pid_t?
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var nextID: UInt64 = 1
    private var readBuffer = Data()
    private var pendingEjectID: UInt64?
    private var pendingEjectTarget: EjectTarget?
    private var pendingEjectExpiresAt: ContinuousClock.Instant?

    init(socketPath: String, expectedPeerPID: pid_t? = nil) {
        self.socketPath = socketPath
        self.expectedPeerPID = expectedPeerPID
    }

    deinit {
        disconnect()
    }

    var hasPendingEject: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingEjectID != nil && fd >= 0
    }

    func disconnect() {
        lock.lock()
        let current = fd
        fd = -1
        readBuffer.removeAll(keepingCapacity: false)
        pendingEjectID = nil
        pendingEjectTarget = nil
        pendingEjectExpiresAt = nil
        lock.unlock()
        if current >= 0 { Darwin.close(current) }
    }

    func ping(timeoutSeconds: Double = 2.5) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        expireStalePendingEjectLocked()
        guard pendingEjectID == nil else { return false }
        let id = allocateIDLocked()
        let request: [String: Any] = ["id": id, "op": "ping"]
        guard let response = pingRoundTripLocked(id: id, request: request, timeoutSeconds: timeoutSeconds) else {
            return false
        }
        guard (response["status"] as? String) == "ready",
              let version = response["version"] as? Int,
              version == 1 else {
            disconnectLocked()
            return false
        }
        return true
    }

    func pollPendingEject(
        timeoutSeconds: Double = 0.25,
        deadlineOverride: (() -> ContinuousClock.Instant?)? = nil
    ) -> GuestUSBEjectResult? {
        lock.lock()
        defer { lock.unlock() }
        if expireStalePendingEjectLocked() {
            return .unavailable("Omarchy did not answer the drive eject request in time. Eject the drive inside Omarchy before disconnecting.")
        }
        guard let pendingID = pendingEjectID, fd >= 0 else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(max(50, Int(timeoutSeconds * 1000))))
        let result = waitForEjectReplyLocked(id: pendingID, fd: fd, deadline: deadline, deadlineOverride: deadlineOverride)
        if case .pending = result, expireStalePendingEjectLocked() {
            return .unavailable("Omarchy did not answer the drive eject request in time. Eject the drive inside Omarchy before disconnecting.")
        }
        return result
    }

    func eject(
        vid: Int,
        pid: Int,
        serial: String?,
        timeoutSeconds: Double = 15.0,
        deadlineOverride: (() -> ContinuousClock.Instant?)? = nil
    ) -> GuestUSBEjectResult {
        lock.lock()
        defer { lock.unlock() }
        let normalizedSerial = USBDeviceIdentity.validSerial(serial)
        let target = EjectTarget(vid: vid, pid: pid, serial: normalizedSerial)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(max(50, Int(timeoutSeconds * 1000))))

        _ = expireStalePendingEjectLocked()
        if let existingID = pendingEjectID, fd >= 0 {
            let existingTarget = pendingEjectTarget
            let existingResult = waitForEjectReplyLocked(
                id: existingID,
                fd: fd,
                deadline: deadline,
                deadlineOverride: deadlineOverride
            )
            if existingTarget == target {
                if case .pending = existingResult, expireStalePendingEjectLocked() {
                    return .unavailable("Omarchy did not answer the drive eject request in time. Eject the drive inside Omarchy before disconnecting.")
                }
                return existingResult
            }
            if case .pending = existingResult {
                return .pending
            }
        }

        let id = allocateIDLocked()
        let guestTimeout = max(1.0, min(30.0, timeoutSeconds - 0.5))
        var request: [String: Any] = ["id": id, "op": "eject", "vid": vid, "pid": pid, "timeout": guestTimeout]
        if let normalizedSerial {
            request["serial"] = normalizedSerial
        }
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return .unavailable("Could not encode guest drive-eject request.")
        }
        var wire = data
        wire.append(UInt8(ascii: "\n"))
        guard let activeFD = ensureConnectedLocked() else {
            return .unavailable("Omarchy did not confirm a clean drive eject. Eject the drive inside Omarchy before disconnecting.")
        }
        guard writeAllLocked(fd: activeFD, data: wire, deadline: deadline) else {
            disconnectLocked()
            return .unavailable("Omarchy did not confirm a clean drive eject. Eject the drive inside Omarchy before disconnecting.")
        }
        pendingEjectID = id
        pendingEjectTarget = target
        // Expire an unanswered pending request once well past the guest agent's
        // own hard deadline so a guest agent restart cannot wedge future ejects.
        pendingEjectExpiresAt = ContinuousClock.now.advanced(by: .milliseconds(Int((guestTimeout + 8.0) * 1000)))
        return waitForEjectReplyLocked(id: id, fd: activeFD, deadline: deadline, deadlineOverride: deadlineOverride)
    }

    @discardableResult
    private func expireStalePendingEjectLocked() -> Bool {
        guard pendingEjectID != nil,
              let expiresAt = pendingEjectExpiresAt,
              ContinuousClock.now >= expiresAt else { return false }
        disconnectLocked()
        return true
    }

    private func allocateIDLocked() -> UInt64 {
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        return id
    }

    private func disconnectLocked() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        readBuffer.removeAll(keepingCapacity: false)
        pendingEjectID = nil
        pendingEjectTarget = nil
        pendingEjectExpiresAt = nil
    }

    private func ensureConnectedLocked() -> Int32? {
        if fd >= 0 { return fd }
        guard let connectedFD = try? NativeBridgeSocket.connectSecure(
            path: socketPath,
            label: "USB guest eject"
        ) else {
            return nil
        }
        guard fcntl(connectedFD, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(connectedFD)
            return nil
        }
        if let expectedPeerPID {
            var peerPID: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(connectedFD, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &length) == 0,
                  peerPID == expectedPeerPID else {
                Darwin.close(connectedFD)
                return nil
            }
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(connectedFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(connectedFD, F_GETFL, 0)
        guard flags >= 0, fcntl(connectedFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(connectedFD)
            return nil
        }
        fd = connectedFD
        readBuffer.removeAll(keepingCapacity: false)
        return fd
    }

    private func pingRoundTripLocked(
        id: UInt64,
        request: [String: Any],
        timeoutSeconds: Double
    ) -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return nil
        }
        var wire = data
        wire.append(UInt8(ascii: "\n"))

        guard let activeFD = ensureConnectedLocked() else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(max(100, Int(timeoutSeconds * 1000))))
        guard writeAllLocked(fd: activeFD, data: wire, deadline: deadline) else {
            disconnectLocked()
            return nil
        }
        while ContinuousClock.now < deadline {
            switch readLineLocked(fd: activeFD, deadline: deadline) {
            case .line(let line):
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let replyID = Self.uint64Value(obj["id"]) else {
                    disconnectLocked()
                    return nil
                }
                if replyID < id { continue }
                guard replyID == id else {
                    disconnectLocked()
                    return nil
                }
                return obj
            case .timedOut, .failed:
                disconnectLocked()
                return nil
            }
        }
        disconnectLocked()
        return nil
    }

    private func waitForEjectReplyLocked(
        id: UInt64,
        fd activeFD: Int32,
        deadline: ContinuousClock.Instant,
        deadlineOverride: (() -> ContinuousClock.Instant?)? = nil
    ) -> GuestUSBEjectResult {
        while true {
            switch readLineLocked(fd: activeFD, deadline: deadline, deadlineOverride: deadlineOverride) {
            case .timedOut:
                // Keep the socket and pendingEjectID intact so we confirm the
                // guest's eventual reply instead of assuming the drive stayed attached.
                return .pending
            case .failed:
                disconnectLocked()
                return .unavailable("Omarchy did not confirm a clean drive eject. Eject the drive inside Omarchy before disconnecting.")
            case .line(let line):
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let replyID = Self.uint64Value(obj["id"]) else {
                    disconnectLocked()
                    return .unavailable("Omarchy sent an unexpected drive-eject response. Eject the drive inside Omarchy before disconnecting.")
                }
                if replyID < id { continue }
                guard replyID == id else {
                    disconnectLocked()
                    return .unavailable("Omarchy sent an unexpected drive-eject response. Eject the drive inside Omarchy before disconnecting.")
                }
                pendingEjectID = nil
                pendingEjectTarget = nil
                pendingEjectExpiresAt = nil
                guard let status = obj["status"] as? String else {
                    disconnectLocked()
                    return .unavailable("Omarchy sent an unexpected drive-eject response. Eject the drive inside Omarchy before disconnecting.")
                }
                switch status {
                case "ok":
                    return .ejected
                case "busy":
                    let mount = (obj["mount"] as? String).flatMap(Self.sanitizeGuestText)
                    return .busy(mount: mount)
                case "partial":
                    let detail = (obj["detail"] as? String).flatMap(Self.sanitizeGuestText)
                        ?? "Some disks on this USB drive were already removed inside Omarchy before eject completed; finish ejecting or reconnect the drive."
                    return .partial(detail)
                default:
                    let detail = (obj["detail"] as? String).flatMap(Self.sanitizeGuestText)
                        ?? "Omarchy could not eject this drive cleanly. Eject it inside Omarchy before disconnecting."
                    return .unavailable(detail)
                }
            }
        }
    }

    private func writeAllLocked(fd: Int32, data: Data, deadline: ContinuousClock.Instant) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let remainingMs = Self.remainingMilliseconds(until: deadline)
                guard remainingMs > 0 else { return false }
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let rc = Darwin.poll(&pfd, 1, min(remainingMs, 100))
                    if rc < 0 && errno != EINTR { return false }
                    continue
                }
                return false
            }
            return true
        }
    }

    private func readLineLocked(
        fd: Int32,
        deadline: ContinuousClock.Instant,
        deadlineOverride: (() -> ContinuousClock.Instant?)? = nil
    ) -> ReadLineOutcome {
        while true {
            if let newline = readBuffer.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = readBuffer.prefix(upTo: newline)
                readBuffer.removeSubrange(...newline)
                guard lineData.count <= Self.maxLineBytes,
                      let line = String(data: lineData, encoding: .utf8) else { return .failed }
                return .line(line)
            }
            if readBuffer.count > Self.maxLineBytes { return .failed }
            let effectiveDeadline = deadlineOverride?().map { min(deadline, $0) } ?? deadline
            let remainingMs = Self.remainingMilliseconds(until: effectiveDeadline)
            guard remainingMs > 0 else { return .timedOut }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, min(remainingMs, 100))
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                return .failed
            }
            var chunk = [UInt8](repeating: 0, count: 1024)
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(contentsOf: chunk.prefix(n))
                if readBuffer.count > Self.maxLineBytes + 1 { return .failed }
            } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else {
                return .failed
            }
        }
    }

    private static func remainingMilliseconds(until deadline: ContinuousClock.Instant) -> Int32 {
        let duration = ContinuousClock.now.duration(to: deadline)
        let ms = duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
        return Int32(max(0, min(ms, Int64(Int32.max))))
    }

    private static func uint64Value(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let signed = number.int64Value
        guard signed >= 0 else { return nil }
        return UInt64(signed)
    }

    private static func sanitizeGuestText(_ raw: String) -> String? {
        let scalars = raw.unicodeScalars.map { ($0.value >= 0x20 && $0.value != 0x7F) ? $0 : UnicodeScalar(0x20)! }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(160))
    }
}

/// Reads child status lines asynchronously on a background thread with exclusive
/// descriptor ownership so `readFD` is never closed while the reader can issue
/// another read on it.
final class USBChildStatusWatcher: @unchecked Sendable {
    private let stopPipeRead: Int32
    private let stopPipeWrite: Int32
    private let stopLock = NSLock()
    private var stopSignaled = false
    private let finished = DispatchSemaphore(value: 0)

    init(
        readFD: Int32,
        onLine: @escaping @Sendable (String) -> Void,
        onEOF: (@Sendable () -> Void)? = nil
    ) {
        var pipeFDs: [Int32] = [-1, -1]
        if Darwin.pipe(&pipeFDs) == 0 {
            for fd in pipeFDs {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            }
        }
        self.stopPipeRead = pipeFDs[0]
        self.stopPipeWrite = pipeFDs[1]

        guard readFD >= 0 else {
            finished.signal()
            return
        }
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(readFD, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(readFD, F_SETFL, flags | O_NONBLOCK) }

        let wakeRead = pipeFDs[0]
        Thread.detachNewThread { [self] in
            defer {
                Darwin.close(readFD)
                onEOF?()
                self.finished.signal()
            }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 512)
            var stopRequested = false
            while true {
                var pfds = [
                    pollfd(fd: readFD, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
                ]
                let rc = Darwin.poll(&pfds, wakeRead >= 0 ? 2 : 1, 200)
                if rc < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if wakeRead >= 0 && (pfds[1].revents & Int16(POLLIN)) != 0 {
                    stopRequested = true
                }
                if (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                    let n = Darwin.read(readFD, &chunk, chunk.count)
                    if n > 0 {
                        for byte in chunk.prefix(n) {
                            if byte == UInt8(ascii: "\n") {
                                if let line = String(data: buffer, encoding: .utf8), !line.isEmpty {
                                    onLine(line)
                                }
                                buffer.removeAll(keepingCapacity: true)
                            } else if buffer.count < 1024 {
                                buffer.append(byte)
                            }
                        }
                        continue
                    } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                        if stopRequested { break }
                        continue
                    } else {
                        break
                    }
                } else if stopRequested {
                    break
                }
            }
            if !buffer.isEmpty, let trailing = String(data: buffer, encoding: .utf8) {
                onLine(trailing)
            }
        }
    }

    deinit {
        if stopPipeRead >= 0 { Darwin.close(stopPipeRead) }
        if stopPipeWrite >= 0 { Darwin.close(stopPipeWrite) }
    }

    /// Waits for the reader to reach EOF and drain buffered status lines; only
    /// signals the reader to exit if EOF did not arrive within the timeout.
    func drainAndStop(timeoutMilliseconds: Int = 500) {
        if finished.wait(timeout: .now() + .milliseconds(max(10, timeoutMilliseconds))) == .success {
            return
        }
        stopLock.lock()
        let shouldSignal = !stopSignaled && stopPipeWrite >= 0
        stopSignaled = true
        let fd = stopPipeWrite
        stopLock.unlock()
        if shouldSignal {
            var byte: UInt8 = 1
            _ = Darwin.write(fd, &byte, 1)
        }
        _ = finished.wait(timeout: .now() + .seconds(2))
    }
}

enum USBStartupStatusReader {
    /// Progress heartbeats emitted by `omarchy-usb-server` while unmounting or
    /// rolling back macOS volumes; each resets the per-step timeout window.
    static let progressLines: Set<String> = ["STATUS:UNMOUNTING", "STATUS:ROLLING_BACK"]

    static func readFirstTerminalLine(
        fd: Int32,
        stepTimeoutSeconds: Double = 15,
        maxTotalSeconds: Double = 90,
        shouldCancel: () -> Bool
    ) -> (line: String?, canceled: Bool, partialBytes: Data) {
        let now = ContinuousClock.now
        let totalDeadline = now.advanced(by: .milliseconds(max(100, Int(maxTotalSeconds * 1000))))
        var stepDeadline = min(
            totalDeadline,
            now.advanced(by: .milliseconds(max(100, Int(stepTimeoutSeconds * 1000))))
        )
        var accumulated = Data()
        while true {
            if shouldCancel() {
                return (nil, true, accumulated)
            }
            let current = ContinuousClock.now
            let activeDeadline = min(stepDeadline, totalDeadline)
            guard current < activeDeadline else {
                // On timeout, preserve any partial buffered prefix (such as "STATUS:")
                // so caller rollback draining can combine it with lines emitted on SIGTERM.
                return (nil, false, accumulated)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 100)
            if rc > 0 {
                var byte: UInt8 = 0
                let n = Darwin.read(fd, &byte, 1)
                if n <= 0 {
                    let wasCanceled = shouldCancel()
                    return (accumulated.isEmpty ? nil : String(data: accumulated, encoding: .utf8), wasCanceled, wasCanceled ? accumulated : Data())
                }
                if byte == UInt8(ascii: "\n") {
                    let line = String(data: accumulated, encoding: .utf8) ?? ""
                    accumulated.removeAll(keepingCapacity: true)
                    if progressLines.contains(line) {
                        stepDeadline = min(
                            totalDeadline,
                            ContinuousClock.now.advanced(by: .milliseconds(max(100, Int(stepTimeoutSeconds * 1000))))
                        )
                        continue
                    }
                    return (line, false, Data())
                }
                if accumulated.count < 1024 {
                    accumulated.append(byte)
                }
            } else if rc < 0 && errno != EINTR {
                break
            }
        }
        let wasCanceled = shouldCancel()
        return (accumulated.isEmpty ? nil : String(data: accumulated, encoding: .utf8), wasCanceled, wasCanceled ? accumulated : Data())
    }

    /// Drains status output after a canceled startup until EOF or `deadline`,
    /// preserving any partial line bytes read prior to cancellation and returning
    /// any `STATUS:ERROR:...` rollback failure emitted before exit.
    static func drainCancellationError(
        fd: Int32,
        initialBuffer: Data = Data(),
        deadline: ContinuousClock.Instant
    ) -> String? {
        var accumulated = initialBuffer
        var lastError: String?
        while ContinuousClock.now < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 100)
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            var byte: UInt8 = 0
            let n = Darwin.read(fd, &byte, 1)
            if n <= 0 { break }
            if byte == UInt8(ascii: "\n") {
                if let line = String(data: accumulated, encoding: .utf8),
                   line.hasPrefix("STATUS:ERROR:") {
                    lastError = String(line.dropFirst("STATUS:ERROR:".count))
                }
                accumulated.removeAll(keepingCapacity: true)
            } else if accumulated.count < 1024 {
                accumulated.append(byte)
            }
        }
        if !accumulated.isEmpty,
           let line = String(data: accumulated, encoding: .utf8),
           line.hasPrefix("STATUS:ERROR:") {
            lastError = String(line.dropFirst("STATUS:ERROR:".count))
        }
        return lastError
    }

    static func drainCancellationError(
        fd: Int32,
        initialBuffer: Data = Data(),
        timeoutSeconds: Double = 18
    ) -> String? {
        drainCancellationError(
            fd: fd,
            initialBuffer: initialBuffer,
            deadline: ContinuousClock.now.advanced(by: .milliseconds(max(100, Int(timeoutSeconds * 1000))))
        )
    }
}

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
/// requires clean guest unmount before detaching USB storage, coordinates Mac
/// sleep ahead of QMP vCPU pause, and routes macOS-managed devices through the
/// approved SMAppService USB helper daemon.
final class NativeUSBBridge: @unchecked Sendable {
    private final class ChildProcessHandle: @unchecked Sendable {
        private enum Kind {
            case unprivileged(pid: pid_t)
            case privileged(process: Process)
        }

        private let kind: Kind
        private let lock = NSLock()
        private var reaped = false

        init(unprivilegedPID: pid_t) {
            self.kind = .unprivileged(pid: unprivilegedPID)
        }

        init(privilegedProcess: Process) {
            self.kind = .privileged(process: privilegedProcess)
        }

        var isRunning: Bool {
            lock.lock()
            defer { lock.unlock() }
            if reaped { return false }
            switch kind {
            case .unprivileged(let pid):
                var status: Int32 = 0
                let done = waitpid(pid, &status, WNOHANG)
                if done == 0 { return true }
                reaped = true
                return false
            case .privileged(let process):
                if process.isRunning { return true }
                reaped = true
                return false
            }
        }

        func finishIfExited() {
            _ = isRunning
            if case .privileged(let process) = kind {
                process.waitUntilExit()
            }
        }

        @discardableResult
        func terminateAndReap(deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(20))) -> Bool {
            lock.lock()
            if reaped {
                lock.unlock()
                if case .privileged(let process) = kind { process.waitUntilExit() }
                return true
            }
            lock.unlock()

            var completedCleanly = true
            switch kind {
            case .unprivileged(let pid):
                var status: Int32 = 0
                var exited = waitpid(pid, &status, WNOHANG) != 0
                if !exited {
                    kill(pid, SIGTERM)
                    while ContinuousClock.now < deadline {
                        if waitpid(pid, &status, WNOHANG) != 0 {
                            exited = true
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    if !exited {
                        completedCleanly = false
                        kill(pid, SIGKILL)
                        _ = waitpid(pid, &status, 0)
                    }
                }
                lock.lock()
                reaped = true
                lock.unlock()
            case .privileged(let process):
                if process.isRunning {
                    process.terminate()
                    while process.isRunning && ContinuousClock.now < deadline {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    if process.isRunning {
                        completedCleanly = false
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
                process.waitUntilExit()
                lock.lock()
                reaped = true
                lock.unlock()
            }
            return completedCleanly
        }
    }

    private struct DiscoveredStorageKey: Hashable {
        let vendorId: Int
        let productId: Int
        let locationId: Int
        let serialNumber: String?

        init(device: USBDeviceIdentity, locationId: Int) {
            self.vendorId = device.vendorId
            self.productId = device.productId
            self.locationId = locationId
            self.serialNumber = USBDeviceIdentity.validSerial(device.serialNumber)
        }
    }

    private enum StopChildOutcome: Equatable {
        case stoppedCleanly
        case stoppedAfterTimeout
        case guestBusyOrPending
    }

    private enum PendingEjectResolution: Equatable {
        case nonePending
        case stillPending
        case restored
        case ejected
        case unconfirmed
    }

    private final class ActiveSession: @unchecked Sendable {
        let id: UInt64
        let handle: ChildProcessHandle
        let watcher: USBChildStatusWatcher
        let device: USBDeviceIdentity
        let displayName: String
        let locationId: Int
        let isStorage: Bool
        var hasTerminalRuntimeStatus: Bool = false
        var pendingGuestEject: Bool = false
        var partialGuestEjectObserved: Bool = false

        init(
            id: UInt64,
            handle: ChildProcessHandle,
            watcher: USBChildStatusWatcher,
            device: USBDeviceIdentity,
            displayName: String,
            locationId: Int,
            isStorage: Bool
        ) {
            self.id = id
            self.handle = handle
            self.watcher = watcher
            self.device = device
            self.displayName = displayName
            self.locationId = locationId
            self.isStorage = isStorage
        }
    }

    private static let sleepHandoffBudgetSeconds: Double = 20.0
    private static let sleepHelperShutdownReserveSeconds: Double = 13.0
    private static let sleepEjectBudgetSeconds: Double = 7.0
    private static let liveEjectBudgetSeconds: Double = 15.0
    private static let resetAbsentGraceMilliseconds: Int = 2500

    private let qemuPID: pid_t
    private let appPID: pid_t
    private let socketPath: String
    private let ejectClient: GuestUSBEjectClient
    private let controlURL: URL
    private let statusURL: URL
    private let ambiguityURL: URL
    private let sleepSocketURL: URL
    private let vmRootPath: String?
    private let layout: USBServiceLayout
    private let processAlive: () -> Bool
    private let lock = NSLock()
    private var stopped = false
    private var hostSleeping = false
    private var sleepPrepared = false
    private var sleepHandoffCompletedCleanly = true
    private var startupSleepRollbackIncomplete = false
    private var sleepDeadline: ContinuousClock.Instant?
    private var sleepAckWaiters: [DispatchSemaphore] = []
    private var wakePipeRead: Int32 = -1
    private var wakePipeWrite: Int32 = -1
    private var activeSession: ActiveSession?
    private var activeSessionID: UInt64 = 0
    private var nextSessionID: UInt64 = 1
    private let statusWriteLock = NSLock()
    private var lastWrittenStatus: USBLiveStatus = .idle
    private var currentControl: USBControlPayload = .disabled
    private var blockedUntilReplugGeneration: UInt64?
    private var discoveredStorageKeys: Set<DiscoveredStorageKey> = []
    private var activeSessionAbsentSince: ContinuousClock.Instant?
    private var retryNotBefore: ContinuousClock.Instant?
    private var ambiguousLock: USBAmbiguityMarker?
    private var wakeCooldownUntil: ContinuousClock.Instant?

    convenience init(
        targetPID: pid_t,
        socketPath: String,
        ejectSocketPath: String,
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
            ejectSocketPath: ejectSocketPath,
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
        ejectSocketPath: String,
        controlURL: URL,
        statusURL: URL,
        vmRootPath: String?,
        layout: USBServiceLayout,
        processAlive: @escaping () -> Bool
    ) throws {
        self.qemuPID = qemuPID
        self.appPID = appPID
        self.socketPath = socketPath
        self.ejectClient = GuestUSBEjectClient(socketPath: ejectSocketPath, expectedPeerPID: qemuPID)
        self.controlURL = controlURL
        self.statusURL = statusURL
        let dir = controlURL.deletingLastPathComponent()
        self.ambiguityURL = dir.appendingPathComponent("usb-ambiguous.json")
        self.sleepSocketURL = dir.appendingPathComponent(USBSleepCoordinator.socketName)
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
        let writeFD = wakePipeWrite
        lock.unlock()
        signalWake(writeFD)
    }

    private func signalWake(_ fd: Int32) {
        guard fd >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(fd, &byte, 1)
    }

    private func signalWakeLocked() {
        signalWake(wakePipeWrite)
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

    private var currentSleepDeadline: ContinuousClock.Instant? {
        lock.lock(); defer { lock.unlock() }
        return sleepDeadline
    }

    private static func remainingSeconds(until deadline: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now.duration(to: deadline)
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func remainingMilliseconds(until deadline: ContinuousClock.Instant) -> Int {
        max(0, Int(remainingSeconds(until: deadline) * 1000))
    }

    private func reportIncompleteSleepHandoff(deviceName: String?, preserveExistingWarning: Bool = false) {
        let name = deviceName?.isEmpty == false ? deviceName! : "the USB device"
        fputs("[usb-bridge] Mac sleep began before USB handoff completed for \(name).\n", stderr)
        updateStatus {
            if preserveExistingWarning && (lastWrittenStatus.state == .guestBusy || lastWrittenStatus.state == .error) {
                return nil
            }
            return USBLiveStatus(
                state: .error,
                detail: "Mac went to sleep before finishing the USB handoff for \(name). Check the drive before unplugging.",
                deviceName: deviceName
            )
        }
    }

    @discardableResult
    private func prepareSleepAndWait() -> Bool {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        let now = ContinuousClock.now
        if !hostSleeping {
            hostSleeping = true
            sleepPrepared = false
            sleepHandoffCompletedCleanly = true
            startupSleepRollbackIncomplete = false
            sleepDeadline = now.advanced(by: .milliseconds(Int(Self.sleepHandoffBudgetSeconds * 1000)))
        } else if sleepDeadline == nil {
            sleepDeadline = now.advanced(by: .milliseconds(Int(Self.sleepHandoffBudgetSeconds * 1000)))
        }
        let deadline = sleepDeadline!
        let alreadyDone = stopped || sleepPrepared
        let cleanSoFar = sleepHandoffCompletedCleanly
        if !alreadyDone {
            sleepAckWaiters.append(sem)
        }
        let writeFD = wakePipeWrite
        lock.unlock()
        if alreadyDone { return cleanSoFar }
        signalWake(writeFD)
        // Share one 20 s deadline across guest eject and helper shutdown so the
        // entire handoff finishes inside USBSleepCoordinator's 22 s wait and
        // macOS's 30 s power acknowledgement limit.
        let waitMs = Self.remainingMilliseconds(until: deadline) + 1000
        let timedOut = sem.wait(timeout: .now() + .milliseconds(max(100, waitMs))) == .timedOut
        if timedOut {
            lock.lock()
            sleepAckWaiters.removeAll { $0 === sem }
            sleepHandoffCompletedCleanly = false
            let activeName = activeSession?.displayName
            lock.unlock()
            reportIncompleteSleepHandoff(deviceName: activeName)
            return false
        }
        lock.lock()
        let completedCleanly = sleepHandoffCompletedCleanly
        lock.unlock()
        return completedCleanly
    }

    private func handleSystemSleep(acknowledge: @escaping () -> Void) {
        _ = prepareSleepAndWait()
        acknowledge()
    }

    private func handleSystemWake() {
        lock.lock()
        hostSleeping = false
        sleepPrepared = false
        sleepHandoffCompletedCleanly = true
        startupSleepRollbackIncomplete = false
        sleepDeadline = nil
        wakeCooldownUntil = ContinuousClock.now.advanced(by: .milliseconds(1500))
        let writeFD = wakePipeWrite
        lock.unlock()
        signalWake(writeFD)
    }

    private func sleepEjectDeadlineOverride() -> ContinuousClock.Instant? {
        guard let deadline = currentSleepDeadline else { return nil }
        let reserveMs = Int(Self.sleepHelperShutdownReserveSeconds * 1000)
        return deadline.advanced(by: .milliseconds(-reserveMs))
    }

    private func isInWakeCooldown() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let cooldown = wakeCooldownUntil else { return false }
        if ContinuousClock.now < cooldown { return true }
        wakeCooldownUntil = nil
        return false
    }

    private func setRetryBackoff(milliseconds: Int) {
        lock.withLock { setRetryBackoffLocked(milliseconds: milliseconds) }
    }

    private func setRetryBackoffLocked(milliseconds: Int) {
        let target = ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
        retryNotBefore = max(retryNotBefore ?? target, target)
    }

    private func isInRetryBackoff() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let deadline = retryNotBefore else { return false }
        if ContinuousClock.now < deadline { return true }
        retryNotBefore = nil
        return false
    }

    private func clearRetryBackoff() {
        lock.lock()
        retryNotBefore = nil
        lock.unlock()
    }

    private func recordAmbiguity(selector: String, selectionId: String?, generation: UInt64) {
        let marker = USBAmbiguityMarker(selector: selector, selectionId: selectionId, generation: generation)
        ambiguousLock = marker
        try? USBPrivateJSONFile.write(marker, to: ambiguityURL)
        if let vmRootPath, !vmRootPath.isEmpty {
            let rootURL = URL(fileURLWithPath: vmRootPath)
            let settings = LauncherSettingsFile.vmSettings(legacy: nil, legacyIsWritable: false, adoptsLegacy: { false }) { rootURL }
            let store = USBDevicePreferenceStore(storage: settings)
            _ = try? store.recordAmbiguousIfMatching(selector: selector, selectionId: selectionId)
        }
    }

    private func isAmbiguityLocked(for control: USBControlPayload, selector: String) -> Bool {
        guard let marker = ambiguousLock, marker.selector == selector else { return false }
        if let markerSel = marker.selectionId, let controlSel = control.selectionId {
            return markerSel == controlSel
        }
        return marker.selectionId == control.selectionId && marker.generation == control.generation
    }

    private func writeStatus(_ status: USBLiveStatus) {
        updateStatus { status }
    }

    private func updateStatus(_ updateLocked: () -> USBLiveStatus?) {
        statusWriteLock.lock()
        defer { statusWriteLock.unlock() }
        let status = lock.withLock {
            let next = updateLocked()
            if let next { lastWrittenStatus = next }
            return next
        }
        if let status { try? USBPrivateJSONFile.write(status, to: statusURL) }
    }

    private func allocateSessionID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextSessionID
        nextSessionID &+= 1
        if nextSessionID == 0 { nextSessionID = 1 }
        return id
    }

    @discardableResult
    private func terminateProcess(_ child: Process, deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(20))) -> Bool {
        var completedCleanly = true
        if child.isRunning {
            child.terminate()
            while child.isRunning && ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if child.isRunning {
                completedCleanly = false
                kill(child.processIdentifier, SIGKILL)
            }
        }
        child.waitUntilExit()
        return completedCleanly
    }

    private func currentActiveSession() -> ActiveSession? {
        lock.lock()
        defer { lock.unlock() }
        return activeSession
    }

    /// Reaps a child that exited on its own while keeping `activeSessionID` active
    /// long enough to drain any final `STATUS:ERROR:...` / `STATUS:DISCONNECTED`
    /// lines before shutting down the status watcher.
    @discardableResult
    private func reapExitedSessionIfNeeded() -> Bool {
        guard let session = currentActiveSession(), !session.handle.isRunning else {
            return false
        }
        session.handle.finishIfExited()
        session.watcher.drainAndStop(timeoutMilliseconds: 500)
        lock.lock()
        if activeSession?.id == session.id {
            activeSession = nil
            activeSessionID = 0
        }
        activeSessionAbsentSince = nil
        let hadPendingEject = session.pendingGuestEject
        lock.unlock()
        if hadPendingEject {
            ejectClient.disconnect()
        }
        setRetryBackoff(milliseconds: 1500)
        return true
    }

    @discardableResult
    private func terminateAndClearActiveSession(
        _ session: ActiveSession,
        deadline: ContinuousClock.Instant? = nil
    ) -> Bool {
        // Invalidate activeSessionID before terminating so late teardown lines
        // from this intentionally stopped session never overwrite the next device's
        // status or retry backoff.
        lock.lock()
        guard let current = activeSession, current.id == session.id else {
            lock.unlock()
            return true
        }
        activeSession = nil
        activeSessionID = 0
        activeSessionAbsentSince = nil
        lock.unlock()

        let defaultDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        let effectiveDeadline = [deadline, currentSleepDeadline, defaultDeadline].compactMap { $0 }.min() ?? defaultDeadline
        let completedCleanly = current.handle.terminateAndReap(deadline: effectiveDeadline)
        current.watcher.drainAndStop(timeoutMilliseconds: 500)
        return completedCleanly
    }

    private func reconcilePendingGuestEjectIfNeeded(for session: ActiveSession) -> PendingEjectResolution {
        lock.lock()
        let isPending = session.pendingGuestEject
        lock.unlock()
        guard isPending else { return .nonePending }

        let result: GuestUSBEjectResult
        if let polled = ejectClient.pollPendingEject(timeoutSeconds: 0.25) {
            result = polled
        } else {
            // The eject socket dropped while an eject was already in flight; re-confirm
            // with the guest before ever showing the drive as Attached again.
            result = ejectClient.eject(
                vid: session.device.vendorId,
                pid: session.device.productId,
                serial: session.device.serialNumber,
                timeoutSeconds: 2.0
            )
        }

        switch result {
        case .ejected:
            lock.lock()
            session.pendingGuestEject = false
            lock.unlock()
            return .ejected
        case .busy(let mount):
            lock.lock()
            let wasPartial = session.partialGuestEjectObserved
            if !wasPartial {
                session.pendingGuestEject = false
            }
            lock.unlock()
            if wasPartial {
                let detail: String
                if let mount {
                    detail = "Some disks on \(session.displayName) were already removed, and files are still open on \(mount) in Omarchy. Close them or reconnect the drive."
                } else {
                    detail = "Some disks on \(session.displayName) were already removed, and Omarchy is still using another partition. Close open files or reconnect the drive."
                }
                writeStatus(USBLiveStatus(state: .guestBusy, detail: detail, deviceName: session.displayName))
                return .unconfirmed
            }
            // Guest refused to unmount, so all block devices remain intact in Omarchy.
            return .restored
        case .pending:
            writeStatus(USBLiveStatus(
                state: .guestBusy,
                detail: "Omarchy is still ejecting \(session.displayName). Waiting for it to finish before continuing.",
                deviceName: session.displayName
            ))
            return .stillPending
        case .partial(let detail):
            // At least one LUN was already removed in-guest; keep pendingGuestEject
            // latched so wake never restores Attached until eject completes cleanly.
            lock.lock()
            session.pendingGuestEject = true
            session.partialGuestEjectObserved = true
            lock.unlock()
            writeStatus(USBLiveStatus(
                state: .guestBusy,
                detail: detail,
                deviceName: session.displayName
            ))
            return .unconfirmed
        case .unavailable(let detail):
            writeStatus(USBLiveStatus(
                state: .guestBusy,
                detail: detail,
                deviceName: session.displayName
            ))
            return .unconfirmed
        }
    }

    /// Stops the currently attached USB session. For USB mass-storage devices,
    /// requires a clean guest flush and unmount over `dev.tryomarchy.usb` unless
    /// `forceWithoutGuestEject` is true (VM already exited).
    @discardableResult
    private func stopActiveChild(
        forceWithoutGuestEject: Bool = false,
        ejectTimeoutSeconds: Double = NativeUSBBridge.liveEjectBudgetSeconds,
        shutdownDeadline: ContinuousClock.Instant? = nil
    ) -> StopChildOutcome {
        if reapExitedSessionIfNeeded() {
            return .stoppedCleanly
        }
        guard let session = currentActiveSession() else {
            return .stoppedCleanly
        }

        if session.isStorage && !forceWithoutGuestEject {
            if ejectTimeoutSeconds <= 0 {
                writeStatus(USBLiveStatus(
                    state: .guestBusy,
                    detail: "Timed out waiting to eject \(session.displayName) inside Omarchy before disconnecting.",
                    deviceName: session.displayName
                ))
                return .guestBusyOrPending
            }
            switch ejectClient.eject(
                vid: session.device.vendorId,
                pid: session.device.productId,
                serial: session.device.serialNumber,
                timeoutSeconds: ejectTimeoutSeconds,
                deadlineOverride: { [weak self] in self?.sleepEjectDeadlineOverride() }
            ) {
            case .ejected:
                lock.lock()
                session.pendingGuestEject = false
                lock.unlock()
            case .busy(let mount):
                lock.lock()
                let wasPartial = session.partialGuestEjectObserved
                if !wasPartial {
                    session.pendingGuestEject = false
                }
                lock.unlock()
                let detail: String
                if wasPartial {
                    if let mount {
                        detail = "Some disks on \(session.displayName) were already removed, and files are still open on \(mount) in Omarchy. Close them or reconnect the drive."
                    } else {
                        detail = "Some disks on \(session.displayName) were already removed, and Omarchy is still using another partition. Close open files or reconnect the drive."
                    }
                } else if let mount {
                    detail = "Files are open on \(mount) in Omarchy. Close them or eject \(session.displayName) inside Omarchy before disconnecting."
                } else {
                    detail = "Omarchy is still using \(session.displayName). Close open files or eject it inside Omarchy before disconnecting."
                }
                writeStatus(USBLiveStatus(state: .guestBusy, detail: detail, deviceName: session.displayName))
                return .guestBusyOrPending
            case .pending:
                lock.lock()
                session.pendingGuestEject = true
                lock.unlock()
                writeStatus(USBLiveStatus(
                    state: .guestBusy,
                    detail: "Omarchy is still ejecting \(session.displayName). Waiting for it to finish before disconnecting.",
                    deviceName: session.displayName
                ))
                return .guestBusyOrPending
            case .partial(let detail):
                lock.lock()
                session.pendingGuestEject = true
                session.partialGuestEjectObserved = true
                lock.unlock()
                writeStatus(USBLiveStatus(state: .guestBusy, detail: detail, deviceName: session.displayName))
                return .guestBusyOrPending
            case .unavailable(let detail):
                // An eject request may already have reached the guest before the
                // socket dropped; require reconfirmation before showing Attached again.
                lock.lock()
                session.pendingGuestEject = true
                lock.unlock()
                writeStatus(USBLiveStatus(state: .guestBusy, detail: detail, deviceName: session.displayName))
                return .guestBusyOrPending
            }
        } else if forceWithoutGuestEject {
            ejectClient.disconnect()
        }

        let completedCleanly = terminateAndClearActiveSession(session, deadline: shutdownDeadline)
        return completedCleanly ? .stoppedCleanly : .stoppedAfterTimeout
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
        guard let sleepListener = USBSleepListener(
            socketPath: sleepSocketURL.path,
            expectedPeerPID: appPID,
            onSleep: { [weak self] in self?.prepareSleepAndWait() ?? true },
            onWake: { [weak self] in self?.handleSystemWake() }
        ) else {
            powerObserver.stop()
            fputs("[usb-bridge] Could not create USB sleep coordination socket; refusing USB forwarding.\n", stderr)
            throw HelperError.io("cannot create USB sleep coordination socket")
        }
        defer {
            sleepListener.stop()
            _ = stopActiveChild(forceWithoutGuestEject: true)
            ejectClient.disconnect()
            writeStatus(.idle)
            lock.lock()
            sleepPrepared = true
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
            ambiguousLock = marker
        }

        writeStatus(.idle)

        while !hasStopped, processAlive() {
            drainWake()
            _ = reapExitedSessionIfNeeded()

            if isHostSleeping {
                lock.lock()
                let alreadyPrepared = sleepPrepared
                let deadline = sleepDeadline ?? ContinuousClock.now.advanced(by: .milliseconds(Int(Self.sleepHandoffBudgetSeconds * 1000)))
                let activeName = activeSession?.displayName
                let startupFailed = startupSleepRollbackIncomplete
                lock.unlock()
                if !alreadyPrepared {
                    let remaining = Self.remainingSeconds(until: deadline)
                    let ejectBudget = min(
                        Self.sleepEjectBudgetSeconds,
                        max(0.0, remaining - Self.sleepHelperShutdownReserveSeconds)
                    )
                    let outcome = stopActiveChild(
                        forceWithoutGuestEject: false,
                        ejectTimeoutSeconds: ejectBudget,
                        shutdownDeadline: deadline
                    )
                    let clean = (outcome == .stoppedCleanly) && !startupFailed
                    if !clean {
                        reportIncompleteSleepHandoff(
                            deviceName: activeName,
                            preserveExistingWarning: outcome == .guestBusyOrPending || startupFailed
                        )
                    }
                    lock.lock()
                    sleepHandoffCompletedCleanly = clean
                    sleepPrepared = true
                    let waiters = sleepAckWaiters
                    sleepAckWaiters.removeAll()
                    lock.unlock()
                    for waiter in waiters { waiter.signal() }
                }
                waitInterruptibly(milliseconds: 500)
                continue
            }

            let control = USBPrivateJSONFile.read(USBControlPayload.self, from: controlURL) ?? .disabled
            if control != currentControl {
                let stillTargetsActive: Bool = {
                    guard let session = currentActiveSession(),
                          control.isEnabled,
                          let raw = control.selector,
                          let parsed = USBPassthroughPolicy.parseWireSelector(raw),
                          !isAmbiguityLocked(for: control, selector: raw) else { return false }
                    return session.device.matchesSavedSelection(parsed)
                }()
                if !stillTargetsActive,
                   stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                if let marker = ambiguousLock,
                   let sel = control.selector {
                    let clearedByDifferentSelector = sel != marker.selector
                    let clearedByExplicitReselection: Bool = {
                        if let markerSel = marker.selectionId, let controlSel = control.selectionId {
                            return markerSel != controlSel
                        }
                        return control.selectionId != nil && marker.selectionId == nil
                    }()
                    if clearedByDifferentSelector || clearedByExplicitReselection {
                        ambiguousLock = nil
                        unlink(ambiguityURL.path)
                    }
                }
                currentControl = control
                blockedUntilReplugGeneration = nil
                discoveredStorageKeys.removeAll()
                activeSessionAbsentSince = nil
                clearRetryBackoff()
            }

            guard control.isEnabled,
                  let rawSelector = control.selector,
                  let desired = USBPassthroughPolicy.parseWireSelector(rawSelector) else {
                if stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                discoveredStorageKeys.removeAll()
                writeStatus(.idle)
                waitInterruptibly(milliseconds: 250)
                continue
            }

            if isAmbiguityLocked(for: control, selector: rawSelector) {
                if stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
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

            guard case .devices(let connected) = HostUSBDevices.enumerate(vmStoragePath: vmRootPath) else {
                // Transient IOKit enumeration failure must never forcibly detach a live session.
                waitInterruptibly(milliseconds: 500)
                continue
            }
            let match = USBPassthroughPolicy.match(desired, from: connected)
            switch match {
            case .ambiguous:
                activeSessionAbsentSince = nil
                if desired.survivesAnyPort {
                    recordAmbiguity(selector: rawSelector, selectionId: control.selectionId, generation: control.generation)
                }
                if stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                writeStatus(USBLiveStatus(
                    state: .ambiguous,
                    detail: "More than one matching USB device is connected. Choose the specific device again.",
                    deviceName: control.name
                ))
                waitInterruptibly(milliseconds: 500)
                continue
            case .blocked(let reason):
                activeSessionAbsentSince = nil
                if stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                writeStatus(USBLiveStatus(state: .blocked, detail: reason, deviceName: control.name))
                waitInterruptibly(milliseconds: 500)
                continue
            case .unsafeLocation:
                activeSessionAbsentSince = nil
                if stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                writeStatus(USBLiveStatus(
                    state: .error,
                    detail: "The saved USB port is invalid. Choose the device again.",
                    deviceName: control.name
                ))
                waitInterruptibly(milliseconds: 500)
                continue
            case .absent:
                // On macOS, a guest USB reset (`libusb_reset_device`) briefly re-enumerates
                // the device in IOKit while the USB server stays alive. Wait out the short
                // reset gap before treating the device as gone; a real unplug exits the server
                // immediately via `reapExitedSessionIfNeeded()`.
                if let session = currentActiveSession(), session.handle.isRunning {
                    let now = ContinuousClock.now
                    if let since = activeSessionAbsentSince {
                        if now < since.advanced(by: .milliseconds(Self.resetAbsentGraceMilliseconds)) {
                            waitInterruptibly(milliseconds: 250)
                            continue
                        }
                    } else {
                        activeSessionAbsentSince = now
                        waitInterruptibly(milliseconds: 250)
                        continue
                    }
                }
                if stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                activeSessionAbsentSince = nil
                blockedUntilReplugGeneration = nil
                discoveredStorageKeys.removeAll()
                clearRetryBackoff()
                writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: control.name))
                waitInterruptibly(milliseconds: 500)
                continue
            case .connected(let matched):
                activeSessionAbsentSince = nil
                if let session = currentActiveSession(), session.handle.isRunning, session.locationId == matched.locationId {
                    switch reconcilePendingGuestEjectIfNeeded(for: session) {
                    case .ejected:
                        // The guest already deleted the block device during the slow eject;
                        // tear down the stale helper session so the next iteration re-attaches cleanly.
                        _ = terminateAndClearActiveSession(session)
                        waitInterruptibly(milliseconds: 250)
                        continue
                    case .stillPending, .unconfirmed:
                        waitInterruptibly(milliseconds: 250)
                        continue
                    case .nonePending, .restored:
                        updateStatus {
                            guard !session.hasTerminalRuntimeStatus,
                                  !session.pendingGuestEject,
                                  lastWrittenStatus.state == .guestBusy else { return nil }
                            return USBLiveStatus(state: .attached, detail: nil, deviceName: session.displayName)
                        }
                        waitInterruptibly(milliseconds: 250)
                        continue
                    }
                }
                if currentActiveSession() != nil,
                   stopActiveChild(forceWithoutGuestEject: false) == .guestBusyOrPending {
                    waitInterruptibly(milliseconds: 2000)
                    continue
                }
                if blockedUntilReplugGeneration == control.generation {
                    waitInterruptibly(milliseconds: 500)
                    continue
                }
                if isInRetryBackoff() {
                    waitInterruptibly(milliseconds: 500)
                    continue
                }
                guard let locationId = matched.locationId else {
                    waitInterruptibly(milliseconds: 500)
                    continue
                }
                let displayName = control.name?.isEmpty == false ? control.name! : matched.displayName
                let treatAsStorage = matched.hasMassStorage || discoveredStorageKeys.contains(DiscoveredStorageKey(device: matched, locationId: locationId))
                if treatAsStorage && !ejectClient.ping(timeoutSeconds: 2.5) {
                    setRetryBackoff(milliseconds: 2500)
                    writeStatus(USBLiveStatus(
                        state: .error,
                        detail: "Waiting for Omarchy’s safe-eject service before attaching USB storage. If Omarchy finished booting, reboot once to update guest integration.",
                        deviceName: displayName
                    ))
                    waitInterruptibly(milliseconds: 500)
                    continue
                }
                attachDevice(
                    matched,
                    desired: desired,
                    locationId: locationId,
                    control: control,
                    displayName: displayName,
                    isStorage: treatAsStorage
                )
            }
        }
    }

    private func attachDevice(
        _ device: USBDeviceIdentity,
        desired: USBDeviceIdentity,
        locationId: Int,
        control: USBControlPayload,
        displayName: String,
        isStorage: Bool
    ) {
        writeStatus(USBLiveStatus(state: .connecting, detail: nil, deviceName: displayName))

        if let serverURL = layout.server {
            let outcome = runUnprivilegedServer(
                serverURL: serverURL,
                device: device,
                desired: desired,
                locationId: locationId,
                displayName: displayName,
                isStorage: isStorage
            )
            switch outcome {
            case .running:
                return
            case .needsHelper:
                break
            case .requiresStorageEject:
                discoveredStorageKeys.insert(DiscoveredStorageKey(device: device, locationId: locationId))
                return
            case .volumeBusy(let msg):
                setRetryBackoff(milliseconds: 5000)
                writeStatus(USBLiveStatus(state: .volumeBusy, detail: msg, deviceName: displayName))
                return
            case .blocked(let msg):
                blockedUntilReplugGeneration = control.generation
                writeStatus(USBLiveStatus(state: .blocked, detail: msg, deviceName: displayName))
                return
            case .busy(let msg):
                setRetryBackoff(milliseconds: 1500)
                writeStatus(USBLiveStatus(state: .busy, detail: msg, deviceName: displayName))
                return
            case .absent:
                setRetryBackoff(milliseconds: 1500)
                writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: displayName))
                return
            case .canceled:
                return
            case .failed(let msg):
                setRetryBackoff(milliseconds: 1500)
                writeStatus(USBLiveStatus(state: .error, detail: msg, deviceName: displayName))
                return
            }
        }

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
            setRetryBackoff(milliseconds: 1500)
            writeStatus(USBLiveStatus(
                state: .needsHelper,
                detail: problem,
                deviceName: displayName
            ))
            return
        }

        let helperOutcome = runPrivilegedClient(
            clientURL: clientURL,
            device: device,
            desired: desired,
            locationId: locationId,
            displayName: displayName,
            isStorage: isStorage
        )
        switch helperOutcome {
        case .running:
            return
        case .requiresStorageEject:
            discoveredStorageKeys.insert(DiscoveredStorageKey(device: device, locationId: locationId))
        case .volumeBusy(let msg):
            setRetryBackoff(milliseconds: 5000)
            writeStatus(USBLiveStatus(state: .volumeBusy, detail: msg, deviceName: displayName))
        case .blocked(let msg):
            blockedUntilReplugGeneration = control.generation
            writeStatus(USBLiveStatus(state: .blocked, detail: msg, deviceName: displayName))
        case .needsHelper:
            setRetryBackoff(milliseconds: 1500)
            writeStatus(USBLiveStatus(
                state: .needsHelper,
                detail: "Approve the USB helper in System Settings → Login Items & Extensions.",
                deviceName: displayName
            ))
        case .busy(let msg):
            setRetryBackoff(milliseconds: 2000)
            writeStatus(USBLiveStatus(state: .busy, detail: msg, deviceName: displayName))
        case .absent:
            setRetryBackoff(milliseconds: 1500)
            writeStatus(USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: displayName))
        case .canceled:
            return
        case .failed(let msg):
            setRetryBackoff(milliseconds: 1500)
            writeStatus(USBLiveStatus(state: .error, detail: msg, deviceName: displayName))
        }
    }

    private enum AttachOutcome {
        case running
        case needsHelper
        case requiresStorageEject
        case volumeBusy(String)
        case blocked(String)
        case busy(String)
        case absent
        case canceled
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

    private func reapChild(
        _ pid: pid_t,
        deadline: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(20))
    ) -> (status: Int32, completedCleanly: Bool) {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) != 0 { return (status, true) }
        kill(pid, SIGTERM)
        var exited = false
        while ContinuousClock.now < deadline {
            if waitpid(pid, &status, WNOHANG) != 0 {
                exited = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if !exited {
            kill(pid, SIGKILL)
            _ = waitpid(pid, &status, 0)
        }
        return (status, exited)
    }

    private static func serialSpec(for device: USBDeviceIdentity, desired: USBDeviceIdentity) -> String? {
        if let serial = USBDeviceIdentity.validSerial(desired.serialNumber) {
            let hex = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
            return "hex:\(hex)"
        }
        if desired.expectsNoSerial { return "none" }
        guard let serial = USBDeviceIdentity.validSerial(device.serialNumber) else { return "none" }
        let hex = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
        return "hex:\(hex)"
    }

    func applyRuntimeStatusLineForTesting(_ line: String, sessionID: UInt64, displayName: String) {
        handleRuntimeStatusLine(line, sessionID: sessionID, displayName: displayName)
    }

    func setActiveSessionIDForTesting(_ sessionID: UInt64) {
        lock.lock()
        activeSessionID = sessionID
        lock.unlock()
    }

    var isInRetryBackoffForTesting: Bool {
        isInRetryBackoff()
    }

    func recordDiscoveredStorageForTesting(device: USBDeviceIdentity, locationId: Int) {
        discoveredStorageKeys.insert(DiscoveredStorageKey(device: device, locationId: locationId))
    }

    func isDiscoveredStorageForTesting(device: USBDeviceIdentity, locationId: Int) -> Bool {
        discoveredStorageKeys.contains(DiscoveredStorageKey(device: device, locationId: locationId))
    }

    func clearDiscoveredStorageForTesting() {
        discoveredStorageKeys.removeAll()
    }

    private func handleRuntimeStatusLine(_ line: String, sessionID: UInt64, displayName: String) {
        let status: USBLiveStatus
        let retryMilliseconds: Int
        if line == "STATUS:DISCONNECTED" {
            status = USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: displayName)
            retryMilliseconds = 1500
        } else if line.hasPrefix("STATUS:ERROR:") {
            let msg = String(line.dropFirst("STATUS:ERROR:".count))
            status = USBLiveStatus(state: .error, detail: msg, deviceName: displayName)
            retryMilliseconds = 2500
        } else if line == "STATUS:BUSY" {
            status = USBLiveStatus(state: .busy, detail: "The USB device is in use by another Mac app.", deviceName: displayName)
            retryMilliseconds = 2000
        } else if line.hasPrefix("STATUS:BLOCKED:") {
            let msg = String(line.dropFirst("STATUS:BLOCKED:".count))
            status = USBLiveStatus(state: .blocked, detail: msg, deviceName: displayName)
            retryMilliseconds = 2500
        } else {
            return
        }

        updateStatus {
            guard sessionID != 0, activeSessionID == sessionID else { return nil }
            activeSession?.hasTerminalRuntimeStatus = true
            setRetryBackoffLocked(milliseconds: retryMilliseconds)
            return status
        }
    }

    private func startupCanceled() -> Bool {
        if hasStopped || isHostSleeping { return true }
        let latest = USBPrivateJSONFile.read(USBControlPayload.self, from: controlURL) ?? .disabled
        return latest != currentControl
    }

    private func runUnprivilegedServer(
        serverURL: URL,
        device: USBDeviceIdentity,
        desired: USBDeviceIdentity,
        locationId: Int,
        displayName: String,
        isStorage: Bool
    ) -> AttachOutcome {
        guard let rawQemuFD = connectQEMUSocket() else {
            return .failed("Could not connect to QEMU’s USB redirection channel.")
        }
        var statusPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&statusPipe) == 0 else {
            Darwin.close(rawQemuFD)
            return .failed("Could not create USB status pipe.")
        }
        _ = fcntl(statusPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(statusPipe[1], F_SETFD, FD_CLOEXEC)
        defer { Darwin.close(statusPipe[0]) }

        guard let qemuFD = moveFDAboveFour(rawQemuFD) else {
            Darwin.close(statusPipe[1])
            return .failed("Could not prepare USB channel descriptor.")
        }
        guard let statusWriteFD = moveFDAboveFour(statusPipe[1]) else {
            Darwin.close(qemuFD)
            return .failed("Could not prepare USB status descriptor.")
        }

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
            "--detach", "0",
            "--allow-storage", isStorage ? "1" : "0",
        ]
        if let spec = Self.serialSpec(for: device, desired: desired) {
            argvStrings += ["--serial", spec]
        }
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

        let (firstLine, canceled, partialBytes) = USBStartupStatusReader.readFirstTerminalLine(
            fd: statusPipe[0],
            stepTimeoutSeconds: 10,
            maxTotalSeconds: 30,
            shouldCancel: { self.startupCanceled() }
        )
        let defaultShutdownDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        let shutdownDeadline = currentSleepDeadline.map { min($0, defaultShutdownDeadline) } ?? defaultShutdownDeadline
        if canceled {
            kill(childPID, SIGTERM)
            let rollbackError = USBStartupStatusReader.drainCancellationError(
                fd: statusPipe[0],
                initialBuffer: partialBytes,
                deadline: shutdownDeadline
            )
            let (_, completedCleanly) = reapChild(childPID, deadline: shutdownDeadline)
            if isHostSleeping && (!completedCleanly || rollbackError != nil) {
                lock.lock()
                startupSleepRollbackIncomplete = true
                lock.unlock()
                if let rollbackError {
                    writeStatus(USBLiveStatus(state: .error, detail: rollbackError, deviceName: displayName))
                } else {
                    reportIncompleteSleepHandoff(deviceName: displayName)
                }
            }
            if let rollbackError { return .failed(rollbackError) }
            return .canceled
        }
        if firstLine == "STATUS:ATTACHED" {
            let sessionID = allocateSessionID()
            lock.lock()
            activeSessionID = sessionID
            lock.unlock()
            writeStatus(USBLiveStatus(state: .attached, detail: nil, deviceName: displayName))
            let watchFD = dup(statusPipe[0])
            let watcher = USBChildStatusWatcher(
                readFD: watchFD,
                onLine: { [weak self] line in
                    self?.handleRuntimeStatusLine(line, sessionID: sessionID, displayName: displayName)
                },
                onEOF: { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.signalWakeLocked()
                    self.lock.unlock()
                }
            )
            lock.lock()
            activeSession = ActiveSession(
                id: sessionID,
                handle: ChildProcessHandle(unprivilegedPID: childPID),
                watcher: watcher,
                device: device,
                displayName: displayName,
                locationId: locationId,
                isStorage: isStorage
            )
            lock.unlock()
            return .running
        }

        var status: Int32 = 0
        let alreadyExited = waitpid(childPID, &status, WNOHANG) != 0
        var rollbackError: String?
        if firstLine == nil {
            if !alreadyExited { kill(childPID, SIGTERM) }
            rollbackError = USBStartupStatusReader.drainCancellationError(
                fd: statusPipe[0],
                initialBuffer: partialBytes,
                deadline: shutdownDeadline
            )
        }
        var completedCleanly = true
        if !alreadyExited {
            let reaped = reapChild(childPID, deadline: shutdownDeadline)
            status = reaped.status
            completedCleanly = reaped.completedCleanly
        }
        if isHostSleeping && (!completedCleanly || rollbackError != nil) {
            lock.lock()
            startupSleepRollbackIncomplete = true
            lock.unlock()
            if let rollbackError {
                writeStatus(USBLiveStatus(state: .error, detail: rollbackError, deviceName: displayName))
            } else {
                reportIncompleteSleepHandoff(deviceName: displayName)
            }
        }
        if let rollbackError { return .failed(rollbackError) }
        return classifyStatus(line: firstLine, exitStatus: WIFEXITED(status) ? WEXITSTATUS(status) : 1)
    }

    private func runPrivilegedClient(
        clientURL: URL,
        device: USBDeviceIdentity,
        desired: USBDeviceIdentity,
        locationId: Int,
        displayName: String,
        isStorage: Bool
    ) -> AttachOutcome {
        let process = Process()
        process.executableURL = clientURL
        let args = [
            "run",
            socketPath,
            String(format: "0x%04x", device.vendorId),
            String(format: "0x%04x", device.productId),
            String(format: "0x%08x", UInt32(truncatingIfNeeded: locationId)),
            "\(qemuPID)",
            "\(appPID)",
            Self.serialSpec(for: device, desired: desired) ?? "",
            vmRootPath ?? "",
            isStorage ? "1" : "0",
        ]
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

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let (firstLine, canceled, partialBytes) = USBStartupStatusReader.readFirstTerminalLine(
            fd: readFD,
            stepTimeoutSeconds: 15,
            maxTotalSeconds: 90,
            shouldCancel: { self.startupCanceled() }
        )
        if !canceled && firstLine == "STATUS:ATTACHED" {
            let sessionID = allocateSessionID()
            lock.lock()
            activeSessionID = sessionID
            lock.unlock()
            writeStatus(USBLiveStatus(state: .attached, detail: nil, deviceName: displayName))
            let watchFD = dup(readFD)
            stdoutPipe.fileHandleForReading.closeFile()
            DispatchQueue.global(qos: .utility).async {
                _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            }
            let watcher = USBChildStatusWatcher(
                readFD: watchFD,
                onLine: { [weak self] line in
                    self?.handleRuntimeStatusLine(line, sessionID: sessionID, displayName: displayName)
                },
                onEOF: { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.signalWakeLocked()
                    self.lock.unlock()
                }
            )
            lock.lock()
            activeSession = ActiveSession(
                id: sessionID,
                handle: ChildProcessHandle(privilegedProcess: process),
                watcher: watcher,
                device: device,
                displayName: displayName,
                locationId: locationId,
                isStorage: isStorage
            )
            lock.unlock()
            return .running
        }

        let defaultShutdownDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        let shutdownDeadline = currentSleepDeadline.map { min($0, defaultShutdownDeadline) } ?? defaultShutdownDeadline
        if canceled {
            // Keep stdout open until the client drains rollback progress/errors
            // within one shared deadline.
            if process.isRunning { process.terminate() }
            let rollbackError = USBStartupStatusReader.drainCancellationError(
                fd: readFD,
                initialBuffer: partialBytes,
                deadline: shutdownDeadline
            )
            let completedCleanly = terminateProcess(process, deadline: shutdownDeadline)
            stdoutPipe.fileHandleForReading.closeFile()
            if isHostSleeping && (!completedCleanly || rollbackError != nil) {
                lock.lock()
                startupSleepRollbackIncomplete = true
                lock.unlock()
                if let rollbackError {
                    writeStatus(USBLiveStatus(state: .error, detail: rollbackError, deviceName: displayName))
                } else {
                    reportIncompleteSleepHandoff(deviceName: displayName)
                }
            }
            if let rollbackError { return .failed(rollbackError) }
            return .canceled
        }

        var rollbackError: String?
        if firstLine == nil {
            if process.isRunning { process.terminate() }
            rollbackError = USBStartupStatusReader.drainCancellationError(
                fd: readFD,
                initialBuffer: partialBytes,
                deadline: shutdownDeadline
            )
        }
        let completedCleanly = terminateProcess(process, deadline: shutdownDeadline)
        stdoutPipe.fileHandleForReading.closeFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: errData.prefix(2_048), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if isHostSleeping && (!completedCleanly || rollbackError != nil) {
            lock.lock()
            startupSleepRollbackIncomplete = true
            lock.unlock()
            if let rollbackError {
                writeStatus(USBLiveStatus(state: .error, detail: rollbackError, deviceName: displayName))
            } else {
                reportIncompleteSleepHandoff(deviceName: displayName)
            }
        }
        if let rollbackError {
            return .failed(rollbackError)
        }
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

    private func classifyStatus(line: String?, exitStatus: Int32) -> AttachOutcome {
        if let line {
            if line == "STATUS:NEEDS_HELPER" { return .needsHelper }
            if line == "STATUS:REQUIRES_STORAGE_EJECT" { return .requiresStorageEject }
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
        case 78: return .requiresStorageEject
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

private func WIFEXITED(_ status: Int32) -> Bool {
    (status & 0x7f) == 0
}

private func WEXITSTATUS(_ status: Int32) -> Int32 {
    (status >> 8) & 0xff
}
