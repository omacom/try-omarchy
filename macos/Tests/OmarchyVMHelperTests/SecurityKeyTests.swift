import AppKit
import Darwin
import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Security key selection and UI", .serialized)
@MainActor
struct SecurityKeyTests {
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
        serialNumber: "ABC",
        locationId: 0x0130_0000
    )

    @Test("stable selectors round-trip wire format and reject malformed values")
    func selectorParsing() {
        let serialSelector = FIDODeviceSelector.serial(vendorId: 0x1050, productId: 0x0407, serial: "YK-5C 99")
        #expect(serialSelector.isPersistable)
        #expect(FIDODeviceSelector.parse(serialSelector.wireValue) == serialSelector)

        let portSelector = FIDODeviceSelector.port(vendorId: 0x1050, productId: 0x0120, locationId: 0x8024_0000)
        #expect(portSelector.isPersistable)
        #expect(FIDODeviceSelector.parse(portSelector.wireValue) == portSelector)

        let regSelector = FIDODeviceSelector.registryID(0x2a)
        #expect(!regSelector.isPersistable)
        #expect(FIDODeviceSelector.parse("0x2a") == regSelector)

        for invalid in [
            "",
            "0x0",
            "vid=1050,pid=0407,serial=",
            "vid=1050,pid=0407,serial=abc",
            "vid=1050,pid=0407,serial=30303030",
            "vid=1050,pid=0407,serial=00",
            "vid=1050,pid=0407,location=0x0",
            "vid=1050,pid=0407,location=0x01000000",
            "vid=105,pid=0407,location=0x01100000",
            "vid=1050,pid=0407,serial=3132,extra=1",
            "vid=1050,pid=0407,serial=3132;rm",
        ] {
            #expect(FIDODeviceSelector.parse(invalid) == nil, "should reject \(invalid)")
        }
    }

    @Test("serial selector survives port changes and replugs; port selector survives same-port replugs without substituting twins")
    func stableMatching() {
        let serialSelector = yubiKey.stableSelector(among: [yubiKey, portOnlyKey])
        #expect(serialSelector == .serial(vendorId: 0x1050, productId: 0x0407, serial: "12345678"))
        var movedYubiKey = yubiKey
        movedYubiKey = FIDODeviceIdentity(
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
        #expect(portSelector == .port(vendorId: 0x1050, productId: 0x0120, locationId: 0x0024_0000))
        let repluggedSamePort = FIDODeviceIdentity(
            registryID: 0x777,
            name: portOnlyKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0120,
            serialNumber: nil,
            locationId: 0x0024_0000
        )
        let twinOtherPort = FIDODeviceIdentity(
            registryID: 0x888,
            name: portOnlyKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0120,
            serialNumber: nil,
            locationId: 0x0124_0000
        )
        #expect(FIDODevicePolicy.selected(selector: portSelector!, from: [repluggedSamePort, twinOtherPort]) == repluggedSamePort)
        #expect(FIDODevicePolicy.selected(selector: portSelector!, from: [twinOtherPort]) == nil)

        // Duplicate serial numbers fall back to pinning the exact physical USB port.
        let duplicateSerialTwin = FIDODeviceIdentity(
            registryID: 0x555,
            name: yubiKey.name,
            isSupported: true,
            vendorId: 0x1050,
            productId: 0x0407,
            serialNumber: "12345678",
            locationId: 0x0210_0000
        )
        #expect(yubiKey.stableSelector(among: [yubiKey, duplicateSerialTwin])
            == .port(vendorId: 0x1050, productId: 0x0407, locationId: 0x0110_0000))
    }

    @Test("USB conflict detection allows unrelated devices and flags the same physical key")
    func usbConflictDetection() {
        let sdr = USBDeviceIdentity(vendorId: 0x0BDA, productId: 0x2838, name: "RTL-SDR", locationId: 0x0220_0000)
        let sameYubiAsUSB = USBDeviceIdentity(vendorId: 0x1050, productId: 0x0407, name: "YubiKey", locationId: 0x0110_0000)
        let otherYubiAsUSB = USBDeviceIdentity(vendorId: 0x1050, productId: 0x0407, name: "YubiKey", locationId: 0x0310_0000)
        let yubiSelector = yubiKey.stableSelector(among: [yubiKey])!

        #expect(!FIDODevicePolicy.conflictsWithUSB(selector: yubiSelector, connectedFIDO: [yubiKey], usbDevice: sdr))
        #expect(FIDODevicePolicy.conflictsWithUSB(selector: yubiSelector, connectedFIDO: [yubiKey], usbDevice: sameYubiAsUSB))
        #expect(!FIDODevicePolicy.conflictsWithUSB(selector: yubiSelector, connectedFIDO: [yubiKey], usbDevice: otherYubiAsUSB))
        #expect(FIDODevicePolicy.conflictsWithUSB(selector: yubiSelector, connectedFIDO: [], usbDevice: sameYubiAsUSB))
    }

    @Test("launch configuration keeps an enabled key active when unplugged so plugging it in later works")
    func launchConfiguration() {
        let saved = SavedSecurityKey(device: yubiKey, among: [yubiKey])!
        let pref = SecurityKeyPreference(key: saved, isEnabled: true)
        let sdr = USBDeviceIdentity(vendorId: 0x0BDA, productId: 0x2838, name: "RTL-SDR", locationId: 0x0220_0000)
        let sameUSB = USBDeviceIdentity(vendorId: 0x1050, productId: 0x0407, name: "YubiKey", locationId: 0x0110_0000)

        let unpluggedConfig = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:], preference: pref, connected: [], usbDevice: sdr
        )
        #expect(unpluggedConfig.key == saved)
        #expect(unpluggedConfig.environment[FIDODevicePolicy.environmentKey] == saved.selector.wireValue)

        let conflictingConfig = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [:], preference: pref, connected: [yubiKey], usbDevice: sameUSB
        )
        #expect(conflictingConfig.key == nil)
        #expect(conflictingConfig.environment[FIDODevicePolicy.environmentKey] == nil)

        let overrideConfig = SecurityKeyLaunchConfiguration.make(
            baseEnvironment: [FIDODevicePolicy.environmentKey: "0x2a"], preference: .disabled, connected: []
        )
        #expect(overrideConfig.environment[FIDODevicePolicy.environmentKey] == "0x2a")
    }

    @Test("preference store round-trips saved keys and refuses ephemeral registry selectors")
    func preferencePersistence() throws {
        let defaults = UserDefaults(suiteName: "dev.tryomarchy.test.security-key.\(UUID().uuidString)")!
        let store = SecurityKeyPreferenceStore(defaults: defaults)
        let saved = SavedSecurityKey(device: yubiKey, among: [yubiKey])!
        try store.save(SecurityKeyPreference(key: saved, isEnabled: true))
        #expect(store.load() == SecurityKeyPreference(key: saved, isEnabled: true))

        try store.save(SecurityKeyPreference(key: SavedSecurityKey(name: "Ephemeral", selector: .registryID(42)), isEnabled: true))
        #expect(store.load() == .disabled)
    }

    @Test("security key editor lists supported keys, disables unsupported ones, and reloads on hotplug")
    func editorReload() throws {
        _ = NSApplication.shared
        let editor = SecurityKeyEditor(
            preference: .disabled,
            connected: [unsupportedKey],
            save: { _ in nil },
            didClose: {}
        )
        #expect(editor.selectedKey == nil)

        editor.reload(connected: [unsupportedKey, yubiKey, portOnlyKey])
        #expect(editor.selectedKey == SavedSecurityKey(device: yubiKey, among: [unsupportedKey, yubiKey, portOnlyKey]))

        let popup = try #require(Mirror(reflecting: editor).children.first { $0.label == "devices" }?.value as? NSPopUpButton)
        #expect(popup.numberOfItems == 3)
        #expect(!popup.item(at: 0)!.isEnabled)
        #expect(popup.item(at: 1)!.isEnabled)
        #expect(popup.item(at: 2)!.isEnabled)
    }

    @Test("native bridge allows immediate re-acquisition after a clean bye release")
    func cleanOnDemandReacquire() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]) }
        let nonce1 = Array<UInt8>(0..<16)
        let nonce2 = Array<UInt8>((0..<16).reversed())
        let packet = FIDOSimulatedFixtures.report(channel: 0x0102_0304)
        let stream = FIDOFrame.hello(nonce1).bytes + FIDOFrame.report(packet).bytes + FIDOFrame.bye.bytes
            + FIDOFrame.hello(nonce2).bytes + FIDOFrame.report(packet).bytes + FIDOFrame.bye.bytes
        try #require(stream.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) } == stream.count)
        let device = FIDOSimulatedDevice()
        var opens = 0
        var ticks = 0
        let fixedNow = ContinuousClock.now
        let bridge = try NativeFIDOBridge(descriptor: pair[1], processAlive: {
            ticks += 1
            return ticks < 4
        }, now: { fixedNow }, openDevice: { input, _ in
            opens += 1
            device.onWrite = input
            return device
        })
        try bridge.run()
        #expect(opens == 2)
        #expect(device.closes == 2)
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
        #expect(frames == [.ready(nonce1), .report(packet), .ready(nonce2), .report(packet)])
    }

    @Test("supervisor stays alive across absence, replug, and busy contention")
    func supervisorResilience() throws {
        var present = false
        var connects = 0
        var openAttempts = 0
        var alive = true
        var notifyPresence: (@Sendable () -> Void)?
        var peerSockets: [Int32] = []
        defer { for fd in peerSockets { Darwin.close(fd) } }

        let supervisor = NativeFIDOSupervisor(
            processAlive: { alive },
            isPresent: { present },
            connect: {
                connects += 1
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                    throw HelperError.io("socketpair failed")
                }
                peerSockets.append(pair[0])
                let hello = FIDOFrame.hello(Array(0..<16)).bytes
                _ = hello.withUnsafeBytes { Darwin.write(pair[0], $0.baseAddress, $0.count) }
                return pair[1]
            },
            busyBackoffMilliseconds: 10,
            startWatcher: { callback in
                notifyPresence = callback
                return {}
            },
            openDevice: { _, _ in
                openAttempts += 1
                if openAttempts == 1 { throw FIDODeviceOpenError.busy }
                return FIDOSimulatedDevice()
            }
        )

        let worker = Thread {
            do { try supervisor.run() } catch { Issue.record("Supervisor should not exit on busy/replug: \(error)") }
        }
        worker.start()
        Thread.sleep(forTimeInterval: 0.05)
        #expect(connects == 0)

        present = true
        notifyPresence?()
        let deadline = Date().addingTimeInterval(2.0)
        while openAttempts < 2 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(openAttempts >= 2)
        #expect(connects >= 2)

        // Unplugging while connected cleanly closes the socket without terminating the supervisor.
        present = false
        notifyPresence?()
        Thread.sleep(forTimeInterval: 0.05)
        alive = false
        supervisor.stop()
        while !worker.isFinished { Thread.sleep(forTimeInterval: 0.01) }
    }
}
