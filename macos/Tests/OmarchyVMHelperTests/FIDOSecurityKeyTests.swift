import AppKit
import Darwin
import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("FIDO security key selection, supervisor, and UI", .serialized)
@MainActor
struct FIDOSecurityKeyTests {
    private let yubiKey = FIDODeviceIdentity(
        registryID: 0x101,
        name: "YubiKey FIDO+CCID",
        isSupported: true,
        vendorId: 0x1050,
        productId: 0x0407,
        serialNumber: "12345678",
        locationId: 0x0110_0000
    )
    private let portOnlyKey = FIDODeviceIdentity(
        registryID: 0x102,
        name: "Security Key NFC",
        isSupported: true,
        vendorId: 0x1050,
        productId: 0x0120,
        serialNumber: nil,
        locationId: 0x0024_0000
    )
    private let unsupportedKey = FIDODeviceIdentity(
        registryID: 0x103,
        name: "Odd FIDO Key",
        isSupported: false,
        vendorId: 0x1234,
        productId: 0x5678,
        serialNumber: "ABC99",
        locationId: 0x0130_0000
    )

    @Test("stable selectors round-trip wire format and reject malformed, placeholder, and non-contiguous values")
    func selectorParsing() {
        let serialSelector = FIDODeviceSelector.serial(vendorId: 0x1050, productId: 0x0407, serial: "YK-5C 99")
        #expect(serialSelector.isPersistable)
        #expect(FIDODeviceSelector.parse(serialSelector.wireValue) == serialSelector)

        let portSelector = FIDODeviceSelector.port(vendorId: 0x1050, productId: 0x0120, locationId: 0x8024_0000)
        #expect(portSelector.isPersistable)
        #expect(FIDODeviceSelector.parse(portSelector.wireValue) == portSelector)

        let portWithSerial = FIDODeviceSelector.port(
            vendorId: 0x1050, productId: 0x0407, locationId: 0x0110_0000, serial: "YK-DUP"
        )
        #expect(portWithSerial.isPersistable)
        #expect(FIDODeviceSelector.parse(portWithSerial.wireValue) == portWithSerial)

        let regSelector = FIDODeviceSelector.registryID(0x2a)
        #expect(!regSelector.isPersistable)
        #expect(FIDODeviceSelector.parse("0x2a") == regSelector)

        for invalid in [
            "",
            "0x0",
            "vid=1050,pid=0407,serial=",
            "vid=1050,pid=0407,serial=abc",
            "vid=1050,pid=0407,serial=30303030",
            "vid=1050,pid=0407,serial=66666666",
            "vid=1050,pid=0407,serial=6e6f6e65",
            "vid=1050,pid=0407,serial=00",
            "vid=1050,pid=0407,location=0x0",
            "vid=1050,pid=0407,location=0x01000000",
            "vid=1050,pid=0407,location=0x01100001",
            "vid=105,pid=0407,location=0x01100000",
            "vid=1050,pid=0407,serial=3132,extra=1",
            "vid=1050,pid=0407,serial=3132;rm",
        ] {
            #expect(FIDODeviceSelector.parse(invalid) == nil, "should reject \(invalid)")
        }
    }

    @Test("port selection rejects serial-bearing replacements and duplicate-serial fallback keeps serial and port")
    func stableMatchingAndPortIsolation() {
        let serialSelector = yubiKey.stableSelector(among: [yubiKey, portOnlyKey])
        #expect(serialSelector == .serial(vendorId: 0x1050, productId: 0x0407, serial: "12345678"))
        let movedYubiKey = FIDODeviceIdentity(
            registryID: 0x999,
            name: yubiKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0407,
            serialNumber: "12345678",
            locationId: 0x0220_0000
        )
        #expect(FIDODevicePolicy.selected(selector: serialSelector!, from: [movedYubiKey]) == movedYubiKey)

        let portSelector = portOnlyKey.stableSelector(among: [yubiKey, portOnlyKey])
        #expect(portSelector == .port(vendorId: 0x1050, productId: 0x0120, locationId: 0x0024_0000, serial: nil))

        // A different key with a real serial plugged into that same port must be rejected.
        let serialBearingReplacement = FIDODeviceIdentity(
            registryID: 0x778,
            name: portOnlyKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0120,
            serialNumber: "98765432",
            locationId: 0x0024_0000
        )
        #expect(FIDODevicePolicy.selected(selector: portSelector!, from: [serialBearingReplacement]) == nil)

        // Duplicate serial numbers fall back to pinning both the serial and physical port.
        let duplicateSerialTwin = FIDODeviceIdentity(
            registryID: 0x555,
            name: yubiKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0407,
            serialNumber: "12345678",
            locationId: 0x0210_0000
        )
        let fallback = yubiKey.stableSelector(among: [yubiKey, duplicateSerialTwin])
        #expect(fallback == .port(vendorId: 0x1050, productId: 0x0407, locationId: 0x0110_0000, serial: "12345678"))
        let differentSerialSamePort = FIDODeviceIdentity(
            registryID: 0x556,
            name: yubiKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0407,
            serialNumber: "87654321",
            locationId: 0x0110_0000
        )
        #expect(FIDODevicePolicy.selected(selector: fallback!, from: [differentSerialSamePort]) == nil)
        #expect(FIDODevicePolicy.selected(selector: fallback!, from: [yubiKey, duplicateSerialTwin]) == yubiKey)
    }

    @Test("USB conflict policy matches QEMU wildcard semantics consistently between Swift and shell")
    func usbConflictDetection() {
        let sdr = USBDeviceIdentity(vendorId: 0x0BDA, productId: 0x2838, name: "RTL-SDR", locationId: 0x0220_0000)
        let sameYubiAsUSB = USBDeviceIdentity(vendorId: 0x1050, productId: 0x0407, name: "YubiKey", locationId: 0x0110_0000)
        let twinYubiOtherPort = USBDeviceIdentity(vendorId: 0x1050, productId: 0x0407, name: "YubiKey", locationId: 0x0310_0000)
        let yubiSerial = yubiKey.stableSelector(among: [yubiKey])!
        let portKeySelector = portOnlyKey.stableSelector(among: [portOnlyKey])!
        let portKeyTwinOtherPort = USBDeviceIdentity(vendorId: 0x1050, productId: 0x0120, name: "Twin", locationId: 0x0124_0000)

        #expect(!FIDODevicePolicy.conflictsWithUSB(selector: yubiSerial, usbDevice: sdr))
        #expect(FIDODevicePolicy.conflictsWithUSB(selector: yubiSerial, usbDevice: sameYubiAsUSB))
        // Serial selectors can move ports, so same VID/PID on another port still conflicts to match shell validation.
        #expect(FIDODevicePolicy.conflictsWithUSB(selector: yubiSerial, usbDevice: twinYubiOtherPort))
        // Port selectors allow an identical model on a different bus/port.
        #expect(!FIDODevicePolicy.conflictsWithUSB(selector: portKeySelector, usbDevice: portKeyTwinOtherPort))
        // Wildcard vendorid=0 or productid=0 in env overrides must conflict.
        #expect(FIDODevicePolicy.conflictsWithUSB(selector: yubiSerial, usbDevice: nil, usbEnvironmentOverride: "vendorid=0"))
        #expect(FIDODevicePolicy.conflictsWithUSB(selector: yubiSerial, usbDevice: nil, usbEnvironmentOverride: "vendorid=0x1050,productid=0x0"))
        #expect(!FIDODevicePolicy.conflictsWithUSB(selector: yubiSerial, usbDevice: nil, usbEnvironmentOverride: "vendorid=0x0bda,productid=0x2838"))
    }

    @Test("pre-first-boot security key settings stay scoped to one VM folder and never migrate across VMs")
    func workspaceScopedPreInitPersistence() throws {
        let defaults = UserDefaults(suiteName: "dev.tryomarchy.test.fido-scope.\(UUID().uuidString)")!
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vmA = base.appendingPathComponent("vm-a", isDirectory: true)
        let vmB = base.appendingPathComponent("vm-b", isDirectory: true)
        try FileManager.default.createDirectory(at: vmA, withIntermediateDirectories: true)
        var currentVM = vmA
        let settings = LauncherSettingsFile.vmSettings(legacy: defaults, legacyIsWritable: true, root: { currentVM })
        let store = SecurityKeyPreferenceStore(storage: settings)
        let saved = SavedSecurityKey(device: yubiKey, among: [yubiKey])!

        try store.save(SecurityKeyPreference(key: saved, isEnabled: true))
        #expect(store.load().activeKey == saved)

        currentVM = vmB
        #expect(store.load() == .disabled)
    }

    @Test("first-boot bridge locks the folder selection before adoption and ignores retries after a new save")
    func firstBootAmbiguity() throws {
        let fixture = try LauncherSettingsFixture()
        let launcher = SecurityKeyPreferenceStore(storage: fixture.vmSettings())
        let bridge = SecurityKeyPreferenceStore(storage: fixture.vmSettings(writable: false, adopts: false))
        let key = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        let selected = SecurityKeyPreference(key: key, isEnabled: true)
        try launcher.save(selected)
        let id = try #require(launcher.load().selectionID)
        let launch = SecurityKeyLaunchConfiguration.make(baseEnvironment: [:], preference: launcher.load())
        #expect(launch.environment[SecurityKeyPreferenceStore.selectionEnvironmentKey] == id.uuidString)
        try fixture.markWorkspace()
        #expect(bridge.recordAmbiguousIfMatching(key.selector, selectionID: id))
        #expect(SecurityKeyPreferenceStore(storage: fixture.vmSettings(legacy: false)).load().requiresReselection)
        #expect(launcher.load().requiresReselection)

        for replacement in [selected, SecurityKeyPreference(key: key, isEnabled: false), .disabled] {
            try launcher.save(replacement)
            let current = launcher.load()
            #expect(bridge.recordAmbiguousIfMatching(key.selector, selectionID: id))
            #expect(launcher.load() == current)
        }
    }

    @Test("a failed lockout write survives reload and retries when the workspace is writable")
    func retryFailedLockout() throws {
        let fixture = try LauncherSettingsFixture()
        let key = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        let store = SecurityKeyPreferenceStore(storage: fixture.vmSettings())
        try store.save(SecurityKeyPreference(key: key, isEnabled: true))
        let reader = SecurityKeyPreferenceStore(storage: fixture.vmSettings(writable: false))
        let id = try #require(reader.load().selectionID)
        #expect(!reader.recordAmbiguousIfMatching(key.selector, selectionID: id))
        #expect(store.load().activeKey == nil)
        try fixture.markWorkspace()
        #expect(store.loadAndRecordAmbiguity(connected: [yubiKey]).requiresReselection)
        #expect(SecurityKeyPreferenceStore(storage: fixture.vmSettings(legacy: false)).load().requiresReselection)
        try store.save(SecurityKeyPreference(key: key, isEnabled: true))
        #expect(store.load().activeKey == key)
    }

    @Test("a reset cannot report success when the workspace is offline")
    func offlineReset() throws {
        let fixture = try LauncherSettingsFixture()
        try fixture.markWorkspace()
        let store = SecurityKeyPreferenceStore(storage: fixture.vmSettings())
        let key = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try store.save(SecurityKeyPreference(key: key, isEnabled: true))
        let offline = fixture.root.appendingPathExtension("offline")
        try FileManager.default.moveItem(at: fixture.root, to: offline)
        defer { try? FileManager.default.removeItem(at: offline) }
        #expect(throws: (any Error).self) { try store.save(.disabled) }
        try FileManager.default.moveItem(at: offline, to: fixture.root)
        try store.save(.disabled)
        #expect(store.load() == .disabled)
    }

    @Test("a disposable bridge lock survives a QEMU restart without authorizing the persistent VM")
    func disposableRestart() throws {
        let fixture = try LauncherSettingsFixture()
        try fixture.markWorkspace()
        let bridge = SecurityKeyPreferenceStore(storage: fixture.vmSettings(legacy: false))
        let disposable = SecurityKeySessionStore(persistent: bridge, isDisposable: true)
        let key = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try disposable.save(SecurityKeyPreference(key: key, isEnabled: true))
        let id = try #require(disposable.load().selectionID)
        bridge.recordAmbiguousIfMatching(key.selector, selectionID: id)
        #expect(disposable.loadAndRecordAmbiguity(connected: [yubiKey]).activeKey == nil)
        #expect(bridge.load() == .disabled)
        try disposable.save(SecurityKeyPreference(key: key, isEnabled: true))
        #expect(disposable.load().activeKey == key)
    }

    @Test("hotplug removal keeps the user's choice disabled instead of silently switching to another key")
    func editorHotplugPreservesExplicitChoice() throws {
        _ = NSApplication.shared
        let editor = SecurityKeyEditor(
            preference: .disabled,
            connected: [yubiKey, portOnlyKey],
            save: { _ in nil },
            didClose: {}
        )
        #expect(editor.selectedKey == SavedSecurityKey(device: yubiKey, among: [yubiKey, portOnlyKey]))
        #expect(editor.saveEnabled)

        // Unplugging yubiKey while the sheet is open must NOT silently select portOnlyKey.
        editor.reload(connected: [portOnlyKey])
        #expect(editor.selectedKey == nil)
        #expect(!editor.saveEnabled)
    }

    @Test("late HID callbacks from a previous lease cannot bleed into the next lease")
    func lateCallbackGenerationIsolation() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]) }
        let nonce1 = Array<UInt8>(0..<16)
        let nonce2 = Array<UInt8>((0..<16).reversed())
        let stalePacket = FIDOSimulatedFixtures.report(channel: 0xDEAD_BEEF)
        let freshPacket = FIDOSimulatedFixtures.report(channel: 0x0102_0304)

        var firstInput: (([UInt8]) -> Void)?
        var firstFailed: (() -> Void)?
        var opens = 0
        var ticks = 0
        let fixedNow = ContinuousClock.now
        let stream = FIDOFrame.hello(nonce1).bytes + FIDOFrame.bye.bytes + FIDOFrame.hello(nonce2).bytes
        try #require(stream.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) } == stream.count)

        let bridge = try NativeFIDOBridge(descriptor: pair[1], processAlive: {
            ticks += 1
            if ticks == 2 {
                // Fire stale report & failure from Lease 1 while Lease 2 is active.
                firstInput?(stalePacket)
                firstFailed?()
                let req = FIDOFrame.report(freshPacket).bytes
                _ = req.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
            }
            return ticks < 4
        }, now: { fixedNow }, openDevice: { input, failed in
            opens += 1
            let dev = FIDOSimulatedDevice()
            if opens == 1 {
                firstInput = input
                firstFailed = failed
            } else {
                dev.onWrite = input
            }
            return dev
        })
        try bridge.run()
        #expect(opens == 2)
        var wire: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(pair[0], &buffer, buffer.count)
            if count <= 0 { break }
            wire += buffer.prefix(count)
        }
        var reader = FIDOFrameReader()
        let frames = try reader.feed(wire)
        try reader.finish()
        #expect(!frames.contains(.report(stalePacket)))
        #expect(frames == [.ready(nonce1), .ready(nonce2), .report(freshPacket), .bye])
    }

    @Test("host sleep releases the key and blocks reacquisition until wake")
    func sleepBlocksImmediateReacquire() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]) }
        let nonce1 = Array<UInt8>(0..<16)
        let nonce2 = Array<UInt8>((0..<16).reversed())
        try #require(FIDOFrame.hello(nonce1).bytes.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) } > 0)

        let device = FIDOSimulatedDevice()
        var opens = 0
        var ticks = 0
        var sleepAcked = false
        let ackSem = DispatchSemaphore(value: 0)
        weak var weakBridge: NativeFIDOBridge?

        let bridge = try NativeFIDOBridge(descriptor: pair[1], processAlive: {
            ticks += 1
            if ticks == 2, let b = weakBridge {
                // Trigger sleep and immediately send a second HELLO before wake.
                DispatchQueue.global().async {
                    b.beginSystemSleepForTesting {
                        sleepAcked = true
                        ackSem.signal()
                    }
                }
                Thread.sleep(forTimeInterval: 0.03)
                _ = FIDOFrame.hello(nonce2).bytes.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
            }
            return ticks < 4
        }, openDevice: { _, _ in
            opens += 1
            return device
        })
        weakBridge = bridge
        #expect(throws: FIDODeviceOpenError.hostSleeping) {
            try bridge.run()
        }
        #expect(ackSem.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(sleepAcked)
        #expect(opens == 1)
        #expect(device.closes == 1)
    }

    @Test("exceeding the clean acquisition burst limit returns recoverable busy instead of a fatal error")
    func cleanBurstReturnsRecoverableBusy() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]) }
        let fixedNow = ContinuousClock.now
        var burst: [UInt8] = []
        for i in 0..<21 {
            let nonce = [UInt8](repeating: UInt8(i + 1), count: 16)
            burst += FIDOFrame.hello(nonce).bytes + FIDOFrame.bye.bytes
        }
        try #require(burst.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) } == burst.count)
        var ticks = 0
        let bridge = try NativeFIDOBridge(descriptor: pair[1], processAlive: {
            ticks += 1
            return ticks < 4
        }, now: { fixedNow }, openDevice: { _, _ in FIDOSimulatedDevice() })
        #expect(throws: FIDODeviceOpenError.busy) {
            try bridge.run()
        }
    }

    @Test("supervisor stays alive across absence, busy contention, unplug, replug, and locks out ambiguous serials",
          arguments: [FIDODeviceOpenError.busy, .io("timeout")])
    func supervisorResilienceAndAmbiguityLockout(firstError: FIDODeviceOpenError) throws {
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var status: FIDODeviceMatchStatus = .absent
            var alive = true
            var connects = 0
            var openAttempts = 0
            var peerSockets: [Int32] = []
            var notify: (@Sendable (HostFIDODeviceEvent) -> Void)?
            let secondOpen = DispatchSemaphore(value: 0)
            let thirdConnect = DispatchSemaphore(value: 0)
        }
        let shared = Shared()
        defer {
            shared.lock.lock()
            let fds = shared.peerSockets
            shared.lock.unlock()
            for fd in fds { Darwin.close(fd) }
        }

        let selector = yubiKey.stableSelector(among: [yubiKey])!
        let supervisor = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.alive
            },
            matchDevice: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.status
            },
            connect: {
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                shared.lock.lock()
                shared.connects += 1
                let count = shared.connects
                shared.peerSockets.append(pair[0])
                shared.lock.unlock()
                let hello = FIDOFrame.hello(Array(0..<16)).bytes
                _ = hello.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                if count == 3 { shared.thirdConnect.signal() }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 50,
            startWatcher: { callback in
                shared.lock.lock()
                shared.notify = callback
                shared.lock.unlock()
                return {}
            },
            openDevice: { expectedRegistryID, _, _ in
                shared.lock.lock()
                shared.openAttempts += 1
                let attempt = shared.openAttempts
                shared.lock.unlock()
                if attempt == 1 {
                    #expect(expectedRegistryID == yubiKey.registryID)
                    throw firstError
                }
                if attempt == 2 {
                    #expect(expectedRegistryID == yubiKey.registryID)
                    shared.secondOpen.signal()
                }
                return FIDOSimulatedDevice()
            }
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try supervisor.run() } catch { Issue.record("Supervisor should not exit: \(error)") }
            done.signal()
        }

        // Attach key -> first open fails, second succeeds.
        shared.lock.lock()
        shared.status = .connected(yubiKey)
        let notify = shared.notify
        shared.lock.unlock()
        notify?(.attached(yubiKey))
        #expect(shared.secondOpen.wait(timeout: .now() + .seconds(2)) == .success)

        // Rapid replug with a new registryID must close old socket and connect a 3rd time.
        let replugged = FIDODeviceIdentity(
            registryID: 0x999,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0220_0000
        )
        shared.lock.lock()
        shared.status = .connected(replugged)
        let notify2 = shared.notify
        shared.lock.unlock()
        notify2?(.removed(registryID: yubiKey.registryID))
        notify2?(.attached(replugged))
        #expect(shared.thirdConnect.wait(timeout: .now() + .seconds(2)) == .success)

        // Observe duplicate serial ambiguity, then remove one twin -> must stay locked out (no 4th connect).
        shared.lock.lock()
        shared.status = .ambiguous
        let notify3 = shared.notify
        shared.lock.unlock()
        notify3?(.unknownChange)
        Thread.sleep(forTimeInterval: 0.05)

        shared.lock.lock()
        shared.status = .connected(replugged)
        let connectsBefore = shared.connects
        let notify4 = shared.notify
        shared.lock.unlock()
        notify4?(.unknownChange)
        Thread.sleep(forTimeInterval: 0.08)

        shared.lock.lock()
        let connectsAfter = shared.connects
        shared.alive = false
        shared.lock.unlock()
        #expect(connectsAfter == connectsBefore)

        supervisor.stop()
        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @Test("disposable security key store never reads, writes, or resets the persistent store")
    func disposableSecurityKeyStoreIsolation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-fido-disposable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let defaultsName = "omarchy-fido-disposable-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let file = LauncherSettingsFile.vmSettings(legacy: defaults, legacyIsWritable: true, root: { root })
        let persistent = SecurityKeyPreferenceStore(storage: file)
        let saved = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try persistent.save(SecurityKeyPreference(key: saved, isEnabled: true))

        let disposable = SecurityKeySessionStore(persistent: persistent, isDisposable: true)
        #expect(disposable.load() == .disabled)

        let otherSaved = try #require(SavedSecurityKey(device: portOnlyKey, among: [portOnlyKey]))
        try disposable.save(SecurityKeyPreference(key: otherSaved, isEnabled: true))
        #expect(disposable.load() == SecurityKeyPreference(key: otherSaved, isEnabled: true))
        #expect(persistent.load().activeKey == saved)

        try disposable.reset()
        #expect(disposable.load() == .disabled)
        #expect(persistent.load().activeKey == saved)
    }

    @Test("handshake arriving during host sleep disconnects cleanly without opening the key or stalling")
    func handshakeDuringSleepDisconnectsWithoutOpening() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]) }

        let opened = NSLock()
        var openCount = 0
        let bridge = try NativeFIDOBridge(
            descriptor: pair[1],
            processAlive: { true },
            openDevice: { _, _ in
                opened.lock(); openCount += 1; opened.unlock()
                return FIDOSimulatedDevice()
            }
        )

        let done = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var runError: Error?
        DispatchQueue.global().async {
            do { try bridge.run() } catch {
                resultLock.lock(); runError = error; resultLock.unlock()
            }
            done.signal()
        }

        let acknowledged = DispatchSemaphore(value: 0)
        bridge.requestSleepRelease { acknowledged.signal() }
        #expect(acknowledged.wait(timeout: .now() + .seconds(2)) == .success)

        let hello = FIDOFrame.hello(Array(0..<16)).bytes
        try #require(hello.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) } == hello.count)

        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
        resultLock.lock()
        let caught = runError
        resultLock.unlock()
        #expect(caught as? FIDODeviceOpenError == .hostSleeping)

        opened.lock()
        let attempts = openCount
        opened.unlock()
        #expect(attempts == 0)

        var byte: UInt8 = 0
        #expect(Darwin.read(pair[0], &byte, 1) == 0)
    }

    @Test("replug during an existing connection cannot open the replacement attachment without reconnecting")
    func replugWithoutWatcherCannotRedirectExistingConnection() throws {
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var status: FIDODeviceMatchStatus
            var alive = true
            var peerSockets: [Int32] = []
            var openedIDs: [UInt64] = []
            var signaledFirstBridge = false
            let firstBridgeRunning = DispatchSemaphore(value: 0)
            let secondOpened = DispatchSemaphore(value: 0)
            init(status: FIDODeviceMatchStatus) { self.status = status }
        }
        let shared = Shared(status: .connected(yubiKey))
        defer {
            shared.lock.lock()
            let fds = shared.peerSockets
            shared.lock.unlock()
            for fd in fds { Darwin.close(fd) }
        }

        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))
        let replugged = FIDODeviceIdentity(
            registryID: 0x777,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0220_0000
        )
        let supervisor = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                shared.lock.lock()
                let alive = shared.alive
                let shouldSignal = !shared.signaledFirstBridge && shared.peerSockets.count == 1
                if shouldSignal { shared.signaledFirstBridge = true }
                shared.lock.unlock()
                if shouldSignal { shared.firstBridgeRunning.signal() }
                return alive
            },
            matchDevice: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.status
            },
            connect: {
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                shared.lock.lock()
                shared.peerSockets.append(pair[0])
                let count = shared.peerSockets.count
                shared.lock.unlock()
                if count > 1 {
                    let hello = FIDOFrame.hello(Array(repeating: 2, count: 16)).bytes
                    _ = hello.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 50,
            openDevice: { expectedRegistryID, _, _ in
                shared.lock.lock()
                shared.openedIDs.append(expectedRegistryID)
                shared.lock.unlock()
                if expectedRegistryID == replugged.registryID {
                    shared.secondOpened.signal()
                }
                return FIDOSimulatedDevice()
            }
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try supervisor.run() } catch { Issue.record("Supervisor should not exit: \(error)") }
            done.signal()
        }

        #expect(shared.firstBridgeRunning.wait(timeout: .now() + .seconds(2)) == .success)

        // Swap attachment without firing a watcher callback, then send HELLO on connection 1.
        shared.lock.lock()
        shared.status = .connected(replugged)
        let firstPeer = shared.peerSockets[0]
        shared.lock.unlock()

        let hello = FIDOFrame.hello(Array(repeating: 1, count: 16)).bytes
        try #require(hello.withUnsafeBytes { Darwin.write(firstPeer, $0.baseAddress, $0.count) } == hello.count)

        #expect(shared.secondOpened.wait(timeout: .now() + .seconds(2)) == .success)

        shared.lock.lock()
        let ids = shared.openedIDs
        shared.alive = false
        shared.lock.unlock()
        #expect(ids == [replugged.registryID])

        supervisor.stop()
        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @Test("duplicate-serial ambiguity persists across launcher checks, supervisor detection, and restarts until reselection")
    func duplicateSerialAmbiguityPersistsAcrossRestarts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-fido-ambiguous-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent(".omarchy-qemu-storage")
        try Data("omarchy-qemu-storage-root-v1\n".utf8).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)

        let settings = LauncherSettingsFile.vmSettings(legacy: nil, legacyIsWritable: false, adoptsLegacy: { false }, root: { root })
        let store = SecurityKeyPreferenceStore(storage: settings)
        let saved = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try store.save(SecurityKeyPreference(key: saved, isEnabled: true))

        let twin = FIDODeviceIdentity(
            registryID: 0x888,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0220_0000
        )

        let editor = SecurityKeyEditor(preference: store.load(), connected: [yubiKey], save: { _ in nil }, didClose: {})
        #expect(editor.saveEnabled)
        editor.reload(connected: [yubiKey, twin], requiresReselection: true)
        #expect(!editor.saveEnabled)
        editor.reload(connected: [])
        #expect(!editor.saveEnabled)

        // Direct launch check refuses ambiguous serials even before persistence updates.
        let blockedAtLaunch = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: store.load(),
            connected: [yubiKey, twin]
        )
        #expect(blockedAtLaunch.key == nil)
        #expect(blockedAtLaunch.environment[FIDODevicePolicy.environmentKey] == nil)

        // Observing ambiguity records requiresReselection on disk so unplugging one twin cannot authorize the other.
        let observed = store.loadAndRecordAmbiguity(connected: [yubiKey, twin])
        #expect(observed.requiresReselection)

        let afterUnplug = store.load()
        #expect(afterUnplug.requiresReselection)
        #expect(afterUnplug.activeKey == nil)
        let blockedAfterUnplug = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: afterUnplug,
            connected: [yubiKey]
        )
        #expect(blockedAfterUnplug.key == nil)
        #expect(blockedAfterUnplug.environment[FIDODevicePolicy.environmentKey] == nil)

        let menu = SecurityKeyMenuState.make(preference: afterUnplug, connected: [yubiKey], environment: [:])
        let presentation = StartMenuPresentation.securityKey(state: menu)
        #expect(!presentation.isGranted)
        #expect(presentation.warning != nil)

        // Turning off while locked must not offer Turn On without explicit reselection.
        try store.save(SecurityKeyPreference(key: saved, isEnabled: false, requiresReselection: true))
        let disabledMenu = SecurityKeyMenuState.make(preference: store.load(), connected: [yubiKey], environment: [:])
        #expect(StartMenuPresentation.securityKey(state: disabledMenu).toggleActionTitle == nil)

        // Explicit reselection clears the lockout.
        try store.save(SecurityKeyPreference(key: saved, isEnabled: true))
        #expect(!store.load().requiresReselection)
        let restored = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: store.load(),
            connected: [yubiKey]
        )
        #expect(restored.key == saved)
        #expect(restored.environment[FIDODevicePolicy.environmentKey] == saved.selector.wireValue)

        // Supervisor runtime detection also persists the lockout via recordAmbiguousIfMatching.
        store.recordAmbiguousIfMatching(saved.selector, selectionID: store.load().selectionID)
        #expect(store.load().requiresReselection)
    }

    @Test("supervisor keeps host sleep protection across reconnects until system wake")
    func supervisorKeepsSleepProtectionAcrossReconnects() throws {
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var connects = 0
            var openAttempts = 0
            var peerSockets: [Int32] = []
            var signaledFirstBridge = false
            let firstBridgeRunning = DispatchSemaphore(value: 0)
            let wakeOpened = DispatchSemaphore(value: 0)
        }
        let shared = Shared()
        defer {
            shared.lock.lock()
            let fds = shared.peerSockets
            shared.lock.unlock()
            for fd in fds { Darwin.close(fd) }
        }

        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))
        let supervisor = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                shared.lock.lock()
                let alive = shared.alive
                let shouldSignal = !shared.signaledFirstBridge && shared.connects == 1
                if shouldSignal { shared.signaledFirstBridge = true }
                shared.lock.unlock()
                if shouldSignal { shared.firstBridgeRunning.signal() }
                return alive
            },
            matchDevice: { .connected(yubiKey) },
            connect: {
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                shared.lock.lock()
                shared.connects += 1
                let count = shared.connects
                shared.peerSockets.append(pair[0])
                shared.lock.unlock()
                if count == 2 {
                    let hello = FIDOFrame.hello(Array(repeating: 9, count: 16)).bytes
                    _ = hello.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 40,
            openDevice: { _, _, _ in
                shared.lock.lock()
                shared.openAttempts += 1
                shared.lock.unlock()
                shared.wakeOpened.signal()
                return FIDOSimulatedDevice()
            }
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try supervisor.run() } catch { Issue.record("Supervisor should not exit: \(error)") }
            done.signal()
        }

        #expect(shared.firstBridgeRunning.wait(timeout: .now() + .seconds(2)) == .success)

        // Enter host sleep, then send HELLO on connection 1 to disconnect it.
        let ack = DispatchSemaphore(value: 0)
        supervisor.handleSystemSleep { ack.signal() }
        #expect(ack.wait(timeout: .now() + .seconds(2)) == .success)

        shared.lock.lock()
        let firstPeer = shared.peerSockets[0]
        shared.lock.unlock()
        let hello = FIDOFrame.hello(Array(repeating: 1, count: 16)).bytes
        try #require(hello.withUnsafeBytes { Darwin.write(firstPeer, $0.baseAddress, $0.count) } == hello.count)

        // Wait longer than busyBackoffMilliseconds and absentPollMilliseconds: supervisor must stay disconnected.
        Thread.sleep(forTimeInterval: 0.12)
        shared.lock.lock()
        let connectsDuringSleep = shared.connects
        let opensDuringSleep = shared.openAttempts
        shared.lock.unlock()
        #expect(connectsDuringSleep == 1)
        #expect(opensDuringSleep == 0)

        // Once the Mac wakes, supervisor reconnects and acquires cleanly.
        supervisor.handleSystemWake()
        #expect(shared.wakeOpened.wait(timeout: .now() + .seconds(2)) == .success)

        shared.lock.lock()
        shared.alive = false
        shared.lock.unlock()
        supervisor.stop()
        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @Test("supervisor retries failed ambiguity persistence, honors startup lockout after restart, and fails closed without sleep observation")
    func supervisorAmbiguityRetryRestartAndSleepObserverFailClosed() throws {
        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))

        // 1. Sleep observer registration failure fails closed instead of running unprotected.
        let unprotected = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: { true },
            matchDevice: { .connected(yubiKey) },
            connect: { throw HelperError.io("should not connect") },
            observeSystemSleep: true,
            startSleepObserver: { _, _ in nil },
            openDevice: { _, _, _ in FIDOSimulatedDevice() }
        )
        #expect(throws: HelperError.self) {
            try unprotected.run()
        }

        // 2. Transient persistence failure retries on subsequent evaluations until persisted.
        final class RetryState: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var status: FIDODeviceMatchStatus = .ambiguous
            var persistCalls = 0
            var connects = 0
            let persisted = DispatchSemaphore(value: 0)
        }
        let state = RetryState()
        let retrying = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                state.lock.lock(); defer { state.lock.unlock() }
                return state.alive
            },
            matchDevice: {
                state.lock.lock(); defer { state.lock.unlock() }
                return state.status
            },
            connect: {
                state.lock.lock(); state.connects += 1; state.lock.unlock()
                throw HelperError.io("should never connect while ambiguous")
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 20,
            onAmbiguousSerial: {
                state.lock.lock()
                state.persistCalls += 1
                let count = state.persistCalls
                // Remove second twin after the first (failed) persistence attempt.
                state.status = .connected(yubiKey)
                state.lock.unlock()
                if count >= 2 {
                    state.persisted.signal()
                    return true
                }
                return false
            },
            openDevice: { _, _, _ in FIDOSimulatedDevice() }
        )
        let done1 = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try retrying.run() } catch { Issue.record("Unexpected supervisor error: \(error)") }
            done1.signal()
        }
        #expect(state.persisted.wait(timeout: .now() + .seconds(2)) == .success)
        state.lock.lock()
        let connects1 = state.connects
        let persistCalls = state.persistCalls
        state.alive = false
        state.lock.unlock()
        retrying.stop()
        #expect(done1.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(connects1 == 0)
        #expect(persistCalls >= 2)

        // 3. A restarted supervisor initialized with initiallyAmbiguousLocked refuses to connect AND still retries persistence when not yet persisted.
        final class RestartState: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var connects = 0
            var persistRetries = 0
            let retried = DispatchSemaphore(value: 0)
        }
        let restartState = RestartState()
        let restarted = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                restartState.lock.lock(); defer { restartState.lock.unlock() }
                return restartState.alive
            },
            matchDevice: { .connected(yubiKey) },
            connect: {
                restartState.lock.lock(); restartState.connects += 1; restartState.lock.unlock()
                throw HelperError.io("should never connect when locked at startup")
            },
            absentPollMilliseconds: 20,
            initiallyAmbiguousLocked: true,
            initiallyAmbiguousPersisted: false,
            onAmbiguousSerial: {
                restartState.lock.lock()
                restartState.persistRetries += 1
                restartState.lock.unlock()
                restartState.retried.signal()
                return true
            },
            openDevice: { _, _, _ in FIDOSimulatedDevice() }
        )
        let done2 = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try restarted.run() } catch { Issue.record("Unexpected supervisor error: \(error)") }
            done2.signal()
        }
        #expect(restartState.retried.wait(timeout: .now() + .seconds(2)) == .success)
        Thread.sleep(forTimeInterval: 0.05)
        restartState.lock.lock()
        let connects2 = restartState.connects
        let retries2 = restartState.persistRetries
        restartState.alive = false
        restartState.lock.unlock()
        restarted.stop()
        #expect(done2.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(connects2 == 0)
        #expect(retries2 == 1)

        // 4. An unreadable settings directory returns false instead of silently succeeding.
        let missingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-fido-unreadable-\(UUID().uuidString)", isDirectory: true)
        let unreadableSettings = LauncherSettingsFile.vmSettings(
            legacy: nil,
            legacyIsWritable: false,
            adoptsLegacy: { false },
            root: { missingRoot }
        )
        let unreadableStore = SecurityKeyPreferenceStore(storage: unreadableSettings)
        #expect(!unreadableStore.recordAmbiguousIfMatching(selector, selectionID: nil))
    }

    @Test("briefly overlapping same-serial keys lock out forwarding via ordered attachment events even when scans only see the replacement")
    func overlappingSameSerialEventsLockOutWithoutScanSeeingBoth() throws {
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var status: FIDODeviceMatchStatus
            var connects = 0
            var openedIDs: [UInt64] = []
            var persistedLockout = false
            var peerSockets: [Int32] = []
            var deliverEvent: (@Sendable (HostFIDODeviceEvent) -> Void)?
            let firstOpened = DispatchSemaphore(value: 0)
            let lockedOut = DispatchSemaphore(value: 0)
            init(status: FIDODeviceMatchStatus) { self.status = status }
        }
        let replacement = FIDODeviceIdentity(
            registryID: 0x502,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0240_0000
        )
        let shared = Shared(status: .connected(yubiKey))
        defer {
            shared.lock.lock()
            let fds = shared.peerSockets
            shared.lock.unlock()
            for fd in fds { Darwin.close(fd) }
        }

        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))
        let supervisor = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.alive
            },
            matchDevice: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.status
            },
            connect: {
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                shared.lock.lock()
                shared.connects += 1
                let count = shared.connects
                shared.peerSockets.append(pair[0])
                shared.lock.unlock()
                let hello = FIDOFrame.hello(Array(repeating: UInt8(count), count: 16)).bytes
                _ = hello.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 30,
            startWatcher: { callback in
                shared.lock.lock()
                shared.deliverEvent = callback
                shared.lock.unlock()
                // Match IOHIDManagerActivate initial enumeration of the already-connected key.
                callback(.attached(yubiKey))
                return {}
            },
            onAmbiguousSerial: {
                shared.lock.lock()
                shared.persistedLockout = true
                shared.lock.unlock()
                shared.lockedOut.signal()
                return true
            },
            openDevice: { expectedRegistryID, _, _ in
                shared.lock.lock()
                shared.openedIDs.append(expectedRegistryID)
                let count = shared.openedIDs.count
                shared.lock.unlock()
                if count == 1 { shared.firstOpened.signal() }
                return FIDOSimulatedDevice()
            }
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try supervisor.run() } catch { Issue.record("Unexpected supervisor error: \(error)") }
            done.signal()
        }
        #expect(shared.firstOpened.wait(timeout: .now() + .seconds(2)) == .success)

        // Simulate matchDevice() already seeing only `replacement` (original unplugged before scan),
        // while ordered IOKit events report attachment of `replacement` before removal of `yubiKey`.
        shared.lock.lock()
        shared.status = .connected(replacement)
        let deliver = shared.deliverEvent
        shared.lock.unlock()
        deliver?(.attached(replacement))
        deliver?(.removed(registryID: yubiKey.registryID))

        #expect(shared.lockedOut.wait(timeout: .now() + .seconds(2)) == .success)
        // Wait longer than the 200 ms reconnect backoff to confirm the replacement is never acquired.
        Thread.sleep(forTimeInterval: 0.35)

        shared.lock.lock()
        let totalConnects = shared.connects
        let opened = shared.openedIDs
        let persisted = shared.persistedLockout
        shared.alive = false
        shared.lock.unlock()
        #expect(persisted)
        #expect(totalConnects == 1)
        #expect(opened == [yubiKey.registryID])

        supervisor.stop()
        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @Test("launcher watcher records overlapping same-serial keys before the refresh scan so the next launch requires reselection")
    func launcherWatcherOverlapLocksNextLaunchEvenIfScanSeesOnlyReplacement() throws {
        let suite = "omarchy-fido-launcher-overlap-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SecurityKeyPreferenceStore(defaults: defaults)
        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try store.save(SecurityKeyPreference(key: savedKey, isEnabled: true))

        let replacement = FIDODeviceIdentity(
            registryID: 0x509,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0240_0000
        )
        let tracker = HostFIDODeviceTracker()
        var refreshCalls = 0
        let deliver: (HostFIDODeviceEvent) -> Void = { event in
            HostFIDODeviceWatcher.handleLauncherEvent(
                event,
                tracker: tracker,
                recordTracked: { tracked in
                    _ = store.loadAndRecordAmbiguity(connected: tracked)
                },
                onChange: {
                    refreshCalls += 1
                }
            )
        }

        // Initial key connected, then replacement plugs in briefly before original unplugs.
        deliver(.attached(yubiKey))
        deliver(.attached(replacement))
        deliver(.removed(registryID: yubiKey.registryID))
        #expect(refreshCalls == 3)

        // Even when both the UI refresh and the next VM launch only ever scan `[replacement]`,
        // the saved preference is already locked and the launch refuses to forward `replacement`.
        let reloaded = store.loadAndRecordAmbiguity(connected: [replacement])
        #expect(reloaded.requiresReselection)
        #expect(reloaded.activeKey == nil)
        let launch = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: reloaded,
            connected: [replacement]
        )
        #expect(launch.key == nil)
        #expect(launch.environment[FIDODevicePolicy.environmentKey] == nil)
    }

    @Test("toggling the sharing switch across a duplicate-key overlap preserves selection ID and lockout in persistent and disposable stores")
    func switchToggleAcrossOverlapPreservesLockoutInPersistentAndDisposableStores() throws {
        let replacement = FIDODeviceIdentity(
            registryID: 0x50a,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0240_0000
        )
        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))

        _ = NSApplication.shared
        for isDisposable in [false, true] {
            let fixture = try LauncherSettingsFixture()
            try fixture.markWorkspace()

            let persistent = SecurityKeyPreferenceStore(storage: fixture.vmSettings(legacy: false))
            let store = SecurityKeySessionStore(persistent: persistent, isDisposable: isDisposable)
            try store.save(SecurityKeyPreference(key: savedKey, isEnabled: true))
            let originalID = try #require(store.load().selectionID)

            var connected = [yubiKey]
            var saveCalls = 0
            let window = StartMenuWindow(
                accessibilityStatus: { .granted },
                microphoneStatus: { .authorized },
                requestAccessibility: {},
                requestMicrophone: { $0(true) },
                canResetStorage: false,
                storageLocation: { nil },
                storageLocationURL: { nil },
                storageLocationStatus: { .defaultLocation },
                validateStorageLocation: { _ in nil },
                chooseStorageLocation: { _ in nil },
                useDefaultStorageLocation: {},
                sharedFolderStatus: { .disabled },
                chooseSharedFolder: { _ in nil },
                setSharedFolderEnabled: { _ in },
                securityKeyStatus: {
                    SecurityKeyMenuState.make(
                        preference: store.loadAndRecordAmbiguity(connected: connected),
                        connected: connected,
                        environment: [:]
                    )
                },
                connectedSecurityKeys: { connected },
                saveSecurityKey: { preference in
                    saveCalls += 1
                    do { try store.save(preference); return nil } catch { return error.localizedDescription }
                },
                setSecurityKeyEnabled: { enabled, expectedSelector in
                    do {
                        try store.setEnabled(enabled, expectedSelector: expectedSelector)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                },
                launch: {}
            )
            defer { window.dismiss() }
            window.prepareForPresentation(visibleFrame: nil)
            #expect(window.state.securityKeyState.isEnabled)
            #expect(!window.state.securityKeyState.requiresReselection)

            // Watcher observes the brief duplicate-key overlap and original unplugs before the UI refreshes.
            let tracker = HostFIDODeviceTracker()
            let deliver: (HostFIDODeviceEvent) -> Void = { event in
                HostFIDODeviceWatcher.handleLauncherEvent(
                    event,
                    tracker: tracker,
                    recordTracked: { tracked in
                        _ = store.loadAndRecordAmbiguity(connected: tracked)
                    },
                    onChange: {}
                )
            }
            deliver(.attached(yubiKey))
            deliver(.attached(replacement))
            deliver(.removed(registryID: yubiKey.registryID))
            connected = [replacement]

            // User flips the switch off (and even back on) from the pre-overlap UI state.
            window.actions.setSecurityKeyEnabled(false)
            #expect(saveCalls == 0)
            #expect(store.load().selectionID == originalID)
            #expect(store.load().requiresReselection)
            #expect(!store.load().isEnabled)

            window.actions.setSecurityKeyEnabled(true)
            #expect(saveCalls == 0)
            #expect(store.load().selectionID == originalID)
            #expect(store.load().requiresReselection)
            #expect(store.load().isEnabled)

            // Next launch still refuses to forward `replacement` until explicitly chosen again.
            let lockedPreference = store.loadAndRecordAmbiguity(connected: [replacement])
            #expect(lockedPreference.requiresReselection)
            #expect(lockedPreference.activeKey == nil)
            let blockedLaunch = SecurityKeyLaunchConfiguration.make(
                baseEnvironment: [:],
                preference: lockedPreference,
                connected: [replacement]
            )
            #expect(blockedLaunch.key == nil)
            #expect(blockedLaunch.environment[FIDODevicePolicy.environmentKey] == nil)

            // Explicit reselection creates a fresh selection ID and unlocks forwarding.
            let reselected = try #require(SavedSecurityKey(device: replacement, among: [replacement]))
            try store.save(SecurityKeyPreference(key: reselected, isEnabled: true))
            let unlocked = store.load()
            #expect(unlocked.selectionID != nil && unlocked.selectionID != originalID)
            #expect(!unlocked.requiresReselection)
            let allowedLaunch = SecurityKeyLaunchConfiguration.make(
                baseEnvironment: [:],
                preference: unlocked,
                connected: [replacement]
            )
            #expect(allowedLaunch.key == reselected)
            #expect(allowedLaunch.environment[FIDODevicePolicy.environmentKey] == reselected.selector.wireValue)
        }
    }

    @Test("toggling sharing before a delayed ambiguity write still matches the saved selection ID")
    func switchToggleBeforeDelayedAmbiguityWriteStillMatchesSelectionID() throws {
        let suite = "omarchy-fido-toggle-order-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SecurityKeyPreferenceStore(defaults: defaults)
        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try store.save(SecurityKeyPreference(key: savedKey, isEnabled: true))
        let originalID = try #require(store.load().selectionID)

        try store.setEnabled(false)
        #expect(store.load().selectionID == originalID)
        #expect(!store.load().isEnabled)

        #expect(store.recordAmbiguousIfMatching(savedKey.selector, selectionID: originalID))
        let locked = store.load()
        #expect(locked.selectionID == originalID)
        #expect(locked.requiresReselection)
        #expect(!locked.isEnabled)
    }

    @Test("toggling fails on an offline workspace and does not enable a concurrently replaced key")
    func switchToggleRejectsOfflineWorkspaceAndStaleSelector() throws {
        let fixture = try LauncherSettingsFixture()
        try fixture.markWorkspace()
        let store = SecurityKeyPreferenceStore(storage: fixture.vmSettings())
        let firstKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        let secondKey = try #require(SavedSecurityKey(device: portOnlyKey, among: [portOnlyKey]))
        try store.save(SecurityKeyPreference(key: firstKey, isEnabled: false))

        // Another launcher switches the saved selection to `secondKey` (still disabled).
        try store.save(SecurityKeyPreference(key: secondKey, isEnabled: false))
        // A stale switch targeting `firstKey` must not enable `secondKey`.
        try store.setEnabled(true, expectedSelector: firstKey.selector)
        #expect(store.load().key == secondKey)
        #expect(!store.load().isEnabled)

        // When the workspace disappears offline, disabling must report an error instead of silently succeeding.
        try store.save(SecurityKeyPreference(key: firstKey, isEnabled: true))
        let offline = fixture.root.appendingPathExtension("offline")
        try FileManager.default.moveItem(at: fixture.root, to: offline)
        defer { try? FileManager.default.removeItem(at: offline) }
        #expect(throws: (any Error).self) {
            try store.setEnabled(false, expectedSelector: firstKey.selector)
        }
        try FileManager.default.moveItem(at: offline, to: fixture.root)
        #expect(store.load().isEnabled)
    }

    @Test("pre-init toggle re-reads the initialized workspace instead of overwriting a bridge lockout")
    func preInitToggleDoesNotOverwriteLockoutWhenWorkspaceInitializesConcurrently() throws {
        final class InitInjectingStorage: LauncherSettingsStorage {
            let wrapped: LauncherSettingsFile
            let onFirstUpdate: () throws -> Void
            var armed = false
            var fired = false

            init(_ wrapped: LauncherSettingsFile, onFirstUpdate: @escaping () throws -> Void) {
                self.wrapped = wrapped
                self.onFirstUpdate = onFirstUpdate
            }

            func settingData(forKey key: String) -> Data? { wrapped.settingData(forKey: key) }
            func setSettingData(_ data: Data, forKey key: String) throws { try wrapped.setSettingData(data, forKey: key) }
            func removeSetting(forKey key: String) throws { try wrapped.removeSetting(forKey: key) }
            var untrustedReason: String? { wrapped.untrustedReason }

            func updateSettingData(forKey key: String, _ change: (Data?) throws -> Data?) throws {
                try wrapped.updateSettingData(forKey: key) { current in
                    if self.armed && !self.fired {
                        self.fired = true
                        try self.onFirstUpdate()
                    }
                    return try change(current)
                }
            }
        }

        let fixture = try LauncherSettingsFixture()
        let launcherSettings = fixture.vmSettings()
        let bridgeSettings = fixture.vmSettings(writable: false, adopts: false)
        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))

        // Simulate workspace initialization + another process's bridge lockout occurring
        // between the pre-init read and the post-write readiness check inside setEnabled().
        let spy = InitInjectingStorage(launcherSettings) {
            try fixture.markWorkspace()
            try bridgeSettings.updateSettingData(forKey: SecurityKeyPreferenceStore.key) { current in
                guard let current,
                      var object = try JSONSerialization.jsonObject(with: current) as? [String: Any] else {
                    return nil
                }
                object["requiresReselection"] = true
                return try JSONSerialization.data(withJSONObject: object)
            }
        }
        let launcher = SecurityKeyPreferenceStore(storage: spy)
        try launcher.save(SecurityKeyPreference(key: savedKey, isEnabled: true))
        let originalID = try #require(launcher.load().selectionID)

        spy.armed = true
        try launcher.setEnabled(false, expectedSelector: savedKey.selector)

        let finalPreference = SecurityKeyPreferenceStore(storage: fixture.vmSettings(legacy: false)).load()
        #expect(finalPreference.selectionID == originalID)
        #expect(finalPreference.requiresReselection)
        #expect(!finalPreference.isEnabled)
    }

    @Test("clean unplug before replug does not falsely lock out even when a scan races removal")
    func cleanUnplugBeforeReplugNeverFalselyLocksOut() throws {
        let tracker = HostFIDODeviceTracker()
        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))
        let replugged = FIDODeviceIdentity(
            registryID: 0x503,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0240_0000
        )
        #expect(FIDODevicePolicy.match(selector: selector, from: tracker.apply(.attached(yubiKey))) == .connected(yubiKey))
        #expect(FIDODevicePolicy.match(selector: selector, from: tracker.apply(.removed(registryID: yubiKey.registryID))) == .absent)
        #expect(FIDODevicePolicy.match(selector: selector, from: tracker.apply(.attached(replugged))) == .connected(replugged))
    }

    @Test("sleep release timeout force-closes a stalled HID write before acknowledging sleep and recovers after wake without waiting for the stalled write")
    func sleepTimeoutForceClosesStalledWriteAndRecoversAfterWake() throws {
        final class DelayedWriteDevice: FIDOReportDevice, @unchecked Sendable {
            private let lock = NSLock()
            let writeStarted = DispatchSemaphore(value: 0)
            let releaseWrite = DispatchSemaphore(value: 0)
            let writeExited = DispatchSemaphore(value: 0)
            var closeCount = 0
            var writes: [[UInt8]] = []
            var onEcho: (([UInt8]) -> Void)?
            let shouldDelay: Bool

            init(shouldDelay: Bool, onEcho: (([UInt8]) -> Void)? = nil) {
                self.shouldDelay = shouldDelay
                self.onEcho = onEcho
            }

            func write(_ report: [UInt8]) throws {
                lock.lock()
                writes.append(report)
                lock.unlock()
                if shouldDelay {
                    writeStarted.signal()
                    _ = releaseWrite.wait(timeout: .now() + .seconds(5))
                    writeExited.signal()
                } else {
                    onEcho?(report)
                }
            }

            func close() {
                lock.lock()
                closeCount += 1
                lock.unlock()
            }

            var closes: Int {
                lock.lock(); defer { lock.unlock() }
                return closeCount
            }
        }

        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var connects = 0
            var peerSockets: [Int32] = []
            var firstDevice: DelayedWriteDevice?
            var secondDevice: DelayedWriteDevice?
            let firstCreated = DispatchSemaphore(value: 0)
            let secondEchoed = DispatchSemaphore(value: 0)
        }
        let shared = Shared()
        defer {
            shared.lock.lock()
            let fds = shared.peerSockets
            let stalled = shared.firstDevice
            shared.lock.unlock()
            stalled?.releaseWrite.signal()
            for fd in fds { Darwin.close(fd) }
        }

        let stalledPacket = FIDOSimulatedFixtures.report(channel: 0x1111_2222)
        let wakePacket = FIDOSimulatedFixtures.report(channel: 0x3333_4444)
        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))
        let supervisor = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.alive
            },
            matchDevice: { .connected(yubiKey) },
            connect: {
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                shared.lock.lock()
                shared.connects += 1
                let count = shared.connects
                shared.peerSockets.append(pair[0])
                shared.lock.unlock()
                let nonce = Array(repeating: UInt8(count), count: 16)
                let packet = count == 1 ? stalledPacket : wakePacket
                let wire = FIDOFrame.hello(nonce).bytes + FIDOFrame.report(packet).bytes
                _ = wire.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 20,
            sleepReleaseTimeout: .milliseconds(80),
            openDevice: { _, received, _ in
                shared.lock.lock()
                let isFirst = shared.firstDevice == nil
                let dev = DelayedWriteDevice(shouldDelay: isFirst) { report in
                    received(report)
                    shared.secondEchoed.signal()
                }
                if isFirst { shared.firstDevice = dev } else { shared.secondDevice = dev }
                shared.lock.unlock()
                if isFirst { shared.firstCreated.signal() }
                return dev
            }
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try supervisor.run() } catch { Issue.record("Unexpected supervisor error: \(error)") }
            done.signal()
        }

        #expect(shared.firstCreated.wait(timeout: .now() + .seconds(3)) == .success)
        shared.lock.lock()
        let firstDevice = shared.firstDevice
        shared.lock.unlock()
        let stalledDevice = try #require(firstDevice)
        #expect(stalledDevice.writeStarted.wait(timeout: .now() + .seconds(3)) == .success)

        // Sleep hits the 80 ms timeout and MUST force-close the stalled device BEFORE acknowledging.
        let ack = DispatchSemaphore(value: 0)
        let closeCountAtAckLock = NSLock()
        var closeCountAtAck = 0
        supervisor.handleSystemSleep {
            closeCountAtAckLock.lock()
            closeCountAtAck = stalledDevice.closes
            closeCountAtAckLock.unlock()
            ack.signal()
        }
        #expect(ack.wait(timeout: .now() + .seconds(2)) == .success)
        closeCountAtAckLock.lock()
        let closedBeforeAck = closeCountAtAck
        closeCountAtAckLock.unlock()
        #expect(closedBeforeAck == 1)

        // Wake the Mac while the old HID write is STILL blocked: supervisor must detach the
        // stalled bridge, reconnect cleanly on wake, and forward reports without waiting.
        supervisor.handleSystemWake()
        #expect(shared.secondEchoed.wait(timeout: .now() + .seconds(3)) == .success)

        // Releasing the old stalled write afterward must unwind cleanly without double-closing.
        stalledDevice.releaseWrite.signal()
        #expect(stalledDevice.writeExited.wait(timeout: .now() + .seconds(2)) == .success)

        shared.lock.lock()
        shared.alive = false
        shared.lock.unlock()
        supervisor.stop()
        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(stalledDevice.closes == 1)
    }

    @Test("abort during a stalled cancellation write still force-closes the physical HID handle once")
    func abortDuringStalledCancellationWriteClosesHandleOnce() throws {
        final class StalledCancelDevice: FIDOReportDevice, @unchecked Sendable {
            let lock = NSLock()
            let cancelWriteStarted = DispatchSemaphore(value: 0)
            let releaseCancelWrite = DispatchSemaphore(value: 0)
            var writeCount = 0
            var closeCount = 0
            func write(_ report: [UInt8]) throws {
                lock.lock()
                writeCount += 1
                let n = writeCount
                lock.unlock()
                if n == 2 {
                    cancelWriteStarted.signal()
                    _ = releaseCancelWrite.wait(timeout: .now() + .seconds(3))
                }
            }
            func close() {
                lock.lock()
                closeCount += 1
                lock.unlock()
            }
            var closes: Int {
                lock.lock(); defer { lock.unlock() }
                return closeCount
            }
        }
        let dev = StalledCancelDevice()
        defer { dev.releaseCancelWrite.signal() }
        let session = FIDOForwardingSession { dev }
        _ = try session.receive(.hello(Array(repeating: 0x11, count: 16)))
        _ = try session.receive(.report(FIDOSimulatedFixtures.report(channel: 0x2222_3333)))

        let closeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            session.close()
            closeDone.signal()
        }
        #expect(dev.cancelWriteStarted.wait(timeout: .now() + .seconds(2)) == .success)
        session.abort()
        #expect(dev.closes == 1)
        dev.releaseCancelWrite.signal()
        #expect(closeDone.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(dev.closes == 1)
    }

    @Test("a supported security key missing usable USB identifiers appears disabled with a neutral explanation, and disconnecting the last key shows the empty-state message")
    func supportedKeyWithoutSerialOrPortShowsDisabledRow() throws {
        _ = NSApplication.shared
        let noSerialOrPort = FIDODeviceIdentity(
            registryID: 0x601,
            name: "Mystery FIDO Key",
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0407,
            serialNumber: nil,
            locationId: nil
        )
        let missingVendorID = FIDODeviceIdentity(
            registryID: 0x602,
            name: "Vendorless Key",
            isSupported: true,
            vendorId: nil,
            productId: 0x0407,
            serialNumber: "SER12345",
            locationId: 0x0110_0000
        )
        let editor = SecurityKeyEditor(
            preference: .disabled,
            connected: [noSerialOrPort, missingVendorID],
            save: { _ in nil },
            didClose: {}
        )
        let popup = try #require(Mirror(reflecting: editor).children.first { $0.label == "devices" }?.value as? NSPopUpButton)
        let detail = try #require(Mirror(reflecting: editor).children.first { $0.label == "detail" }?.value as? NSTextField)
        #expect(popup.numberOfItems == 2)
        #expect(popup.item(at: 0)?.isEnabled == false)
        #expect(popup.item(at: 0)?.title.contains("Mystery FIDO Key") == true)
        #expect(popup.item(at: 0)?.title.contains("cannot be saved automatically") == true)
        #expect(popup.item(at: 1)?.isEnabled == false)
        #expect(popup.item(at: 1)?.title.contains("Vendorless Key") == true)
        #expect(popup.item(at: 1)?.title.contains("cannot be saved automatically") == true)
        #expect(detail.stringValue.contains("lack usable USB identifiers"))
        #expect(editor.selectedKey == nil)
        #expect(!editor.saveEnabled)

        // Disconnecting the last selected key shows the empty-state message even though a
        // disabled "Disconnected:" placeholder remains in the popup.
        let disconnectingEditor = SecurityKeyEditor(
            preference: .disabled,
            connected: [yubiKey],
            save: { _ in nil },
            didClose: {}
        )
        disconnectingEditor.reload(connected: [])
        let disconnectingPopup = try #require(Mirror(reflecting: disconnectingEditor).children.first { $0.label == "devices" }?.value as? NSPopUpButton)
        let disconnectingDetail = try #require(Mirror(reflecting: disconnectingEditor).children.first { $0.label == "detail" }?.value as? NSTextField)
        #expect(disconnectingPopup.numberOfItems == 1)
        #expect(disconnectingPopup.item(at: 0)?.title.hasPrefix("Disconnected:") == true)
        #expect(disconnectingDetail.stringValue.contains("No supported USB security keys are connected"))
        #expect(!disconnectingEditor.saveEnabled)
    }

    @Test("switching VMs mid-read never migrates or deletes another VM's staged security key")
    func switchingVMMidReadDoesNotMoveStagedKeyBetweenVMs() throws {
        let suite = "dev.tryomarchy.test.fido-switch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let vmA = base.appendingPathComponent("vm-a", isDirectory: true)
        let vmB = base.appendingPathComponent("vm-b", isDirectory: true)
        try FileManager.default.createDirectory(at: vmA, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: vmB, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let markerA = vmA.appendingPathComponent(StorageLocationPolicy.rootMarkerName)
        FileManager.default.createFile(
            atPath: markerA.path,
            contents: Data((StorageLocationPolicy.rootMarkerContent + "\n").utf8),
            attributes: [.posixPermissions: 0o600]
        )

        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        // Stage a security key for uninitialized VM B.
        let storeB = SecurityKeyPreferenceStore(storage: LauncherSettingsFile.vmSettings(
            legacy: defaults, legacyIsWritable: true, adoptsLegacy: { false }, root: { vmB }
        ))
        try storeB.save(SecurityKeyPreference(key: savedKey, isEnabled: true))
        #expect(storeB.load().activeKey == savedKey)

        // Simulate switching from VM A to VM B right after the first root lookup during a read.
        var rootLookups = 0
        let switchingSettings = LauncherSettingsFile.vmSettings(
            legacy: defaults,
            legacyIsWritable: true,
            adoptsLegacy: { false },
            root: {
                rootLookups += 1
                return rootLookups == 1 ? vmA : vmB
            }
        )
        let switchingStore = SecurityKeyPreferenceStore(storage: switchingSettings)
        #expect(switchingStore.load() == .disabled)
        #expect(rootLookups == 1)

        // VM A must not have adopted VM B's key, and VM B's staged key must still be intact.
        let storeA = SecurityKeyPreferenceStore(storage: LauncherSettingsFile.vmSettings(
            legacy: defaults, legacyIsWritable: true, adoptsLegacy: { false }, root: { vmA }
        ))
        #expect(storeA.load() == .disabled)
        #expect(storeB.load().activeKey == savedKey)
    }

    @Test("matching FIDO environment override keeps the saved selection ID for lockout while unrelated overrides do not")
    func matchingOverridePreservesSelectionIDForLockoutWhileUnrelatedOverrideDoesNot() throws {
        let fixture = try LauncherSettingsFixture()
        try fixture.markWorkspace()
        let store = SecurityKeyPreferenceStore(storage: fixture.vmSettings())
        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))
        try store.save(SecurityKeyPreference(key: savedKey, isEnabled: true))
        let saved = store.load()
        let savedID = try #require(saved.selectionID)

        // Unrelated override must not carry the saved VM's selection ID.
        let unrelatedSelector = FIDODeviceSelector.serial(vendorId: 0x1050, productId: 0x0407, serial: "OTHER999")
        let unrelatedLaunch = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [FIDODevicePolicy.environmentKey: unrelatedSelector.wireValue],
            preference: saved,
            connected: [yubiKey]
        )
        #expect(unrelatedLaunch.environment[SecurityKeyPreferenceStore.selectionEnvironmentKey] == nil)

        // Matching serial override carries the saved selection ID so a bridge lockout persists for later launches.
        let matchingLaunch = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [FIDODevicePolicy.environmentKey: savedKey.selector.wireValue],
            preference: saved,
            connected: [yubiKey]
        )
        #expect(matchingLaunch.environment[SecurityKeyPreferenceStore.selectionEnvironmentKey] == savedID.uuidString)

        let bridge = SecurityKeyPreferenceStore(storage: fixture.vmSettings(writable: false, adopts: false))
        let envID = try #require(matchingLaunch.environment[SecurityKeyPreferenceStore.selectionEnvironmentKey].flatMap(UUID.init(uuidString:)))
        #expect(bridge.recordAmbiguousIfMatching(savedKey.selector, selectionID: envID))

        // Next ordinary launch without the override refuses to forward the remaining twin.
        let twin = FIDODeviceIdentity(
            registryID: 0x709,
            name: yubiKey.name,
            isSupported: true,
            vendorId: yubiKey.vendorId,
            productId: yubiKey.productId,
            serialNumber: yubiKey.serialNumber,
            locationId: 0x0240_0000
        )
        let ordinaryLaunch = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:],
            preference: store.load(),
            connected: [twin]
        )
        #expect(ordinaryLaunch.key == nil)
        #expect(ordinaryLaunch.environment[FIDODevicePolicy.environmentKey] == nil)
    }

    @Test("explicit pre-boot state root allows staging save and reset while offline VM folders stay protected")
    func newExplicitStateRootAllowsPreBootSaveAndResetWhileOfflineFolderStaysProtected() throws {
        let suite = "dev.tryomarchy.test.fido-explicit-root-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("omarchy-explicit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        let newRoot = parent.appendingPathComponent("first-boot-vm", isDirectory: true)
        let savedKey = try #require(SavedSecurityKey(device: yubiKey, among: [yubiKey]))

        // Explicit OMARCHY_QEMU_GPU_STATE_ROOT before first boot: Save and Reset both succeed.
        let explicitSettings = LauncherSettingsFile.vmSettings(
            legacy: defaults,
            legacyIsWritable: true,
            adoptsLegacy: { false },
            allowsMissingRoot: true,
            root: { newRoot }
        )
        let explicitStore = SecurityKeyPreferenceStore(storage: explicitSettings)
        try explicitStore.save(.disabled)
        try explicitStore.save(SecurityKeyPreference(key: savedKey, isEnabled: true))
        #expect(explicitStore.load().activeKey == savedKey)
        try explicitStore.save(.disabled)
        #expect(explicitStore.load() == .disabled)

        // An unmounted /Volumes/... path stays rejected even with allowsMissingFolder.
        let offlineVolume = URL(fileURLWithPath: "/Volumes/UnmountedOmarchyDrive-\(UUID().uuidString)/vm", isDirectory: true)
        #expect(!StorageLocationPolicy.canStageSettings(in: offlineVolume, environment: [:], allowsMissingFolder: true))

        // A missing custom VM folder without explicit state-root override stays protected.
        let offlineCustomSettings = LauncherSettingsFile.vmSettings(
            legacy: defaults,
            legacyIsWritable: true,
            adoptsLegacy: { false },
            allowsMissingRoot: false,
            root: { newRoot }
        )
        let offlineStore = SecurityKeyPreferenceStore(storage: offlineCustomSettings)
        #expect(throws: (any Error).self) { try offlineStore.save(SecurityKeyPreference(key: savedKey, isEnabled: true)) }
        #expect(throws: (any Error).self) { try offlineStore.save(.disabled) }
    }

    @Test("security key picker disables autoenablesItems so disabled rows stay disabled after menu validation and mixed hotplug")
    func securityKeyEditorDisablesAutoenablesItemsAcrossMenuValidationAndMixedHotplug() throws {
        _ = NSApplication.shared
        let noSerialOrPort = FIDODeviceIdentity(
            registryID: 0x610,
            name: "Mystery Key",
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0407,
            serialNumber: nil,
            locationId: nil
        )
        let editor = SecurityKeyEditor(
            preference: .disabled,
            connected: [unsupportedKey, noSerialOrPort, yubiKey],
            save: { _ in nil },
            didClose: {}
        )
        let popup = try #require(Mirror(reflecting: editor).children.first { $0.label == "devices" }?.value as? NSPopUpButton)
        #expect(!popup.autoenablesItems)
        popup.menu?.update()
        #expect(popup.numberOfItems == 3)
        #expect(popup.item(at: 0)?.isEnabled == false)
        #expect(popup.item(at: 1)?.isEnabled == false)
        #expect(popup.item(at: 2)?.isEnabled == true)
        #expect(editor.selectedKey?.matches(yubiKey) == true)
        #expect(editor.saveEnabled)

        // Hotplug unplugging the selectable key leaves only disabled rows + Disconnected placeholder.
        editor.reload(connected: [unsupportedKey, noSerialOrPort])
        popup.menu?.update()
        #expect(popup.numberOfItems == 3)
        #expect(popup.item(at: 0)?.isEnabled == false)
        #expect(popup.item(at: 1)?.isEnabled == false)
        #expect(popup.item(at: 2)?.isEnabled == false)
        #expect(popup.item(at: 2)?.title.hasPrefix("Disconnected:") == true)
        #expect(editor.selectedKey == nil)
        #expect(!editor.saveEnabled)

        // Hotplugging a different selectable key keeps disabled rows disabled while enabling the new key.
        editor.reload(connected: [unsupportedKey, portOnlyKey])
        popup.menu?.update()
        #expect(popup.item(at: 0)?.isEnabled == false)
        #expect(popup.item(at: 1)?.isEnabled == true)
        #expect(popup.item(at: 2)?.isEnabled == false)
        #expect(!editor.saveEnabled)
    }

    @Test("sleep release timeout acknowledges sleep and recovers on wake even when close() itself stalls")
    func sleepTimeoutAcknowledgesEvenWhenDeviceCloseStalls() throws {
        final class StalledCloseDevice: FIDOReportDevice, @unchecked Sendable {
            let writeStarted = DispatchSemaphore(value: 0)
            let releaseWrite = DispatchSemaphore(value: 0)
            let closeStarted = DispatchSemaphore(value: 0)
            let releaseClose = DispatchSemaphore(value: 0)
            let shouldStall: Bool
            let onEcho: (([UInt8]) -> Void)?

            init(shouldStall: Bool, onEcho: (([UInt8]) -> Void)? = nil) {
                self.shouldStall = shouldStall
                self.onEcho = onEcho
            }

            func write(_ report: [UInt8]) throws {
                if shouldStall {
                    writeStarted.signal()
                    _ = releaseWrite.wait(timeout: .now() + .seconds(5))
                } else {
                    onEcho?(report)
                }
            }

            func close() {
                if shouldStall {
                    closeStarted.signal()
                    _ = releaseClose.wait(timeout: .now() + .seconds(5))
                }
            }
        }

        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var connects = 0
            var peerSockets: [Int32] = []
            var firstDevice: StalledCloseDevice?
            let firstCreated = DispatchSemaphore(value: 0)
            let secondEchoed = DispatchSemaphore(value: 0)
        }
        let shared = Shared()
        defer {
            shared.lock.lock()
            let fds = shared.peerSockets
            let stalled = shared.firstDevice
            shared.lock.unlock()
            stalled?.releaseWrite.signal()
            stalled?.releaseClose.signal()
            for fd in fds { Darwin.close(fd) }
        }

        let stalledPacket = FIDOSimulatedFixtures.report(channel: 0x4444_5555)
        let wakePacket = FIDOSimulatedFixtures.report(channel: 0x6666_7777)
        let selector = try #require(yubiKey.stableSelector(among: [yubiKey]))
        let supervisor = try NativeFIDOSupervisor(
            selector: selector,
            processAlive: {
                shared.lock.lock(); defer { shared.lock.unlock() }
                return shared.alive
            },
            matchDevice: { .connected(yubiKey) },
            connect: {
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                shared.lock.lock()
                shared.connects += 1
                let count = shared.connects
                shared.peerSockets.append(pair[0])
                shared.lock.unlock()
                let nonce = Array(repeating: UInt8(count), count: 16)
                let packet = count == 1 ? stalledPacket : wakePacket
                let wire = FIDOFrame.hello(nonce).bytes + FIDOFrame.report(packet).bytes
                _ = wire.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            absentPollMilliseconds: 20,
            sleepReleaseTimeout: .milliseconds(80),
            sleepAbortTimeout: .milliseconds(80),
            openDevice: { _, received, _ in
                shared.lock.lock()
                let isFirst = shared.firstDevice == nil
                shared.lock.unlock()
                if isFirst {
                    let dev = StalledCloseDevice(shouldStall: true)
                    shared.lock.lock()
                    shared.firstDevice = dev
                    shared.lock.unlock()
                    shared.firstCreated.signal()
                    return dev
                }
                return StalledCloseDevice(shouldStall: false) { report in
                    received(report)
                    if report == wakePacket { shared.secondEchoed.signal() }
                }
            }
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try supervisor.run() } catch { Issue.record("Unexpected supervisor error: \(error)") }
            done.signal()
        }
        #expect(shared.firstCreated.wait(timeout: .now() + .seconds(2)) == .success)
        let stalledDevice = try #require({
            shared.lock.lock(); defer { shared.lock.unlock() }
            return shared.firstDevice
        }())
        #expect(stalledDevice.writeStarted.wait(timeout: .now() + .seconds(2)) == .success)

        // Trigger sleep while BOTH write() and close() are wedged: acknowledge() must still fire promptly.
        let ack = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            supervisor.handleSystemSleep { ack.signal() }
        }
        #expect(stalledDevice.closeStarted.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(ack.wait(timeout: .now() + .seconds(2)) == .success)

        // Wake recovers on a fresh channel even while both old write() and old close() stay blocked.
        supervisor.handleSystemWake()
        #expect(shared.secondEchoed.wait(timeout: .now() + .seconds(3)) == .success)

        stalledDevice.releaseWrite.signal()
        stalledDevice.releaseClose.signal()
        shared.lock.lock()
        shared.alive = false
        shared.lock.unlock()
        supervisor.stop()
        #expect(done.wait(timeout: .now() + .seconds(2)) == .success)
    }
}
