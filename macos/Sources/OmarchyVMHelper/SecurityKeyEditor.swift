import AppKit

@MainActor
final class SecurityKeyEditor: NSObject {
    private let alert = NSAlert()
    private let devices = NSPopUpButton()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let stack = NSStackView()
    private var savedPreference: SecurityKeyPreference
    private let save: (SecurityKeyPreference) -> String?
    private let didClose: () -> Void
    private var lastExplicitSelection: SavedSecurityKey?

    init(
        preference: SecurityKeyPreference,
        connected: [FIDODeviceIdentity],
        save: @escaping (SecurityKeyPreference) -> String?,
        didClose: @escaping () -> Void
    ) {
        self.savedPreference = preference
        self.save = save
        self.didClose = didClose
        super.init()

        alert.messageText = "Security key"
        alert.icon = NativeSheetChrome.iconImage(symbol: "key.fill", color: .systemTeal)
        alert.informativeText = "The chosen security key applies the next time you start Omarchy."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        devices.autoenablesItems = false
        devices.setAccessibilityLabel("Security key")
        devices.target = self
        devices.action = #selector(selectionChanged)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor

        let rows: [NSView] = [devices, detail]
        for row in rows { stack.addArrangedSubview(row) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setContentHuggingPriority(.required, for: .vertical)
        for row in rows { row.widthAnchor.constraint(equalToConstant: 430).isActive = true }

        reload(connected: connected, preferredSelection: preference.key, allowAutoSelect: true)
        alert.accessoryView = stack
        alert.layout()
    }

    @objc private func selectionChanged() {
        if let key = selectedKey {
            lastExplicitSelection = key
        }
        updateSaveButton()
    }

    func reload(connected: [FIDODeviceIdentity], requiresReselection: Bool = false,
                preferredSelection: SavedSecurityKey? = nil, allowAutoSelect: Bool = false) {
        if requiresReselection { savedPreference.requiresReselection = true }
        let desired = preferredSelection ?? selectedKey ?? lastExplicitSelection ?? savedPreference.key
        devices.removeAllItems()

        var selectableKeys: [SavedSecurityKey] = []
        var hasUnselectableConnectedKey = false
        for device in connected {
            if let key = SavedSecurityKey(device: device, among: connected) {
                addItem(title: device.selectionName(among: connected), key: key, enabled: true)
                selectableKeys.append(key)
            } else if !device.isSupported {
                hasUnselectableConnectedKey = true
                addItem(title: "\(device.displayName) (unsupported report layout)", key: nil, enabled: false)
            } else {
                hasUnselectableConnectedKey = true
                addItem(title: "\(device.displayName) (cannot be saved automatically)", key: nil, enabled: false)
            }
        }
        if let saved = savedPreference.key,
           !savedPreference.requiresReselection,
           !selectableKeys.contains(saved) {
            addItem(title: "Not connected: \(saved.selectionName)", key: saved, enabled: true)
            selectableKeys.append(saved)
        }

        if let desired {
            if let item = devices.itemArray.first(where: { ($0.representedObject as? SavedSecurityKey) == desired }) {
                devices.select(item)
                lastExplicitSelection = desired
            } else {
                // Keep a disconnected selection visible and disabled so hotplug cannot
                // silently switch Save to a different key.
                addItem(title: "Disconnected: \(desired.selectionName)", key: nil, enabled: false)
                if let placeholder = devices.itemArray.last {
                    devices.select(placeholder)
                }
            }
        } else if allowAutoSelect || lastExplicitSelection == nil,
                  let firstEnabled = devices.itemArray.first(where: { $0.isEnabled && $0.representedObject != nil }) {
            devices.select(firstEnabled)
            lastExplicitSelection = firstEnabled.representedObject as? SavedSecurityKey
        }

        devices.isEnabled = devices.numberOfItems > 0
        updateSaveButton()
        if !selectableKeys.isEmpty {
            detail.stringValue = """
                Only the key’s FIDO interface is shared. Omarchy uses it while an app requests it, and your Mac can still use it the rest of the time.

                Keys with a unique serial number work on any USB port and survive replugging. Keys without a serial number authorize that specific USB port.
                """
        } else if hasUnselectableConnectedKey {
            detail.stringValue = "Connected security keys cannot be saved automatically because they lack usable USB identifiers or use an unsupported report layout."
        } else {
            detail.stringValue = "No supported USB security keys are connected to this Mac. Plug one in — it will appear here automatically."
        }

        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(NSSize(width: 430, height: stack.fittingSize.height))
    }

    private func updateSaveButton() {
        alert.buttons.first?.isEnabled = selectedKey != nil
    }

    private func addItem(title: String, key: SavedSecurityKey?, enabled: Bool) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = key
        item.isEnabled = enabled
        devices.menu?.addItem(item)
    }

    var selectedKey: SavedSecurityKey? {
        guard let item = devices.selectedItem, item.isEnabled else { return nil }
        return item.representedObject as? SavedSecurityKey
    }

    var saveEnabled: Bool {
        alert.buttons.first?.isEnabled == true
    }

    func beginSheet(for window: NSWindow) {
        alert.beginSheetModal(for: window) { [self] response in
            var saveError: String?
            if response == .alertFirstButtonReturn, let key = selectedKey {
                saveError = save(SecurityKeyPreference(key: key, isEnabled: true))
            }
            didClose()
            if let saveError {
                let errorAlert = NSAlert()
                errorAlert.alertStyle = .warning
                errorAlert.messageText = "Security key couldn’t be saved"
                errorAlert.informativeText = saveError
                errorAlert.addButton(withTitle: "OK")
                errorAlert.beginSheetModal(for: window)
            }
        }
    }
}
