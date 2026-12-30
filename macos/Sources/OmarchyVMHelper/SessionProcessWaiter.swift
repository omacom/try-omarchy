import Darwin
import Foundation

enum SessionProcessWaiter {
    struct DirectoryIdentity: Equatable {
        let device: dev_t
        let inode: UInt64

        static func parse(_ text: String) -> Self? {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  !parts[0].isEmpty,
                  !parts[1].isEmpty,
                  parts[0].allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  parts[1].allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let rawDevice = Int64(parts[0]),
                  let device = dev_t(exactly: rawDevice),
                  let inode = UInt64(parts[1]) else {
                return nil
            }
            return Self(device: device, inode: inode)
        }
    }

    struct Options: Equatable {
        let pids: [pid_t]
        let networkDirectory: String?
        let networkDirectoryIdentity: DirectoryIdentity?
        let timeoutMilliseconds: Int?
    }

    enum Event: Equatable {
        case processExited(pid_t)
        case networkChanged
        case parentExited
        case timedOut
    }

    enum NetworkWatchMode: Equatable {
        case none
        case vnode
        case pollingFallback
    }

    struct WaitResult: Equatable {
        let event: Event
        let networkWatchMode: NetworkWatchMode
        let vnodeWakeups: Int
        let pollWakeups: Int
    }

    static let timeoutExitCode: Int32 = 2
    static let networkChangedExitCode: Int32 = 3
    private static let maximumTimeoutMilliseconds = 3_600_000
    static let fallbackPollIntervalNanoseconds: UInt64 = 250_000_000
    // SZOMB in XNU <sys/proc.h>, not imported into userland Swift.
    private static let zombieProcessStatus: UInt32 = 5

    static func nextWaitNanoseconds(
        deadline: UInt64?,
        now: UInt64,
        needsNetworkPollFallback: Bool
    ) -> UInt64? {
        var waitNanoseconds: UInt64?
        if let deadline {
            if now >= deadline {
                return 0
            }
            waitNanoseconds = deadline - now
        }
        if needsNetworkPollFallback {
            waitNanoseconds = min(waitNanoseconds ?? fallbackPollIntervalNanoseconds, fallbackPollIntervalNanoseconds)
        }
        return waitNanoseconds
    }

    static func parseArguments(_ arguments: [String]) -> Options? {
        var index = 0
        var networkDirectory: String?
        var networkDirectoryIdentity: DirectoryIdentity?
        var timeoutMilliseconds: Int?
        var pids: [pid_t] = []
        var seen: Set<pid_t> = []
        let selfPID = getpid()

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--timeout-ms":
                guard timeoutMilliseconds == nil,
                      index + 1 < arguments.count,
                      let parsed = Int(arguments[index + 1]),
                      parsed > 0,
                      parsed <= maximumTimeoutMilliseconds else {
                    return nil
                }
                timeoutMilliseconds = parsed
                index += 2
            case "--network-dir":
                guard networkDirectory == nil, index + 1 < arguments.count else {
                    return nil
                }
                let path = arguments[index + 1]
                guard path.hasPrefix("/"),
                      !path.utf8.contains(0),
                      !path.contains("\n"),
                      !path.contains("\r") else {
                    return nil
                }
                networkDirectory = path
                index += 2
            case "--network-dir-id":
                guard networkDirectoryIdentity == nil,
                      index + 1 < arguments.count,
                      let parsed = DirectoryIdentity.parse(arguments[index + 1]) else {
                    return nil
                }
                networkDirectoryIdentity = parsed
                index += 2
            default:
                guard !argument.hasPrefix("-"),
                      let pid = pid_t(argument),
                      pid > 1,
                      pid != selfPID else {
                    return nil
                }
                if seen.insert(pid).inserted {
                    pids.append(pid)
                }
                index += 1
            }
        }

        guard !pids.isEmpty else { return nil }
        if networkDirectoryIdentity != nil && networkDirectory == nil {
            return nil
        }
        return Options(
            pids: pids,
            networkDirectory: networkDirectory,
            networkDirectoryIdentity: networkDirectoryIdentity,
            timeoutMilliseconds: timeoutMilliseconds
        )
    }

    static func wait(
        options: Options,
        expectedParentPID: pid_t? = nil,
        watchParentExit: Bool = true,
        allowVnodeWatch: Bool = true
    ) throws -> Event {
        try waitDetailed(
            options: options,
            expectedParentPID: expectedParentPID,
            watchParentExit: watchParentExit,
            allowVnodeWatch: allowVnodeWatch
        ).event
    }

    static func waitDetailed(
        options: Options,
        expectedParentPID: pid_t? = nil,
        watchParentExit: Bool = true,
        allowVnodeWatch: Bool = true
    ) throws -> WaitResult {
        let queue = kqueue()
        guard queue >= 0 else {
            throw HelperError.io("cannot create session event queue: \(String(cString: strerror(errno)))")
        }
        defer { close(queue) }

        let parentPID = getppid()
        if watchParentExit {
            guard parentPID > 1 else {
                return WaitResult(event: .parentExited, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
            }
            if try !registerProcessExit(parentPID, on: queue) {
                return WaitResult(event: .parentExited, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
            }
            guard getppid() == parentPID else {
                return WaitResult(event: .parentExited, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
            }
        }

        let watchedPIDSet = Set(options.pids)
        for pid in options.pids {
            if !(watchParentExit && pid == parentPID) {
                if try !registerProcessExit(pid, on: queue) {
                    return WaitResult(event: .processExited(pid), networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
                }
            }
            if let expectedParentPID, try !isLiveChild(pid, of: expectedParentPID) {
                return WaitResult(event: .processExited(pid), networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
            }
        }

        var networkDescriptor: Int32 = -1
        var networkIdentity = options.networkDirectoryIdentity
        var networkWatchMode: NetworkWatchMode = .none
        defer {
            if networkDescriptor >= 0 {
                close(networkDescriptor)
            }
        }

        if let networkDirectory = options.networkDirectory {
            if networkSessionEnded(at: networkDirectory, expectedIdentity: networkIdentity) {
                return WaitResult(event: .networkChanged, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
            }
            if allowVnodeWatch {
                let fd = open(networkDirectory, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0 {
                    var info = stat()
                    if fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                        let openedIdentity = DirectoryIdentity(device: info.st_dev, inode: info.st_ino)
                        if let expected = networkIdentity, expected != openedIdentity {
                            close(fd)
                            return WaitResult(event: .networkChanged, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
                        }
                        if registerDirectoryWatch(fd, on: queue) {
                            networkDescriptor = fd
                            networkIdentity = openedIdentity
                            networkWatchMode = .vnode
                        } else {
                            close(fd)
                            networkWatchMode = .pollingFallback
                        }
                    } else {
                        close(fd)
                        return WaitResult(event: .networkChanged, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
                    }
                } else if errno == ENOENT || errno == ENOTDIR {
                    return WaitResult(event: .networkChanged, networkWatchMode: .none, vnodeWakeups: 0, pollWakeups: 0)
                } else {
                    networkWatchMode = .pollingFallback
                }
            } else {
                networkWatchMode = .pollingFallback
            }
            if networkSessionEnded(at: networkDirectory, expectedIdentity: networkIdentity) {
                return WaitResult(event: .networkChanged, networkWatchMode: networkWatchMode, vnodeWakeups: 0, pollWakeups: 0)
            }
        }

        let deadline = options.timeoutMilliseconds.map {
            DispatchTime.now().uptimeNanoseconds + UInt64($0) * 1_000_000
        }
        let needsNetworkPollFallback = networkWatchMode == .pollingFallback
        var vnodeWakeups = 0
        var pollWakeups = 0
        var events = [kevent64_s](repeating: kevent64_s(), count: 16)

        while true {
            var timeout = timespec()
            var hasTimeout = false
            let now = DispatchTime.now().uptimeNanoseconds
            if let waitNanoseconds = nextWaitNanoseconds(
                deadline: deadline,
                now: now,
                needsNetworkPollFallback: needsNetworkPollFallback
            ) {
                if waitNanoseconds == 0 {
                    if let networkDirectory = options.networkDirectory,
                       networkSessionEnded(at: networkDirectory, expectedIdentity: networkIdentity) {
                        return WaitResult(event: .networkChanged, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                    }
                    return WaitResult(event: .timedOut, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                }
                timeout = timespec(
                    tv_sec: Int(waitNanoseconds / 1_000_000_000),
                    tv_nsec: Int(waitNanoseconds % 1_000_000_000)
                )
                hasTimeout = true
            }

            let count: Int32 = events.withUnsafeMutableBufferPointer { buffer in
                if hasTimeout {
                    return withUnsafePointer(to: &timeout) { timeoutPointer in
                        kevent64(queue, nil, 0, buffer.baseAddress, Int32(buffer.count), 0, timeoutPointer)
                    }
                }
                return kevent64(queue, nil, 0, buffer.baseAddress, Int32(buffer.count), 0, nil)
            }

            if count < 0 {
                if errno == EINTR { continue }
                throw HelperError.io("session event wait failed: \(String(cString: strerror(errno)))")
            }

            if count == 0 {
                if needsNetworkPollFallback {
                    pollWakeups += 1
                }
                if let networkDirectory = options.networkDirectory,
                   networkSessionEnded(at: networkDirectory, expectedIdentity: networkIdentity) {
                    return WaitResult(event: .networkChanged, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                }
                if let deadline, DispatchTime.now().uptimeNanoseconds >= deadline {
                    return WaitResult(event: .timedOut, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                }
                continue
            }

            for index in 0..<Int(count) {
                let event = events[index]
                if event.filter == Int16(EVFILT_PROC) {
                    let pid = pid_t(event.ident)
                    if watchParentExit, pid == parentPID, !watchedPIDSet.contains(pid) {
                        return WaitResult(event: .parentExited, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                    }
                    return WaitResult(event: .processExited(pid), networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                }
                if event.filter == Int16(EVFILT_VNODE) {
                    vnodeWakeups += 1
                    let revoked = UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)
                    if (event.fflags & revoked) != 0 {
                        return WaitResult(event: .networkChanged, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                    }
                    if let networkDirectory = options.networkDirectory,
                       networkSessionEnded(at: networkDirectory, expectedIdentity: networkIdentity) {
                        return WaitResult(event: .networkChanged, networkWatchMode: networkWatchMode, vnodeWakeups: vnodeWakeups, pollWakeups: pollWakeups)
                    }
                }
            }
        }
    }

    private static func registerProcessExit(_ pid: pid_t, on queue: Int32) throws -> Bool {
        var change = kevent64_s(
            ident: UInt64(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT | EV_RECEIPT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: 0,
            ext: (0, 0)
        )
        var receipt = kevent64_s()
        var result: Int32
        repeat {
            result = kevent64(queue, &change, 1, &receipt, 1, 0, nil)
        } while result < 0 && errno == EINTR
        guard result == 1 else {
            throw HelperError.io("cannot watch process \(pid): \(String(cString: strerror(errno)))")
        }
        if receipt.data == 0 {
            return true
        }
        if receipt.data == Int64(ESRCH) {
            return false
        }
        throw HelperError.io("cannot watch process \(pid): \(String(cString: strerror(Int32(receipt.data))))")
    }

    private static func registerDirectoryWatch(_ descriptor: Int32, on queue: Int32) -> Bool {
        var change = kevent64_s(
            ident: UInt64(descriptor),
            filter: Int16(EVFILT_VNODE),
            flags: UInt16(EV_ADD | EV_CLEAR | EV_RECEIPT),
            fflags: UInt32(NOTE_WRITE | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE),
            data: 0,
            udata: 0,
            ext: (0, 0)
        )
        var receipt = kevent64_s()
        var result: Int32
        repeat {
            result = kevent64(queue, &change, 1, &receipt, 1, 0, nil)
        } while result < 0 && errno == EINTR
        return result == 1 && receipt.data == 0
    }

    private static func isLiveChild(_ pid: pid_t, of expectedParentPID: pid_t) throws -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        var bytes: Int32 = 0
        var lastError: Int32 = 0
        while true {
            errno = 0
            bytes = withUnsafeMutablePointer(to: &info) {
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size)
            }
            lastError = errno
            if bytes == size {
                return info.pbi_status != zombieProcessStatus && info.pbi_ppid == UInt32(expectedParentPID)
            }
            if lastError == EINTR {
                continue
            }
            if lastError == ESRCH {
                return false
            }
            let detail = lastError != 0 ? String(cString: strerror(lastError)) : "short read"
            throw HelperError.io("cannot inspect process \(pid): \(detail)")
        }
    }

    private static func networkSessionEnded(
        at directory: String,
        expectedIdentity: DirectoryIdentity?
    ) -> Bool {
        var directoryInfo = stat()
        guard fstatat(AT_FDCWD, directory, &directoryInfo, 0) == 0,
              (directoryInfo.st_mode & S_IFMT) == S_IFDIR else {
            return true
        }
        if let expectedIdentity,
           directoryInfo.st_dev != expectedIdentity.device || directoryInfo.st_ino != expectedIdentity.inode {
            return true
        }
        for marker in ["failed", "done"] {
            var markerInfo = stat()
            if fstatat(AT_FDCWD, "\(directory)/\(marker)", &markerInfo, 0) == 0,
               (markerInfo.st_mode & S_IFMT) == S_IFREG {
                return true
            }
        }
        return false
    }
}
