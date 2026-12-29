import Foundation

enum StartMenuPermissionAction: Equatable {
    case request
    case openSettings
}

struct StartMenuPermissionPresentation: Equatable {
    let detail: String
    let detailLines: [String]?
    let warning: String?
    let isGranted: Bool
    let actionTitle: String?
    let action: StartMenuPermissionAction?

    init(
        detail: String,
        detailLines: [String]? = nil,
        warning: String? = nil,
        isGranted: Bool,
        actionTitle: String?,
        action: StartMenuPermissionAction?
    ) {
        self.detail = detail
        self.detailLines = detailLines
        self.warning = warning
        self.isGranted = isGranted
        self.actionTitle = actionTitle
        self.action = action
    }
}

struct StartMenuSharedFolderPresentation: Equatable {
    let detail: String
    let compactDetailLines: [String]?
    let isGranted: Bool
    let toggleActionTitle: String?
}

struct StartMenuMemoryPresentation: Equatable {
    let detail: String
    /// The MiB value behind each popup entry, in display order.
    let choicesMiB: [Int]
    let choiceTitles: [String]
    let selectedIndex: Int
    /// False when this Mac's RAM fits only the default, so the popup renders
    /// disabled rather than offering a single-item "choice".
    let isAdjustable: Bool
}

struct StartMenuUSBDevicePresentation: Equatable {
    let detail: String
    let compactDetailLines: [String]?
    let warning: String?
    let isGranted: Bool
    let toggleActionTitle: String?
    /// False while the environment owns the choice, so the buttons that would
    /// change it render disabled rather than quietly doing nothing.
    let actionsEnabled: Bool

    init(
        detail: String,
        compactDetailLines: [String]?,
        warning: String? = nil,
        isGranted: Bool,
        toggleActionTitle: String?,
        actionsEnabled: Bool
    ) {
        self.detail = detail
        self.compactDetailLines = compactDetailLines
        self.warning = warning
        self.isGranted = isGranted
        self.toggleActionTitle = toggleActionTitle
        self.actionsEnabled = actionsEnabled
    }
}

struct StartMenuPortForwardingPresentation: Equatable {
    let detail: String
    let compactDetailLines: [String]?
    let isGranted: Bool
    let grantedStatusLabel: String
}

/// Pure presentation rules for the start menu. Keeping user-visible state out
/// of AppKit makes the important behavior testable without relying on window
/// positions, font metrics, run-loop timing, or the current display size.
enum StartMenuPresentation {
    static func resources(_ resources: VMResources) -> String {
        "\(resources.cpuCount) processor cores · \(resources.memoryGiB) GiB memory"
            + (resources.diskGiB.map { " · \($0) GiB disk" } ?? "")
    }

    static func accessibility(
        state: AccessibilityTrustState,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        productName: String = ProductName.defaultName
    ) -> StartMenuPermissionPresentation {
        switch state {
        case .granted:
            return StartMenuPermissionPresentation(
                detail: "Super shortcuts and your full Mac keyboard work inside Omarchy.",
                isGranted: true,
                actionTitle: nil,
                action: nil
            )
        case .perAppOnly:
            let lines = [
                "Choose Override System Protections (Control Your Entire Mac and All Apps).",
                "Confirm each row in the sheet to enable Allow.",
            ]
            return StartMenuPermissionPresentation(
                detail: lines.joined(separator: " "),
                detailLines: lines,
                warning: "Per-app access (“Choose Apps”) isn’t enough for Super shortcuts.",
                isGranted: false,
                actionTitle: "Open Settings",
                action: .request
            )
        case .notGranted:
            switch AccessibilityPermissionCopy.naming(for: osVersion) {
            case .accessibility:
                return StartMenuPermissionPresentation(
                    detail: "Needed for Super shortcuts and your full Mac keyboard inside Omarchy.",
                    isGranted: false,
                    actionTitle: "Open Settings",
                    action: .request
                )
            case .deviceControlAndDataAccess:
                let lines = [
                    "Needed for Super shortcuts and your full Mac keyboard.",
                    "Allow \(productName) in Device Control and Data Access.",
                ]
                return StartMenuPermissionPresentation(
                    detail: lines.joined(separator: " "),
                    detailLines: lines,
                    isGranted: false,
                    actionTitle: "Open Settings",
                    action: .request
                )
            case .systemAndAppProtectionOverride:
                let lines = [
                    "Needed for Super shortcuts and your full Mac keyboard.",
                    "Choose Override System Protections (Control Your Entire Mac and All Apps).",
                    "Confirm each row in the sheet to enable Allow.",
                ]
                return StartMenuPermissionPresentation(
                    detail: lines.joined(separator: " "),
                    detailLines: lines,
                    isGranted: false,
                    actionTitle: "Open Settings",
                    action: .request
                )
            }
        }
    }

    static func permissionsFooter(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        productName: String = ProductName.defaultName
    ) -> String {
        switch AccessibilityPermissionCopy.naming(for: osVersion) {
        case .systemAndAppProtectionOverride:
            return "On macOS 27.3 and newer, \(productName) appears under System & App Protection Override, not Accessibility (which is for assistive apps). Microphone and camera are optional; change these anytime in System Settings › Privacy & Security."
        case .accessibility, .deviceControlAndDataAccess:
            return "Microphone and camera are optional. Change these anytime in System Settings › Privacy & Security."
        }
    }

    static func microphone(
        state: MicrophoneAuthorizationState,
        requestInFlight: Bool
    ) -> StartMenuPermissionPresentation {
        switch state {
        case .authorized:
            StartMenuPermissionPresentation(
                detail: "Apps in Omarchy can record from your Mac microphone.",
                isGranted: true,
                actionTitle: nil,
                action: nil
            )
        case .notDetermined:
            StartMenuPermissionPresentation(
                detail: "Optional. Speaker playback works without microphone access.",
                isGranted: false,
                actionTitle: requestInFlight ? "Waiting" : "Allow…",
                action: .request
            )
        case .denied:
            StartMenuPermissionPresentation(
                detail: "Recording is off. Speaker playback will still work.",
                isGranted: false,
                actionTitle: "Open Settings",
                action: .openSettings
            )
        case .restricted:
            StartMenuPermissionPresentation(
                detail: "Recording is unavailable because of this Mac’s policy.",
                isGranted: false,
                actionTitle: nil,
                action: nil
            )
        }
    }

    static func camera(
        state: CameraAuthorizationState,
        requestInFlight: Bool
    ) -> StartMenuPermissionPresentation {
        switch state {
        case .authorized:
            StartMenuPermissionPresentation(
                detail: "Apps in Omarchy can use your Mac camera while they are recording.",
                isGranted: true,
                actionTitle: nil,
                action: nil
            )
        case .notDetermined:
            StartMenuPermissionPresentation(
                detail: "Optional. The camera turns on only while an Omarchy app uses it.",
                isGranted: false,
                actionTitle: requestInFlight ? "Waiting" : "Allow…",
                action: .request
            )
        case .denied:
            StartMenuPermissionPresentation(
                detail: "The Mac camera is off inside Omarchy.",
                isGranted: false,
                actionTitle: "Open Settings",
                action: .openSettings
            )
        case .restricted:
            StartMenuPermissionPresentation(
                detail: "Camera access is unavailable because of this Mac’s policy.",
                isGranted: false,
                actionTitle: nil,
                action: nil
            )
        }
    }

    static func sharedFolder(
        state: SharedFolderMenuState
    ) -> StartMenuSharedFolderPresentation {
        let detail: String
        let compactDetailLines: [String]?
        if let problem = state.problem {
            detail = problem
            compactDetailLines = nil
        } else if let displayPath = state.displayPath, state.isEnabled {
            let guestPath = "~/\(SharedFolderPolicy.guestLinkName(state.path ?? displayPath))"
            detail = "Mac folder: \(displayPath). In Omarchy: \(guestPath)."
            compactDetailLines = [
                "Mac folder: \(displayPath)",
                "In Omarchy: \(guestPath)",
            ]
        } else if let displayPath = state.displayPath {
            detail = "Mac folder: \(displayPath). In Omarchy: Off."
            compactDetailLines = [
                "Mac folder: \(displayPath)",
                "In Omarchy: Off",
            ]
        } else {
            detail = "Optional. Pick a Mac folder to use inside Omarchy under the same name."
            compactDetailLines = nil
        }

        return StartMenuSharedFolderPresentation(
            detail: detail,
            compactDetailLines: compactDetailLines,
            isGranted: state.isEnabled && state.problem == nil,
            toggleActionTitle: state.path == nil ? nil : (state.isEnabled ? "Turn Off" : "Turn On")
        )
    }

    static func usbDevice(
        state: USBDeviceMenuState
    ) -> StartMenuUSBDevicePresentation {
        if let override = state.environmentOverride {
            let key = state.overrideKey ?? USBPassthroughPolicy.environmentKey
            return StartMenuUSBDevicePresentation(
                detail: "Set by \(key): \(override)",
                compactDetailLines: [
                    "Set by \(key)",
                    override,
                ],
                warning: nil,
                isGranted: true,
                toggleActionTitle: nil,
                actionsEnabled: false
            )
        }
        if let live = state.liveStatus, live.state == .guestBusy {
            let warning = live.detail ?? "Close open files or eject this drive inside Omarchy before disconnecting."
            let busyDeviceName = (live.deviceName?.isEmpty == false)
                ? live.deviceName!
                : (state.device?.selectionName ?? "USB drive")
            let toggleTitle: String? = state.device == nil ? nil : (state.isEnabled ? "Turn Off" : (state.requiresReselection ? nil : "Turn On"))
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(busyDeviceName). \(warning)",
                compactDetailLines: ["Mac device: \(busyDeviceName)"],
                warning: warning,
                isGranted: false,
                toggleActionTitle: toggleTitle,
                actionsEnabled: true
            )
        }
        guard let device = state.device else {
            return StartMenuUSBDevicePresentation(
                detail: "Optional. Pass a connected Mac USB device to Omarchy, including drives, serial adapters, webcams, audio, and phones.",
                compactDetailLines: nil,
                warning: nil,
                isGranted: false,
                toggleActionTitle: nil,
                actionsEnabled: true
            )
        }
        if !state.isEnabled {
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). In Omarchy: Off.",
                compactDetailLines: [
                    "Mac device: \(device.selectionName)",
                    "In Omarchy: Off",
                ],
                warning: nil,
                isGranted: false,
                toggleActionTitle: state.requiresReselection ? nil : "Turn On",
                actionsEnabled: true
            )
        }
        if state.requiresReselection {
            let warning = "More than one device shared this serial number. Choose the device again."
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). \(warning)",
                compactDetailLines: ["Mac device: \(device.selectionName)"],
                warning: warning,
                isGranted: false,
                toggleActionTitle: "Turn Off",
                actionsEnabled: true
            )
        }
        if let live = state.liveStatus, live.state != .idle {
            switch live.state {
            case .attached:
                let status = "Attached to Omarchy — returned to macOS when turned off or on sleep"
                return StartMenuUSBDevicePresentation(
                    detail: "Mac device: \(device.selectionName). \(status).",
                    compactDetailLines: ["Mac device: \(device.selectionName)", status],
                    warning: nil,
                    isGranted: true,
                    toggleActionTitle: "Turn Off",
                    actionsEnabled: true
                )
            case .connecting:
                return StartMenuUSBDevicePresentation(
                    detail: "Mac device: \(device.selectionName). Connecting to Omarchy…",
                    compactDetailLines: ["Mac device: \(device.selectionName)", "Connecting to Omarchy…"],
                    warning: nil,
                    isGranted: true,
                    toggleActionTitle: "Turn Off",
                    actionsEnabled: true
                )
            case .waitingForDevice:
                let status = device.survivesAnyPort
                    ? "Not plugged in — attaches automatically when plugged in"
                    : "Not plugged in — attaches automatically on the same USB port"
                return StartMenuUSBDevicePresentation(
                    detail: "Mac device: \(device.selectionName). \(status).",
                    compactDetailLines: ["Mac device: \(device.selectionName)", status],
                    warning: nil,
                    isGranted: true,
                    toggleActionTitle: "Turn Off",
                    actionsEnabled: true
                )
            case .needsHelper:
                let warning = live.detail ?? "Approve the USB helper to share this macOS-managed device."
                return StartMenuUSBDevicePresentation(
                    detail: "Mac device: \(device.selectionName). \(warning)",
                    compactDetailLines: ["Mac device: \(device.selectionName)"],
                    warning: warning,
                    isGranted: false,
                    toggleActionTitle: "Turn Off",
                    actionsEnabled: true
                )
            case .volumeBusy, .guestBusy, .blocked, .ambiguous, .busy, .error:
                let warning = live.detail ?? "Could not attach this USB device."
                return StartMenuUSBDevicePresentation(
                    detail: "Mac device: \(device.selectionName). \(warning)",
                    compactDetailLines: ["Mac device: \(device.selectionName)"],
                    warning: warning,
                    isGranted: false,
                    toggleActionTitle: "Turn Off",
                    actionsEnabled: true
                )
            case .idle:
                break
            }
        }
        switch state.matchStatus {
        case .unsafeLocation:
            let warning = "Cannot safely select this USB port. Connect it to another port and choose again."
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). \(warning)",
                compactDetailLines: ["Mac device: \(device.selectionName)"],
                warning: warning,
                isGranted: false,
                toggleActionTitle: "Turn Off",
                actionsEnabled: true
            )
        case .blocked(let reason):
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). \(reason)",
                compactDetailLines: ["Mac device: \(device.selectionName)"],
                warning: reason,
                isGranted: false,
                toggleActionTitle: "Turn Off",
                actionsEnabled: true
            )
        case .ambiguous:
            let warning = "More than one matching USB device is connected. Choose the specific device again."
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). \(warning)",
                compactDetailLines: ["Mac device: \(device.selectionName)"],
                warning: warning,
                isGranted: false,
                toggleActionTitle: "Turn Off",
                actionsEnabled: true
            )
        case .connected:
            let status = "Ready — attaches to Omarchy and returns to macOS on detach or sleep"
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). \(status).",
                compactDetailLines: ["Mac device: \(device.selectionName)", status],
                warning: nil,
                isGranted: true,
                toggleActionTitle: "Turn Off",
                actionsEnabled: true
            )
        case .absent:
            let status = device.survivesAnyPort
                ? "Not plugged in — attaches automatically when plugged in"
                : "Not plugged in — attaches automatically on the same USB port"
            return StartMenuUSBDevicePresentation(
                detail: "Mac device: \(device.selectionName). \(status).",
                compactDetailLines: ["Mac device: \(device.selectionName)", status],
                warning: nil,
                isGranted: true,
                toggleActionTitle: "Turn Off",
                actionsEnabled: true
            )
        }
    }

    static func portForwarding(
        mappings: [PortForwardMapping]
    ) -> StartMenuPortForwardingPresentation {
        if mappings.isEmpty {
            return StartMenuPortForwardingPresentation(
                detail: "Optional. Reach services running in Omarchy at localhost on this Mac.",
                compactDetailLines: nil,
                isGranted: false,
                grantedStatusLabel: "●  0 Ports"
            )
        }
        if mappings.count == 1, let mapping = mappings.first {
            return StartMenuPortForwardingPresentation(
                detail: "localhost:\(mapping.hostPort) → "
                    + "Omarchy:\(mapping.guestPort) · \(mapping.protocol.displayName)",
                compactDetailLines: [
                    "Mac: localhost:\(mapping.hostPort)",
                    "Omarchy: port \(mapping.guestPort) · \(mapping.protocol.displayName)",
                ],
                isGranted: true,
                grantedStatusLabel: "●  1 Port"
            )
        }
        return StartMenuPortForwardingPresentation(
            detail: "\(mappings.count) localhost mappings. Available only on this Mac.",
            compactDetailLines: [
                "\(mappings.count) localhost mappings",
                "Available only on this Mac",
            ],
            isGranted: true,
            grantedStatusLabel: "●  \(mappings.count) Ports"
        )
    }

    static func memory(
        preferredMiB: Int,
        hostMemoryMiB: Int
    ) -> StartMenuMemoryPresentation {
        let choices = MemoryPolicy.allowedChoicesMiB(hostMemoryMiB: hostMemoryMiB)
        let selected = MemoryPolicy.resolvedMemoryMiB(
            preferredMiB: preferredMiB,
            hostMemoryMiB: hostMemoryMiB
        )
        let titles = choices.map { choice in
            MemoryPolicy.choiceTitle(memoryMiB: choice, hostMemoryMiB: hostMemoryMiB)
        }
        let isAdjustable = choices.count > 1
        return StartMenuMemoryPresentation(
            detail: isAdjustable
                ? "Higher allocations may affect macOS performance. Applies on the next launch."
                : "This Mac’s memory fits the \(MemoryPolicy.displayLabel(memoryMiB: MemoryPolicy.defaultMemoryMiB)) default.",
            choicesMiB: choices,
            choiceTitles: titles,
            selectedIndex: choices.firstIndex(of: selected) ?? 0,
            isAdjustable: isAdjustable
        )
    }

    static func immersiveDetail(isEnabled: Bool) -> String {
        isEnabled
            ? "Omarchy opens Full Screen with the Mac menu bar and Dock hidden."
            : "Omarchy opens in a window with the Mac menu bar and Dock available."
    }

    static func keyboardRouting(_ preferences: KeyboardRoutingPreferences) -> String {
        let rows: [(String, KeyRoute)] = [
            ("Brightness", preferences.brightness),
            ("Mission Control", preferences.missionControl),
            ("Spotlight", preferences.spotlight),
            ("Dictation", preferences.dictation),
            ("Do Not Disturb", preferences.doNotDisturb),
            ("Media", preferences.media),
        ]
        let shortcuts = preferences.shortcuts.count
        let macOS = rows.filter { $0.1 == .macOS }.map(\.0)
            + (shortcuts == 0 ? [] : ["\(shortcuts) \(shortcuts == 1 ? "shortcut" : "shortcuts")"])
        let omarchy = rows.filter { $0.1 == .omarchy }.map(\.0)
        let staysWithMacOS = "\(macOS.joined(separator: ", ")) \(macOS.count == 1 && shortcuts < 2 ? "stays" : "stay") with macOS"
        let goesToOmarchy = "\(omarchy.joined(separator: ", ")) \(omarchy.count == 1 ? "goes" : "go") to Omarchy"
        switch (macOS.isEmpty, omarchy.isEmpty) {
        case (false, true): return staysWithMacOS + "."
        case (true, false): return goesToOmarchy + "."
        default: return "\(staysWithMacOS) · \(goesToOmarchy)."
        }
    }

    static func notchDetail(isEnabled: Bool) -> String {
        isEnabled
            ? "Full Screen fills the area beside the notch, with Omarchy’s bar around it."
            : "Full Screen stays below the notch, like other Mac apps."
    }

    static func displaysDetail(isEnabled: Bool, displaysHaveSeparateSpaces: Bool) -> String {
        guard isEnabled else { return "Full Screen uses one display." }
        guard displaysHaveSeparateSpaces else {
            return "Uses one display until “Displays have separate Spaces” is on in macOS Desktop & Dock. Log out to apply."
        }
        return "Full Screen covers every display, arranged as in System Settings."
    }

    static func videoAccelerationDetail(isEnabled: Bool) -> String {
        isEnabled
            ? "Uses macOS VideoToolbox for H.264 and HEVC video decoding and encoding."
            : "Video decoding and encoding use the CPU."
    }
}
