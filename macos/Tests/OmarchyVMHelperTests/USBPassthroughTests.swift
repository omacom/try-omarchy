import Foundation
import ServiceManagement
import Testing
@testable import OmarchyVMHelper

@Suite("USB passthrough")
struct USBPassthroughTests {
    private let iPhone = USBDeviceIdentity(vendorId: 0x05AC, productId: 0x12A8, name: "iPhone", locationId: 0x0110_0000)
    private let drive = USBDeviceIdentity(vendorId: 0x05E3, productId: 0x0764, name: "USB Storage", locationId: 0x0120_0000)

    @Test("the launcher emits the usbredir device selector for the chosen device")
    func publishesTheChosenDevice() {
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: USBDevicePreference(device: iPhone, isEnabled: true),
            connected: [iPhone]
        )
        #expect(configuration.device == iPhone)
        #expect(
            configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey]
                == "vid=05ac,pid=12a8,location=0x01100000"
        )
        #expect(configuration.environment[USBPassthroughPolicy.environmentKey] == nil)
    }

    @Test("a device with a unique serial survives moving to another USB port")
    func uniqueSerialSurvivesPortChange() {
        let onPort1 = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "SanDisk Ultra",
            locationId: 0x0110_0000, serialNumber: "4C530001234567"
        )
        let saved = onPort1.savedSelection(among: [onPort1])
        #expect(saved.survivesAnyPort)
        #expect(saved.locationId == nil)
        #expect(saved.serialNumber == "4C530001234567")

        let onPort2 = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "SanDisk Ultra",
            locationId: 0x0240_0000, serialNumber: "4C530001234567"
        )
        #expect(USBPassthroughPolicy.match(saved, from: [onPort2]) == .connected(onPort2))

        let selector = USBPassthroughPolicy.wireSelector(for: saved)
        #expect(selector != nil)
        let parsed = selector.flatMap { USBPassthroughPolicy.parseWireSelector($0) }
        #expect(parsed?.vendorId == 0x0781)
        #expect(parsed?.productId == 0x5581)
        #expect(parsed?.serialNumber == "4C530001234567")
        #expect(parsed?.locationId == nil)
    }

    @Test("duplicate or placeholder serial numbers fall back to port pinning")
    func duplicateOrPlaceholderSerialPinsToPort() {
        let a = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Drive",
            locationId: 0x0110_0000, serialNumber: "SAME1234"
        )
        let b = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Drive",
            locationId: 0x0210_0000, serialNumber: "SAME1234"
        )
        let savedDup = a.savedSelection(among: [a, b])
        #expect(!savedDup.survivesAnyPort)
        #expect(savedDup.locationId == 0x0110_0000)

        for placeholder in ["", "   ", "00000000", "FFFFFFFF", "None", "UNKNOWN", "default", "bad\nserial", "é", "éé"] {
            #expect(USBDeviceIdentity.validSerial(placeholder) == nil)
        }
        #expect(USBDeviceIdentity.validSerial("café-123") == "café-123")
        #expect(USBDeviceIdentity.validSerial("Éé") == "Éé")
    }

    @Test("legacy port-only saved USB devices still match adapters that report a serial number")
    func legacySavedDeviceStillMatchesSerialDevice() throws {
        // Pre-upgrade settings.json stored only VID, PID, name, and locationId.
        let legacyJSON = Data("""
        {"schemaVersion":1,"isEnabled":true,"device":{"vendorId":1452,"productId":4776,"name":"iPhone","locationId":17825792}}
        """.utf8)
        let suite = "omarchy-usb-legacy-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(legacyJSON, forKey: USBDevicePreferenceStore.key)

        let store = USBDevicePreferenceStore(defaults: defaults)
        let loaded = store.load()
        let saved = try #require(loaded.device)
        #expect(saved.serialNumber == nil)
        #expect(!saved.expectsNoSerial)

        let connectedWithSerial = USBDeviceIdentity(
            vendorId: 0x05AC, productId: 0x12A8, name: "iPhone",
            locationId: 0x0110_0000, serialNumber: "SERIAL012345"
        )
        #expect(USBPassthroughPolicy.match(saved, from: [connectedWithSerial]) == .connected(connectedWithSerial))

        // By contrast, a newly saved serial-less device pins expectsNoSerial and rejects a serial-bearing swap.
        let newlySavedNoSerial = iPhone.savedSelection(among: [iPhone])
        #expect(newlySavedNoSerial.expectsNoSerial)
        #expect(USBPassthroughPolicy.match(newlySavedNoSerial, from: [connectedWithSerial]) == .absent)
        #expect(USBPassthroughPolicy.match(newlySavedNoSerial, from: [iPhone]) == .connected(iPhone))
        let wire = try #require(USBPassthroughPolicy.wireSelector(for: newlySavedNoSerial))
        #expect(wire == "vid=05ac,pid=12a8,location=0x01100000,serial=none")
        #expect(USBPassthroughPolicy.parseWireSelector(wire)?.expectsNoSerial == true)
    }

    @Test("a serial-less connected unit never matches a port pinned to a specific serial")
    func serialLessUnitNeverMatchesPortPinnedSerial() {
        let portPinnedWithSerial = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Drive",
            locationId: 0x0110_0000, serialNumber: "SAME1234"
        )
        let serialLessAtSamePort = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Drive",
            locationId: 0x0110_0000, serialNumber: nil
        )
        let differentSerialAtSamePort = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Drive",
            locationId: 0x0110_0000, serialNumber: "DIFF9999"
        )
        #expect(USBPassthroughPolicy.match(portPinnedWithSerial, from: [serialLessAtSamePort]) == .absent)
        #expect(USBPassthroughPolicy.match(portPinnedWithSerial, from: [differentSerialAtSamePort]) == .absent)
        #expect(USBPassthroughPolicy.match(portPinnedWithSerial, from: [portPinnedWithSerial]) == .connected(portPinnedWithSerial))
    }

    @Test("failed disk lookup fails closed and blocks sharing, while planned fresh-install paths resolve their existing parent")
    func failedDiskLookupBlocksSharing() {
        #expect(USBSafetyPolicy.backingUSBLocations(forPath: "/nonexistent/try-omarchy-missing-\(UUID().uuidString)") == .failed)
        #expect(USBSafetyPolicy.backingUSBLocations(forPath: "/Volumes/try-omarchy-unmounted-\(UUID().uuidString)/VM/v1") == .failed)
        #expect(USBSafetyPolicy.backingUSBLocations(forPath: "/volumes/try-omarchy-unmounted-\(UUID().uuidString)/VM/v1") == .failed)
        let plannedWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("try-omarchy-fresh-\(UUID().uuidString)/VM/v1").path
        if case .resolved = USBSafetyPolicy.backingUSBLocations(forPath: plannedWorkspace) {
            // Expected: resolves to the volume holding the existing parent directory.
        } else {
            Issue.record("Expected planned fresh-install workspace path to resolve via its existing parent directory")
        }
        let unverified = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Drive",
            locationId: 0x0110_0000, isBlockedLookupFailure: true
        )
        #expect(!unverified.isSafeToShare)
        #expect(unverified.blockReason?.contains("Could not verify protected Mac or VM disks") == true)
        let config = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: USBDevicePreference(device: unverified, isEnabled: true),
            connected: [unverified]
        )
        #expect(config.device == nil)
        #expect(config.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
    }

    @Test("guest busy status warns even after Turn Off and names the live busy drive when switching to another device")
    func guestBusyShowsWarningEvenWhenDisabled() {
        let preference = USBDevicePreference(device: drive, isEnabled: false)
        let state = USBDeviceMenuState.make(
            preference: preference,
            connected: [drive],
            environment: [:],
            liveStatus: USBLiveStatus(
                state: .guestBusy,
                detail: "Files are open on /run/media/user/USB in Omarchy.",
                deviceName: drive.displayName
            )
        )
        let pres = StartMenuPresentation.usbDevice(state: state)
        #expect(!pres.isGranted)
        #expect(pres.warning == "Files are open on /run/media/user/USB in Omarchy.")

        // Switching to iPhone while `drive` is still busy in Omarchy must name `drive`, not `iPhone`.
        let switchingState = USBDeviceMenuState.make(
            preference: USBDevicePreference(device: iPhone, isEnabled: true),
            connected: [drive, iPhone],
            environment: [:],
            liveStatus: USBLiveStatus(
                state: .guestBusy,
                detail: "Files are open on /run/media/user/USB in Omarchy.",
                deviceName: drive.displayName
            )
        )
        let switchingPres = StartMenuPresentation.usbDevice(state: switchingState)
        #expect(!switchingPres.isGranted)
        #expect(switchingPres.detail.contains(drive.displayName))
        #expect(!switchingPres.detail.contains(iPhone.displayName))
        #expect(switchingPres.compactDetailLines == ["Mac device: \(drive.displayName)"])
    }

    @Test("startup status reader extends deadline on UNMOUNTING progress heartbeats")
    func startupStatusReaderAccountsForMultiDiskProgress() throws {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&fds) == 0)
        defer { Darwin.close(fds[0]) }
        let writeFD = fds[1]
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 0.12)
                let msg = "STATUS:UNMOUNTING\n"
                _ = msg.withCString { Darwin.write(writeFD, $0, strlen($0)) }
            }
            Thread.sleep(forTimeInterval: 0.12)
            let done = "STATUS:ATTACHED\n"
            _ = done.withCString { Darwin.write(writeFD, $0, strlen($0)) }
            Darwin.close(writeFD)
        }
        // Total elapsed (~0.48 s) exceeds step timeout (0.25 s), but each heartbeat resets it.
        let result = USBStartupStatusReader.readFirstTerminalLine(
            fd: fds[0],
            stepTimeoutSeconds: 0.25,
            maxTotalSeconds: 3.0,
            shouldCancel: { false }
        )
        #expect(!result.canceled)
        #expect(result.line == "STATUS:ATTACHED")
    }

    @Test("child status watcher drains final error lines before closing")
    func childWatcherDrainsFinalErrors() throws {
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ line: String) {
                lock.lock(); items.append(line); lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock(); defer { lock.unlock() }
                return items
            }
        }
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&fds) == 0)
        let collector = LineCollector()
        let watcher = USBChildStatusWatcher(readFD: fds[0]) { line in
            collector.append(line)
        }
        let lines = [
            "STATUS:ERROR:" + String(repeating: "x", count: 600),
            "STATUS:ERROR:QEMU rejected the USB device.",
        ]
        let payload = lines.joined(separator: "\n")
        let written = payload.withCString { Darwin.write(fds[1], $0, strlen($0)) }
        Darwin.close(fds[1])
        watcher.drainAndStop(timeoutMilliseconds: 500)
        #expect(written == payload.utf8.count)
        #expect(collector.snapshot() == lines)
    }

    @Test("runtime status ignores stale sessions and pauses after disconnect")
    func runtimeStatusGuardsStaleSessionsAndPausesAfterDisconnect() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-bridge-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let statusURL = dir.appendingPathComponent("usb-status.json")
        let bridge = try NativeUSBBridge(
            qemuPID: getpid(),
            appPID: getpid(),
            socketPath: dir.appendingPathComponent("redir.sock").path,
            ejectSocketPath: dir.appendingPathComponent("eject.sock").path,
            controlURL: dir.appendingPathComponent("usb-control.json"),
            statusURL: statusURL,
            vmRootPath: nil,
            layout: USBServiceLayout(bundleURL: dir, resources: nil, executableDirectory: nil),
            processAlive: { true }
        )

        bridge.setActiveSessionIDForTesting(2)
        // Stale session 1 must be ignored and must not write status or set backoff.
        bridge.applyRuntimeStatusLineForTesting("STATUS:ERROR:Old device failed", sessionID: 1, displayName: "Old")
        #expect(!bridge.isInRetryBackoffForTesting)
        #expect(USBPrivateJSONFile.read(USBLiveStatus.self, from: statusURL) == nil)

        // Current session 2 disconnect sets backoff and writes waitingForDevice.
        bridge.applyRuntimeStatusLineForTesting("STATUS:DISCONNECTED", sessionID: 2, displayName: "New")
        #expect(bridge.isInRetryBackoffForTesting)
        bridge.applyRuntimeStatusLineForTesting("STATUS:ERROR:Late failure", sessionID: 1, displayName: "Old")
        let current = USBPrivateJSONFile.read(USBLiveStatus.self, from: statusURL)
        #expect(current == USBLiveStatus(state: .waitingForDevice, detail: nil, deviceName: "New"))
    }

    @Test("guest eject client handles ping, clean eject, busy mount sanitization, and stale replies")
    func guestEjectClientRoundTrip() throws {
        let dir = URL(fileURLWithPath: "/tmp/omarchy-usb-eject-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockPath = dir.appendingPathComponent("eject.sock").path

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            _ = sockPath.withCString { strncpy(ptr, $0, maxPathLen) }
        }
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)

        let serverDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { serverDone.signal() }
            let conn = Darwin.accept(listenFD, nil, nil)
            guard conn >= 0 else { return }
            defer { Darwin.close(conn) }
            let handle = FileHandle(fileDescriptor: conn, closeOnDealloc: false)
            var recoveryAttempt = 0
            var buf = Data()
            var byte: UInt8 = 0
            while Darwin.read(conn, &byte, 1) == 1 {
                if byte == UInt8(ascii: "\n") {
                    guard let obj = try? JSONSerialization.jsonObject(with: buf) as? [String: Any],
                          let id = obj["id"] as? Int,
                          let op = obj["op"] as? String else { break }
                    buf.removeAll(keepingCapacity: true)
                    let reply: String
                    if op == "ping" {
                        reply = "{\"id\":\(id),\"status\":\"ready\",\"version\":1}\n"
                    } else if op == "eject", let vid = obj["vid"] as? Int, vid == 1 {
                        // Send a stale earlier-ID line first, then the real busy reply with a control char.
                        let stale = "{\"id\":\(id - 1),\"status\":\"ok\"}\n"
                        try? handle.write(contentsOf: Data(stale.utf8))
                        reply = "{\"id\":\(id),\"status\":\"busy\",\"mount\":\"/mnt/USB\\u0007Drive\"}\n"
                    } else if op == "eject", let vid = obj["vid"] as? Int, vid == 2 {
                        reply = "{\"id\":\(id),\"status\":\"partial\",\"detail\":\"Removed some disks on USB\\u0007before timeout\"}\n"
                    } else if op == "eject", let vid = obj["vid"] as? Int, vid == 4 {
                        recoveryAttempt += 1
                        switch recoveryAttempt {
                        case 1:
                            reply = "{\"id\":\(id),\"status\":\"error\",\"detail\":\"Could not restore read-write access on /dev/sda\"}\n"
                        case 2:
                            reply = "{\"id\":\(id),\"status\":\"busy\",\"mount\":\"/dev/sda\"}\n"
                        default:
                            reply = "{\"id\":\(id),\"status\":\"ok\"}\n"
                        }
                    } else {
                        reply = "{\"id\":\(id),\"status\":\"ok\"}\n"
                    }
                    try? handle.write(contentsOf: Data(reply.utf8))
                } else {
                    buf.append(byte)
                }
            }
        }

        let client = GuestUSBEjectClient(socketPath: sockPath, expectedPeerPID: getpid())
        #expect(client.ping(timeoutSeconds: 2.0))
        #expect(client.eject(vid: 1, pid: 2, serial: nil, timeoutSeconds: 2.0) == .busy(mount: "/mnt/USB Drive"))
        #expect(client.eject(vid: 2, pid: 2, serial: nil, timeoutSeconds: 2.0) == .incomplete("Removed some disks on USB before timeout"))
        var state = GuestUSBEjectState()
        let warning = GuestUSBEjectResult.incomplete("Could not restore read-write access on /dev/sda")
        #expect(state.record(client.eject(vid: 4, pid: 2, serial: nil, timeoutSeconds: 2.0)) == warning)
        #expect(state.record(client.eject(vid: 4, pid: 2, serial: nil, timeoutSeconds: 2.0)) == warning)
        #expect(state.pending)
        #expect(state.record(.pending) == warning)
        #expect(state.record(.unavailable("timeout")) == warning)
        #expect(state.record(client.eject(vid: 4, pid: 2, serial: nil, timeoutSeconds: 2.0)) == .ejected)
        #expect(!state.pending)
        #expect(state.record(.busy(mount: nil)) == .busy(mount: nil))
        #expect(!state.pending)
        #expect(client.eject(vid: 3, pid: 4, serial: "SER12345", timeoutSeconds: 2.0) == .ejected)
        client.disconnect()
        _ = serverDone.wait(timeout: .now() + .seconds(2))
    }

    @Test("kit USBServiceControls reads cached status on notification without looping refreshes")
    @MainActor
    func kitUSBServiceControlsDoesNotLoopRefresh() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock(); value += 1; lock.unlock()
            }
            var count: Int {
                lock.lock(); defer { lock.unlock() }
                return value
            }
        }
        let probes = Counter()
        let dir = FileManager.default.temporaryDirectory
        let layout = USBServiceLayout(bundleURL: dir, resources: nil, executableDirectory: nil)
        let controls = USBServiceControls.forRunMode(layout: layout, productName: "TestApp") {
            probes.increment()
            return .available
        }
        var seenStatuses: [String] = []
        let cancel = controls.observe? {
            seenStatuses.append(controls.status())
        }
        defer { cancel?() }
        // Wait briefly for the initial + observe probe(s) to settle, then verify no loop occurs.
        for _ in 0..<20 {
            if controls.status() == "USB helper ready" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(controls.status() == "USB helper ready")
        #expect(controls.isReady())
        #expect(probes.count <= 2)
    }

    @Test("USB sleep coordinator runs bridge sleep handler synchronously before returning")
    func usbSleepCoordinatorCompletesBeforeReturn() throws {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var sleepCompleted = false
            var wakeCalled = false
            func markSleepDone() { lock.lock(); sleepCompleted = true; lock.unlock() }
            func markWake() { lock.lock(); wakeCalled = true; lock.unlock() }
            func snapshot() -> (Bool, Bool) { lock.lock(); defer { lock.unlock() }; return (sleepCompleted, wakeCalled) }
        }
        let dir = URL(fileURLWithPath: "/tmp/omarchy-usb-sleep-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockPath = dir.appendingPathComponent(USBSleepCoordinator.socketName).path
        let state = State()
        let listener = try #require(USBSleepListener(
            socketPath: sockPath,
            expectedPeerPID: getpid(),
            onSleep: {
                Thread.sleep(forTimeInterval: 0.08)
                state.markSleepDone()
                return true
            },
            onWake: {
                state.markWake()
            }
        ))
        defer { listener.stop() }

        #expect(USBSleepCoordinator.notifySleep(socketPath: sockPath, timeoutSeconds: 2.0))
        #expect(state.snapshot().0 == true)
        #expect(USBSleepCoordinator.notifyWake(socketPath: sockPath, timeoutSeconds: 2.0))
        #expect(state.snapshot().1 == true)

        // An incomplete sleep handoff returns false immediately instead of claiming success.
        let incompletePath = dir.appendingPathComponent("usb-sleep-incomplete.sock").path
        let incompleteListener = try #require(USBSleepListener(
            socketPath: incompletePath,
            expectedPeerPID: getpid(),
            onSleep: { false },
            onWake: {}
        ))
        defer { incompleteListener.stop() }
        #expect(!USBSleepCoordinator.notifySleep(socketPath: incompletePath, timeoutSeconds: 2.0))
    }

    @Test("slow guest eject preserves the pending request without duplicating it and confirms the delayed reply")
    func slowGuestEjectPreservesPendingRequestAndConfirmsLaterReply() throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var ejectRequests = 0
            func increment() { lock.lock(); ejectRequests += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return ejectRequests }
        }
        let dir = URL(fileURLWithPath: "/tmp/omarchy-usb-slow-eject-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockPath = dir.appendingPathComponent("eject.sock").path

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            _ = sockPath.withCString { strncpy(ptr, $0, maxPathLen) }
        }
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)

        let requestReceived = DispatchSemaphore(value: 0)
        let allowReply = DispatchSemaphore(value: 0)
        defer { allowReply.signal() }
        let serverDone = DispatchSemaphore(value: 0)
        let counter = Counter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { serverDone.signal() }
            let conn = Darwin.accept(listenFD, nil, nil)
            guard conn >= 0 else { return }
            defer { Darwin.close(conn) }
            let handle = FileHandle(fileDescriptor: conn, closeOnDealloc: false)
            var buf = Data()
            var byte: UInt8 = 0
            while Darwin.read(conn, &byte, 1) == 1 {
                if byte == UInt8(ascii: "\n") {
                    guard let obj = try? JSONSerialization.jsonObject(with: buf) as? [String: Any],
                          let id = obj["id"] as? Int,
                          let op = obj["op"] as? String else { break }
                    buf.removeAll(keepingCapacity: true)
                    if op == "eject" {
                        counter.increment()
                        requestReceived.signal()
                        guard allowReply.wait(timeout: .now() + .seconds(15)) == .success else { break }
                        let reply = "{\"id\":\(id),\"status\":\"ok\"}\n"
                        try? handle.write(contentsOf: Data(reply.utf8))
                    }
                } else {
                    buf.append(byte)
                }
            }
        }

        let client = GuestUSBEjectClient(socketPath: sockPath, expectedPeerPID: getpid())
        // First wait times out: must stay pending with the socket open and reject interleaved pings.
        #expect(client.eject(vid: 0x0781, pid: 0x5581, serial: "SER12345", timeoutSeconds: 0.12) == .pending)
        #expect(requestReceived.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(client.hasPendingEject)
        #expect(!client.ping(timeoutSeconds: 0.1))

        // Retrying eject while still pending must await the same request without sending a second eject.
        #expect(client.eject(vid: 0x0781, pid: 0x5581, serial: "SER12345", timeoutSeconds: 0.1) == .pending)
        #expect(counter.value == 1)

        // Once the guest finishes flushing, retrying eject consumes the original reply without sending a second eject.
        allowReply.signal()
        #expect(client.eject(vid: 0x0781, pid: 0x5581, serial: "SER12345", timeoutSeconds: 2.0) == .ejected)
        #expect(!client.hasPendingEject)
        #expect(counter.value == 1)
        client.disconnect()
        _ = serverDone.wait(timeout: .now() + .seconds(2))
    }

    @Test("Repair after an update excludes new sessions until unregister finishes", arguments: [false, true])
    @MainActor
    func repairUpdatedUSBHelper(fails: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let server = try FileHandle(forReadingFrom: file)
        defer { try? server.close() }
        var events = [String]()
        do {
            try await USBService.repair(
                isEnabled: true,
                prepare: { events.append("register") },
                verify: {
                    events.append("verify")
                    if events.count == 1 { throw HelperError.io("Client signature changed") }
                },
                remove: {
                    try await USBService.remove(
                        status: { .enabled }, lockPath: file.path, lockOwner: getuid(),
                        startDaemon: { Issue.record("The old daemon rejects the new client") },
                        unregister: {
                            events.append("unregister")
                            await Task.yield()
                            #expect(flock(server.fileDescriptor, LOCK_EX | LOCK_NB) == -1)
                            if fails { throw HelperError.io("Unregister failed") }
                        }
                    )
                }
            )
            #expect(!fails)
        } catch {
            #expect(fails)
        }
        #expect(events == (fails ? ["verify", "unregister"] : ["verify", "unregister", "register", "verify"]))
        #expect(flock(server.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    }

    @Test("Only a registration still awaiting approval can be removed without a session lock")
    @MainActor
    func removeUnapprovedUSBHelper() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var unregistered = 0
        var starts = 0
        var status = SMAppService.Status.requiresApproval
        func remove() async throws {
            try await USBService.remove(
                status: { status }, lockPath: file.path, lockOwner: getuid(),
                startDaemon: { starts += 1 },
                unregister: { unregistered += 1 }
            )
        }
        try await remove()
        #expect(unregistered == 1)
        #expect(starts == 0)
        status = .notRegistered
        try await remove()
        #expect(unregistered == 1)
        status = .enabled
        await #expect(throws: Error.self) { try await remove() }
        #expect(starts == 1)
        #expect(unregistered == 1)

        try Data().write(to: file)
        let server = try FileHandle(forReadingFrom: file)
        defer { try? server.close() }
        #expect(flock(server.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: Error.self) { try await remove() }
        status = .requiresApproval
        await #expect(throws: Error.self) { try await remove() }
        #expect(unregistered == 1)
    }

    @Test("An enabled USB helper must establish its session lock before removal")
    @MainActor
    func removeUSBHelperDuringApproval() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var approved = false
        var unregistered = false
        await #expect(throws: Error.self) {
            try await USBService.remove(
                status: {
                    defer { approved = true }
                    return approved ? .enabled : .requiresApproval
                },
                lockPath: file.path, lockOwner: getuid(),
                startDaemon: { Issue.record("Unexpected daemon launch") },
                unregister: { unregistered = true }
            )
        }
        #expect(!unregistered)
        try await USBService.remove(
            status: { .enabled }, lockPath: file.path, lockOwner: getuid(),
            startDaemon: { try? Data().write(to: file) },
            unregister: { unregistered = true }
        )
        #expect(unregistered)
    }

    @Test("USB helper removal and repair unregister are refused while a live USB session is active")
    @MainActor
    func helperRemovalBlockedWhileLiveSessionActive() async throws {
        var active = false
        var removedCount = 0
        var preparedCount = 0
        let controls = USBServiceControls.thisApp(
            canMutateService: { active ? "Turn off USB device sharing first." : nil },
            isServiceEnabled: { true },
            performPrepare: { preparedCount += 1 },
            performVerify: {
                // Simulate a drive attaching mid-verify before verify fails and tries to remove().
                active = true
                throw HelperError.io("verify failed")
            },
            performRemove: { removedCount += 1 }
        )
        await #expect(throws: Error.self) { try await controls.repair?() }
        #expect(removedCount == 0)
        #expect(preparedCount == 0)

        await #expect(throws: Error.self) { try await controls.remove?() }
        #expect(removedCount == 0)

        active = false
        try await controls.remove?()
        #expect(removedCount == 1)

        // Live session blocker fails closed when usb-control.json exists without readable status.
        let runDir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-blocker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        try USBControlPayload.publish(preference: USBDevicePreference(device: drive, isEnabled: true), in: runDir)
        #expect(USBServiceControls.liveSessionMutationBlocker(socketDirectory: runDir) != nil)
        try USBPrivateJSONFile.write(USBLiveStatus.idle, to: runDir.appendingPathComponent("usb-status.json"))
        #expect(USBServiceControls.liveSessionMutationBlocker(socketDirectory: runDir) == nil)
    }

    @Test("discovered storage tracking is scoped to the device identity and does not spill onto another device on the same port")
    func discoveredStorageIsScopedToDeviceIdentity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-storage-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bridge = try NativeUSBBridge(
            qemuPID: getpid(),
            appPID: getpid(),
            socketPath: dir.appendingPathComponent("redir.sock").path,
            ejectSocketPath: dir.appendingPathComponent("eject.sock").path,
            controlURL: dir.appendingPathComponent("usb-control.json"),
            statusURL: dir.appendingPathComponent("usb-status.json"),
            vmRootPath: nil,
            layout: USBServiceLayout(bundleURL: dir, resources: nil, executableDirectory: nil),
            processAlive: { true }
        )

        let driveOnPort = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Flash",
            locationId: 0x0110_0000, serialNumber: "DRIVE001"
        )
        let adapterOnSamePort = USBDeviceIdentity(
            vendorId: 0x0403, productId: 0x6001, name: "Serial Adapter",
            locationId: 0x0110_0000, serialNumber: "FTDI0001"
        )
        bridge.recordDiscoveredStorageForTesting(device: driveOnPort, locationId: 0x0110_0000)
        #expect(bridge.isDiscoveredStorageForTesting(device: driveOnPort, locationId: 0x0110_0000))
        #expect(!bridge.isDiscoveredStorageForTesting(device: adapterOnSamePort, locationId: 0x0110_0000))
        bridge.clearDiscoveredStorageForTesting()
        #expect(!bridge.isDiscoveredStorageForTesting(device: driveOnPort, locationId: 0x0110_0000))
    }

    @Test("startup timeout drains rollback remount errors emitted during helper shutdown")
    func startupTimeoutDrainsRollbackErrors() {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&fds) == 0)
        defer { Darwin.close(fds[0]) }
        let writeFD = fds[1]
        let timedOut = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let prefix = "STATUS:UNMOUNTING\nSTATUS:"
            _ = prefix.withCString { Darwin.write(writeFD, $0, strlen($0)) }
            _ = timedOut.wait(timeout: .now() + .seconds(2))
            let suffix = "ERROR:Could not remount Archive on macOS (busy)\n"
            _ = suffix.withCString { Darwin.write(writeFD, $0, strlen($0)) }
            Darwin.close(writeFD)
        }
        let startup = USBStartupStatusReader.readFirstTerminalLine(
            fd: fds[0],
            stepTimeoutSeconds: 0.15,
            maxTotalSeconds: 0.3,
            shouldCancel: { false }
        )
        #expect(!startup.canceled)
        #expect(startup.line == nil)
        timedOut.signal()
        let rollbackError = USBStartupStatusReader.drainCancellationError(
            fd: fds[0],
            initialBuffer: startup.partialBytes,
            timeoutSeconds: 2.0
        )
        #expect(rollbackError == "Could not remount Archive on macOS (busy)")
    }

    @Test("cancellation drain preserves partial prefix bytes and captures rollback failure messages")
    func cancellationDrainCapturesRollbackError() {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&fds) == 0)
        defer { Darwin.close(fds[0]) }
        let writeFD = fds[1]
        DispatchQueue.global(qos: .userInitiated).async {
            let suffix = "ERROR:Could not remount Data on macOS (timed out)\n"
            _ = suffix.withCString { Darwin.write(writeFD, $0, strlen($0)) }
            Darwin.close(writeFD)
        }
        let err = USBStartupStatusReader.drainCancellationError(
            fd: fds[0],
            initialBuffer: Data("STATUS:".utf8),
            timeoutSeconds: 2.0
        )
        #expect(err == "Could not remount Data on macOS (timed out)")
    }

    @Test("explicit Security Key environment suppresses saved USB device passthrough so launch succeeds")
    func fidoEnvironmentSuppressesSavedUSBDevice() {
        let config = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [FIDODevicePolicy.environmentKey: "0x2a"],
            preference: USBDevicePreference(device: iPhone, isEnabled: true, selectionId: "sel-1"),
            connected: []
        )
        #expect(config.device == nil)
        #expect(config.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
        #expect(config.environment[USBPassthroughPolicy.selectionIdEnvironmentKey] == nil)
        #expect(config.environment[FIDODevicePolicy.environmentKey] == "0x2a")
    }

    @Test("wire selector validation rejects malformed selectors")
    func wireSelectorRejectsMalformedInput() {
        for bogus in [
            "",
            "vid=05ac",
            "vid=05ac,pid=12a8,location=0x01000000",
            "vid=05ac,pid=12a8,location=0x01010000",
            "vid=05ac,pid=12a8,serial=zz",
            "vid=05ac,pid=12a8,serial=30303030",
            "vid=05ac,pid=12a8,extra=1",
            "vid=05ac,pid=12a8,location=0x01100000 --evil",
        ] {
            #expect(USBPassthroughPolicy.parseWireSelector(bogus) == nil)
        }
    }

    @Test("a device that is saved but switched off never reaches the VM")
    func disabledPassthroughRemovesTheKey() {
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: USBDevicePreference(device: iPhone, isEnabled: false),
            connected: [iPhone]
        )
        #expect(configuration.device == nil)
        #expect(configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
        #expect(configuration.environment[USBPassthroughPolicy.environmentKey] == nil)
    }

    @Test("an inherited empty value is cleared rather than silently reused")
    func staleEnvironmentIsCleared() {
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [
                USBPassthroughPolicy.environmentKey: "",
                USBPassthroughPolicy.deviceEnvironmentKey: "",
            ],
            preference: .disabled,
            connected: []
        )
        #expect(configuration.environment[USBPassthroughPolicy.environmentKey] == nil)
        #expect(configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
    }

    @Test("an explicit environment override wins over the saved choice")
    func environmentOverrideWins() {
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [USBPassthroughPolicy.environmentKey: "hostbus=1,hostaddr=6"],
            preference: USBDevicePreference(device: iPhone, isEnabled: true),
            connected: [iPhone]
        )
        #expect(configuration.environment[USBPassthroughPolicy.environmentKey] == "hostbus=1,hostaddr=6")
        #expect(configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
    }

    @Test("the port is read from locationID the way libusb numbers it and rejects interior zeros")
    func locationIdDecodesToHostBusAndPort() {
        let direct = USBDeviceIdentity(vendorId: 1, productId: 2, name: "", locationId: 0x0010_0000)
        #expect(direct.hostBus == 0)
        #expect(direct.hostPort == "1")
        let behindHub = USBDeviceIdentity(vendorId: 1, productId: 2, name: "", locationId: 0x0223_0000)
        #expect(behindHub.hostBus == 2)
        #expect(behindHub.hostPort == "2.3")
        #expect(USBDeviceIdentity.decodeHostPort(0x0101_0000) == nil)
    }

    @Test("an absent selected device stays authorized for hotplug without authorizing a twin")
    func absentSelectionAuthorizesExactDeviceForHotplugOnly() {
        var twin = drive
        twin.locationId = 0x0220_0000
        let preference = USBDevicePreference(device: drive, isEnabled: true)
        for connected in [[], [twin]] {
            #expect(USBPassthroughPolicy.match(drive, from: connected) == .absent)
            let configuration = USBPassthroughLaunchConfiguration.make(
                baseEnvironment: [:], preference: preference, connected: connected
            )
            // The exact selector is passed to the live bridge so plugging the real device in attaches it automatically.
            #expect(configuration.device == drive)
            #expect(configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey]
                == "vid=05e3,pid=0764,location=0x01200000")
            let state = USBDeviceMenuState.make(
                preference: preference, connected: connected, environment: [:]
            )
            #expect(!state.isConnected)
            let presentation = StartMenuPresentation.usbDevice(state: state)
            #expect(presentation.isGranted)
            #expect(presentation.detail.contains("Not plugged in"))
        }
    }

    @Test("a device behind bus 0 is pinned to bus 0 exactly")
    func busZeroIsPinned() {
        var chosen = drive
        chosen.locationId = 0x0024_4000
        var twin = drive
        twin.locationId = 0x0124_4000
        let preference = USBDevicePreference(device: chosen, isEnabled: true)
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [:], preference: preference, connected: [chosen, twin]
        )
        #expect(configuration.device == chosen)
        #expect(configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey]
            == "vid=05e3,pid=0764,location=0x00244000")
        #expect(USBPassthroughPolicy.properties(for: chosen)
            == "vendorid=0x05e3,productid=0x0764,hostbus=0,hostport=2.4.4")
        let state = USBDeviceMenuState.make(
            preference: preference, connected: [chosen, twin], environment: [:]
        )
        #expect(!state.hasUnsafeLocation)
        #expect(StartMenuPresentation.usbDevice(state: state).isGranted)
    }

    @Test("old or invalid locations require a new selection", arguments: [
        nil, -1, 0x1_0110_0000, 0x0100_0000, 0x0101_0000,
    ] as [Int?])
    func unsafeLocationPassesNothing(location: Int?) {
        var saved = drive
        saved.locationId = location
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: USBDevicePreference(device: saved, isEnabled: true), connected: [saved]
        )
        #expect(configuration.device == nil)
        #expect(configuration.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
    }

    @Test("safety policy blocks hubs, built-in, non-removable, boot disks, and VM disks")
    func safetyPolicyBlocksUnsafeDevices() {
        let hub = USBDeviceIdentity(vendorId: 1, productId: 2, name: "Hub", locationId: 0x0110_0000, deviceClass: 9)
        let builtIn = USBDeviceIdentity(vendorId: 1, productId: 2, name: "Cam", locationId: 0x0110_0000, isBuiltIn: true)
        let nonRemovable = USBDeviceIdentity(vendorId: 1, productId: 2, name: "Chip", locationId: 0x0110_0000, isNonRemovable: true)
        let bootDisk = USBDeviceIdentity(vendorId: 1, productId: 2, name: "Boot", locationId: 0x0110_0000, isBlockedBootDisk: true)
        let vmDisk = USBDeviceIdentity(vendorId: 1, productId: 2, name: "VM", locationId: 0x0110_0000, isBlockedVMDisk: true)
        for device in [hub, builtIn, nonRemovable, bootDisk, vmDisk] {
            #expect(!device.isSafeToShare)
            #expect(device.blockReason != nil)
            let config = USBPassthroughLaunchConfiguration.make(
                baseEnvironment: [:],
                preference: USBDevicePreference(device: device, isEnabled: true),
                connected: [device]
            )
            #expect(config.device == nil)
            #expect(config.environment[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
        }
    }

    @Test("a missing product string does not lose the saved physical selection")
    func productStringIsNotIdentity() {
        var unnamed = drive
        unnamed.name = ""
        let configuration = USBPassthroughLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: USBDevicePreference(device: drive, isEnabled: true), connected: [unnamed]
        )
        #expect(configuration.device == drive)
    }

    @Test("the row reflects live status states including helper setup and volume busy")
    func menuStateTracksLiveStatus() {
        let preference = USBDevicePreference(device: iPhone, isEnabled: true)
        let attached = USBDeviceMenuState.make(
            preference: preference,
            connected: [drive, iPhone],
            environment: [:],
            liveStatus: USBLiveStatus(state: .attached, detail: nil, deviceName: iPhone.displayName)
        )
        #expect(attached.isConnected)
        let attachedPres = StartMenuPresentation.usbDevice(state: attached)
        #expect(attachedPres.isGranted)
        #expect(attachedPres.detail.contains("Attached to Omarchy"))
        #expect(attachedPres.warning == nil)

        let needsHelper = USBDeviceMenuState.make(
            preference: preference,
            connected: [iPhone],
            environment: [:],
            liveStatus: USBLiveStatus(state: .needsHelper, detail: "Approve the USB helper.", deviceName: iPhone.displayName)
        )
        let helperPres = StartMenuPresentation.usbDevice(state: needsHelper)
        #expect(!helperPres.isGranted)
        #expect(helperPres.warning == "Approve the USB helper.")

        let volumeBusy = USBDeviceMenuState.make(
            preference: preference,
            connected: [iPhone],
            environment: [:],
            liveStatus: USBLiveStatus(state: .volumeBusy, detail: "Close files on \"USB\".", deviceName: iPhone.displayName)
        )
        let busyPres = StartMenuPresentation.usbDevice(state: volumeBusy)
        #expect(!busyPres.isGranted)
        #expect(busyPres.warning == "Close files on \"USB\".")

        let detached = USBDeviceMenuState.make(
            preference: preference,
            connected: [drive],
            environment: [:]
        )
        #expect(!detached.isConnected)
        let detachedPres = StartMenuPresentation.usbDevice(state: detached)
        #expect(detachedPres.isGranted)
        #expect(detachedPres.detail.contains("Not plugged in"))
        #expect(detachedPres.toggleActionTitle == "Turn Off")
    }

    @Test("the row offers no switch until a device has been chosen")
    func noDeviceOffersNoToggle() {
        let presentation = StartMenuPresentation.usbDevice(state: .disabled)
        #expect(!presentation.isGranted)
        #expect(presentation.toggleActionTitle == nil)
        #expect(presentation.actionsEnabled)
    }

    @Test("an environment override disables the buttons that would not change it")
    func overrideLocksTheRow() {
        let state = USBDeviceMenuState.make(
            preference: .disabled,
            connected: [],
            environment: [USBPassthroughPolicy.environmentKey: "vendorid=0x05ac"]
        )
        let presentation = StartMenuPresentation.usbDevice(state: state)
        #expect(!presentation.actionsEnabled)
        #expect(presentation.isGranted)
        #expect(presentation.detail.contains(USBPassthroughPolicy.environmentKey))
    }

    @Test("a stored device survives a round trip, records duplicate-serial lockout, and drops invalid identifiers")
    func storeRoundTripAndAmbiguityLockout() throws {
        let suite = "omarchy-usb-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = USBDevicePreferenceStore(defaults: defaults)

        let serialDevice = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Flash",
            locationId: nil, serialNumber: "SER12345"
        )
        try store.save(USBDevicePreference(device: serialDevice, isEnabled: true))
        #expect(store.load() == USBDevicePreference(device: serialDevice, isEnabled: true))

        // Connecting two devices with the same serial locks out forwarding persistently.
        let dupA = USBDeviceIdentity(vendorId: 0x0781, productId: 0x5581, name: "Flash", locationId: 0x0110_0000, serialNumber: "SER12345")
        let dupB = USBDeviceIdentity(vendorId: 0x0781, productId: 0x5581, name: "Flash", locationId: 0x0210_0000, serialNumber: "SER12345")
        let locked = store.loadAndRecordAmbiguity(connected: [dupA, dupB])
        #expect(locked.requiresReselection)
        #expect(locked.activeDevice == nil)
        #expect(store.load().requiresReselection)

        try store.save(USBDevicePreference(
            device: USBDeviceIdentity(vendorId: 0x1_0000, productId: 1, name: "Bogus"),
            isEnabled: true
        ))
        #expect(store.load() == .disabled)
    }

    @Test("disposable VM USB selections never modify persistent workspace settings")
    func disposableSessionStoreIsIsolated() throws {
        let suite = "omarchy-usb-disp-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persistent = USBDevicePreferenceStore(defaults: defaults)
        try persistent.save(USBDevicePreference(device: iPhone, isEnabled: true))

        let disposable = USBDeviceSessionStore(persistent: persistent, isDisposable: true)
        #expect(disposable.load() == .disabled)
        try disposable.save(USBDevicePreference(device: drive, isEnabled: true))
        #expect(disposable.load().device == drive)
        #expect(persistent.load().device == iPhone)

        // Resetting settings even from an ephemeral launch clears both in-memory and persistent USB preferences.
        try disposable.reset()
        #expect(disposable.load() == .disabled)
        #expect(persistent.load() == .disabled)
    }

    @Test("atomic ambiguity recording checks selectionId so stale observations never lock a newer selection")
    func atomicAmbiguityRecordingDoesNotClobber() throws {
        let suite = "omarchy-usb-atomic-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = USBDevicePreferenceStore(defaults: defaults)

        let serialDevice = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Flash",
            locationId: nil, serialNumber: "SER99999"
        )
        let selector = try #require(USBPassthroughPolicy.wireSelector(for: serialDevice))

        // Different device saved: recording ambiguity for the old selector must not touch it.
        try store.save(USBDevicePreference(device: iPhone, isEnabled: true, selectionId: "sel-1"))
        let matchedDifferent = try store.recordAmbiguousIfMatching(selector: selector, selectionId: "sel-1")
        #expect(!matchedDifferent)
        #expect(store.load() == USBDevicePreference(device: iPhone, isEnabled: true, selectionId: "sel-1"))

        // Same selector but newer selectionId (user explicitly reselected): stale observation must not lock it.
        try store.save(USBDevicePreference(device: serialDevice, isEnabled: true, selectionId: "sel-new"))
        let matchedStale = try store.recordAmbiguousIfMatching(selector: selector, selectionId: "sel-old")
        #expect(!matchedStale)
        #expect(!store.load().requiresReselection)

        // Matching selector AND selectionId: recording ambiguity sets requiresReselection.
        let matchedSame = try store.recordAmbiguousIfMatching(selector: selector, selectionId: "sel-new")
        #expect(matchedSame)
        #expect(store.load().requiresReselection)
        #expect(store.load().activeDevice == nil)
    }

    @Test("disposable session store retains runtime ambiguity markers across toggles and restarts")
    func disposableSessionStoreSyncsRuntimeAmbiguity() throws {
        let suite = "omarchy-usb-disp-ambig-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persistent = USBDevicePreferenceStore(defaults: defaults)
        let disposable = USBDeviceSessionStore(persistent: persistent, isDisposable: true)

        let serialDevice = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Flash",
            locationId: nil, serialNumber: "SER88888"
        )
        let selector = try #require(USBPassthroughPolicy.wireSelector(for: serialDevice))
        try disposable.save(USBDevicePreference(device: serialDevice, isEnabled: true, selectionId: "sel-disp-1"))
        disposable.syncRuntimeAmbiguity(USBAmbiguityMarker(selector: selector, selectionId: "sel-disp-1", generation: 1))
        #expect(disposable.load().requiresReselection)
        #expect(disposable.load().activeDevice == nil)
    }

    @Test("private JSON control publishing checks bridge presence, increments generation, and throws on unwritable path")
    func controlPublishIncrementsGeneration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-ctl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(!USBControlPayload.isBridgeActive(in: dir))
        try USBControlPayload.publish(preference: USBDevicePreference(device: iPhone, isEnabled: true, selectionId: "sel-a"), in: dir)
        #expect(USBControlPayload.isBridgeActive(in: dir))
        let first = try #require(USBPrivateJSONFile.read(USBControlPayload.self, from: dir.appendingPathComponent("usb-control.json")))
        #expect(first.generation == 1)
        #expect(first.isEnabled)
        #expect(first.selectionId == "sel-a")
        #expect(first.selector == "vid=05ac,pid=12a8,location=0x01100000")

        try USBControlPayload.publish(preference: .disabled, in: dir)
        let second = try #require(USBPrivateJSONFile.read(USBControlPayload.self, from: dir.appendingPathComponent("usb-control.json")))
        #expect(second.generation == 2)
        #expect(!second.isEnabled)
        #expect(second.selector == nil)

        let missingDir = dir.appendingPathComponent("does-not-exist")
        #expect(throws: Error.self) {
            try USBControlPayload.publish(preference: .disabled, in: missingDir)
        }
    }

    @Test("a device with no product string still reads as a device")
    func namelessDeviceFallsBackToIdentifiers() {
        let anonymous = USBDeviceIdentity(vendorId: 0x0451, productId: 0x8142, name: "")
        #expect(anonymous.displayName == "0451:8142")
        #expect(iPhone.displayName == "iPhone · 05ac:12a8")
    }

    @Test("a storage reset clears both legacy and usbredir USB passthrough keys")
    func resetDropsThePassthroughKeys() {
        let sanitized = QEMUGPURuntimeEnvironment.sanitizedForReset([
            USBPassthroughPolicy.environmentKey: "vendorid=0x05ac",
            USBPassthroughPolicy.deviceEnvironmentKey: "vid=05ac,pid=12a8,location=0x01100000",
        ])
        #expect(sanitized[USBPassthroughPolicy.environmentKey] == nil)
        #expect(sanitized[USBPassthroughPolicy.deviceEnvironmentKey] == nil)
    }
}
