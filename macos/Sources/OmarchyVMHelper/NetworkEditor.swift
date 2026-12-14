import AppKit

@MainActor
final class NetworkEditor: NSObject, NSTextFieldDelegate {
    private let alert = NSAlert()
    private let mode = NSPopUpButton()
    private let interface = NSPopUpButton()
    private let hostBridge = NSPopUpButton()
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let joinStatus = NSTextField(wrappingLabelWithString: "")
    private let addressing = NSPopUpButton()
    private let dhcpNote = NSTextField(wrappingLabelWithString: "Choose this only when something on that network answers DHCP.")
    private let addressField = NSTextField()
    private let prefixField = NSTextField()
    private let gatewayField = NSTextField()
    private let dnsField = NSTextField()
    private let addressRow = NSStackView()
    private let prefixRow = NSStackView()
    private let gatewayRow = NSStackView()
    private let dnsRow = NSStackView()
    private let ssh = NSButton(checkboxWithTitle: "Allow SSH connections from the LAN", target: nil, action: nil)
    private let macAddress = NSTextField(wrappingLabelWithString: "")
    private let macHelp = NSTextField(wrappingLabelWithString: "This address stays the same when you update or move this VM. For a copied VM, generate a new address before running both copies.")
    private let copyMAC = NSButton(title: "Copy MAC", target: nil, action: nil)
    private let regenerateMAC = NSButton(title: "Generate new MAC…", target: nil, action: nil)
    private let macControls = NSStackView()
    private let identity: VMNetworkIdentityAccess
    private let service: NetworkServiceControls
    private var currentMAC = ""
    private var canReplaceMAC = false
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let serviceStatus = NSTextField(wrappingLabelWithString: "")
    private let setup = NSButton()
    private let remove = NativeSheetChrome.destructiveButton("Remove Networking Helper", target: nil, action: nil)
    private let controls = NSStackView()
    private let stack = NSStackView()
    private var serviceBusy = false
    private var serviceResult: String?
    private let savedPreferences: VMNetworkPreferences
    private let interfaces: [VMBridgeInterface]
    private let hostBridges: [VMHostBridge]
    private let save: (VMNetworkPreferences) -> String?
    private let didClose: () -> Void

    init(preferences: VMNetworkPreferences, interfaces: [VMBridgeInterface],
         hostBridges: [VMHostBridge] = VMHostBridges.available(),
         identity: VMNetworkIdentityAccess = .unavailable, service: NetworkServiceControls = .thisApp,
         save: @escaping (VMNetworkPreferences) -> String?, didClose: @escaping () -> Void) {
        self.identity = identity
        self.service = service
        self.savedPreferences = preferences
        self.interfaces = interfaces
        self.hostBridges = hostBridges
        self.save = save
        self.didClose = didClose
        super.init()
        alert.messageText = "Networking"
        alert.icon = NativeSheetChrome.iconImage(symbol: "network", color: .systemBlue)
        alert.informativeText = "Changes apply the next time you start Omarchy."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        mode.addItems(withTitles: ["Shared connection (NAT)", "Bridged, own LAN address", "Join an existing network"])
        switch preferences.mode {
        case .nat: mode.selectItem(at: 0)
        case .bridged: mode.selectItem(at: 1)
        case .join: mode.selectItem(at: 2)
        }
        mode.target = self; mode.action = #selector(update)
        mode.setAccessibilityLabel("Network mode")
        for item in interfaces { interface.addItem(withTitle: item.title) }
        // A saved join bridge is not a physical port, so the bridged popup starts fresh.
        let physicalName = preferences.mode == .join ? "" : preferences.interface
        if let index = interfaces.firstIndex(where: { $0.name == physicalName }) {
            interface.selectItem(at: index)
        } else if !physicalName.isEmpty {
            interface.addItem(withTitle: "Unavailable: \(physicalName)")
            interface.selectItem(at: interfaces.count)
        } else if let unchosen = VMBridgeInterfaces.unchosenDefault(in: interfaces),
                  let index = interfaces.firstIndex(of: unchosen) {
            interface.selectItem(at: index)
        }
        interface.target = self; interface.action = #selector(update)
        interface.setAccessibilityLabel("Bridge interface")
        for bridge in hostBridges { hostBridge.addItem(withTitle: bridge.title) }
        if let index = hostBridges.firstIndex(where: { $0.name == preferences.interface }) {
            hostBridge.selectItem(at: index)
        } else if preferences.mode == .join, !preferences.interface.isEmpty {
            hostBridge.addItem(withTitle: preferences.interface)
            hostBridge.selectItem(at: hostBridges.count)
        }
        hostBridge.target = self; hostBridge.action = #selector(update)
        hostBridge.setAccessibilityLabel("Existing network")
        addressing.addItems(withTitles: ["Automatic (DHCP)", "Manual"])
        addressing.selectItem(at: preferences.mode == .join && preferences.addressing == .dhcp ? 0 : 1)
        addressing.target = self; addressing.action = #selector(update)
        addressing.setAccessibilityLabel("IP addressing")
        dhcpNote.font = .systemFont(ofSize: 12)
        dhcpNote.textColor = .secondaryLabelColor
        install("IP address", field: addressField, value: preferences.address, row: addressRow)
        install("Prefix", field: prefixField, value: String(preferences.prefix), row: prefixRow)
        install("Gateway", field: gatewayField, value: preferences.gateway, row: gatewayRow)
        gatewayField.placeholderString = "Optional"
        install("DNS", field: dnsField, value: preferences.dns.joined(separator: ", "), row: dnsRow)
        dnsField.placeholderString = "Comma-separated IPv4 addresses"
        ssh.state = preferences.bridgedSSH ? .on : .off
        explanation.font = .systemFont(ofSize: 12)
        explanation.textColor = .secondaryLabelColor
        joinStatus.font = .systemFont(ofSize: 12)
        joinStatus.textColor = .secondaryLabelColor
        setup.title = "Set Up / Repair Networking…"
        setup.target = self; setup.action = #selector(setUpService)
        remove.target = self; remove.action = #selector(removeService)
        controls.addArrangedSubview(setup)
        controls.addArrangedSubview(remove)
        controls.spacing = 8
        macAddress.setAccessibilityLabel("Bridged MAC address")
        macAddress.isSelectable = true
        macHelp.font = .systemFont(ofSize: 12)
        macHelp.textColor = .secondaryLabelColor
        if identity.isEphemeral {
            macHelp.stringValue = "Ephemeral VMs receive a new MAC address on each launch."
        }
        copyMAC.target = self; copyMAC.action = #selector(copyAddress)
        regenerateMAC.target = self; regenerateMAC.action = #selector(regenerateAddress)
        macControls.addArrangedSubview(copyMAC)
        macControls.addArrangedSubview(regenerateMAC)
        macControls.spacing = 8
        loadIdentity()
        let rows: [NSView] = [
            mode, interface, hostBridge, explanation, joinStatus, addressing, dhcpNote,
            addressRow, prefixRow, gatewayRow, dnsRow,
            ssh, macAddress, macHelp, macControls, detail, serviceStatus, controls,
        ]
        for row in rows { stack.addArrangedSubview(row) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.detachesHiddenViews = true
        stack.setContentHuggingPriority(.required, for: .vertical)
        for row in rows { row.widthAnchor.constraint(equalToConstant: 430).isActive = true }
        alert.accessoryView = stack
        update()
    }

    func serviceChanged() {
        update()
    }

    func controlTextDidChange(_ notification: Notification) {
        update()
    }

    @objc private func update() {
        serviceStatus.stringValue = serviceBusy ? "Checking networking helper" : (serviceResult ?? service.status())
        setup.isEnabled = !serviceBusy
        remove.isEnabled = !serviceBusy
        mode.isEnabled = !serviceBusy
        alert.buttons.last?.isEnabled = !serviceBusy
        let bridged = mode.indexOfSelectedItem == 1
        let join = mode.indexOfSelectedItem == 2
        let member = bridged || join
        interface.isHidden = !bridged
        hostBridge.isHidden = !join
        explanation.isHidden = !member
        addressing.isHidden = !join
        let manual = addressing.indexOfSelectedItem != 0
        dhcpNote.isHidden = !join || manual
        for row in [addressRow, prefixRow, gatewayRow, dnsRow] as [NSView] {
            row.isHidden = !join || !manual
        }
        for view in [ssh, macAddress, macHelp, macControls, serviceStatus] as [NSView] {
            view.isHidden = !member
        }
        detail.isHidden = join
        controls.isHidden = !member || service.repair == nil
        let valid = interfaces.indices.contains(interface.indexOfSelectedItem)
        interface.isEnabled = bridged && !serviceBusy
        hostBridge.isEnabled = join && !serviceBusy
        addressing.isEnabled = join && !serviceBusy
        let fieldsEnabled = join && manual && !serviceBusy
        for field in [addressField, prefixField, gatewayField, dnsField] {
            field.isEnabled = fieldsEnabled
        }
        let compatibilityRequired = bridged && valid && VMNetworkPolicy.requiresWiFiCompatibility(
            isWiFi: interfaces[interface.indexOfSelectedItem].isWiFi,
            supported: VMNetworkPolicy.supportsWiFiCompatibility)
        if join {
            explanation.stringValue = "Omarchy is added as another member. Your Mac’s Wi-Fi and Ethernet stay where they are."
        } else {
            explanation.stringValue = compatibilityRequired
                ? "Wi-Fi bridging on this Mac temporarily adjusts DHCP handling for all bridged VMs, including other virtualization apps. The previous setting is restored when Omarchy stops. Saving this choice enables that handling automatically."
                : "The networking helper is approved once through macOS. Subsequent bridged launches do not ask for your password."
        }
        ssh.title = join ? "Allow SSH connections from this network" : "Allow SSH connections from the LAN"
        copyMAC.isEnabled = !serviceBusy && !currentMAC.isEmpty
        regenerateMAC.isEnabled = !serviceBusy && !currentMAC.isEmpty && canReplaceMAC
        ssh.isEnabled = member && !serviceBusy
        let joinFailure = join ? joinSelectionFailure() : nil
        joinStatus.stringValue = joinFailure ?? ""
        joinStatus.isHidden = joinFailure == nil
        let bridgedCanSave = valid || (savedPreferences.mode != .join && !savedPreferences.interface.isEmpty)
        let canSave = join ? joinFailure == nil : (!bridged || bridgedCanSave)
        alert.buttons.first?.isEnabled = !serviceBusy && canSave
        detail.stringValue = bridged
            ? "Bridging requires one-time helper approval in System Settings. Services listening on the guest network interface can be reached from the LAN. Saved port-forwarding rules are inactive."
            : "Omarchy uses your Mac’s network connection. No additional setup is needed. Saved port-forwarding rules apply in this mode."
        if bridged && !valid { detail.stringValue = "The selected adapter is unavailable. Omarchy will start offline and connect automatically when this adapter returns." }
        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(NSSize(width: 430, height: stack.fittingSize.height))
        alert.layout()
    }

    private func joinSelectionFailure() -> String? {
        guard !hostBridges.isEmpty else { return "No bridges found on this Mac." }
        let index = hostBridge.indexOfSelectedItem
        guard hostBridges.indices.contains(index) else { return "Choose a bridge on this Mac." }
        let bridge = hostBridges[index]
        if !bridge.isActive { return "That bridge is inactive." }
        guard bridge.address != nil else { return "That bridge has no address." }
        return VMNetworkPolicy.joinFieldError(
            interface: bridge.name,
            addressing: addressing.indexOfSelectedItem == 0 ? .dhcp : .manual,
            address: addressField.stringValue,
            prefixText: prefixField.stringValue,
            gateway: gatewayField.stringValue,
            dnsText: dnsField.stringValue,
            bridgeAddress: bridge.address
        )
    }

    private func loadIdentity() {
        do {
            currentMAC = try identity.read()
            canReplaceMAC = !currentMAC.isEmpty && identity.canReplace()
            regenerateMAC.toolTip = identity.isEphemeral
                ? "Ephemeral MAC addresses cannot be changed here."
                : (canReplaceMAC ? nil : "Shut down the VM before changing its MAC address.")
            if currentMAC.isEmpty {
                macAddress.stringValue = identity.isEphemeral
                    ? "MAC address: assigned on each launch."
                    : "MAC address: assigned on the first launch."
            } else {
                let text = NSMutableAttributedString(string: "MAC address: ", attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                    .foregroundColor: NSColor.labelColor,
                ])
                text.append(NSAttributedString(string: currentMAC, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                    .foregroundColor: NSColor.labelColor,
                ]))
                macAddress.attributedStringValue = text
            }
        } catch {
            currentMAC = ""
            macAddress.stringValue = error.localizedDescription
        }
    }

    @objc private func copyAddress() {
        guard !currentMAC.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentMAC, forType: .string)
    }

    @objc private func regenerateAddress() {
        guard !serviceBusy, !currentMAC.isEmpty else { return }
        var proposed = VMNetworkIdentityAccess.proposedMAC()
        while proposed == currentMAC { proposed = VMNetworkIdentityAccess.proposedMAC() }
        let confirmation = NSAlert()
        confirmation.messageText = "Generate a new MAC address?"
        confirmation.informativeText = "Current: \(currentMAC)\nNew: \(proposed)\n\nThis VM must be shut down. DHCP reservations may need updating. This change is saved immediately, independently of the Networking Save button."
        confirmation.addButton(withTitle: "Change MAC Address")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        do {
            _ = try identity.replace(currentMAC, proposed)
        } catch {
            let problem = NSAlert()
            problem.messageText = "MAC address could not be changed"
            problem.informativeText = error.localizedDescription
            problem.runModal()
        }
        loadIdentity()
        update()
    }

    private func serviceAction(success: String? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard !serviceBusy else { return }
        serviceBusy = true
        serviceResult = nil
        update()
        Task { @MainActor in
            do {
                try await action()
                serviceResult = success
            } catch {
                serviceResult = "Networking helper check failed. Use Set Up / Repair to check again."

                let problem = NSAlert()
                problem.messageText = "Networking helper"
                problem.informativeText = error.localizedDescription
                problem.runModal()
            }
            serviceBusy = false
            update()
        }
    }

    @objc private func setUpService() {
        guard let repair = service.repair else { return }
        serviceAction(success: "Networking helper ready — connection verified") { try await repair() }
    }
    @objc private func removeService() {
        guard !serviceBusy, let remove = service.remove else { return }
        let confirmation = NSAlert()
        confirmation.messageText = "Remove the networking helper?"
        confirmation.informativeText = "This stops networking for any active bridged or joined Omarchy VM. Shut those VMs down first. You can set up the helper again later."
        confirmation.addButton(withTitle: "Remove Helper")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        serviceAction { try await remove() }
    }

    func beginSheet(for window: NSWindow) {
        alert.beginSheetModal(for: window) { [self] response in
            guard response == .alertFirstButtonReturn else {
                didClose()
                return
            }
            let value = makePreferences()
            guard let copy = confirmCopy(for: value) else {
                commit(value, window: window)
                didClose()
                return
            }
            let confirmation = NSAlert()
            confirmation.messageText = value.mode == .join ? "Switch Omarchy to this network?" : "Leave this network?"
            confirmation.informativeText = copy
            confirmation.addButton(withTitle: "Save")
            confirmation.addButton(withTitle: "Cancel")
            // The networking sheet has to finish closing before another sheet can attach.
            Task { @MainActor in
                confirmation.beginSheetModal(for: window) { response in
                    if response == .alertFirstButtonReturn {
                        self.commit(value, window: window)
                    }
                    self.didClose()
                }
            }
        }
    }

    private func confirmCopy(for value: VMNetworkPreferences) -> String? {
        Self.confirmationCopy(from: savedPreferences, to: value)
    }

    nonisolated static func confirmationCopy(from saved: VMNetworkPreferences, to value: VMNetworkPreferences) -> String? {
        let enteredOrEdited = value.mode == .join && (
            saved.mode == .nat || saved.mode == .bridged || joinChanged(from: saved, to: value))
        if enteredOrEdited {
            return "Omarchy switches to this network the next time it starts. Port forwards stop. The Mac’s other networks are left as they are."
        }
        if saved.mode == .join && (value.mode == .nat || value.mode == .bridged) {
            return "Omarchy leaves this network the next time it starts. The Mac’s other networks are left as they are."
        }
        return nil
    }

    nonisolated private static func joinChanged(from saved: VMNetworkPreferences, to value: VMNetworkPreferences) -> Bool {
        saved.mode == .join && value.mode == .join && (
            saved.interface != value.interface || saved.addressing != value.addressing
                || saved.address != value.address || saved.prefix != value.prefix
                || saved.gateway != value.gateway || saved.dns != value.dns)
    }

    private func makePreferences() -> VMNetworkPreferences {
        let selectedMode: VMNetworkMode
        switch mode.indexOfSelectedItem {
        case 1: selectedMode = .bridged
        case 2: selectedMode = .join
        default: selectedMode = .nat
        }
        let physicalIndex = interface.indexOfSelectedItem
        let physical = interfaces.indices.contains(physicalIndex) ? interfaces[physicalIndex] : nil
        let hostIndex = hostBridge.indexOfSelectedItem
        let host = hostBridges.indices.contains(hostIndex) ? hostBridges[hostIndex] : nil
        let interfaceName: String
        switch selectedMode {
        case .bridged:
            interfaceName = physical?.name ?? (savedPreferences.mode == .bridged ? savedPreferences.interface : "")
        case .join:
            interfaceName = host?.name ?? ""
        case .nat:
            interfaceName = physical?.name ?? (savedPreferences.mode == .join ? "" : savedPreferences.interface)
        }
        let prefixText = prefixField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = Int(prefixText).flatMap { String($0) == prefixText ? $0 : nil } ?? savedPreferences.prefix
        return VMNetworkPreferences(
            mode: selectedMode,
            interface: interfaceName,
            wifiCompatibility: selectedMode == .join ? false : (physical.map {
                VMNetworkPolicy.requiresWiFiCompatibility(isWiFi: $0.isWiFi, supported: VMNetworkPolicy.supportsWiFiCompatibility)
            } ?? savedPreferences.wifiCompatibility),
            bridgedSSH: ssh.state == .on,
            addressing: addressing.indexOfSelectedItem == 0 ? .dhcp : .manual,
            address: addressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            prefix: prefix,
            gateway: gatewayField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            dns: VMNetworkPolicy.dnsList(dnsField.stringValue) ?? []
        )
    }

    private func commit(_ value: VMNetworkPreferences, window: NSWindow) {
        if let error = save(value) {
            let problem = NSAlert()
            problem.messageText = "Networking could not be saved"
            problem.informativeText = error
            // Wait for the closing sheet to detach before presenting the error sheet.
            Task { @MainActor in
                problem.beginSheetModal(for: window)
            }
        }
    }

    private func install(_ title: String, field: NSTextField, value: String, row: NSStackView) {
        field.stringValue = value
        field.placeholderString = title
        field.controlSize = .regular
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel(title)
        let label = NSTextField(labelWithString: title)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.widthAnchor.constraint(equalToConstant: 88).isActive = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.distribution = .fill
        row.addArrangedSubview(label)
        row.addArrangedSubview(field)
    }
}
