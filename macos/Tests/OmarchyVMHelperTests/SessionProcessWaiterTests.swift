import Darwin
import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Session process waiter")
struct SessionProcessWaiterTests {
    private static let helper = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/debug/omarchy-vm-helper")

    private static func spawnChild(_ path: String, arguments: [String] = []) throws -> pid_t {
        var pid: pid_t = 0
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw HelperError.io("posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        guard posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
            throw HelperError.io("posix_spawn_file_actions_addopen failed")
        }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw HelperError.io("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        var emptyMask = sigset_t()
        var defaultSignals = sigset_t()
        sigemptyset(&emptyMask)
        sigfillset(&defaultSignals)
        let flags = Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setsigmask(&attributes, &emptyMask) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0 else {
            throw HelperError.io("posix_spawnattr setup failed")
        }

        let argvStrings = [path] + arguments
        let cStrings = argvStrings.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var argv: [UnsafeMutablePointer<CChar>?] = cStrings + [nil]
        let status = posix_spawn(&pid, path, &fileActions, &attributes, &argv, environ)
        guard status == 0 else {
            throw HelperError.io("posix_spawn failed: \(String(cString: strerror(status)))")
        }
        return pid
    }

    private static func reap(_ pid: pid_t, terminateFirst: Bool = false) {
        if terminateFirst {
            kill(pid, SIGKILL)
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }

    private static func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-waiter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func directoryIdentity(_ url: URL) throws -> SessionProcessWaiter.DirectoryIdentity {
        var info = stat()
        guard fstatat(AT_FDCWD, url.path, &info, 0) == 0 else {
            throw HelperError.io("stat failed for \(url.path)")
        }
        return .init(device: info.st_dev, inode: info.st_ino)
    }

    private static func runAfter(_ delay: TimeInterval, _ action: @escaping () -> Void) {
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: delay)
            action()
        }
    }

    @Test("argument parsing validates flags, deduplicates PIDs, and rejects invalid inputs")
    func parsesArguments() {
        let parsed = SessionProcessWaiter.parseArguments([
            "--timeout-ms", "2000",
            "--network-dir", "/private/tmp/omarchy-network.abcdef",
            "--network-dir-id", "16777220:42",
            "100", "200", "100",
        ])
        #expect(parsed == SessionProcessWaiter.Options(
            pids: [100, 200],
            networkDirectory: "/private/tmp/omarchy-network.abcdef",
            networkDirectoryIdentity: .init(device: 16777220, inode: 42),
            timeoutMilliseconds: 2000
        ))

        let invalid: [[String]] = [
            [],
            ["--timeout-ms", "0", "100"],
            ["--timeout-ms", "-5", "100"],
            ["--timeout-ms", "3600001", "100"],
            ["--timeout-ms", "100", "--timeout-ms", "200", "100"],
            ["--timeout-ms"],
            ["--network-dir", "relative/path", "100"],
            ["--network-dir", "/tmp/bad\npath", "100"],
            ["--network-dir", "/tmp/a", "--network-dir", "/tmp/b", "100"],
            ["--network-dir"],
            ["--network-dir-id", "1:2", "100"],
            ["--network-dir", "/tmp/a", "--network-dir-id", "bad", "100"],
            ["--network-dir", "/tmp/a", "--network-dir-id", "-1:2", "100"],
            ["--network-dir", "/tmp/a", "--network-dir-id", "1:2", "--network-dir-id", "3:4", "100"],
            ["--network-dir", "/tmp/a", "--network-dir-id"],
            ["--unknown", "100"],
            ["0"],
            ["1"],
            ["-42"],
            ["\(getpid())"],
            ["abc"],
        ]
        for arguments in invalid {
            #expect(SessionProcessWaiter.parseArguments(arguments) == nil)
        }
    }

    @Test("timeout budget stays monotonic across intermediate wakeups and caps fallback polls")
    func computesMonotonicTimeoutBudget() {
        let poll = SessionProcessWaiter.fallbackPollIntervalNanoseconds
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: nil, now: 1_000, needsNetworkPollFallback: false) == nil)
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: nil, now: 1_000, needsNetworkPollFallback: true) == poll)

        let deadline: UInt64 = 1_000_000_000 + 240_000_000
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: deadline, now: 1_000_000_000, needsNetworkPollFallback: false) == 240_000_000)
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: deadline, now: 1_180_000_000, needsNetworkPollFallback: false) == 60_000_000)
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: deadline, now: deadline, needsNetworkPollFallback: false) == 0)
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: deadline, now: deadline + 50, needsNetworkPollFallback: true) == 0)
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: 1_000_000_000 + 600_000_000, now: 1_000_000_000, needsNetworkPollFallback: true) == poll)
        #expect(SessionProcessWaiter.nextWaitNanoseconds(deadline: 1_000_000_000 + 100_000_000, now: 1_000_000_000, needsNetworkPollFallback: true) == 100_000_000)
    }

    @Test("wakes promptly when a watched child exits")
    func wakesOnChildExit() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        Self.runAfter(0.06) {
            kill(child, SIGTERM)
        }

        let result = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(result.event == .processExited(child))
        #expect(result.networkWatchMode == .none)
        #expect(result.pollWakeups == 0)
    }

    @Test("detects an already-exited zombie child immediately")
    func detectsZombieImmediately() throws {
        let child = try Self.spawnChild("/usr/bin/true")
        defer { Self.reap(child) }

        let deadline = ContinuousClock.now + .seconds(10)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        while ContinuousClock.now < deadline {
            let bytes = withUnsafeMutablePointer(to: &info) {
                proc_pidinfo(child, PROC_PIDTBSDINFO, 0, $0, size)
            }
            if bytes != size || info.pbi_status == 5 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }

        let event = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(event == .processExited(child))
    }

    @Test("treats a process owned by a different parent as exited")
    func detectsUnrelatedParent() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        let event = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 15_000),
            expectedParentPID: 1,
            watchParentExit: false
        )
        #expect(event == .processExited(child))
    }

    @Test("returns timedOut when watched children remain alive")
    func timesOutWhenAlive() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        let started = ContinuousClock.now
        let event = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 120),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        let elapsed = ContinuousClock.now - started
        #expect(event == .timedOut)
        #expect(elapsed >= .milliseconds(90))
    }

    @Test("wakes when any one of multiple watched children exits")
    func wakesOnAnyChildExit() throws {
        let first = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        let second = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer {
            Self.reap(first, terminateFirst: true)
            Self.reap(second, terminateFirst: true)
        }

        Self.runAfter(0.06) {
            kill(second, SIGTERM)
        }

        let event = try SessionProcessWaiter.wait(
            options: .init(pids: [first, second], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(event == .processExited(second))
    }

    @Test("vnode watch detects failed, done, replacement, removal, and EACCES falls back to polling")
    func watchesNetworkDirectoryViaVnode() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        let dir = try Self.makeTempDirectory()
        defer {
            chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        let identity = try Self.directoryIdentity(dir)

        // Repeated unrelated writes wake EVFILT_VNODE internally without ending the wait early.
        let writesDone = DispatchGroup()
        writesDone.enter()
        Self.runAfter(0.04) {
            defer { writesDone.leave() }
            for step in 1...3 {
                try? Data("\(step) up\n".utf8).write(to: dir.appendingPathComponent("link-state"), options: .atomic)
                Thread.sleep(forTimeInterval: 0.04)
            }
        }
        let unrelatedStart = ContinuousClock.now
        let ignoredResult = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 240),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        let unrelatedElapsed = ContinuousClock.now - unrelatedStart
        writesDone.wait()
        #expect(ignoredResult.event == .timedOut)
        #expect(ignoredResult.networkWatchMode == .vnode)
        #expect(ignoredResult.vnodeWakeups >= 1)
        #expect(ignoredResult.pollWakeups == 0)
        #expect(unrelatedElapsed >= .milliseconds(200))

        // Marker creation wakes through EVFILT_VNODE with zero polling ticks.
        for marker in ["failed", "done"] {
            Self.runAfter(0.04) {
                try? Data("\(marker)\n".utf8).write(to: dir.appendingPathComponent(marker))
            }
            let result = try SessionProcessWaiter.waitDetailed(
                options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 15_000),
                expectedParentPID: getpid(),
                watchParentExit: false
            )
            #expect(result.event == .networkChanged)
            #expect(result.networkWatchMode == .vnode)
            #expect(result.pollWakeups == 0)
            try FileManager.default.removeItem(at: dir.appendingPathComponent(marker))
        }

        // Without read permission (0311, mirroring EACCES on a root-owned 0711 session dir),
        // open(O_EVTONLY) fails with EACCES and the polling fallback detects markers.
        #expect(chmod(dir.path, 0o311) == 0)
        let probeFD = open(dir.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let probeErrno = errno
        if probeFD >= 0 { close(probeFD) }
        #expect(probeFD < 0)
        #expect(probeErrno == EACCES)
        Self.runAfter(0.04) {
            try? Data("failed\n".utf8).write(to: dir.appendingPathComponent("failed"))
        }
        let restrictedResult = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(restrictedResult.event == .networkChanged)
        #expect(restrictedResult.networkWatchMode == .pollingFallback)
        #expect(restrictedResult.pollWakeups >= 1)
        #expect(chmod(dir.path, 0o700) == 0)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("failed"))

        // Replacing the directory at the same path wakes via vnode and mismatches the saved identity.
        let movedAside = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + "-old")
        defer { try? FileManager.default.removeItem(at: movedAside) }
        let replaceDone = DispatchGroup()
        replaceDone.enter()
        Self.runAfter(0.04) {
            defer { replaceDone.leave() }
            try? FileManager.default.moveItem(at: dir, to: movedAside)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let replacedResult = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(replacedResult.event == .networkChanged)
        #expect(replacedResult.networkWatchMode == .vnode)
        #expect(replacedResult.pollWakeups == 0)
        replaceDone.wait()

        // Passing the original identity against the replacement directory fails immediately across waits.
        let staleIdentityEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(staleIdentityEvent == .networkChanged)

        // Removing the replacement directory wakes via vnode, and an already-missing directory returns immediately.
        let replacementIdentity = try Self.directoryIdentity(dir)
        Self.runAfter(0.04) {
            try? FileManager.default.removeItem(at: dir)
        }
        let removedResult = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: replacementIdentity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(removedResult.event == .networkChanged)
        #expect(removedResult.networkWatchMode == .vnode)
        #expect(removedResult.pollWakeups == 0)

        let missingEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: replacementIdentity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(missingEvent == .networkChanged)
    }

    @Test("polling fallback detects markers and directory replacement by saved identity")
    func pollingFallbackDetectsChanges() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        let dir = try Self.makeTempDirectory()
        let movedAside = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + "-moved")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: movedAside)
        }
        let identity = try Self.directoryIdentity(dir)

        Self.runAfter(0.05) {
            try? Data("done\n".utf8).write(to: dir.appendingPathComponent("done"))
        }
        let doneResult = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false,
            allowVnodeWatch: false
        )
        #expect(doneResult.event == .networkChanged)
        #expect(doneResult.networkWatchMode == .pollingFallback)
        #expect(doneResult.pollWakeups >= 1)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("done"))

        let replaceDone = DispatchGroup()
        replaceDone.enter()
        Self.runAfter(0.05) {
            defer { replaceDone.leave() }
            try? FileManager.default.moveItem(at: dir, to: movedAside)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let replaceResult = try SessionProcessWaiter.waitDetailed(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 15_000),
            expectedParentPID: getpid(),
            watchParentExit: false,
            allowVnodeWatch: false
        )
        replaceDone.wait()
        #expect(replaceResult.event == .networkChanged)
        #expect(replaceResult.networkWatchMode == .pollingFallback)
        #expect(replaceResult.pollWakeups >= 1)
    }

    @Test("exits when parent dies unexpectedly")
    func exitsWhenParentIsKilled() throws {
        try #require(FileManager.default.isExecutableFile(atPath: Self.helper.path))
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidsFile = dir.appendingPathComponent("pids")
        let script = """
        /bin/sleep 30 &
        child=$!
        "\(Self.helper.path)" --wait-for-session-event "$child" &
        waiter=$!
        printf '%s %s\\n' "$child" "$waiter" >"\(pidsFile.path)"
        exec /bin/sleep 30
        """
        var shell = try Self.spawnChild("/bin/bash", arguments: ["-c", script])
        var childPID: pid_t = 0
        var waiterPID: pid_t = 0
        defer {
            if shell > 1 { Self.reap(shell, terminateFirst: true) }
            if childPID > 1 { kill(childPID, SIGKILL) }
            if waiterPID > 1 { kill(waiterPID, SIGKILL) }
        }

        let parseDeadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < parseDeadline {
            if let text = try? String(contentsOf: pidsFile, encoding: .utf8),
               text.hasSuffix("\n") {
                let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
                if parts.count == 2, let c = pid_t(parts[0]), let w = pid_t(parts[1]) {
                    childPID = c
                    waiterPID = w
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        try #require(childPID > 1 && waiterPID > 1)
        Thread.sleep(forTimeInterval: 0.1)
        #expect(kill(waiterPID, 0) == 0)
        Self.reap(shell, terminateFirst: true)
        shell = 0

        let exitDeadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < exitDeadline {
            if kill(waiterPID, 0) != 0 && errno == ESRCH {
                waiterPID = 0
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(waiterPID == 0)
    }
}
