import AppKit

@MainActor
final class SecurityKeyEditor: NSObject {
    private let alert = NSAlert()
    private let devices = NSPopUpButton()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let stack = NSStackView()
    private let savedPreference: SecurityKeyPreference
    private let save: (SecurityKeyPreference) -> String?
    private let didClose: () -> Void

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

        devices.setAccessibilityLabel("Security key")
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor

        let rows: [NSView] = [devices, detail]
        for row in rows { stack.addArrangedSubview(row) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setContentHuggingPriority(.required, for: .vertical)
        for row in rows { row.widthAnchor.constraint(equalToConstant: 430).isActive = true }

        reload(connected: connected, preferredSelection: preference.key)
        alert.accessoryView = stack
        alert.layout()
    }

    func reload(connected: [FIDODeviceIdentity], preferredSelection: SavedSecurityKey? = nil) {
        let desired = preferredSelection ?? selectedKey ?? savedPreference.key
        devices.removeAllItems()

        var selectableKeys: [SavedSecurityKey] = []
        for device in connected {
            if let key = SavedSecurityKey(device: device, among: connected) {
                addItem(title: device.selectionName(among: connected), key: key, enabled: true)
                selectableKeys.append(key)
            } else if !device.isSupported {
                addItem(title: "\(device.displayName) (unsupported report layout)", key: nil, enabled: false)
            }
        }
        if let saved = savedPreference.key,
           !connected.contains(where: { saved.matches($0) }) {
            addItem(title: "Not connected: \(saved.selectionName)", key: saved, enabled: true)
            selectableKeys.append(saved)
        }

        if let desired,
           let item = devices.itemArray.first(where: { ($0.representedObject as? SavedSecurityKey) == desired }) {
            devices.select(item)
        } else if let firstEnabled = devices.itemArray.first(where: { $0.isEnabled }) {
            devices.select(firstEnabled)
        }

        let hasChoice = !selectableKeys.isEmpty
        devices.isEnabled = devices.numberOfItems > 0
        alert.buttons.first?.isEnabled = hasChoice
        detail.stringValue = hasChoice
            ? """
                Only the key’s FIDO interface is shared. Omarchy uses it while an app requests it, and your Mac can still use it the rest of the time.

                Keys with a serial number work on any USB port and survive replugging. Keys without a serial number stay tied to their USB port.
                """
            : "No supported USB security keys are connected to this Mac. Plug one in — it will appear here automatically."

        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(NSSize(width: 430, height: stack.fittingSize.height))
    }

    private func addItem(title: String, key: SavedSecurityKey?, enabled: Bool) {
        // Explicit NSMenuItems keep duplicate titles intact with their distinct identities.
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = key
        item.isEnabled = enabled
        devices.menu?.addItem(item)
    }

    var selectedKey: SavedSecurityKey? {
        guard let item = devices.selectedItem, item.isEnabled else { return nil }
        return item.representedObject as? SavedSecurityKey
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
