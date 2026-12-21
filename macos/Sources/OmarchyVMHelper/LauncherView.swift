import SwiftUI

/// The launcher's commands. `StartMenuWindow` owns the behavior; the views
/// only forward user intent.
@MainActor
struct LauncherActions {
    var launchOrDone: () -> Void = {}
    var launchAnyway: () -> Void = {}
    var dismissPermissionPrompt: () -> Void = {}
    var dismissWhatsNew: () -> Void = {}
    var openWhatsNewNotes: () -> Void = {}
    var accessibilityAction: () -> Void = {}
    var microphoneAction: () -> Void = {}
    var cameraAction: () -> Void = {}
    var chooseSharedFolder: () -> Void = {}
    var setSharedFolderEnabled: (Bool) -> Void = { _ in }
    var chooseUSBDevice: () -> Void = {}
    var setUSBDeviceEnabled: (Bool) -> Void = { _ in }
    var configureNetwork: () -> Void = {}
    var configurePortForwarding: () -> Void = {}
    var setLockdownEnabled: (Bool) -> Void = { _ in }
    var setLockdownNetworkMode: (LockdownNetworkMode) -> Void = { _ in }
    var configureResources: () -> Void = {}
    var setVideoAcceleration: (Bool) -> Void = { _ in }
    var manageStorage: () -> Void = {}
    var openStorageLocation: () -> Void = {}
    var setImmersive: (Bool) -> Void = { _ in }
    var setUsesNotch: (Bool) -> Void = { _ in }
    var configureKeyboard: () -> Void = {}
    var setUsesAllDisplays: (Bool) -> Void = { _ in }
    var setStartAutomatically: (Bool) -> Void = { _ in }
    var resetSettings: () -> Void = {}
    var restart: () -> Void = {}
    var shutDown: () -> Void = {}
    var checkForUpdates: () -> Void = {}
}

extension LauncherPane {
    var icon: SettingIcon {
        switch self {
        case .home: .omarchy
        case .permissions: SettingIcon("hand.raised.fill", .blue)
        case .sharing: SettingIcon("folder.fill", .cyan)
        case .network: SettingIcon("network", .blue)
        case .security: SettingIcon("lock.shield.fill", .orange)
        case .virtualMachine: SettingIcon("cpu", .purple)
        case .startup: SettingIcon("power", .gray)
        }
    }
}

extension LauncherAttentionItem {
    var icon: SettingIcon {
        switch kind {
        case .storage: SettingIcon("externaldrive.fill", .gray)
        case .network: SettingIcon("network", .blue)
        case .usb: SettingIcon("cable.connector", .gray)
        case .sharedFolder: SettingIcon("folder.fill", .cyan)
        case .security: SettingIcon("lock.shield.fill", .orange)
        }
    }
}

struct LauncherView: View {
    @Bindable var state: LauncherState
    let actions: LauncherActions

    var body: some View {
        // A plain side-by-side layout instead of NavigationSplitView: the
        // split view's divider draws a hard dark line beside the content.
        HStack(spacing: 0) {
            LauncherSidebar(state: state, actions: actions)
                .frame(width: 220)
            VStack(spacing: 0) {
                header
                pane
                    // One continuous background behind the header and panes.
                    .scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .disabled(state.permissionRequestInFlight)
            .sheet(isPresented: $state.whatsNewPresented) {
                WhatsNewSheet(state: state, actions: actions)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 760, minHeight: 500)
        .sheet(isPresented: $state.permissionPromptPresented) {
            PermissionPromptSheet(state: state, actions: actions)
        }
    }

    /// The pane title shares the title bar row with the window buttons, with
    /// Launch one click away from every settings pane.
    private var header: some View {
        HStack(spacing: 12) {
            Text((state.selectedPane ?? .home).rawValue)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if state.selectedPane != .home {
                if state.launchInProgress {
                    HStack(spacing: 8) {
                        Text(state.launchStatus).foregroundStyle(.secondary)
                        LaunchProgress(state: state, width: 80)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Button(action: actions.launchOrDone) {
                        if state.isRunning {
                            Text("Done")
                        } else {
                            Label("Launch Omarchy", systemImage: "play.fill")
                        }
                    }
                    .disabled(!state.launchEnabled)
                    .accessibilityIdentifier("toolbar-launch-button")
                }
            }
        }
        .padding(.horizontal, 28)
        .frame(height: 52)
    }

    @ViewBuilder private var pane: some View {
        switch state.selectedPane ?? .home {
        case .home:
            HomePane(state: state, actions: actions)
        case .permissions:
            Form { PermissionsSection(state: state, actions: actions) }.formStyle(.grouped)
        case .sharing:
            Form { SharingSection(state: state, actions: actions) }.formStyle(.grouped)
        case .network:
            Form { NetworkSection(state: state, actions: actions) }.formStyle(.grouped)
        case .security:
            Form { SecuritySection(state: state, actions: actions) }.formStyle(.grouped)
        case .virtualMachine:
            Form {
                VirtualMachineSection(state: state, actions: actions)
                ResetSection(state: state, actions: actions)
            }
            .formStyle(.grouped)
        case .startup:
            Form { StartupSection(state: state, actions: actions) }.formStyle(.grouped)
        }
    }
}

// MARK: - Sidebar

private struct LauncherSidebar: View {
    @Bindable var state: LauncherState
    let actions: LauncherActions

    var body: some View {
        List(selection: $state.selectedPane) {
            // Home stands apart from the settings panes, like the account row
            // atop System Settings.
            Section { row(.home) }
            Section {
                row(.permissions)
                row(.sharing)
                row(.network)
                row(.security)
                row(.virtualMachine)
            }
            Section { row(.startup) }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: 44) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !state.runsInAnotherApp { appRelease }
        }
    }

    private var appRelease: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.appVersionLabel)
                .lineLimit(2)
                .truncationMode(.middle)
                .help(state.appVersionLabel)
                .accessibilityIdentifier("app-version")
            Button(state.appReleaseActionTitle, action: actions.checkForUpdates)
                .buttonStyle(.link)
                .accessibilityIdentifier("app-release-check")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func row(_ pane: LauncherPane) -> some View {
        Label {
            Text(pane.rawValue)
        } icon: {
            pane.icon.environment(\.settingIconSize, 20)
        }
        // Roomier rows than the default sidebar are easier to click.
        .padding(.vertical, 5)
        .badge(pane == .home ? 0 : state.attentionCount(for: pane))
        .tag(pane)
    }
}

// MARK: - Home

private struct HomePane: View {
    @Bindable var state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 22) {
                    OmarchyAppTile(size: 104)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(state.productName)
                            .font(.system(size: 26, weight: .bold))
                            .accessibilityAddTraits(.isHeader)
                        status
                        Text(state.guest.lines.first ?? "")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) { homeActions }
                            .padding(.top, 10)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .padding(.horizontal, 8)
            }

            if !state.getStartedPermissions.isEmpty {
                Section {
                    PermissionRows(state: state, actions: actions, permissions: state.getStartedPermissions)
                } header: {
                    Text("Get Started")
                } footer: {
                    SectionNote(state.lockdown.isEnabled
                        ? "Omarchy runs without this, but your Mac keyboard shortcuts won’t fully work inside it."
                        : "Omarchy runs without these, but your Mac keyboard, microphone, and camera won’t fully work inside it.")
                }
            }

            if !state.attentionItems.isEmpty {
                Section("Needs Attention") {
                    ForEach(state.attentionItems) { item in
                        SettingRow(icon: item.icon, title: item.title, detail: [item.detail]) {
                            Button("Review…") { state.selectedPane = item.pane }
                        }
                    }
                }
            }

            Section("Quick Settings") {
                SettingRow(
                    icon: SettingIcon("arrow.up.left.and.arrow.down.right", .black),
                    title: "Immersive Mode",
                    detail: [StartMenuPresentation.immersiveDetail(isEnabled: state.immersive)]
                ) {
                    LauncherSwitch("Immersive Mode", isOn: state.immersive, set: actions.setImmersive)
                }
                if state.immersive {
                    SettingRow(
                        icon: SettingIcon("display.2", .blue),
                        title: "All Displays",
                        detail: [StartMenuPresentation.displaysDetail(
                            isEnabled: state.usesAllDisplays,
                            displaysHaveSeparateSpaces: state.displaysHaveSeparateSpaces
                        )]
                    ) {
                        LauncherSwitch("All Displays", isOn: state.usesAllDisplays, set: actions.setUsesAllDisplays)
                    }
                }
                SettingRow(
                    icon: SettingIcon("lock.shield.fill", .orange),
                    title: "Lockdown Mode",
                    detail: [StartMenuPresentation.lockdownCompactDetail(preferences: state.lockdown)]
                ) {
                    if state.lockdown.isEnabled {
                        Button("Security…") { state.selectedPane = .security }
                    }
                    LauncherSwitch("Lockdown Mode", isOn: state.lockdown.isEnabled, set: actions.setLockdownEnabled)
                }
                SettingRow(
                    icon: SettingIcon("folder.fill", .cyan),
                    title: "Shared Folder",
                    detail: state.lockdown.isEnabled
                        ? ["Disabled in Lockdown Mode. Your saved folder is kept."]
                        : state.sharedFolder.compactDetailLines ?? [state.sharedFolder.detail]
                ) {
                    if state.sharedFolderState.path == nil {
                        Button("Choose…", action: actions.chooseSharedFolder)
                            .disabled(state.lockdown.isEnabled)
                    } else {
                        LauncherSwitch(
                            "Shared Folder",
                            isOn: state.lockdown.isEnabled ? false : state.sharedFolderState.isEnabled,
                            set: actions.setSharedFolderEnabled
                        )
                        .disabled(state.lockdown.isEnabled)
                    }
                }
                SettingRow(
                    icon: SettingIcon("cpu", .purple),
                    title: "Resources",
                    detail: [state.resourcesSummary]
                ) {
                    Button("Configure…", action: actions.configureResources)
                }
            }
            .disabled(!state.settingsEnabled)
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var status: some View {
        Group {
            if state.isRunning {
                if state.shutdownInProgress {
                    Text("Waiting for Omarchy to shut down. Finish saving your work inside Omarchy.")
                } else {
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 7, height: 7)
                        if let launched = state.launchedLockdown, launched.isEnabled {
                            if state.lockdown != launched {
                                Text("Running · \(StartMenuPresentation.lockdownStatusBadge(preferences: launched)) · restart to apply changes")
                            } else {
                                Text("Running · \(StartMenuPresentation.lockdownStatusBadge(preferences: launched))")
                            }
                        } else {
                            Text("Running · some changes apply after a restart")
                        }
                    }
                }
            } else if state.launchInProgress {
                Text(state.launchStatus)
            } else if state.lockdown.isEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill").foregroundStyle(.orange)
                    Text("Ready to launch · \(StartMenuPresentation.lockdownStatusBadge(preferences: state.lockdown))")
                }
            } else if state.attentionItems.isEmpty {
                Text("Ready to launch")
            } else {
                Text("Ready to launch · review \(state.attentionItems.count == 1 ? "1 item" : "\(state.attentionItems.count) items") below")
            }
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var homeActions: some View {
        if state.isRunning {
            Button("Done", action: actions.launchOrDone)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!state.launchEnabled)
                .accessibilityIdentifier("launch-button")
            if !state.runsInAnotherApp {
                Button("Restart Omarchy…", action: actions.restart)
                    .controlSize(.large)
                    .disabled(!state.runningActionsEnabled)
                    .accessibilityIdentifier("restart-vm-button")
            }
            if state.canResetStorage {
                Button("Shut Down…", action: actions.shutDown)
                    .controlSize(.large)
                    .disabled(!state.runningActionsEnabled)
                    .accessibilityIdentifier("manage-vm-button")
            }
            if state.shutdownInProgress { ProgressView().controlSize(.small) }
        } else if state.launchInProgress {
            // The hidden button keeps the card the same height as before the launch.
            ZStack(alignment: .leading) {
                launchButton.hidden()
                LaunchProgress(state: state, width: 240)
            }
        } else {
            launchButton
                .keyboardShortcut(state.storageMoveInProgress ? nil : .defaultAction)
                .disabled(!state.launchEnabled)
                .accessibilityIdentifier("launch-button")
        }
    }

    private var launchButton: some View {
        Button(action: actions.launchOrDone) {
            Label("Launch Omarchy", systemImage: "play.fill")
                .padding(.horizontal, 8)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.extraLarge)
    }
}

/// A bar with its measured amount while a launch step can be measured, and a
/// spinner while it can't. The status line names the step.
private struct LaunchProgress: View {
    let state: LauncherState
    let width: CGFloat

    var body: some View {
        HStack(spacing: 10) {
            if let fraction = state.launchFraction {
                ProgressView(value: fraction)
                    .frame(width: width)
                    .accessibilityLabel(state.launchStatus)
                    .accessibilityValue(state.launchCaption ?? "")
                if let caption = state.launchCaption {
                    Text(caption)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(state.launchStatus)
            }
        }
        .accessibilityIdentifier("launch-progress")
    }
}

/// A native switch that reports changes instead of owning the value, so a
/// refused or failed save leaves it showing the stored preference.
private struct LauncherSwitch: View {
    let title: String
    let isOn: Bool
    let set: (Bool) -> Void

    init(_ title: String, isOn: Bool, set: @escaping (Bool) -> Void) {
        self.title = title
        self.isOn = isOn
        self.set = set
    }

    var body: some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: { value in
            // Leave the SwiftUI transaction before any confirmation runs modally.
            DispatchQueue.main.async { set(value) }
        }))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.mini)
    }
}

// MARK: - Permissions

private struct PermissionsSection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("accessibility", .blue),
                title: state.accessibilityTitle,
                detail: state.accessibility.detailLines ?? [state.accessibility.detail],
                detailLineLimit: nil,
                warning: state.accessibility.warning
            ) {
                PermissionControl(presentation: state.accessibility, action: actions.accessibilityAction)
            }
            SettingRow(
                icon: SettingIcon("mic.fill", .orange),
                title: "Microphone",
                detail: [state.lockdown.isEnabled ? "Disabled in Lockdown Mode." : state.microphone.detail]
            ) {
                PermissionControl(
                    presentation: state.microphone,
                    waiting: state.microphoneRequestInFlight,
                    action: actions.microphoneAction
                )
                .disabled(state.lockdown.isEnabled)
            }
            SettingRow(
                icon: SettingIcon("camera.fill", .green),
                title: "Camera",
                detail: [state.lockdown.isEnabled ? "Disabled in Lockdown Mode." : state.camera.detail]
            ) {
                PermissionControl(
                    presentation: state.camera,
                    waiting: state.cameraRequestInFlight,
                    action: actions.cameraAction
                )
                .disabled(state.lockdown.isEnabled)
            }
        } footer: {
            SectionNote(state.lockdown.isEnabled
                ? "Microphone and camera are disabled while Lockdown Mode is on. " + state.permissionsFooter
                : state.permissionsFooter)
        }
    }
}

/// Requests that bring the Mac keyboard, microphone, and camera into
/// Omarchy, shared by Home and the first-launch prompt.
private struct PermissionRows: View {
    let state: LauncherState
    let actions: LauncherActions
    let permissions: [LauncherPermission]

    var body: some View {
        ForEach(permissions) { permission in
            switch permission {
            case .accessibility:
                SettingRow(
                    icon: SettingIcon("keyboard.fill", .blue),
                    title: state.accessibilityTitle,
                    detail: state.accessibility.detailLines ?? [state.accessibility.detail],
                    detailLineLimit: nil,
                    warning: state.accessibility.warning
                ) {
                    PermissionControl(presentation: state.accessibility, action: actions.accessibilityAction)
                }
            case .microphone:
                SettingRow(
                    icon: SettingIcon("mic.fill", .orange),
                    title: "Microphone",
                    detail: ["Use your microphones inside Omarchy."]
                ) {
                    PermissionControl(
                        presentation: state.microphone,
                        waiting: state.microphoneRequestInFlight,
                        action: actions.microphoneAction
                    )
                }
            case .camera:
                SettingRow(
                    icon: SettingIcon("camera.fill", .green),
                    title: "Camera",
                    detail: ["Use your cameras inside Omarchy."]
                ) {
                    PermissionControl(
                        presentation: state.camera,
                        waiting: state.cameraRequestInFlight,
                        action: actions.cameraAction
                    )
                }
            }
        }
    }
}

/// Offered once, on the first launch that still has unanswered permissions.
private struct PermissionPromptSheet: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                OmarchyAppTile(size: 64)
                    .accessibilityHidden(true)
                Text("Get the Full Experience")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(state.lockdown.isEnabled
                    ? "Allow this so your Mac keyboard shortcuts work inside Omarchy. You can change it anytime in Permissions."
                    : "Allow these so your Mac keyboard, microphone, and camera work inside Omarchy. You can change them anytime in Permissions.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32)
            .padding(.top, 28)

            Form {
                Section {
                    PermissionRows(
                        state: state,
                        actions: actions,
                        permissions: state.lockdown.isEnabled ? [.accessibility] : LauncherPermission.allCases
                    )
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Cancel", action: actions.dismissPermissionPrompt)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(state.pendingPermissions.isEmpty ? "Launch Omarchy" : "Launch Anyway", action: actions.launchAnyway)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("permission-prompt-launch")
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 520)
        .disabled(state.permissionRequestInFlight)
    }
}

/// What changed in this release, once after an update; an item that is a
/// setting has its switch here.
private struct WhatsNewSheet: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                OmarchyAppTile(size: 64)
                    .accessibilityHidden(true)
                Text("What’s New in Try Omarchy \(WhatsNew.version.major).\(WhatsNew.version.minor)")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("You can change these anytime in Settings.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32)
            .padding(.top, 28)

            Form {
                Section {
                    ForEach(WhatsNew.items) { item in
                        SettingRow(icon: SettingIcon(item.symbol, item.color), title: item.title,
                                   detail: [detail(for: item)]) {
                            if item.setting == .allDisplays {
                                LauncherSwitch(
                                    "All Displays",
                                    isOn: state.immersive && state.usesAllDisplays,
                                    set: actions.setUsesAllDisplays
                                )
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Release Notes", action: actions.openWhatsNewNotes)
                Spacer()
                Button("Continue", action: actions.dismissWhatsNew)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("whats-new-continue")
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 520)
    }

    private func detail(for item: WhatsNew.Item) -> String {
        guard item.setting == .allDisplays else { return item.detail }
        if state.immersive, state.usesAllDisplays, !state.displaysHaveSeparateSpaces {
            return StartMenuPresentation.displaysDetail(isEnabled: true, displaysHaveSeparateSpaces: false)
        }
        guard !state.immersive else { return item.detail }
        return item.detail + " Turning it on also turns on Immersive Mode."
    }
}

private struct PermissionControl: View {
    let presentation: StartMenuPermissionPresentation
    var waiting = false
    let action: () -> Void

    var body: some View {
        if presentation.isGranted {
            StatusLabel(text: "Allowed", symbol: "checkmark.circle.fill", color: .green)
        } else if waiting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Waiting").foregroundStyle(.secondary)
            }
        } else if let title = presentation.actionTitle {
            Button(title == "Open Settings" ? "Open Settings…" : title, action: action)
        } else {
            StatusLabel(text: "Unavailable", symbol: "lock.fill", color: .secondary)
        }
    }
}

// MARK: - Sharing

private struct SharingSection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("folder.fill", .cyan),
                title: "Shared Folder",
                detail: state.lockdown.isEnabled
                    ? ["Disabled in Lockdown Mode. Your saved folder is kept."]
                    : (state.sharedFolderState.problem == nil
                        ? state.sharedFolder.compactDetailLines ?? [state.sharedFolder.detail] : []),
                warning: state.lockdown.isEnabled ? nil : state.sharedFolderState.problem
            ) {
                Button("Choose…", action: actions.chooseSharedFolder)
                    .disabled(state.lockdown.isEnabled)
                if state.sharedFolderState.path != nil {
                    LauncherSwitch(
                        "Shared Folder",
                        isOn: state.lockdown.isEnabled ? false : state.sharedFolderState.isEnabled,
                        set: actions.setSharedFolderEnabled
                    )
                    .disabled(state.lockdown.isEnabled)
                }
            }

            SettingRow(
                icon: SettingIcon("cable.connector", .gray),
                title: "USB Device",
                badge: "Experimental",
                detail: state.lockdown.isEnabled
                    ? ["Disabled in Lockdown Mode. Your saved device is kept."]
                    : state.usbDevice.compactDetailLines ?? [state.usbDevice.detail]
            ) {
                Button("Choose…", action: actions.chooseUSBDevice)
                    .disabled(state.lockdown.isEnabled || !state.usbDevice.actionsEnabled)
                if state.usbDevice.toggleActionTitle != nil {
                    LauncherSwitch(
                        "USB Device",
                        isOn: state.lockdown.isEnabled ? false : state.usbDeviceState.isEnabled,
                        set: actions.setUSBDeviceEnabled
                    )
                    .disabled(state.lockdown.isEnabled)
                }
            }
        } footer: {
            SectionNote(state.lockdown.isEnabled
                ? "Shared folders and USB passthrough are disabled while Lockdown Mode is on. Turn off Lockdown Mode in Security to use them."
                : "Changes apply the next time Omarchy starts.")
        }
        .disabled(!state.settingsEnabled)
    }
}

// MARK: - Network

private struct NetworkSection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("network", .blue),
                title: "Network",
                detail: state.lockdown.isEnabled
                    ? [
                        StartMenuPresentation.lockdownStatusBadge(preferences: state.lockdown),
                        "Managed by Lockdown Mode. Your saved network setting is kept.",
                    ]
                    : [state.networkDetail],
                warning: state.lockdown.isEnabled ? nil : state.networkWarning
            ) {
                if state.lockdown.isEnabled {
                    Button("Security…") { state.selectedPane = .security }
                }
                Button("Configure…", action: actions.configureNetwork)
                    .disabled(state.lockdown.isEnabled)
            }

            SettingRow(
                icon: SettingIcon("arrow.left.arrow.right", .indigo),
                title: "Port Forwarding",
                detail: state.lockdown.isEnabled
                    ? ["Disabled in Lockdown Mode. Your saved rules are kept."]
                    : (state.networkIsBridged
                        ? ["Inactive in bridged mode. Your saved rules are kept."]
                        : state.portForwarding.compactDetailLines ?? [state.portForwarding.detail])
            ) {
                if !state.lockdown.isEnabled, !state.networkIsBridged, state.portCount > 0 {
                    Text(state.portCount == 1 ? "1 Port" : "\(state.portCount) Ports")
                        .foregroundStyle(.secondary)
                }
                Button("Configure…", action: actions.configurePortForwarding)
                    .disabled(state.lockdown.isEnabled || state.networkIsBridged)
            }
        } footer: {
            SectionNote(state.lockdown.isEnabled
                ? "Networking and port forwarding are managed by Lockdown Mode. Choose Offline or Isolated Internet in Security."
                : "Changes apply the next time Omarchy starts.")
        }
        .disabled(!state.settingsEnabled)
    }
}

// MARK: - Security

private struct SecuritySection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("lock.shield.fill", .orange),
                title: "Lockdown Mode",
                detail: [StartMenuPresentation.lockdownDetail(preferences: state.lockdown)],
                detailLineLimit: nil,
                warning: state.lockdownProblem ?? (state.isRunning && state.launchedLockdown != state.lockdown
                    ? "Restart Omarchy for this Lockdown Mode change to take effect."
                    : nil)
            ) {
                LauncherSwitch("Lockdown Mode", isOn: state.lockdown.isEnabled, set: actions.setLockdownEnabled)
                    .accessibilityIdentifier("lockdown-mode-switch")
            }

            if state.lockdown.isEnabled {
                SettingRow(
                    icon: SettingIcon(
                        state.lockdown.networkMode == .offline ? "wifi.slash" : "globe",
                        state.lockdown.networkMode == .offline ? .gray : .teal
                    ),
                    title: "Network Access",
                    detail: [StartMenuPresentation.lockdownNetworkDetail(state.lockdown.networkMode)],
                    detailLineLimit: nil
                ) {
                    Picker("Lockdown Network", selection: Binding(
                        get: { state.lockdown.networkMode },
                        set: { mode in DispatchQueue.main.async { actions.setLockdownNetworkMode(mode) } }
                    )) {
                        Text(StartMenuPresentation.lockdownNetworkTitle(.offline))
                            .tag(LockdownNetworkMode.offline)
                        Text(StartMenuPresentation.lockdownNetworkTitle(.isolated))
                            .tag(LockdownNetworkMode.isolated)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 190)
                    .accessibilityIdentifier("lockdown-network-picker")
                }
            }
        } footer: {
            SectionNote(state.lockdown.isEnabled
                ? "QEMU runs in a macOS Seatbelt sandbox with no access to your home folder, microphone, camera, clipboard, Touch ID, FIDO, USB passthrough, shared folders, port forwarding, bridged networking, or integration package shares. Your normal settings are kept and restored when Lockdown Mode is turned off. Changes apply on the next launch."
                : "Turn on Lockdown Mode before running untrusted code or agents. Your normal Sharing and Network settings are preserved.")
        }
        .disabled(!state.settingsEnabled)
    }
}

// MARK: - Virtual machine

private struct VirtualMachineSection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("cpu", .purple),
                title: "Resources",
                detail: [state.resourcesSummary]
            ) {
                if state.resourcesAreDefault {
                    Text("Default").foregroundStyle(.secondary)
                }
                Button("Configure…", action: actions.configureResources)
                    .disabled(!state.settingsEnabled)
            }

            SettingRow(
                icon: SettingIcon("film", .indigo),
                title: "Video Acceleration",
                badge: "Beta",
                detail: [StartMenuPresentation.videoAccelerationDetail(isEnabled: state.videoAcceleration)]
            ) {
                LauncherSwitch(
                    "Video Acceleration",
                    isOn: state.videoAcceleration,
                    set: actions.setVideoAcceleration
                )
                .disabled(!state.settingsEnabled)
            }

            if let storage = state.storage {
                SettingRow(
                    icon: SettingIcon(storage.isExternal ? "externaldrive.fill" : "internaldrive.fill", .gray),
                    title: "Selected VM",
                    detail: storage.lines,
                    warning: storage.problem
                ) {
                    if storage.canOpenInFinder {
                        Button(action: actions.openStorageLocation) {
                            Image(systemName: "arrow.forward.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Show in Finder")
                        .accessibilityLabel("Open in Finder")
                    }
                    Button("Manage…", action: actions.manageStorage)
                        .disabled(!state.manageStorageEnabled)
                }
            }

            // Omarchy updates itself inside the VM (omarchy update); this row
            // only reports what the guest last said about its versions.
            SettingRow(icon: .omarchy, title: "Omarchy", detail: state.guest.lines) {
                if state.guestReported {
                    if state.guest.isCurrent {
                        StatusLabel(text: "Up to Date", symbol: "checkmark.circle.fill", color: .green)
                    } else {
                        StatusLabel(text: "Update Pending", symbol: "arrow.down.circle.fill", color: .orange)
                    }
                }
            }
        } footer: {
            SectionNote("Changes apply the next time Omarchy starts. Omarchy updates itself inside the VM with omarchy update.")
        }
    }
}

// MARK: - Startup

private struct StartupSection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("arrow.up.left.and.arrow.down.right", .black),
                title: "Immersive Mode",
                detail: [StartMenuPresentation.immersiveDetail(isEnabled: state.immersive)]
            ) {
                LauncherSwitch("Immersive Mode", isOn: state.immersive, set: actions.setImmersive)
            }

            if state.notchAvailable {
                SettingRow(
                    icon: SettingIcon("macbook", .gray),
                    title: "Camera Notch",
                    detail: [StartMenuPresentation.notchDetail(isEnabled: state.usesNotch)]
                ) {
                    LauncherSwitch("Camera Notch", isOn: state.usesNotch, set: actions.setUsesNotch)
                }
            }

            if state.immersive {
                SettingRow(
                    icon: SettingIcon("display.2", .blue),
                    title: "All Displays",
                    detail: [StartMenuPresentation.displaysDetail(
                        isEnabled: state.usesAllDisplays,
                        displaysHaveSeparateSpaces: state.displaysHaveSeparateSpaces
                    )]
                ) {
                    LauncherSwitch("All Displays", isOn: state.usesAllDisplays, set: actions.setUsesAllDisplays)
                }
            }

            SettingRow(
                icon: SettingIcon("keyboard", .gray),
                title: "Keyboard",
                detail: [state.keyboardRouting]
            ) {
                if state.keyboardRoutingIsDefault {
                    Text("Default").foregroundStyle(.secondary)
                }
                Button("Configure…", action: actions.configureKeyboard)
            }

            if !state.runsInAnotherApp {
                SettingRow(
                    icon: SettingIcon("forward.fill", .orange),
                    title: "Skip Launcher",
                    detail: [state.isRunning
                        ? "Launch Omarchy with your saved settings. Open settings anytime from Omarchy’s Setup menu."
                        : "Launch Omarchy with your saved settings. Hold Option while opening the app to show the launcher."]
                ) {
                    LauncherSwitch("Skip Launcher", isOn: state.startAutomatically, set: actions.setStartAutomatically)
                }
            }
        }
        .disabled(!state.settingsEnabled)
    }
}

// MARK: - Reset

private struct ResetSection: View {
    let state: LauncherState
    let actions: LauncherActions

    var body: some View {
        Section {
            SettingRow(
                icon: SettingIcon("arrow.counterclockwise", .gray),
                title: "Reset Settings",
                detail: ["Return every launcher setting to its default. Your VM and its files are kept."]
            ) {
                Button("Reset Settings…", action: actions.resetSettings)
                    .disabled(!state.settingsEnabled)
                    .accessibilityIdentifier("reset-settings-button")
            }
        } footer: {
            if !state.runsInAnotherApp {
                SectionNote("To start over with a fresh Omarchy, delete the VM in Manage VMs.")
            }
        }
    }
}
