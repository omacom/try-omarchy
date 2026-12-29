import Foundation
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
