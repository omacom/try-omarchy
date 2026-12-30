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
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw HelperError.io("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        var emptyMask = sigset_t()
        var defaultSignals = sigset_t()
        sigemptyset(&emptyMask)
        sigfillset(&defaultSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)

        let argvStrings = [path] + arguments
        let cStrings = argvStrings.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var argv: [UnsafeMutablePointer<CChar>?] = cStrings + [nil]
        let status = posix_spawn(&pid, path, nil, &attributes, &argv, environ)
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

    @Test("wakes promptly when a watched child exits")
    func wakesOnChildExit() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            kill(child, SIGTERM)
        }

        let started = ContinuousClock.now
        let event = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 5000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        let elapsed = ContinuousClock.now - started
        #expect(event == .processExited(child))
        #expect(elapsed < .seconds(2))
    }

    @Test("detects an already-exited zombie child immediately")
    func detectsZombieImmediately() throws {
        let child = try Self.spawnChild("/usr/bin/true")
        defer { Self.reap(child) }

        let deadline = ContinuousClock.now + .seconds(2)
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
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 5000),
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
            options: .init(pids: [child], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 5000),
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
        #expect(elapsed < .seconds(2))
    }

    @Test("wakes when any one of multiple watched children exits")
    func wakesOnAnyChildExit() throws {
        let first = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        let second = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer {
            Self.reap(first, terminateFirst: true)
            Self.reap(second, terminateFirst: true)
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            kill(second, SIGTERM)
        }

        let event = try SessionProcessWaiter.wait(
            options: .init(pids: [first, second], networkDirectory: nil, networkDirectoryIdentity: nil, timeoutMilliseconds: 5000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(event == .processExited(second))
    }

    @Test("vnode watch detects failed, done, replacement, removal, and traversal-only markers faster than fallback polling")
    func watchesNetworkDirectoryViaVnode() throws {
        let child = try Self.spawnChild("/bin/sleep", arguments: ["30"])
        defer { Self.reap(child, terminateFirst: true) }

        let dir = try Self.makeTempDirectory()
        defer {
            chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        let identity = try Self.directoryIdentity(dir)

        // Repeated unrelated writes must neither end the wait early nor reset the timeout.
        for delay in [0.04, 0.10, 0.18] {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                try? Data("1 up\n".utf8).write(to: dir.appendingPathComponent("link-state"), options: .atomic)
            }
        }
        let unrelatedStart = ContinuousClock.now
        let ignoredEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 240),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        let unrelatedElapsed = ContinuousClock.now - unrelatedStart
        #expect(ignoredEvent == .timedOut)
        #expect(unrelatedElapsed >= .milliseconds(200))
        #expect(unrelatedElapsed < .milliseconds(340))

        // Marker creation must wake via EVFILT_VNODE well under the 250 ms fallback poll period.
        for marker in ["failed", "done"] {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
                try? Data("\(marker)\n".utf8).write(to: dir.appendingPathComponent(marker))
            }
            let started = ContinuousClock.now
            let event = try SessionProcessWaiter.wait(
                options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 5000),
                expectedParentPID: getpid(),
                watchParentExit: false
            )
            let elapsed = ContinuousClock.now - started
            #expect(event == .networkChanged)
            #expect(elapsed < .milliseconds(200))
            try FileManager.default.removeItem(at: dir.appendingPathComponent(marker))
        }

        // Without read permission (0311, mirroring EACCES on a root-owned 0711 session dir),
        // open(O_EVTONLY) fails with EACCES and the 250 ms polling fallback detects markers.
        #expect(chmod(dir.path, 0o311) == 0)
        #expect(open(dir.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) < 0)
        #expect(errno == EACCES)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
            try? Data("failed\n".utf8).write(to: dir.appendingPathComponent("failed"))
        }
        let restrictedStart = ContinuousClock.now
        let restrictedEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 2000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        let restrictedElapsed = ContinuousClock.now - restrictedStart
        #expect(restrictedEvent == .networkChanged)
        #expect(restrictedElapsed >= .milliseconds(180))
        #expect(restrictedElapsed < .milliseconds(1000))
        #expect(chmod(dir.path, 0o700) == 0)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("failed"))

        // Replacing the directory at the same path wakes via vnode and mismatches the saved identity.
        let movedAside = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + "-old")
        defer { try? FileManager.default.removeItem(at: movedAside) }
        let replaceDone = DispatchGroup()
        replaceDone.enter()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
            defer { replaceDone.leave() }
            try? FileManager.default.moveItem(at: dir, to: movedAside)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let replaceStart = ContinuousClock.now
        let replacedEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 5000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(replacedEvent == .networkChanged)
        #expect(ContinuousClock.now - replaceStart < .milliseconds(200))
        replaceDone.wait()

        // Passing the original identity against the replacement directory fails immediately across waits.
        let staleIdentityEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 5000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(staleIdentityEvent == .networkChanged)

        // Removing the replacement directory wakes via vnode, and an already-missing directory returns immediately.
        let replacementIdentity = try Self.directoryIdentity(dir)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
            try? FileManager.default.removeItem(at: dir)
        }
        let removedEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: replacementIdentity, timeoutMilliseconds: 5000),
            expectedParentPID: getpid(),
            watchParentExit: false
        )
        #expect(removedEvent == .networkChanged)

        let missingEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: replacementIdentity, timeoutMilliseconds: 5000),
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

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            try? Data("done\n".utf8).write(to: dir.appendingPathComponent("done"))
        }
        let doneEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 2000),
            expectedParentPID: getpid(),
            watchParentExit: false,
            allowVnodeWatch: false
        )
        #expect(doneEvent == .networkChanged)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("done"))

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            try? FileManager.default.moveItem(at: dir, to: movedAside)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let replaceEvent = try SessionProcessWaiter.wait(
            options: .init(pids: [child], networkDirectory: dir.path, networkDirectoryIdentity: identity, timeoutMilliseconds: 2000),
            expectedParentPID: getpid(),
            watchParentExit: false,
            allowVnodeWatch: false
        )
        #expect(replaceEvent == .networkChanged)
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
        /bin/sleep 30
        """
        let shell = try Self.spawnChild("/bin/bash", arguments: ["-c", script])
        var childPID: pid_t = 0
        var waiterPID: pid_t = 0
        defer {
            Self.reap(shell, terminateFirst: true)
            if childPID > 1 { kill(childPID, SIGKILL) }
            if waiterPID > 1 { kill(waiterPID, SIGKILL) }
        }

        let parseDeadline = ContinuousClock.now + .seconds(3)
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
        // Confirm the waiter is alive and blocked before killing its parent.
        Thread.sleep(forTimeInterval: 0.1)
        #expect(kill(waiterPID, 0) == 0)
        kill(shell, SIGKILL)
        Self.reap(shell)

        let exitDeadline = ContinuousClock.now + .seconds(3)
        var exited = false
        while ContinuousClock.now < exitDeadline {
            if kill(waiterPID, 0) != 0 && errno == ESRCH {
                exited = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(exited)
    }
}
