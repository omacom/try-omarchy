import AppKit

/// Picks the Mac USB device to share with Omarchy and manages the optional
/// macOS USB helper needed for macOS-managed devices (drives, serial adapters,
/// webcams, audio interfaces, and phones).
@MainActor
final class USBDeviceEditor: NSObject {
    private let alert = NSAlert()
    private let devices = NSPopUpButton()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let helperStatus = NSTextField(wrappingLabelWithString: "")
    private let setupButton = NSButton()
    private let removeButton = NativeSheetChrome.destructiveButton("Remove USB Helper", target: nil, action: nil)
    private let helperControls = NSStackView()
    private let stack = NSStackView()
    private let savedPreference: USBDevicePreference
    private var savedPreferenceLockedAmbiguous: Bool
    private let service: USBServiceControls
    private let save: (USBDevicePreference) -> String?
    private let didClose: () -> Void
    private var lastConnected: [USBDeviceIdentity] = []
    private var userChosenSelection: USBDeviceIdentity?
    private var currentDisplayedSelection: USBDeviceIdentity?
    private var displayedSelectionIsDisconnectedSavedRecord = false
    private var stopServiceObserver: (() -> Void)?
    private var serviceBusy = false
    private var serviceMessage: String?

    init(
        preference: USBDevicePreference,
        connected: [USBDeviceIdentity],
        service: USBServiceControls = .thisApp,
        save: @escaping (USBDevicePreference) -> String?,
        didClose: @escaping () -> Void
    ) {
        self.savedPreference = preference
        self.savedPreferenceLockedAmbiguous = preference.requiresReselection
        self.service = service
        self.save = save
        self.didClose = didClose
        super.init()

        alert.messageText = "USB device"
        alert.icon = NativeSheetChrome.iconImage(symbol: "cable.connector", color: .systemTeal)
        alert.informativeText = "Changes apply right away while Omarchy is running, or on the next start."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        devices.setAccessibilityLabel("USB device")
        devices.target = self
        devices.action = #selector(selectionChanged)

        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor

        helperStatus.font = .systemFont(ofSize: 12)
        helperStatus.textColor = .secondaryLabelColor

        setupButton.title = "Set Up / Repair USB Helper…"
        setupButton.target = self
        setupButton.action = #selector(setUpHelper)
        removeButton.target = self
        removeButton.action = #selector(removeHelper)
        helperControls.addArrangedSubview(setupButton)
        helperControls.addArrangedSubview(removeButton)
        helperControls.spacing = 8

        let rows: [NSView] = [devices, detail, helperStatus, helperControls]
        for row in rows { stack.addArrangedSubview(row) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setContentHuggingPriority(.required, for: .vertical)
        for row in rows { row.widthAnchor.constraint(equalToConstant: 430).isActive = true }

        reload(connected: connected, preferredSelection: preference.device, allowAutoSelect: true)
        stopServiceObserver = service.observe? { [weak self] in
            self?.updateHelperViews()
        }
        alert.accessoryView = stack
        alert.layout()
    }

    func serviceChanged() {
        service.refresh?()
        updateHelperViews()
    }

    @objc private func selectionChanged() {
        if let device = selectedDevice {
            userChosenSelection = device
            currentDisplayedSelection = device
            displayedSelectionIsDisconnectedSavedRecord = devices.selectedItem?.title.hasPrefix("Not connected:") == true
        }
        updateDetailAndButtons()
    }

    func reload(
        connected: [USBDeviceIdentity],
        preferredSelection: USBDeviceIdentity? = nil,
        allowAutoSelect: Bool = false
    ) {
        lastConnected = connected
        devices.removeAllItems()

        if !savedPreferenceLockedAmbiguous,
           let saved = savedPreference.device,
           saved.survivesAnyPort,
           USBPassthroughPolicy.match(saved, from: connected) == .ambiguous {
            savedPreferenceLockedAmbiguous = true
            userChosenSelection = nil
            currentDisplayedSelection = nil
            displayedSelectionIsDisconnectedSavedRecord = false
        }

        // When locked by duplicate serials, never auto-select until the user
        // explicitly picks a physical device from the popup. Reserve legacy
        // port-only matching strictly for persisted `savedPreference.device`
        // before it has resolved to a live device, so replacing a live
        // serial-less device with a serialized one never adopts the replacement.
        let desired: USBDeviceIdentity?
        let desiredIsSavedRecord: Bool
        if savedPreferenceLockedAmbiguous {
            desired = userChosenSelection
            desiredIsSavedRecord = false
        } else if let preferredSelection {
            desired = preferredSelection
            desiredIsSavedRecord = (preferredSelection == savedPreference.device)
        } else if let userChosenSelection {
            desired = userChosenSelection
            desiredIsSavedRecord = displayedSelectionIsDisconnectedSavedRecord
        } else if let currentDisplayedSelection {
            desired = currentDisplayedSelection
            desiredIsSavedRecord = displayedSelectionIsDisconnectedSavedRecord
        } else {
            desired = savedPreference.device
            desiredIsSavedRecord = (savedPreference.device != nil)
        }

        for device in connected {
            if let reason = device.blockReason {
                addDevice(nil, title: "\(device.displayName) (\(reason))", enabled: false)
            } else {
                addDevice(device, title: device.selectionName, enabled: true)
            }
        }

        if let saved = savedPreference.device,
           !savedPreferenceLockedAmbiguous,
           !connected.contains(where: { $0.matchesSavedSelection(saved) }) {
            addDevice(saved, title: "Not connected: \(saved.selectionName)", enabled: true)
        }

        if let desired {
            if let item = devices.itemArray.first(where: {
                guard $0.isEnabled, let candidate = $0.representedObject as? USBDeviceIdentity else { return false }
                if desiredIsSavedRecord {
                    return candidate == desired || candidate.matchesSavedSelection(desired)
                }
                return candidate.matchesExactPhysicalDevice(desired)
            }) {
                devices.select(item)
                currentDisplayedSelection = item.representedObject as? USBDeviceIdentity
                displayedSelectionIsDisconnectedSavedRecord = item.title.hasPrefix("Not connected:")
            } else {
                addDevice(nil, title: "Disconnected: \(desired.selectionName)", enabled: false)
                if let placeholder = devices.itemArray.last {
                    devices.select(placeholder)
                }
            }
        } else if savedPreferenceLockedAmbiguous {
            addDevice(nil, title: "Choose a USB device…", enabled: false)
            if let placeholder = devices.itemArray.last {
                devices.select(placeholder)
            }
        } else if allowAutoSelect || currentDisplayedSelection == nil,
                  let firstEnabled = devices.itemArray.first(where: { $0.isEnabled }) {
            devices.select(firstEnabled)
            currentDisplayedSelection = firstEnabled.representedObject as? USBDeviceIdentity
            displayedSelectionIsDisconnectedSavedRecord = firstEnabled.title.hasPrefix("Not connected:")
        }

        devices.isEnabled = !serviceBusy && devices.numberOfItems > 0
        updateDetailAndButtons()
        updateHelperViews()
    }

    private func addDevice(_ device: USBDeviceIdentity?, title: String, enabled: Bool) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = device
        item.isEnabled = enabled
        devices.menu?.addItem(item)
    }

    private func updateDetailAndButtons() {
        alert.buttons.first?.isEnabled = !serviceBusy && selectedDevice != nil
        alert.buttons.last?.isEnabled = !serviceBusy

        if let selected = selectedDevice {
            var lines: [String] = []
            if selected.hasFIDOInterface {
                lines.append("This looks like a USB security key. For on-demand sharing without losing Mac access, use Security Key instead.")
            }
            lines.append("Omarchy takes this device while attached, and returns it to macOS automatically when you turn it off, quit, or sleep your Mac.")
            lines.append("Mounted USB drives unmount on macOS before attaching and flush and unmount inside Omarchy before disconnecting. If files are open inside Omarchy, close them or eject the drive there before disconnecting.")
            detail.stringValue = lines.joined(separator: "\n\n")
        } else if devices.numberOfItems == 0 {
            detail.stringValue = "No external USB devices are connected to this Mac. Plug one in — it will appear here automatically."
        } else {
            detail.stringValue = "Select a connected external USB device to share with Omarchy."
        }
        relayout()
    }

    private func updateHelperViews() {
        helperStatus.stringValue = serviceBusy ? "Checking USB helper…" : (serviceMessage ?? service.status())
        helperControls.isHidden = service.repair == nil
        setupButton.isEnabled = !serviceBusy
        removeButton.isEnabled = !serviceBusy
        devices.isEnabled = !serviceBusy && devices.numberOfItems > 0
        alert.buttons.first?.isEnabled = !serviceBusy && selectedDevice != nil
        alert.buttons.last?.isEnabled = !serviceBusy
        relayout()
    }

    private func relayout() {
        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(NSSize(width: 430, height: stack.fittingSize.height))
        alert.layout()
    }

    @objc private func setUpHelper() {
        guard !serviceBusy, let repair = service.repair else { return }
        serviceBusy = true
        serviceMessage = nil
        updateHelperViews()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await repair()
                self.serviceMessage = "USB helper ready."
            } catch {
                self.serviceMessage = error.localizedDescription
            }
            self.serviceBusy = false
            self.updateHelperViews()
        }
    }

    @objc private func removeHelper() {
        guard !serviceBusy, let remove = service.remove else { return }
        serviceBusy = true
        serviceMessage = nil
        updateHelperViews()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await remove()
                self.serviceMessage = "USB helper removed."
            } catch {
                self.serviceMessage = error.localizedDescription
            }
            self.serviceBusy = false
            self.updateHelperViews()
        }
    }

    var selectedDevice: USBDeviceIdentity? {
        guard let item = devices.selectedItem, item.isEnabled else { return nil }
        return item.representedObject as? USBDeviceIdentity
    }

    var saveEnabled: Bool {
        alert.buttons.first?.isEnabled == true
    }

    func beginSheet(for window: NSWindow) {
        alert.beginSheetModal(for: window) { [self] response in
            stopServiceObserver?()
            stopServiceObserver = nil
            var saveError: String?
            if response == .alertFirstButtonReturn, let chosen = selectedDevice {
                let toSave = lastConnected.contains(where: { $0.matchesExactPhysicalDevice(chosen) })
                    ? chosen.savedSelection(among: lastConnected)
                    : chosen
                saveError = save(USBDevicePreference(
                    device: toSave,
                    isEnabled: true,
                    requiresReselection: false,
                    selectionId: UUID().uuidString
                ))
            }
            didClose()
            if let saveError {
                let errorAlert = NSAlert()
                errorAlert.alertStyle = .warning
                errorAlert.messageText = "USB device couldn’t be saved"
                errorAlert.informativeText = saveError
                errorAlert.addButton(withTitle: "OK")
                errorAlert.beginSheetModal(for: window)
            }
        }
    }
}
