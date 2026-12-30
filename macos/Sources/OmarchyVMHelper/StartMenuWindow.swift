import AppKit
import SwiftUI

@MainActor
enum StartMenuWindowChrome {
    static let contentSize = NSSize(width: 860, height: 600)
    static let minimumContentSize = NSSize(width: 760, height: 500)

    static func apply(to window: NSWindow, title: String = ProductName.defaultName) {
        window.title = title
        // Each pane draws its own title beside the window buttons.
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        // Let the panes run under the toolbar instead of a separate gray band.
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.contentMinSize = minimumContentSize
        // Follow the system Light or Dark appearance like other Mac apps.
        window.appearance = nil
    }
}

@MainActor
final class StartMenuWindow: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow
    let state = LauncherState()
    private(set) var actions = LauncherActions()
    private let accessibilityStatus: () -> AccessibilityTrustState
    private let operatingSystemVersion: OperatingSystemVersion
    private let microphoneStatus: () -> MicrophoneAuthorizationState
    private let cameraStatus: () -> CameraAuthorizationState
    private let requestAccessibility: () -> Void
    private let requestMicrophone: (@escaping (Bool) -> Void) -> Void
    private let requestCamera: (@escaping (Bool) -> Void) -> Void
    private let resetSettings: () -> String?
    private let sharedFolderStatus: () -> SharedFolderMenuState
    private let chooseSharedFolder: (String) -> String?
    private let setSharedFolderEnabled: (Bool) -> Void
    private let securityKeyStatus: () -> SecurityKeyMenuState
    private let connectedSecurityKeys: () -> [FIDODeviceIdentity]
    private let saveSecurityKey: (SecurityKeyPreference) -> String?
    private let setSecurityKeyEnabled: (Bool, FIDODeviceSelector?) -> String?
    private let startSecurityKeyWatcher: (@escaping @Sendable () -> Void) -> () -> Void
    private let usbDeviceStatus: () -> USBDeviceMenuState
    private let connectedUSBDevices: () -> [USBDeviceIdentity]
    private let saveUSBDevice: (USBDevicePreference) -> Void
    private let portForwardingStatus: () -> [PortForwardMapping]
    private let savePortForwarding: ([PortForwardMapping]) -> String?
    private let resources: () -> VMResources
    private let minimumDiskGiB: () -> Int
    private let resourceLimits: VMResourceLimits
    private let saveResources: (VMResources) -> Void
    private let videoAcceleration: () -> Bool
    private let setVideoAcceleration: (Bool) -> Void
    private let networkPreferences: () -> VMNetworkPreferences
    private let saveNetworkPreferences: (VMNetworkPreferences) -> String?
    private let networkIdentity: VMNetworkIdentityAccess
    private let networkService: NetworkServiceControls
    private var networkEditor: NetworkEditor?
    private let immersiveMode: () -> Bool
    private let setImmersiveMode: (Bool) -> Void
    private let notchAvailable: () -> Bool
    private let usesNotch: () -> Bool
    private let setUsesNotch: (Bool) -> Void
    private let keyboardRouting: () -> KeyboardRoutingPreferences
    private let saveKeyboardRouting: (KeyboardRoutingPreferences) -> Void
    private let usesAllDisplays: () -> Bool
    private let displaysHaveSeparateSpaces: () -> Bool
    private let presentSeparateSpacesGuide: (NSAlert, NSWindow, @escaping (Bool) -> Void) -> Void
    private let openSeparateSpacesSettings: () -> Void
    private let setUsesAllDisplays: (Bool) -> Void
    private let startAutomatically: () -> Bool
    private let setStartAutomatically: (Bool) -> String?
    private let presentStartupSaveError: (NSAlert, NSWindow) -> Void
    private let confirmAutomaticStartup: (NSAlert) -> NSApplication.ModalResponse
    private let presentSettingsResetConfirmation: (NSAlert, NSWindow, @escaping (Bool) -> Void) -> Void
    private let launch: () -> Void
    private let permissionPromptShown: () -> Bool
    private let setPermissionPromptShown: () -> Void
    private let whatsNewDue: () -> Bool
    private let setWhatsNewSeen: () -> Void
    private let firstBootCompleted: () -> Bool
    private let setFirstBootCompleted: () -> Void
    private let appReleaseActionTitle: () -> String
    private let checkForAppUpdates: () -> Void
    private let canResetStorage: Bool
    private let storageLocation: () -> String?
    private let storageLocationURL: () -> URL?
    private let storageLocationStatus: () -> StorageLocationMenuState
    private let validateStorageLocation: (String) -> String?
    private let chooseStorageLocation: (String) -> String?
    private let deleteStorageLocation: VMStorageEditor.Delete
    private let discardStorageLocation: VMStorageEditor.Delete
    private let moveStorageLocation: VMStorageEditor.Move
    private let useDefaultStorageLocation: () -> Void

    private var closeRunningSettings: (() -> Void)?
    private var requestSettingsAction: ((VMRunLifecycle.SettingsAction) -> Void)?
    private var controlsBusy: Bool { state.controlsBusy }
    var onAppReleasePromptOpportunity: (() -> Void)?
    var canPresentAppReleasePrompt: Bool {
        window.isKeyWindow && !controlsBusy
            && !state.permissionRequestInFlight && !state.permissionPromptPresented && !state.whatsNewPresented
            && window.attachedSheet == nil && networkEditor == nil
            && portForwardingEditor == nil && resourceEditor == nil && usbDeviceEditor == nil
            && securityKeyEditor == nil && keyboardRoutingEditor == nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if state.isRunning { window.level = .floating }
        onAppReleasePromptOpportunity?()
    }

    /// While Omarchy runs the window floats above Omarchy's, so it drops to
    /// the normal level before Finder or System Settings opens, and floats
    /// again once it is key.
    private func yieldToAnotherApp() {
        window.level = .normal
    }
    private var prelaunchControlsLocked: Bool { state.prelaunchLocked }
    private var settingsResetConfirmation: NSAlert?
    private var separateSpacesGuide: NSAlert?
    private(set) var portForwardingEditor: PortForwardingEditor?
    private(set) var resourceEditor: VMResourceEditor?
    private(set) var securityKeyEditor: SecurityKeyEditor?
    private(set) var usbDeviceEditor: USBDeviceEditor?
    private var stopSecurityKeyWatcher: (() -> Void)?
    private(set) var storageEditor: VMStorageEditor? {
        didSet { state.storageEditorOpen = storageEditor != nil }
    }
    private(set) var keyboardRoutingEditor: KeyboardRoutingEditor?

    init(
        accessibilityStatus: @escaping () -> AccessibilityTrustState,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        microphoneStatus: @escaping () -> MicrophoneAuthorizationState,
        cameraStatus: @escaping () -> CameraAuthorizationState = { .authorized },
        requestAccessibility: @escaping () -> Void,
        requestMicrophone: @escaping (@escaping (Bool) -> Void) -> Void,
        requestCamera: @escaping (@escaping (Bool) -> Void) -> Void = { completion in
            completion(true)
        },
        canResetStorage: Bool,
        storageLocation: @escaping () -> String?,
        storageLocationURL: @escaping () -> URL?,
        storageLocationStatus: @escaping () -> StorageLocationMenuState,
        validateStorageLocation: @escaping (String) -> String?,
        chooseStorageLocation: @escaping (String) -> String?,
        useDefaultStorageLocation: @escaping () -> Void,
        resetSettings: @escaping () -> String? = { nil },
        deleteStorageLocation: @escaping VMStorageEditor.Delete = { _, _, completion in completion("VM deletion is unavailable.") },
        discardStorageLocation: @escaping VMStorageEditor.Delete = { _, _, completion in completion("VM deletion is unavailable.") },
        moveStorageLocation: @escaping VMStorageEditor.Move = { _, _, _, completion in completion("VM relocation is unavailable.") },
        sharedFolderStatus: @escaping () -> SharedFolderMenuState,
        chooseSharedFolder: @escaping (String) -> String?,
        setSharedFolderEnabled: @escaping (Bool) -> Void,
        securityKeyStatus: @escaping () -> SecurityKeyMenuState = { .disabled },
        connectedSecurityKeys: @escaping () -> [FIDODeviceIdentity] = { [] },
        saveSecurityKey: @escaping (SecurityKeyPreference) -> String? = { _ in nil },
        setSecurityKeyEnabled: @escaping (Bool, FIDODeviceSelector?) -> String? = { _, _ in nil },
        startSecurityKeyWatcher: @escaping (@escaping @Sendable () -> Void) -> () -> Void = { _ in {} },
        usbDeviceStatus: @escaping () -> USBDeviceMenuState = { .disabled },
        connectedUSBDevices: @escaping () -> [USBDeviceIdentity] = { [] },
        saveUSBDevice: @escaping (USBDevicePreference) -> Void = { _ in },
        portForwardingStatus: @escaping () -> [PortForwardMapping] = { [] },
        savePortForwarding: @escaping ([PortForwardMapping]) -> String? = { _ in nil },
        resources: @escaping () -> VMResources = { VMResourceLimits.current.defaults },
        resourceLimits: VMResourceLimits = .current,
        minimumDiskGiB: @escaping () -> Int = { 1 },
        saveResources: @escaping (VMResources) -> Void = { _ in },
        videoAcceleration: @escaping () -> Bool = { false },
        setVideoAcceleration: @escaping (Bool) -> Void = { _ in },
        networkPreferences: @escaping () -> VMNetworkPreferences = { VMNetworkPreferences() },
        saveNetworkPreferences: @escaping (VMNetworkPreferences) -> String? = { _ in nil },
        networkIdentity: VMNetworkIdentityAccess = .unavailable,
        networkService: NetworkServiceControls = .thisApp,
        immersiveMode: @escaping () -> Bool = { true },
        setImmersiveMode: @escaping (Bool) -> Void = { _ in },
        notchAvailable: @escaping () -> Bool = { false },
        usesNotch: @escaping () -> Bool = { true },
        setUsesNotch: @escaping (Bool) -> Void = { _ in },
        keyboardRouting: @escaping () -> KeyboardRoutingPreferences = { .defaults },
        saveKeyboardRouting: @escaping (KeyboardRoutingPreferences) -> Void = { _ in },
        usesAllDisplays: @escaping () -> Bool = { false },
        displaysHaveSeparateSpaces: @escaping () -> Bool = { true },
        setUsesAllDisplays: @escaping (Bool) -> Void = { _ in },
        startAutomatically: @escaping () -> Bool = { false },
        setStartAutomatically: @escaping (Bool) -> String? = { _ in nil },
        presentStartupSaveError: @escaping (NSAlert, NSWindow) -> Void = { $0.beginSheetModal(for: $1) },
        confirmAutomaticStartup: @escaping (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        presentSettingsResetConfirmation: @escaping (NSAlert, NSWindow, @escaping (Bool) -> Void) -> Void = { alert, window, decide in
            alert.beginSheetModal(for: window) { decide($0 == .alertFirstButtonReturn) }
        },
        presentSeparateSpacesGuide: @escaping (NSAlert, NSWindow, @escaping (Bool) -> Void) -> Void = { alert, window, decide in
            alert.beginSheetModal(for: window) { decide($0 == .alertFirstButtonReturn) }
        },
        openSeparateSpacesSettings: @escaping () -> Void = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension?displays-have-separate-spaces") {
                NSWorkspace.shared.open(url)
            }
        },
        appVersionLabel: String = InstalledAppRelease.current.label,
        appReleaseActionTitle: @escaping () -> String = { "Check for Updates…" },
        checkForAppUpdates: @escaping () -> Void = {},
        productName: String = ProductName.current,
        runsInAnotherApp: Bool = false,
        permissionPromptShown: @escaping () -> Bool = { true },
        setPermissionPromptShown: @escaping () -> Void = {},
        firstBootCompleted: @escaping () -> Bool = { false },
        setFirstBootCompleted: @escaping () -> Void = {},
        whatsNewDue: @escaping () -> Bool = { false },
        setWhatsNewSeen: @escaping () -> Void = {},
        launch: @escaping () -> Void
    ) {
        self.accessibilityStatus = accessibilityStatus
        self.operatingSystemVersion = operatingSystemVersion
        self.microphoneStatus = microphoneStatus
        self.cameraStatus = cameraStatus
        self.requestAccessibility = requestAccessibility
        self.requestMicrophone = requestMicrophone
        self.requestCamera = requestCamera
        self.canResetStorage = canResetStorage
        self.storageLocation = storageLocation
        self.storageLocationURL = storageLocationURL
        self.storageLocationStatus = storageLocationStatus
        self.validateStorageLocation = validateStorageLocation
        self.chooseStorageLocation = chooseStorageLocation
        self.deleteStorageLocation = deleteStorageLocation
        self.discardStorageLocation = discardStorageLocation
        self.moveStorageLocation = moveStorageLocation
        self.useDefaultStorageLocation = useDefaultStorageLocation
        self.resetSettings = resetSettings
        self.sharedFolderStatus = sharedFolderStatus
        self.chooseSharedFolder = chooseSharedFolder
        self.setSharedFolderEnabled = setSharedFolderEnabled
        self.securityKeyStatus = securityKeyStatus
        self.connectedSecurityKeys = connectedSecurityKeys
        self.saveSecurityKey = saveSecurityKey
        self.setSecurityKeyEnabled = setSecurityKeyEnabled
        self.startSecurityKeyWatcher = startSecurityKeyWatcher
        self.usbDeviceStatus = usbDeviceStatus
        self.connectedUSBDevices = connectedUSBDevices
        self.saveUSBDevice = saveUSBDevice
        self.portForwardingStatus = portForwardingStatus
        self.savePortForwarding = savePortForwarding
        self.resources = resources
        self.minimumDiskGiB = minimumDiskGiB
        self.resourceLimits = resourceLimits
        self.saveResources = saveResources
        self.videoAcceleration = videoAcceleration
        self.setVideoAcceleration = setVideoAcceleration
        self.networkPreferences = networkPreferences
        self.saveNetworkPreferences = saveNetworkPreferences
        self.networkIdentity = networkIdentity
        self.networkService = networkService
        self.immersiveMode = immersiveMode
        self.setImmersiveMode = setImmersiveMode
        self.notchAvailable = notchAvailable
        self.usesNotch = usesNotch
        self.setUsesNotch = setUsesNotch
        self.keyboardRouting = keyboardRouting
        self.saveKeyboardRouting = saveKeyboardRouting
        self.usesAllDisplays = usesAllDisplays
        self.displaysHaveSeparateSpaces = displaysHaveSeparateSpaces
        self.presentSeparateSpacesGuide = presentSeparateSpacesGuide
        self.openSeparateSpacesSettings = openSeparateSpacesSettings
        self.setUsesAllDisplays = setUsesAllDisplays
        self.startAutomatically = startAutomatically
        self.setStartAutomatically = setStartAutomatically
        self.presentStartupSaveError = presentStartupSaveError
        self.confirmAutomaticStartup = confirmAutomaticStartup
        self.presentSettingsResetConfirmation = presentSettingsResetConfirmation
        self.launch = launch
        self.permissionPromptShown = permissionPromptShown
        self.setPermissionPromptShown = setPermissionPromptShown
        self.whatsNewDue = whatsNewDue
        self.setWhatsNewSeen = setWhatsNewSeen
        self.firstBootCompleted = firstBootCompleted
        self.setFirstBootCompleted = setFirstBootCompleted
        self.appReleaseActionTitle = appReleaseActionTitle
        self.checkForAppUpdates = checkForAppUpdates

        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: StartMenuWindowChrome.contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        state.canResetStorage = canResetStorage
        state.appVersionLabel = appVersionLabel
        state.productName = productName
        state.runsInAnotherApp = runsInAnotherApp
        actions = makeActions()
        let host = NSHostingController(rootView: LauncherView(state: state, actions: actions))
        // Panes draw their own titles; bridging would show a second one.
        host.sceneBridgingOptions = []
        // The window ignores contentMinSize under a hosting controller, so the
        // view's own minimum frame keeps panes from collapsing.
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        StartMenuWindowChrome.apply(to: window, title: productName)
        window.setContentSize(StartMenuWindowChrome.contentSize)
        window.delegate = self
    }

    private func makeActions() -> LauncherActions {
        LauncherActions(
            launchOrDone: { [weak self] in
                guard let self else { return }
                if state.isRunning { closeSettings() } else { requestLaunch() }
            },
            launchAnyway: { [weak self] in
                guard let self else { return }
                state.permissionPromptPresented = false
                launchOmarchy()
            },
            dismissPermissionPrompt: { [weak self] in self?.state.permissionPromptPresented = false },
            dismissWhatsNew: { [weak self] in self?.state.whatsNewPresented = false },
            openWhatsNewNotes: { NSWorkspace.shared.open(WhatsNew.releaseNotesURL) },
            accessibilityAction: { [weak self] in self?.beginAccessibilityRequest() },
            microphoneAction: { [weak self] in
                guard let self else { return }
                if state.microphone.action == .openSettings {
                    openPrivacySettings("Privacy_Microphone")
                } else {
                    beginMicrophoneRequest()
                }
            },
            cameraAction: { [weak self] in
                guard let self else { return }
                if state.camera.action == .openSettings {
                    openPrivacySettings("Privacy_Camera")
                } else {
                    beginCameraRequest()
                }
            },
            chooseSharedFolder: { [weak self] in self?.beginSharedFolderSelection() },
            setSharedFolderEnabled: { [weak self] in self?.changeSharedFolderEnabled($0) },
            chooseSecurityKey: { [weak self] in self?.beginSecurityKeySelection() },
            setSecurityKeyEnabled: { [weak self] in self?.changeSecurityKeyEnabled($0) },
            chooseUSBDevice: { [weak self] in self?.beginUSBDeviceSelection() },
            setUSBDeviceEnabled: { [weak self] in self?.changeUSBDeviceEnabled($0) },
            configureNetwork: { [weak self] in self?.beginNetworkConfiguration() },
            configurePortForwarding: { [weak self] in self?.beginPortForwardingConfiguration() },
            configureResources: { [weak self] in self?.beginResourceConfiguration() },
            setVideoAcceleration: { [weak self] in self?.changeVideoAcceleration($0) },
            manageStorage: { [weak self] in self?.showStorageActions() },
            openStorageLocation: { [weak self] in self?.openStorageLocation() },
            setImmersive: { [weak self] in self?.changeImmersiveMode($0) },
            setUsesNotch: { [weak self] in self?.changeNotchMode($0) },
            configureKeyboard: { [weak self] in self?.beginKeyboardConfiguration() },
            setUsesAllDisplays: { [weak self] in self?.changeDisplaysMode($0) },
            setStartAutomatically: { [weak self] in self?.changeStartAutomatically($0) },
            resetSettings: { [weak self] in self?.confirmSettingsReset() },
            restart: { [weak self] in self?.requestShutdown(.restart) },
            shutDown: { [weak self] in self?.requestShutdown(.manage) },
            checkForUpdates: { [weak self] in self?.checkForAppUpdates() }
        )
    }

    func virtualMachineDidStart(
        requestSettingsAction: @escaping (VMRunLifecycle.SettingsAction) -> Void = { _ in },
        closeSettings: @escaping () -> Void
    ) {
        state.launchInProgress = false
        state.isRunning = true
        if !state.firstBootCompleted {
            state.firstBootCompleted = true
            setFirstBootCompleted()
        }
        closeRunningSettings = closeSettings
        self.requestSettingsAction = requestSettingsAction
        // The VM has its own Cocoa process and may occupy a fullscreen Space.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = .floating
    }

    func shutdownDidBegin() {
        state.shutdownInProgress = true
        refresh()
    }

    func shutdownDidFail(_ message: String) {
        state.shutdownInProgress = false
        refresh()
        let alert = NSAlert()
        alert.messageText = "Omarchy couldn’t shut down"
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    private func requestShutdown(_ action: VMRunLifecycle.SettingsAction) {
        guard state.isRunning, !controlsBusy, !state.permissionRequestInFlight,
              window.attachedSheet == nil, portForwardingEditor == nil else { return }
        let alert = NSAlert()
        alert.messageText = action == .restart ? "Restart \(state.productName)?" : "Shut down Omarchy to manage this VM?"
        alert.informativeText = action == .restart
            ? "Save your work first. Omarchy will shut down and start again with your saved settings."
            : "Save your work first. The settings window will stay open so you can manage this VM."
        alert.addButton(withTitle: action == .restart ? "Restart" : "Shut Down")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.requestSettingsAction?(action)
        }
    }

    private func closeSettings() {
        guard state.isRunning else { return }
        dismiss()
        closeRunningSettings?()
    }

    func show() {
        ensureSecurityKeyWatcher()
        prepareForPresentation(
            visibleFrame: (window.screen ?? NSScreen.main)?.visibleFrame
        )
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !state.isRunning, whatsNewDue() {
            setWhatsNewSeen()
            state.whatsNewPresented = true
        }
    }

    /// Reuse the current view hierarchy so open editors keep their drafts.
    func bringToFront() {
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func refreshAppReleaseStatus() {
        state.appReleaseActionTitle = appReleaseActionTitle()
    }

    func prepareForPresentation(visibleFrame: NSRect?) {
        refresh()
        guard let visibleFrame else { return }
        let available = window.contentRect(forFrameRect: visibleFrame.insetBy(dx: 0, dy: 16)).size
        let size = NSSize(
            width: min(StartMenuWindowChrome.contentSize.width, max(1, available.width)),
            height: min(StartMenuWindowChrome.contentSize.height, max(1, available.height))
        )
        if window.contentRect(forFrameRect: window.frame).size != size, !window.isVisible {
            window.setContentSize(size)
        }
    }

    func refreshPermissionStatus() {
        guard !controlsBusy else { return }
        updatePermissionState()
    }

    func applicationDidBecomeActive() {
        // Returning from Settings or a system prompt must not rebuild the
        // launcher, probe VM storage, or disturb an open sheet or its draft.
        refreshPermissionStatus()
    }

    private func updatePermissionState() {
        state.accessibilityTitle = AccessibilityPermissionCopy.paneName(for: operatingSystemVersion)
        state.permissionsFooter = StartMenuPresentation.permissionsFooter(
            osVersion: operatingSystemVersion,
            productName: state.productName
        )
        state.accessibility = StartMenuPresentation.accessibility(
            state: accessibilityStatus(),
            osVersion: operatingSystemVersion,
            productName: state.productName
        )
        state.microphone = StartMenuPresentation.microphone(
            state: microphoneStatus(), requestInFlight: state.microphoneRequestInFlight
        )
        state.camera = StartMenuPresentation.camera(
            state: cameraStatus(), requestInFlight: state.cameraRequestInFlight
        )
    }

    /// A reset requested on the command line opens Manage VMs and asks to
    /// move the selected VM to Trash, so the next launch starts fresh.
    func promptForDeletion() {
        guard canResetStorage else { return }
        state.selectedPane = .virtualMachine
        window.makeKeyAndOrderFront(nil)
        showStorageActions()
        storageEditor?.deleteSelectedVM()
    }

    func dismiss() {
        stopSecurityKeyWatcher?()
        stopSecurityKeyWatcher = nil
        if let sheet = settingsResetConfirmation?.window, sheet.sheetParent != nil {
            window.endSheet(sheet, returnCode: .cancel)
        }
        settingsResetConfirmation = nil
        if let sheet = separateSpacesGuide?.window, let parent = sheet.sheetParent {
            parent.endSheet(sheet, returnCode: .cancel)
        }
        separateSpacesGuide = nil
        portForwardingEditor?.dismiss()
        portForwardingEditor = nil
        resourceEditor?.dismiss()
        resourceEditor = nil
        storageEditor?.dismiss()
        storageEditor = nil
        keyboardRoutingEditor?.dismiss()
        keyboardRoutingEditor = nil
        window.orderOut(nil)
    }

    func launchDidProgress(to progress: VMProgress<VMLaunchPhase>) {
        guard state.launchInProgress, state.launchProgress != progress else { return }
        let phaseChanged = state.launchProgress.phase != progress.phase
        state.launchProgress = progress
        state.launchDownload = nil
        if phaseChanged { announce(progress.phase.title) }
    }

    /// The download runs before the launcher; an automatic start shows the
    /// window so a long first download is never invisible.
    func launchDidDownload(_ progress: FactoryDownloadProgress) {
        guard state.launchInProgress, state.launchDownload != progress else { return }
        let phaseChanged = state.launchDownload?.phase != progress.phase
        state.launchDownload = progress
        if !window.isVisible { show() }
        if phaseChanged { announce(progress.title) }
    }

    func launchDidFinishDownload() {
        guard state.launchInProgress else { return }
        state.launchDownload = nil
    }

    private func announce(_ text: String) {
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    /// Clears the launching state when the controller stopped before the
    /// launcher was ever started. The controller presents its own explanation.
    func launchDidAbort() {
        guard state.launchInProgress else { return }
        state.launchInProgress = false
        state.launchDownload = nil
        show()
    }

    func launchDidFail(errorMessage: String) {
        guard state.launchInProgress else { return }
        state.launchInProgress = false
        state.launchDownload = nil
        show()

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "\(state.productName) couldn’t start"
        alert.informativeText = errorMessage
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if state.storageMoveInProgress { return false }
        if state.isRunning {
            closeSettings()
        } else {
            NSApp.terminate(nil)
        }
        return false
    }

    /// The networking helper can change while the window is open.
    func networkServiceChanged() {
        refreshNetwork()
        networkEditor?.serviceChanged()
    }

    private func refreshNetwork() {
        let network = networkPreferences()
        let networkSummary = LauncherState.networkSummary(
            network,
            bridgeAvailable: network.mode != .bridged
                || VMBridgeInterfaces.available().contains { $0.name == network.interface },
            serviceEnabled: network.mode != .bridged || networkService.isReady()
        )
        state.networkIsBridged = network.mode == .bridged
        state.networkDetail = networkSummary.detail
        state.networkWarning = networkSummary.warning
    }

    /// Reads every setting the launcher shows. Only explicit refreshes call
    /// this; app activation refreshes permissions alone.
    private func refresh() {
        defer { onAppReleasePromptOpportunity?() }
        updatePermissionState()

        let sharedFolder = sharedFolderStatus()
        state.sharedFolderState = sharedFolder
        state.sharedFolder = StartMenuPresentation.sharedFolder(state: sharedFolder)
        let securityKey = securityKeyStatus()
        state.securityKeyState = securityKey
        state.securityKey = StartMenuPresentation.securityKey(state: securityKey)
        let usbDevice = usbDeviceStatus()
        state.usbDeviceState = usbDevice
        state.usbDevice = StartMenuPresentation.usbDevice(state: usbDevice)

        refreshNetwork()
        let portMappings = portForwardingStatus()
        state.portCount = portMappings.count
        state.portForwarding = StartMenuPresentation.portForwarding(mappings: portMappings)

        let selectedResources = resources()
        state.resourcesSummary = StartMenuPresentation.resources(selectedResources)
        state.resourcesAreDefault = selectedResources == resourceLimits.defaults
        state.videoAcceleration = videoAcceleration()

        if let storagePath = storageLocation() {
            state.storage = LauncherState.storageSummary(
                path: storagePath,
                status: storageLocationStatus(),
                moving: state.storageMoveInProgress,
                canOpen: storageLocationURL() != nil
            )
        } else {
            state.storage = nil
        }
        let record = storageLocationURL().flatMap {
            ShellGuestStatusRecord.read($0.appendingPathComponent("shell/guest-status.json"))
        }
        state.guestReported = record?.report != nil
        state.guest = ShellGuestPresentation.make(
            record: record, bundledPackage: ShellGuestPresentation.bundledPackageVersion()
        )

        state.firstBootCompleted = firstBootCompleted()
        state.immersive = immersiveMode()
        state.notchAvailable = notchAvailable()
        state.usesNotch = usesNotch()
        let routing = keyboardRouting()
        state.keyboardRouting = StartMenuPresentation.keyboardRouting(routing)
        state.keyboardRoutingIsDefault = routing == .defaults
        state.usesAllDisplays = usesAllDisplays()
        state.displaysHaveSeparateSpaces = displaysHaveSeparateSpaces()
        state.startAutomatically = startAutomatically()
        state.appReleaseActionTitle = appReleaseActionTitle()
    }

    private func beginAccessibilityRequest() {
        yieldToAnotherApp()
        requestAccessibility()
        updatePermissionState()
    }

    private func beginMicrophoneRequest() {
        guard microphoneStatus() == .notDetermined, !state.microphoneRequestInFlight else { return }
        state.microphoneRequestInFlight = true
        updatePermissionState()
        requestMicrophone { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.state.microphoneRequestInFlight = false
                self.updatePermissionState()
                self.onAppReleasePromptOpportunity?()
            }
        }
    }

    private func beginCameraRequest() {
        guard cameraStatus() == .notDetermined, !state.cameraRequestInFlight else { return }
        state.cameraRequestInFlight = true
        updatePermissionState()
        requestCamera { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.state.cameraRequestInFlight = false
                self.updatePermissionState()
                self.onAppReleasePromptOpportunity?()
            }
        }
    }

    private func openPrivacySettings(_ anchor: String) {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        ) else { return }
        yieldToAnotherApp()
        NSWorkspace.shared.open(url)
    }

    private func openStorageLocation() {
        guard let storageLocationURL = storageLocationURL() else { return }
        do {
            if !FileManager.default.fileExists(atPath: storageLocationURL.path) {
                // Only the default folder is ever created from here. A chosen
                // folder that has gone missing means its drive is not mounted,
                // and "the parent exists" is not proof otherwise: a leftover
                // /Volumes/<name> directory on the boot volume satisfies that
                // test, so creating the folder would silently rebuild the
                // workspace on the internal disk and the next launch would
                // initialize a brand-new VM there.
                guard storageLocationStatus().isDefault else {
                    throw NSError(
                        domain: "TryOmarchy.StorageLocation",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "The drive that holds this folder is not connected. Reconnect it, or switch back to the default folder.",
                        ]
                    )
                }
                try FileManager.default.createDirectory(
                    at: storageLocationURL,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            yieldToAnotherApp()
            guard NSWorkspace.shared.open(storageLocationURL) else {
                throw NSError(
                    domain: "TryOmarchy.StorageLocation",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Finder could not open the data directory."]
                )
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn’t open the data directory"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
    }

    private func showStorageActions() {
        guard canResetStorage, !prelaunchControlsLocked,
              !storageLocationStatus().isEnvironmentOverride, storageEditor == nil else { return }
        let editor = VMStorageEditor(
            selectedRoot: storageLocationURL,
            isDefault: { [weak self] in self?.storageLocationStatus().isDefault ?? true },
            validate: validateStorageLocation,
            select: chooseStorageLocation,
            useDefault: useDefaultStorageLocation,
            move: { [weak self] source, destination, progress, completion in
                guard let self else { completion("The launcher was closed."); return }
                self.state.storageMoveInProgress = true
                self.moveStorageLocation(source, destination, progress) { [weak self] error in
                    self?.state.storageMoveInProgress = false
                    completion(error)
                }
            },
            delete: { [weak self] source, identity, completion in
                guard let self else { completion("The launcher was closed."); return }
                self.state.storageMoveInProgress = true
                self.deleteStorageLocation(source, identity) { [weak self] error in
                    self?.state.storageMoveInProgress = false
                    completion(error)
                }
            },
            discardPrevious: { [weak self] source, identity, completion in
                guard let self else { completion("The launcher was closed."); return }
                self.state.storageMoveInProgress = true
                self.discardStorageLocation(source, identity) { [weak self] error in
                    self?.state.storageMoveInProgress = false
                    completion(error)
                }
            },
            didClose: { [weak self] in
                self?.storageEditor = nil
                self?.refresh()
            }
        )
        storageEditor = editor
        refresh()
        editor.beginSheet(for: window)
    }

    private func beginSharedFolderSelection() {
        guard !controlsBusy, !state.permissionRequestInFlight else { return }
        let panel = NSOpenPanel()
        panel.prompt = "Share"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        if let current = sharedFolderStatus().path {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let problem = chooseSharedFolder(url.path) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "That folder can’t be shared"
            alert.informativeText = problem
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
        refresh()
    }

    private func changeSharedFolderEnabled(_ isEnabled: Bool) {
        guard !controlsBusy else { return }
        setSharedFolderEnabled(isEnabled)
        refresh()
    }

    private func ensureSecurityKeyWatcher() {
        guard stopSecurityKeyWatcher == nil else { return }
        stopSecurityKeyWatcher = startSecurityKeyWatcher { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleSecurityKeyDevicesChanged()
            }
        }
    }

    private func handleSecurityKeyDevicesChanged() {
        let securityKey = securityKeyStatus()
        state.securityKeyState = securityKey
        state.securityKey = StartMenuPresentation.securityKey(state: securityKey)
        securityKeyEditor?.reload(connected: connectedSecurityKeys(), requiresReselection: securityKey.requiresReselection)
    }

    private func beginSecurityKeySelection() {
        guard !controlsBusy, !state.permissionRequestInFlight,
              securityKeyEditor == nil, window.attachedSheet == nil else { return }
        ensureSecurityKeyWatcher()
        let keyState = securityKeyStatus()
        let editor = SecurityKeyEditor(
            preference: SecurityKeyPreference(
                key: keyState.key,
                isEnabled: keyState.isEnabled,
                requiresReselection: keyState.requiresReselection
            ),
            connected: connectedSecurityKeys(),
            save: { [weak self] preference in
                guard let self, let key = preference.key else { return "The selected security key is unavailable." }
                let current = self.securityKeyStatus()
                let match = FIDODevicePolicy.match(selector: key.selector, from: self.connectedSecurityKeys())
                if match == .ambiguous || (current.requiresReselection && match.connectedDevice == nil) {
                    return "Select a connected security key and try again."
                }
                return self.saveSecurityKey(preference)
            },
            didClose: { [weak self] in
                self?.securityKeyEditor = nil
                self?.refresh()
            }
        )
        securityKeyEditor = editor
        editor.beginSheet(for: window)
    }

    private func changeSecurityKeyEnabled(_ isEnabled: Bool) {
        guard !controlsBusy, let expectedSelector = state.securityKeyState.key?.selector else { return }
        if let error = setSecurityKeyEnabled(isEnabled, expectedSelector) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Security key couldn’t be saved"
            alert.informativeText = error
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
        }
        refresh()
    }

    private func beginUSBDeviceSelection() {
        guard !controlsBusy, !state.permissionRequestInFlight,
              usbDeviceEditor == nil, window.attachedSheet == nil else { return }
        let usbState = usbDeviceStatus()
        let editor = USBDeviceEditor(
            preference: USBDevicePreference(device: usbState.device, isEnabled: usbState.isEnabled),
            connected: connectedUSBDevices(),
            save: { [weak self] preference in self?.saveUSBDevice(preference) },
            didClose: { [weak self] in
                self?.usbDeviceEditor = nil
                self?.refresh()
            }
        )
        usbDeviceEditor = editor
        editor.beginSheet(for: window)
    }

    private func changeUSBDeviceEnabled(_ isEnabled: Bool) {
        guard !controlsBusy, let device = usbDeviceStatus().device else { return }
        saveUSBDevice(USBDevicePreference(device: device, isEnabled: isEnabled))
        refresh()
    }

    private func beginNetworkConfiguration() {
        guard !controlsBusy, networkEditor == nil else { return }
        let editor = NetworkEditor(preferences: networkPreferences(), interfaces: VMBridgeInterfaces.available(),
            identity: networkIdentity, service: networkService, save: saveNetworkPreferences, didClose: { [weak self] in
                self?.networkEditor = nil
                self?.refresh()
            })
        networkEditor = editor
        editor.beginSheet(for: window)
    }

    private func beginPortForwardingConfiguration() {
        guard !controlsBusy, portForwardingEditor == nil else { return }
        let editor = PortForwardingEditor(
            mappings: portForwardingStatus(),
            save: { [weak self] mappings in
                guard let self else {
                    return "Port forwarding could not be saved because the start menu is unavailable."
                }
                return self.savePortForwarding(mappings)
            },
            didClose: { [weak self] in
                guard let self else { return }
                self.portForwardingEditor = nil
                self.refresh()
            }
        )
        portForwardingEditor = editor
        editor.beginSheet(for: window)
    }

    private func beginResourceConfiguration() {
        guard !controlsBusy, !state.permissionRequestInFlight,
              resourceEditor == nil, window.attachedSheet == nil else { return }
        let editor = VMResourceEditor(
            resources: resources(),
            limits: resourceLimits,
            minimumDiskGiB: minimumDiskGiB(),
            save: { [weak self] resources in self?.saveResources(resources) },
            didClose: { [weak self] in
                self?.resourceEditor = nil
                self?.refresh()
            }
        )
        resourceEditor = editor
        editor.beginSheet(for: window)
    }

    private func beginKeyboardConfiguration() {
        guard !controlsBusy, !state.permissionRequestInFlight,
              keyboardRoutingEditor == nil, window.attachedSheet == nil else { return }
        let editor = KeyboardRoutingEditor(
            preferences: keyboardRouting(),
            save: { [weak self] preferences in self?.saveKeyboardRouting(preferences) },
            didClose: { [weak self] in
                self?.keyboardRoutingEditor = nil
                self?.refresh()
            }
        )
        keyboardRoutingEditor = editor
        editor.beginSheet(for: window)
    }

    func changeImmersiveMode(_ isEnabled: Bool) {
        guard !controlsBusy else { return }
        setImmersiveMode(isEnabled)
        state.immersive = isEnabled
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: StartMenuPresentation.immersiveDetail(isEnabled: isEnabled),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    func changeDisplaysMode(_ isEnabled: Bool) {
        guard !controlsBusy else { return }
        if isEnabled, !displaysHaveSeparateSpaces() {
            guideToSeparateSpaces()
            return
        }
        saveDisplaysMode(isEnabled)
    }

    /// macOS keeps full screen to one display unless each display has its
    /// own Spaces, and that setting applies only after logging out.
    private func guideToSeparateSpaces() {
        guard separateSpacesGuide == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Turn on separate Spaces for your displays"
        alert.informativeText = """
            To use every display, Omarchy needs “Displays have separate Spaces”, a macOS setting.

            In Desktop & Dock settings, turn it on under Mission Control. Then log out of your Mac and back in.
            """
        alert.addButton(withTitle: "Open Desktop & Dock")
        alert.addButton(withTitle: "Cancel")
        separateSpacesGuide = alert
        presentSeparateSpacesGuide(alert, window.attachedSheet ?? window) { [weak self, weak alert] confirmed in
            guard let self, let alert, separateSpacesGuide === alert else { return }
            separateSpacesGuide = nil
            guard confirmed, !controlsBusy else { return }
            saveDisplaysMode(true)
            yieldToAnotherApp()
            openSeparateSpacesSettings()
        }
    }

    /// All Displays works in Immersive Mode only, so turning it on turns
    /// Immersive Mode on too.
    private func saveDisplaysMode(_ isEnabled: Bool) {
        if isEnabled, !state.immersive {
            setImmersiveMode(true)
            state.immersive = true
        }
        setUsesAllDisplays(isEnabled)
        state.usesAllDisplays = isEnabled
        state.displaysHaveSeparateSpaces = displaysHaveSeparateSpaces()
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: StartMenuPresentation.displaysDetail(
                    isEnabled: isEnabled,
                    displaysHaveSeparateSpaces: state.displaysHaveSeparateSpaces
                ),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    func changeNotchMode(_ isEnabled: Bool) {
        guard !controlsBusy else { return }
        setUsesNotch(isEnabled)
        state.usesNotch = isEnabled
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: StartMenuPresentation.notchDetail(isEnabled: isEnabled),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    func changeVideoAcceleration(_ isEnabled: Bool) {
        guard !controlsBusy else { return }
        setVideoAcceleration(isEnabled)
        state.videoAcceleration = isEnabled
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: StartMenuPresentation.videoAccelerationDetail(isEnabled: isEnabled),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    /// Settings return to their defaults; the VM and which VM is selected
    /// stay as they are.
    private func confirmSettingsReset() {
        guard state.settingsEnabled,
              settingsResetConfirmation == nil,
              window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Reset all settings?"
        alert.informativeText = state.runsInAnotherApp
            ? "Resources, Video Acceleration, networking, port forwarding, the shared folder, security key, USB device, Immersive Mode, Camera Notch, and Keyboard return to their defaults. Your VM and its files are not changed."
            : "Resources, Video Acceleration, networking, port forwarding, the shared folder, security key, USB device, audio devices, Immersive Mode, Camera Notch, Keyboard, and Skip Launcher return to their defaults. Your VM and its files are not changed."
        let reset = alert.addButton(withTitle: "Reset Settings")
        reset.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        settingsResetConfirmation = alert
        presentSettingsResetConfirmation(alert, window) { [weak self, weak alert] confirmed in
            guard let self, let alert, settingsResetConfirmation === alert else { return }
            settingsResetConfirmation = nil
            guard confirmed, state.settingsEnabled else { return }
            if let error = resetSettings() {
                refresh()
                let errorAlert = NSAlert()
                errorAlert.alertStyle = .warning
                errorAlert.messageText = "Settings couldn’t be reset"
                errorAlert.informativeText = error
                errorAlert.addButton(withTitle: "OK")
                errorAlert.beginSheetModal(for: window)
                return
            }
            refresh()
            announce("Settings reset to their defaults.")
        }
    }

    func changeStartAutomatically(_ enabled: Bool) {
        guard !controlsBusy else { return }
        if enabled {
            // Keep the preference off until the user confirms.
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Skip the launcher"
            alert.informativeText = """
                If this setting is on, Omarchy will start automatically with your current settings whenever you open Try Omarchy.

                To see the launcher again, hold Option while opening the app, or inside Omarchy, open the Omarchy menu and choose Setup → Try Omarchy Settings.
                """
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            state.automaticStartupConfirmationInProgress = true
            let confirmed = confirmAutomaticStartup(alert) == .alertFirstButtonReturn
            state.automaticStartupConfirmationInProgress = false
            guard confirmed, !controlsBusy else {
                state.startAutomatically = startAutomatically()
                return
            }
        }
        if let error = setStartAutomatically(enabled) {
            state.startAutomatically = startAutomatically()
            let alert = NSAlert()
            alert.messageText = "Skip launcher couldn’t be saved"
            alert.informativeText = error
            presentStartupSaveError(alert, window)
        } else {
            state.startAutomatically = enabled
        }
    }

    /// Without these permissions Omarchy loses the Mac keyboard, microphone,
    /// and camera, so the first launch that still lacks one offers them once.
    private func requestLaunch() {
        guard !prelaunchControlsLocked,
              !state.permissionRequestInFlight else { return }
        if !state.pendingPermissions.isEmpty, !permissionPromptShown() {
            setPermissionPromptShown()
            state.permissionPromptPresented = true
            return
        }
        launchOmarchy()
    }

    @objc func launchOmarchy() {
        guard !prelaunchControlsLocked,
              !state.permissionRequestInFlight else { return }
        state.launchProgress = VMProgress(phase: .checking)
        state.launchDownload = nil
        state.launchInProgress = true
        refresh()
        launch()
    }
}
