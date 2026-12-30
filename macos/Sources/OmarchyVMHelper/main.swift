import AppKit
import Darwin
import Foundation
import TryOmarchyKitClient

private var terminationSignalSources: [DispatchSourceSignal] = []

private func usage() -> Never {
    fputs("Usage: omarchy-vm-helper --run-qemu [--ephemeral | --reset-storage | --reset-storage-only] [GUEST_DIR] | --run-vm | --copy-vm SOURCE EMPTY_DESTINATION | --trash-vm SOURCE CONFIRMED_IDENTITY | --host-keyboard-geometry | --host-caps-lock-input | --host-display-cutouts | --host-display-layout | --host-display-panel | --host-display-pixels | --host-timezone | --host-audio-frequency output|input [SDL_NAME] | --wait-for-qmp QEMU_PID SOCKET | --wait-for-session-event [--timeout-ms MS] [--network-dir DIR [--network-dir-id DEV:INO]] PID... | --sparsify DISK | --bridge-guest-status QEMU_PID SOCKET STATUS_FILE | --bridge-stay-awake QEMU_PID SOCKET | --bridge-command-super QEMU_PID QMP_SOCKET | --bridge-native-audio QEMU_PID SOCKET ROUTE_DIRECTORY | --bridge-native-authentication QEMU_PID SOCKET | --bridge-native-camera QEMU_PID SOCKET | --bridge-native-battery QEMU_PID SOCKET | --bridge-native-clipboard QEMU_PID SOCKET | --bridge-native-timezone QEMU_PID SOCKET | --list-fido-devices | --validate-fido-device SELECTOR [USB_HOST_PROPERTIES] | --bridge-native-fido QEMU_PID SOCKET DEVICE_ID [--state-root DIR]\n", stderr)
    exit(64)
}

/// The launcher's Camera notch setting, as run-qemu-gpu.sh hands it to QEMU.
private func hostNotchEnabled() -> Bool {
    ProcessInfo.processInfo.environment["TRYOMARCHY_NOTCH"] != "0"
}

private func effectiveArguments() -> [String] {
    let supplied = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
    if !supplied.isEmpty {
        return Array(supplied)
    }
    return Bundle.main.bundleURL.pathExtension == "app" ? ["--run-qemu"] : []
}

private func failLaunch(_ error: Error, advice: String? = nil) -> Never {
    fputs("omarchy-vm-helper: \(error.localizedDescription)\n", stderr)
    MainActor.assumeIsolated { LaunchFailureAlert.present(error, advice: advice) }
    exit(1)
}

let arguments = effectiveArguments()
do {
    if arguments.first == "--host-timezone" {
        guard arguments.count == 1 else { usage() }
        let zone = HostTimeZone.current()
        guard HostTimeZone.isValid(zone) else { throw HelperError.io("unsupported Mac time zone") }
        print(zone)
        exit(0)
    }
    if arguments.first == "--bridge-native-timezone" {
        guard arguments.count == 3, let pid = Int32(arguments[1]), pid > 1 else { usage() }
        // Default SIGTERM/SIGINT termination closes the socket and unblocks
        // the guest. This bridge owns no state or resources requiring cleanup.
        let bridge = try NativeTimeZoneBridge(targetPID: pid, socketPath: arguments[2])
        try bridge.run()
        exit(0)
    }
    if arguments.first == "--copy-vm" {
        guard arguments.count == 3 else { usage() }
        var previousPhase: VMTransferProgress.Phase?
        var lastEmission: TimeInterval = 0
        print(try VMWorkspaceTransfer.copy(from: arguments[1], to: arguments[2], progress: { update in
            let now = ProcessInfo.processInfo.systemUptime
            guard update.phase != previousPhase || now - lastEmission >= 0.2 || update.fraction == 1 else { return }
            previousPhase = update.phase
            lastEmission = now
            FileHandle.standardError.write(Data(update.line.utf8))
        }))
        exit(0)
    }
    if arguments.first == "--trash-vm" {
        guard arguments.count == 3 else { usage() }
        try VMWorkspaceTransfer.trash(arguments[1], expectedIdentity: arguments[2])
        exit(0)
    }
    if arguments.first == "--wait-for-qmp" {
        guard arguments.count == 3, let pid = Int32(arguments[1]), pid > 1 else { usage() }
        try QMPMonitorReadiness.wait(targetPID: pid, socketPath: arguments[2])
        exit(0)
    }

    if arguments.first == "--wait-for-session-event" {
        guard let options = SessionProcessWaiter.parseArguments(Array(arguments.dropFirst())) else { usage() }
        switch try SessionProcessWaiter.wait(options: options, expectedParentPID: getppid()) {
        case .timedOut:
            exit(SessionProcessWaiter.timeoutExitCode)
        case .networkChanged:
            exit(SessionProcessWaiter.networkChangedExitCode)
        case .processExited, .parentExited:
            exit(0)
        }
    }

    if arguments.first == "--bridge-network-link" {
        guard arguments.count == 4, let pid = Int32(arguments[1]), pid > 1 else { usage() }
        try NetworkLinkBridge.run(targetPID: pid, qmpSocketPath: arguments[2], statusPath: arguments[3])
        exit(0)
    }

    if arguments.first == "--network-service-status" {
        print(MainActor.assumeIsolated { NetworkService.statusText })
        exit(0)
    }
    if arguments.first == "--network-service-register" {
        try MainActor.assumeIsolated { try NetworkService.prepare() }
        print(MainActor.assumeIsolated { NetworkService.statusText })
        exit(0)
    }
    if arguments.first == "--network-service-remove" || arguments.first == "--network-service-repair" {
        Task { @MainActor in
            do {
                if arguments.first == "--network-service-repair" {
                    try await NetworkService.repair()
                } else {
                    try await NetworkService.remove()
                }
                print(NetworkService.statusText)
                exit(0)
            } catch {
                fputs("Networking helper operation failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        dispatchMain()
    }
    if arguments.first == "--sparsify" {
        guard arguments.count == 2 else { usage() }
        let punched = try SparseDiskZeroRanges.punch(path: arguments[1])
        print(punched)
        exit(0)
    }
    if arguments.first == "--bridge-guest-status" {
        guard arguments.count == 4, let pid = Int32(arguments[1]), pid > 1 else { usage() }
        try ShellGuestStatusBridge.run(targetPID: pid, socketPath: arguments[2], statusPath: arguments[3])
        exit(0)
    }
    if arguments.first == "--bridge-stay-awake" {
        guard arguments.count == 3, let pid = Int32(arguments[1]), pid > 1 else { usage() }
        try StayAwakeBridge.run(targetPID: pid, socketPath: arguments[2])
        exit(0)
    }

    if arguments.first == "--bridge-native-audio" {
        guard arguments.count == 4,
              let processIdentifier = Int32(arguments[1]),
              processIdentifier > 1 else { usage() }
        let bridge = try NativeAudioBridge(
            targetPID: processIdentifier,
            socketPath: arguments[2],
            routeDirectoryPath: arguments[3]
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            // `run()` blocks while reading the virtio channel, so signal
            // delivery must not depend on the main queue being serviced.
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber,
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler { bridge.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        fputs("[audio-bridge] Host audio devices are available inside Omarchy.\n", stderr)
        try bridge.run()
        exit(0)
    }

    if arguments.first == "--bridge-native-clipboard" {
        guard arguments.count == 3,
              let processIdentifier = Int32(arguments[1]),
              processIdentifier > 1 else { usage() }
        let bridge = try NativeClipboardBridge(
            targetPID: processIdentifier,
            socketPath: arguments[2]
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber,
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler { bridge.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        fputs("[clipboard-bridge] The Mac clipboard is shared with Omarchy.\n", stderr)
        try bridge.run()
        exit(0)
    }

    if arguments.first == "--bridge-native-authentication" {
        guard arguments.count == 3,
              let processIdentifier = Int32(arguments[1]),
              processIdentifier > 1 else { usage() }
        let bridge = try NativeAuthenticationBridge(
            targetPID: processIdentifier,
            socketPath: arguments[2]
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber,
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler { bridge.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        fputs("[authentication-bridge] Signed Touch ID sudo authentication is available inside Omarchy.\n", stderr)
        try bridge.run()
        exit(0)
    }

    if arguments.first == "--list-fido-devices" {
        guard arguments.count == 1 else { usage() }
        let connected = HostFIDODevices.connected()
        let devices: [[String: Any]] = connected.map { device in
            var entry: [String: Any] = [
                "id": device.selector,
                "name": device.name,
                "supported": device.isSupported,
            ]
            if let vendorId = device.vendorId { entry["vendorId"] = String(format: "0x%04x", vendorId) }
            if let productId = device.productId { entry["productId"] = String(format: "0x%04x", productId) }
            if let locationId = device.locationId { entry["locationId"] = String(format: "0x%08x", UInt32(truncatingIfNeeded: locationId)) }
            if let serial = device.serialNumber { entry["serial"] = serial }
            if let stable = device.stableSelector(among: connected) { entry["selector"] = stable.wireValue }
            return entry
        }
        let data = try JSONSerialization.data(withJSONObject: devices, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    }

    if arguments.first == "--validate-fido-device" {
        guard arguments.count == 2 || arguments.count == 3 else { usage() }
        let usbProperties = arguments.count == 3 ? arguments[2] : ""
        if let error = FIDODevicePolicy.validateLaunch(selectorRaw: arguments[1], usbHostProperties: usbProperties) {
            fputs("\(error)\n", stderr)
            exit(1)
        }
        exit(0)
    }

    if arguments.first == "--bridge-native-fido" {
        guard (arguments.count == 4 || (arguments.count == 6 && arguments[4] == "--state-root")),
              let pid = Int32(arguments[1]), pid > 1,
              let selector = FIDODevicePolicy.selector(arguments[3]) else { usage() }
        let socketPath = arguments[2]
        let stateRootPath = arguments.count == 6 ? arguments[5] : nil
        let sessionLockURL = URL(fileURLWithPath: socketPath)
            .deletingLastPathComponent()
            .appendingPathComponent("fido-ambiguous.lock", isDirectory: false)
        let selectionID = ProcessInfo.processInfo.environment[SecurityKeyPreferenceStore.selectionEnvironmentKey]
            .flatMap(UUID.init(uuidString:))
        let persistedStore: SecurityKeyPreferenceStore? = stateRootPath.flatMap { path in
            guard path.hasPrefix("/") else { return nil }
            let root = URL(fileURLWithPath: path, isDirectory: true)
            let settings = LauncherSettingsFile.vmSettings(
                legacy: LauncherSettingsFile.fullAppPreferences(),
                legacyIsWritable: false,
                adoptsLegacy: { false },
                root: { root }
            )
            return SecurityKeyPreferenceStore(storage: settings)
        }
        let sessionLocked = FileManager.default.fileExists(atPath: sessionLockURL.path)
        let persistedLocked: Bool = persistedStore.map { store in
            let pref = store.load()
            return pref.key?.selector == selector && pref.requiresReselection
        } ?? false
        let supervisor = try NativeFIDOSupervisor(
            targetPID: pid,
            socketPath: socketPath,
            selector: selector,
            initiallyAmbiguousLocked: sessionLocked || persistedLocked,
            initiallyAmbiguousPersisted: persistedStore == nil ? sessionLocked : (sessionLocked && persistedLocked),
            onAmbiguousSerial: {
                let fd = Darwin.open(sessionLockURL.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
                let sessionOK: Bool
                if fd >= 0 {
                    Darwin.close(fd)
                    sessionOK = true
                } else {
                    fputs("[fido-bridge] Could not write session ambiguity lock: \(String(cString: strerror(errno)))\n", stderr)
                    sessionOK = false
                }
                let persistedOK = persistedStore?.recordAmbiguousIfMatching(selector, selectionID: selectionID) ?? true
                return sessionOK && persistedOK
            }
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global(qos: .userInitiated))
            source.setEventHandler { supervisor.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        try supervisor.run()
        exit(0)
    }

    if arguments.first == "--bridge-native-camera" {
        guard arguments.count == 3,
              let processIdentifier = Int32(arguments[1]),
              processIdentifier > 1 else { usage() }
        let bridge = try NativeCameraBridge(
            targetPID: processIdentifier,
            socketPath: arguments[2]
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber,
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler { bridge.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        fputs("[camera-bridge] The Mac camera is available to Omarchy on demand.\n", stderr)
        try bridge.run()
        exit(0)
    }

    if arguments.first == "--bridge-native-battery" {
        guard arguments.count == 3,
              let processIdentifier = Int32(arguments[1]),
              processIdentifier > 1 else { usage() }
        let bridge = try NativeBatteryBridge(
            targetPID: processIdentifier,
            socketPath: arguments[2]
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: signalNumber,
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler { bridge.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        fputs("[battery-bridge] The Mac battery is mirrored inside Omarchy.\n", stderr)
        try bridge.run()
        exit(0)
    }

    if arguments.first == "--bridge-command-super" {
        guard arguments.count == 3,
              let processIdentifier = Int32(arguments[1]),
              processIdentifier > 1 else { usage() }
        let accessibilityTrust = AccessibilityTrust.state()
        guard accessibilityTrust.isGranted else {
            throw HelperError.io(AccessibilityPermissionCopy.commandSuperError(for: accessibilityTrust))
        }
        let bridge = try FocusedCommandSuperBridge(
            targetPID: processIdentifier,
            qmpSocketPath: arguments[2]
        )
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { bridge.stop() }
            source.resume()
            terminationSignalSources.append(source)
        }
        fputs("[input-bridge] Command is captured as guest Super only while QEMU pid \(processIdentifier) is focused.\n", stderr)
        try bridge.run()
        exit(0)
    }

    if arguments.first == "--host-audio-frequency" {
        guard (2...3).contains(arguments.count),
              let direction = HostAudioDirection(rawValue: arguments[1]) else { usage() }
        let selectedName = arguments.count == 3 ? arguments[2] : nil
        guard let rate = CoreAudioHostAudioDeviceProvider().nominalSampleRate(
            direction: direction, selectedSDLName: selectedName
        ) else { exit(1) }
        print(rate)
        exit(0)
    }

    if arguments.first == "--host-display-cutouts" {
        guard arguments.count == 1 else { usage() }
        print(MainActor.assumeIsolated { HostDisplayCutouts.detect() })
        exit(0)
    }

    if arguments.first == "--host-caps-lock-input" {
        guard arguments.count == 1 else { usage() }
        print(HostCapsLockInput.detect())
        exit(0)
    }

    if arguments.first == "--host-display-layout" {
        guard arguments.count == 1 else { usage() }
        print(MainActor.assumeIsolated { HostDisplayLayout.detect(notch: hostNotchEnabled()) })
        exit(0)
    }

    if arguments.first == "--host-display-panel" {
        guard arguments.count == 1 else { usage() }
        print(MainActor.assumeIsolated { HostDisplayLayout.detectPanel() })
        exit(0)
    }

    if arguments.first == "--host-display-pixels" {
        guard arguments.count == 1 else { usage() }
        print(MainActor.assumeIsolated { HostDisplayLayout.detectPixels(notch: hostNotchEnabled()) })
        exit(0)
    }

    if arguments.first == "--host-keyboard-geometry" {
        guard arguments.count == 1 else { usage() }
        do {
            fputs(try HostKeyboardGeometry.detect().rawValue + "\n", stdout)
            exit(0)
        } catch {
            fputs("unknown host Mac keyboard geometry\n", stderr)
            exit(1)
        }
    }

    if arguments.first == "--run-vm" {
        guard arguments.count == 1 else { usage() }
        Darwin.signal(SIGPIPE, SIG_IGN)
        let configuration: VMRunConfiguration
        let launcher: URL
        do {
            configuration = try VMRunInput.readConfiguration()
        } catch {
            VMRunOutput.fail(VMRunError(code: .invalidConfiguration, message: "The run mode configuration is invalid."),
                             status: 64)
        }
        do {
            launcher = try QEMUGPULauncherPath.resolve()
        } catch {
            VMRunOutput.fail(VMRunError(code: .launchFailed, message: error.localizedDescription), status: 1)
        }
        MainActor.assumeIsolated {
            let application = NSApplication.shared
            application.setActivationPolicy(.prohibited)
            let controller = VMRunModeController(configuration: configuration, launcherURL: launcher)
            application.delegate = controller
            for signalNumber in [SIGHUP, SIGINT, SIGTERM] {
                Darwin.signal(signalNumber, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
                source.setEventHandler {
                    let signals = source.data
                    MainActor.assumeIsolated {
                        for _ in 0..<max(1, signals) { controller.handleTerminationSignal() }
                    }
                }
                source.resume()
                terminationSignalSources.append(source)
            }
            VMRunInput.follow {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { controller.requestShutdown() }
                }
            }
            application.run()
        }
        exit(0)
    }

    if arguments.first == "--run-qemu" {
        guard let request = QEMUGPULaunchRequest(arguments: Array(arguments.dropFirst())) else {
            usage()
        }
        let launcher: URL
        let launcherArguments: [String]
        do {
            launcher = try QEMUGPULauncherPath.resolve()
        } catch {
            failLaunch(error, advice: LaunchFailureAlert.damagedAppAdvice)
        }
        do {
            launcherArguments = try request.validatedScriptArguments()
        } catch {
            failLaunch(error)
        }

        // The executable's top level starts on the process main thread. Make
        // that invariant explicit so the AppKit lifecycle stays MainActor
        // isolated while `NSApplication.run()` services its event loop.
        let status = MainActor.assumeIsolated { () -> Int32 in
            let application = NSApplication.shared
            application.setActivationPolicy(ApplicationPresentation.prelaunchActivationPolicy)
            let controller = VMApplicationController(
                launcherURL: launcher,
                initialArguments: launcherArguments
            )
            ApplicationPresentation.installMainMenu(
                in: application,
                applicationName: "Try Omarchy",
                actionsTarget: controller
            )
            application.delegate = controller
            for signalNumber in [SIGHUP, SIGINT, SIGTERM] {
                Darwin.signal(signalNumber, SIG_IGN)
                let source = DispatchSource.makeSignalSource(
                    signal: signalNumber,
                    queue: .main
                )
                source.setEventHandler {
                    MainActor.assumeIsolated {
                        controller.handleTerminationSignal(signalNumber)
                    }
                }
                source.resume()
                terminationSignalSources.append(source)
            }
            application.run()
            return controller.exitStatus
        }
        exit(status)
    }

    usage()
} catch {
    fputs("omarchy-vm-helper: \(error.localizedDescription)\n", stderr)
    exit(1)
}
