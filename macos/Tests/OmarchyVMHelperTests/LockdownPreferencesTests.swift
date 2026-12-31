import AppKit
import Foundation
import XCTest
import TryOmarchyKitClient
@testable import OmarchyVMHelper

private final class FailingSettingsStorage: LauncherSettingsStorage {
    var stored: Data?
    var saveError: Error?
    var untrustedReason: String?

    func settingData(forKey key: String) -> Data? { stored }
    func setSettingData(_ data: Data, forKey key: String) throws {
        if let saveError { throw saveError }
        stored = data
    }
    func removeSetting(forKey key: String) throws {
        if let saveError { throw saveError }
        stored = nil
    }
}

final class LockdownPreferencesTests: XCTestCase {
    func testDefaultsToDisabledOfflineWhenAbsent() {
        let defaults = makeIsolatedDefaults()
        let store = LockdownPreferenceStore(defaults: defaults)
        XCTAssertEqual(store.loadResult(), .absent)
        XCTAssertEqual(store.load(), LockdownPreferences(isEnabled: false, networkMode: .offline))
        XCTAssertNil(store.problem())
    }

    func testRoundTripsOfflineAndIsolatedPreferences() {
        let defaults = makeIsolatedDefaults()
        let store = LockdownPreferenceStore(defaults: defaults)

        let offline = LockdownPreferences(isEnabled: true, networkMode: .offline)
        XCTAssertNil(store.save(offline))
        XCTAssertEqual(store.loadResult(), .valid(offline))
        XCTAssertEqual(store.load(), offline)

        let isolated = LockdownPreferences(isEnabled: true, networkMode: .isolated)
        XCTAssertNil(store.save(isolated))
        XCTAssertEqual(store.loadResult(), .valid(isolated))
        XCTAssertEqual(store.load(), isolated)

        let disabled = LockdownPreferences(isEnabled: false, networkMode: .isolated)
        XCTAssertNil(store.save(disabled))
        XCTAssertEqual(store.loadResult(), .valid(disabled))
        XCTAssertEqual(store.load(), disabled)
    }

    func testFailsClosedOnCorruptSchemaOrUnknownNetworkMode() {
        let defaults = makeIsolatedDefaults()
        let store = LockdownPreferenceStore(defaults: defaults)

        defaults.set(Data("{not json".utf8), forKey: LockdownPreferenceStore.key)
        if case .invalid = store.loadResult() {} else { XCTFail("expected invalid result for malformed JSON") }
        XCTAssertEqual(store.load(), .failClosed)
        XCTAssertNotNil(store.problem())

        defaults.set(Data(#"{"schemaVersion":2,"isEnabled":false,"networkMode":"offline"}"#.utf8),
                     forKey: LockdownPreferenceStore.key)
        if case .invalid = store.loadResult() {} else { XCTFail("expected invalid result for newer schema") }
        XCTAssertEqual(store.load(), .failClosed)
        XCTAssertNotNil(store.problem())

        defaults.set(Data(#"{"schemaVersion":1,"isEnabled":true,"networkMode":"bridged"}"#.utf8),
                     forKey: LockdownPreferenceStore.key)
        if case .invalid = store.loadResult() {} else { XCTFail("expected invalid result for unknown networkMode") }
        XCTAssertEqual(store.load(), .failClosed)
        XCTAssertNotNil(store.problem())
    }

    func testSavePropagatesPersistenceErrorAndDoesNotMutateStorage() {
        let storage = FailingSettingsStorage()
        storage.saveError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
        let store = LockdownPreferenceStore(storage: storage)

        let error = store.save(LockdownPreferences(isEnabled: true, networkMode: .offline))
        XCTAssertEqual(error, "Disk full")
        XCTAssertEqual(store.loadResult(), .absent)
    }

    func testResolveCombinesStoredPreferencesAndEnvironmentOverridesAndFailsClosed() {
        XCTAssertEqual(
            LockdownPreferences.resolve(stored: .absent, environment: [:]),
            .success(.defaults)
        )
        XCTAssertEqual(
            LockdownPreferences.resolve(
                stored: .absent,
                environment: [
                    LockdownLaunchConfiguration.environmentKey: "1",
                    LockdownLaunchConfiguration.networkEnvironmentKey: "isolated",
                ]
            ),
            .success(LockdownPreferences(isEnabled: true, networkMode: .isolated))
        )
        XCTAssertEqual(
            LockdownPreferences.resolve(
                stored: .valid(LockdownPreferences(isEnabled: true, networkMode: .offline)),
                environment: [LockdownLaunchConfiguration.environmentKey: "0"]
            ),
            .success(LockdownPreferences(isEnabled: true, networkMode: .offline))
        )
        if case .failure = LockdownPreferences.resolve(
            stored: .invalid(reason: "Corrupt"),
            environment: [:]
        ) {} else {
            XCTFail("invalid stored lockdown config must refuse launch")
        }
        if case .failure = LockdownPreferences.resolve(
            stored: .absent,
            environment: [LockdownLaunchConfiguration.environmentKey: "maybe"]
        ) {} else {
            XCTFail("invalid env flag must refuse launch")
        }
        if case .failure = LockdownPreferences.resolve(
            stored: .absent,
            environment: [LockdownLaunchConfiguration.networkEnvironmentKey: "bridged"]
        ) {} else {
            XCTFail("invalid env network must refuse launch")
        }
    }

    func testLaunchConfigurationStripsAllHostIntegrationsWhenEnabled() {
        let base: [String: String] = [
            "PATH": "/usr/bin:/bin",
            SharedFolderPolicy.environmentKey: "/Users/example/Work",
            USBPassthroughPolicy.environmentKey: "vendorid=0x05ac,productid=0x12a8",
            FIDODevicePolicy.environmentKey: "0x2a",
            PortForwardPolicy.environmentKey: "tcp:2222:22",
            VMNetworkPolicy.modeKey: "bridged",
            VMNetworkPolicy.interfaceKey: "en0",
            VMNetworkPolicy.compatibilityKey: "1",
            VMNetworkPolicy.sshKey: "1",
            VMNetworkPolicy.ownerKey: "1234",
            AudioLaunchConfiguration.outputDeviceNameKey: "Speakers",
            AudioLaunchConfiguration.inputDeviceNameKey: "Mic",
            AudioLaunchConfiguration.inheritedSDLDeviceNameKey: "Legacy",
            LanguageLaunchConfiguration.environmentKey: "ja_JP.UTF-8",
            LanguageLaunchConfiguration.macLanguageKey: "ja",
            VMRunBridges.environmentKey: "clipboard authentication camera battery timezone stay-awake settings",
        ]

        let offline = LockdownLaunchConfiguration.make(
            baseEnvironment: base,
            preferences: LockdownPreferences(isEnabled: true, networkMode: .offline)
        ).environment
        XCTAssertEqual(offline[LockdownLaunchConfiguration.environmentKey], "1")
        XCTAssertEqual(offline[LockdownLaunchConfiguration.networkEnvironmentKey], "offline")
        XCTAssertEqual(offline[VMRunBridges.environmentKey], "")
        XCTAssertEqual(offline["PATH"], "/usr/bin:/bin")
        XCTAssertNil(offline[SharedFolderPolicy.environmentKey])
        XCTAssertNil(offline[USBPassthroughPolicy.environmentKey])
        XCTAssertNil(offline[FIDODevicePolicy.environmentKey])
        XCTAssertNil(offline[PortForwardPolicy.environmentKey])
        XCTAssertNil(offline[VMNetworkPolicy.modeKey])
        XCTAssertNil(offline[VMNetworkPolicy.interfaceKey])
        XCTAssertNil(offline[VMNetworkPolicy.sshKey])
        XCTAssertNil(offline[AudioLaunchConfiguration.outputDeviceNameKey])
        XCTAssertNil(offline[AudioLaunchConfiguration.inputDeviceNameKey])
        XCTAssertNil(offline[AudioLaunchConfiguration.inheritedSDLDeviceNameKey])
        XCTAssertNil(offline[LanguageLaunchConfiguration.environmentKey])
        XCTAssertNil(offline[LanguageLaunchConfiguration.macLanguageKey])

        let isolated = LockdownLaunchConfiguration.make(
            baseEnvironment: base,
            preferences: LockdownPreferences(isEnabled: true, networkMode: .isolated)
        ).environment
        XCTAssertEqual(isolated[LockdownLaunchConfiguration.environmentKey], "1")
        XCTAssertEqual(isolated[LockdownLaunchConfiguration.networkEnvironmentKey], "isolated")
        XCTAssertEqual(isolated[VMRunBridges.environmentKey], "")
        XCTAssertNil(isolated[SharedFolderPolicy.environmentKey])
        XCTAssertNil(isolated[PortForwardPolicy.environmentKey])
        XCTAssertNil(isolated[LanguageLaunchConfiguration.environmentKey])
        XCTAssertNil(isolated[LanguageLaunchConfiguration.macLanguageKey])

        let disabled = LockdownLaunchConfiguration.make(
            baseEnvironment: base,
            preferences: LockdownPreferences(isEnabled: false, networkMode: .isolated)
        ).environment
        XCTAssertEqual(disabled[LockdownLaunchConfiguration.environmentKey], "0")
        XCTAssertNil(disabled[LockdownLaunchConfiguration.networkEnvironmentKey])
        XCTAssertEqual(disabled[SharedFolderPolicy.environmentKey], "/Users/example/Work")
        XCTAssertEqual(disabled[PortForwardPolicy.environmentKey], "tcp:2222:22")
        XCTAssertEqual(disabled[VMNetworkPolicy.modeKey], "bridged")
        XCTAssertEqual(disabled[LanguageLaunchConfiguration.environmentKey], "ja_JP.UTF-8")
        XCTAssertEqual(disabled[LanguageLaunchConfiguration.macLanguageKey], "ja")
    }

    func testKernelProcessIdentityRecognizesLockdownQEMUBinary() {
        let identity = KernelProcessIdentity(
            processIdentifier: 42,
            executablePath: "/Applications/Try Omarchy.app/Contents/Resources/runtime/bin/Try Omarchy Lockdown",
            startSeconds: 100,
            startMicroseconds: 0
        )
        XCTAssertTrue(identity.isQEMUSystemProcess)
    }

    @MainActor
    func testLauncherStateSuppressesSharingAndNetworkAttentionItemsDuringLockdown() {
        let state = LauncherState()
        state.networkWarning = "Adapter unavailable"
        state.sharedFolderState = SharedFolderMenuState(
            path: "/Users/example/Missing",
            displayPath: "~/Missing",
            isEnabled: true,
            problem: "Folder not found"
        )
        XCTAssertEqual(state.attentionItems.count, 2)

        state.updateLockdown(stored: .valid(.failClosed))
        XCTAssertTrue(state.attentionItems.isEmpty)

        state.updateLockdown(stored: .invalid(reason: "Saved Lockdown Mode settings are unreadable."))
        XCTAssertEqual(state.attentionItems.map(\.kind), [.security])

        state.storage = LauncherStorageSummary(
            lines: ["/Volumes/Gone"],
            problem: "Drive disconnected",
            isDefault: false,
            isExternal: true,
            canOpenInFinder: false,
            isEnvironmentOverride: false
        )
        XCTAssertEqual(state.attentionItems.map(\.kind), [.storage, .security])
    }

    @MainActor
    func testLauncherStateOmitsMicrophoneAndCameraFromPendingPermissionsDuringLockdown() {
        let state = LauncherState()
        state.accessibility = StartMenuPermissionPresentation(
            detail: "Not allowed",
            isGranted: false,
            actionTitle: "Open Settings",
            action: .openSettings
        )
        state.microphone = StartMenuPermissionPresentation(
            detail: "Not allowed",
            isGranted: false,
            actionTitle: "Allow…",
            action: .request
        )
        state.camera = StartMenuPermissionPresentation(
            detail: "Not allowed",
            isGranted: false,
            actionTitle: "Allow…",
            action: .request
        )
        XCTAssertEqual(state.pendingPermissions, [.accessibility, .microphone, .camera])
        XCTAssertEqual(state.attentionCount(for: .permissions), 3)

        state.updateLockdown(stored: .valid(.failClosed))
        XCTAssertEqual(state.pendingPermissions, [.accessibility])
        XCTAssertEqual(state.attentionCount(for: .permissions), 1)
    }

    @MainActor
    func testStartMenuWindowRevertsLockdownUIWhenSaveFailsAndTracksLaunchedConfig() {
        var saved = LockdownPreferences.defaults
        var failSaves = true
        var presentedAlert = false
        _ = NSApplication.shared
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
            lockdownPreferences: { .valid(saved) },
            saveLockdownPreferences: { prefs in
                if failSaves { return "Disk full" }
                saved = prefs
                return nil
            },
            presentStartupSaveError: { _, _ in presentedAlert = true },
            launch: {}
        )
        defer { window.dismiss() }

        window.changeLockdownEnabled(true)
        XCTAssertTrue(presentedAlert)
        XCTAssertEqual(window.state.lockdown, LockdownPreferences.defaults)

        failSaves = false
        presentedAlert = false
        window.virtualMachineDidStart(launchedLockdown: LockdownPreferences.defaults, closeSettings: {})
        XCTAssertEqual(window.state.launchedLockdown, LockdownPreferences.defaults)
        window.changeLockdownEnabled(true)
        XCTAssertFalse(presentedAlert)
        XCTAssertEqual(window.state.lockdown, LockdownPreferences(isEnabled: true, networkMode: .offline))
        XCTAssertEqual(window.state.launchedLockdown, LockdownPreferences.defaults)
        XCTAssertEqual(window.state.lockdownDetail, "Running · Lockdown off")
        XCTAssertEqual(window.state.lockdownWarning, "After restart · Lockdown · Offline")
        window.changeLockdownNetworkMode(.isolated)
        XCTAssertEqual(window.state.lockdownWarning, "After restart · Lockdown · Isolated Internet")
        window.changeLockdownEnabled(false)
        XCTAssertNil(window.state.lockdownWarning)
    }

    @MainActor
    func testKitReopensSecurityAfterSavingOffAndVisitingHome() throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        defer { app.setActivationPolicy(policy) }
        let fixture = try LauncherSettingsFixture()
        try fixture.markWorkspace()
        let settings = fixture.vmSettings(legacy: false)
        let launched = LockdownPreferences(isEnabled: true, networkMode: .isolated)
        let store = LockdownPreferenceStore(storage: settings)
        XCTAssertNil(store.save(launched))
        let kit = VMRunSettingsWindow(
            configuration: VMRunConfiguration(productName: "Test Kit", storageRoot: fixture.root.path),
            stateRoot: fixture.root,
            storageLocationStore: StorageLocationPreferenceStore(defaults: fixture.legacy),
            settings: settings, bundle: .main, launchedLockdown: launched,
            lockdownEnvironment: [:], networkService: .thisApp
        )
        defer { kit.close() }

        XCTAssertTrue(kit.show())
        let menu = try XCTUnwrap(kit.startMenuWindow)
        XCTAssertEqual(menu.state.selectedPane, .security)
        menu.changeLockdownEnabled(false)
        XCTAssertFalse(store.load().isEnabled)
        menu.state.selectedPane = .home
        kit.close()

        XCTAssertTrue(kit.show())
        XCTAssertEqual(menu.state.selectedPane, .security)
        XCTAssertEqual(menu.state.launchedLockdown, launched)
        XCTAssertFalse(menu.state.lockdown.isEnabled)
        XCTAssertTrue(menu.state.lockdownPending)
    }

    @MainActor
    func testLockdownShowsOverridesSeparatelyFromSavedAndRunningModes() {
        let state = LauncherState()
        let offline = LockdownPreferences(isEnabled: true, networkMode: .offline)
        let isolated = LockdownPreferences(isEnabled: true, networkMode: .isolated)
        let environment = [LockdownLaunchConfiguration.networkEnvironmentKey: "isolated"]
        state.updateLockdown(stored: .valid(offline), environment: environment)
        XCTAssertEqual(state.lockdown, offline)
        XCTAssertEqual(state.nextLockdown, isolated)
        XCTAssertEqual(state.lockdownDetail, "Next launch · Lockdown · Isolated Internet")
        XCTAssertTrue(state.lockdownWarning?.contains("environment override") == true)

        state.launchedLockdown = isolated
        XCTAssertFalse(state.lockdownPending)
        XCTAssertEqual(state.lockdownDetail, "Running · Lockdown · Isolated Internet")
        state.updateLockdown(stored: .valid(offline))
        XCTAssertEqual(state.lockdownWarning, "After restart · Lockdown · Offline")
        state.updateLockdown(stored: .absent)
        XCTAssertEqual(state.lockdownWarning, "After restart · Lockdown off")
        state.updateLockdown(stored: .absent, environment: [LockdownLaunchConfiguration.environmentKey: "1"])
        XCTAssertTrue(state.lockdownEnabled)
        XCTAssertFalse(state.lockdown.isEnabled)
        XCTAssertEqual(state.lockdownWarning, "After restart · Lockdown · Offline (environment override)")

        state.updateLockdown(stored: .valid(offline), environment: [LockdownLaunchConfiguration.networkEnvironmentKey: "bad"])
        XCTAssertNil(state.nextLockdown)
        XCTAssertNotNil(state.lockdownProblem)
        XCTAssertFalse(state.lockdownPending)
        XCTAssertEqual(state.lockdownDetail, "Running · Lockdown · Isolated Internet")
    }

    func testLauncherSettingsFileFailsClosedOnDamagedOrUntrustedWorkspaceSettings() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-lockdown-file-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer {
            let settingsURL = dir.appendingPathComponent(LauncherSettingsFile.vmSettingsFileName)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let marker = dir.appendingPathComponent(StorageLocationPolicy.rootMarkerName)
        try Data("\(StorageLocationPolicy.rootMarkerContent)\n".utf8).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)

        let settingsFile = LauncherSettingsFile.vmSettings(legacy: nil, adoptsLegacy: { false }) { dir }
        let store = LockdownPreferenceStore(storage: settingsFile)
        XCTAssertEqual(store.loadResult(), .absent)

        // Successful save returns nil (no error) and persists.
        XCTAssertNil(store.save(LockdownPreferences(isEnabled: true, networkMode: .isolated)))
        XCTAssertEqual(store.loadResult(), .valid(LockdownPreferences(isEnabled: true, networkMode: .isolated)))

        // Damaged settings.json fails closed instead of silently returning .absent.
        let settingsURL = dir.appendingPathComponent(LauncherSettingsFile.vmSettingsFileName)
        try Data("{corrupt json".utf8).write(to: settingsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        if case .invalid = store.loadResult() {} else {
            XCTFail("damaged workspace settings.json must fail closed")
        }
        XCTAssertEqual(store.load(), .failClosed)
        XCTAssertNotNil(store.problem())
        if case .failure = LockdownPreferences.resolve(stored: store.loadResult(), environment: [:]) {} else {
            XCTFail("damaged workspace settings.json must refuse launch")
        }

        // Unreadable settings.json permissions fail closed.
        try Data(#"{"schemaVersion":1,"settings":{"lockdownPreferences":{"schemaVersion":1,"isEnabled":false,"networkMode":"offline"}}}"#.utf8)
            .write(to: settingsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: settingsURL.path)
        if case .invalid = store.loadResult() {} else {
            XCTFail("unreadable workspace settings.json must fail closed")
        }

        // Non-private settings.json permissions fail closed.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settingsURL.path)
        if case .invalid = store.loadResult() {} else {
            XCTFail("world-readable workspace settings.json must fail closed")
        }

        // Non-private workspace directory permissions also fail closed, and saving
        // in the full app fails instead of falling back to legacy UserDefaults.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        if case .invalid = store.loadResult() {} else {
            XCTFail("non-private marked workspace directory must fail closed")
        }
        let legacyDefaults = makeIsolatedDefaults()
        let fullAppSettings = LauncherSettingsFile.vmSettings(
            legacy: legacyDefaults, legacyIsWritable: true, adoptsLegacy: { true }
        ) { dir }
        let fullAppStore = LockdownPreferenceStore(storage: fullAppSettings)
        let saveError = fullAppStore.save(LockdownPreferences(isEnabled: false, networkMode: .offline))
        XCTAssertNotNil(saveError)
        XCTAssertNil(legacyDefaults.data(forKey: LockdownPreferenceStore.key))
        if case .invalid = fullAppStore.loadResult() {} else {
            XCTFail("failed save on non-private workspace must leave Lockdown invalid")
        }
    }

    func testStorageFallbackFromMissingDrivePreservesDefaultVMLockdown() throws {
        let defaultRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-lockdown-default-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let missingExternal = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-lockdown-missing-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: defaultRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: defaultRoot) }

        let marker = defaultRoot.appendingPathComponent(StorageLocationPolicy.rootMarkerName)
        try Data("\(StorageLocationPolicy.rootMarkerContent)\n".utf8).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)

        let defaultSettings = LauncherSettingsFile.vmSettings(legacy: nil, adoptsLegacy: { false }) { defaultRoot }
        XCTAssertNil(LockdownPreferenceStore(storage: defaultSettings).save(
            LockdownPreferences(isEnabled: true, networkMode: .offline)
        ))

        var activeRoot = missingExternal
        let dynamicSettings = LauncherSettingsFile.vmSettings(legacy: nil, adoptsLegacy: { false }) { activeRoot }
        let store = LockdownPreferenceStore(storage: dynamicSettings)

        // Before storage fallback, the disconnected drive has no settings.
        XCTAssertEqual(store.loadResult(), .absent)

        // After falling back to the default folder, resolving Lockdown reads the default VM's protection.
        activeRoot = defaultRoot
        XCTAssertEqual(
            LockdownPreferences.resolve(stored: store.loadResult(), environment: [:]),
            .success(LockdownPreferences(isEnabled: true, networkMode: .offline))
        )
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.tryomarchy.tests.lockdown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
}
