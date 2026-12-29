import AppKit
import Testing
@testable import OmarchyVMHelper

@Suite("USB device picker", .serialized)
@MainActor
struct USBDeviceEditorTests {
    private let first = USBDeviceIdentity(
        vendorId: 1, productId: 2, name: "Board", locationId: 0x0110_0000
    )
    private let twin = USBDeviceIdentity(
        vendorId: 1, productId: 2, name: "Board", locationId: 0x0210_0000
    )
    private let other = USBDeviceIdentity(
        vendorId: 3, productId: 4, name: "Other board", locationId: 0x0310_0000
    )

    @Test("identical port numbers on different buses preserve all device choices")
    func distinctBuses() throws {
        _ = NSApplication.shared
        let editor = makeEditor(connected: [first, twin, other])
        let popup = try popup(in: editor)
        #expect(popup.numberOfItems == 3)
        #expect(Set(popup.itemTitles).count == 3)
        #expect(popup.itemTitles[0].contains("bus 1, port 1"))
        #expect(popup.itemTitles[1].contains("bus 2, port 1"))
        for (index, device) in [first, twin, other].enumerated() {
            popup.selectItem(at: index)
            #expect(editor.selectedDevice == device)
        }
    }

    @Test("even duplicate labels cannot shift another item's saved identity")
    func duplicateLabels() throws {
        _ = NSApplication.shared
        var unlocated = first
        unlocated.locationId = nil
        let editor = makeEditor(connected: [unlocated, unlocated, other])
        let popup = try popup(in: editor)
        #expect(popup.numberOfItems == 3)
        popup.selectItem(at: 2)
        #expect(editor.selectedDevice == other)
    }

    @Test("an absent saved device remains selected even when its twin is connected")
    func absentSavedDevice() throws {
        _ = NSApplication.shared
        let editor = makeEditor(saved: first, connected: [twin, other])
        let popup = try popup(in: editor)
        #expect(popup.numberOfItems == 3)
        #expect(popup.selectedItem?.title.hasPrefix("Not connected:") == true)
        #expect(editor.selectedDevice == first)
    }

    @Test("a connected saved twin is selected by its physical location")
    func savedTwin() throws {
        _ = NSApplication.shared
        let editor = makeEditor(saved: twin, connected: [first, twin, other])
        #expect(editor.selectedDevice == twin)
    }

    @Test("a new picker selects the first device and an empty picker has no selection")
    func initialSelection() {
        _ = NSApplication.shared
        #expect(makeEditor(connected: [first, other]).selectedDevice == first)
        #expect(makeEditor(connected: []).selectedDevice == nil)
    }

    @Test("hotplugging out the selected device disables Save instead of silently switching to another device")
    func hotplugUnplugDoesNotSilentlySwitch() throws {
        _ = NSApplication.shared
        let editor = makeEditor(connected: [first, other])
        #expect(editor.selectedDevice == first)
        #expect(editor.saveEnabled)

        editor.reload(connected: [other])
        #expect(editor.selectedDevice == nil)
        #expect(!editor.saveEnabled)
        let popup = try popup(in: editor)
        #expect(popup.selectedItem?.title.hasPrefix("Disconnected:") == true)

        // Plugging it back in restores the selection automatically.
        editor.reload(connected: [other, first])
        #expect(editor.selectedDevice == first)
        #expect(editor.saveEnabled)
    }

    @Test("blocked VM and boot disks appear once, disabled, even when previously saved")
    func blockedDiskIsDisabled() throws {
        _ = NSApplication.shared
        let vmDisk = USBDeviceIdentity(
            vendorId: 0x1058, productId: 0x2620, name: "External SSD",
            locationId: 0x0130_0000, isBlockedVMDisk: true
        )
        let editor = makeEditor(saved: vmDisk, connected: [vmDisk])
        let popup = try popup(in: editor)
        #expect(!popup.itemTitles.contains { $0.hasPrefix("Not connected:") })
        #expect(popup.item(at: 0)?.isEnabled == false)
        #expect(popup.item(at: 0)?.title.contains("Contains this VM") == true)
        #expect(editor.selectedDevice == nil)
        #expect(!editor.saveEnabled)
    }

    @Test("a saved serial that becomes ambiguous refuses auto-selection and Save until an explicit choice is made")
    func ambiguousSerialCannotBeSavedAsNotConnected() throws {
        _ = NSApplication.shared
        let saved = USBDeviceIdentity(
            vendorId: 0x1234, productId: 0x5678, name: "Adapter",
            locationId: nil, serialNumber: "DUPSER01"
        )
        let unitA = USBDeviceIdentity(
            vendorId: 0x1234, productId: 0x5678, name: "Adapter",
            locationId: 0x0110_0000, serialNumber: "DUPSER01"
        )
        let unitB = USBDeviceIdentity(
            vendorId: 0x1234, productId: 0x5678, name: "Adapter",
            locationId: 0x0210_0000, serialNumber: "DUPSER01"
        )
        // Opening directly while ambiguous or requiring reselection must NOT auto-select unitA.
        let lockedEditor = makeEditor(saved: saved, requiresReselection: true, connected: [unitA, unitB])
        #expect(lockedEditor.selectedDevice == nil)
        #expect(!lockedEditor.saveEnabled)

        // Becoming ambiguous while open must immediately clear auto-selection and disable Save
        // until the user explicitly chooses a unit, and unplugging must not offer "Not connected:".
        let editor = makeEditor(saved: saved, connected: [unitA])
        #expect(editor.selectedDevice == unitA)
        #expect(editor.saveEnabled)
        editor.reload(connected: [unitA, unitB])
        #expect(editor.selectedDevice == nil)
        #expect(!editor.saveEnabled)

        // Making an explicit choice in the popup re-enables Save for that unit.
        let popup = try popup(in: editor)
        popup.selectItem(at: 1)
        NSApp.sendAction(popup.action!, to: popup.target, from: popup)
        #expect(editor.selectedDevice == unitB)
        #expect(editor.saveEnabled)

        editor.reload(connected: [])
        #expect(!popup.itemTitles.contains { $0.hasPrefix("Not connected:") })
        #expect(editor.selectedDevice == nil)
        #expect(!editor.saveEnabled)
    }

    @Test("a failed protected-disk lookup disables every USB device row and Save")
    func failedLookupDisablesPicker() throws {
        _ = NSApplication.shared
        let unverified = USBDeviceIdentity(
            vendorId: 0x0781, productId: 0x5581, name: "Flash Drive",
            locationId: 0x0140_0000, isBlockedLookupFailure: true
        )
        let editor = makeEditor(connected: [unverified])
        let popup = try popup(in: editor)
        #expect(popup.item(at: 0)?.isEnabled == false)
        #expect(popup.item(at: 0)?.title.contains("Could not verify protected Mac or VM disks") == true)
        #expect(editor.selectedDevice == nil)
        #expect(!editor.saveEnabled)
    }

    @Test("replacing a serial-less live device with a serialized device on the same port disables Save")
    func serialLessLiveSelectionDoesNotAdoptSerializedReplacement() throws {
        _ = NSApplication.shared
        let serialLess = USBDeviceIdentity(
            vendorId: 0x1234, productId: 0x5678, name: "Adapter",
            locationId: 0x0110_0000, serialNumber: nil
        )
        let serializedReplacement = USBDeviceIdentity(
            vendorId: 0x1234, productId: 0x5678, name: "Adapter",
            locationId: 0x0110_0000, serialNumber: "NEWSER99"
        )
        let editor = makeEditor(connected: [serialLess])
        #expect(editor.selectedDevice == serialLess)
        #expect(editor.saveEnabled)

        editor.reload(connected: [serializedReplacement])
        #expect(editor.selectedDevice == nil)
        #expect(!editor.saveEnabled)
        let popup = try popup(in: editor)
        #expect(popup.selectedItem?.title.hasPrefix("Disconnected:") == true)

        // Even when a legacy saved record already matched the live serial-less device,
        // swapping in a serialized unit on the same port must still disable Save.
        let savedEditor = makeEditor(saved: serialLess, connected: [serialLess])
        #expect(savedEditor.selectedDevice == serialLess)
        savedEditor.reload(connected: [serializedReplacement])
        #expect(savedEditor.selectedDevice == nil)
        #expect(!savedEditor.saveEnabled)
    }

    @Test("a FIDO security key shows guidance recommending the Security Key setting")
    func fidoDeviceShowsGuidance() throws {
        _ = NSApplication.shared
        let yubi = USBDeviceIdentity(
            vendorId: 0x1050, productId: 0x0407, name: "YubiKey",
            locationId: 0x0140_0000, hasFIDOInterface: true
        )
        let editor = makeEditor(connected: [yubi])
        let detail = try #require(Mirror(reflecting: editor).children.first { $0.label == "detail" }?.value as? NSTextField)
        #expect(detail.stringValue.contains("Security Key"))
    }

    private func makeEditor(
        saved: USBDeviceIdentity? = nil,
        requiresReselection: Bool = false,
        connected: [USBDeviceIdentity]
    ) -> USBDeviceEditor {
        USBDeviceEditor(
            preference: USBDevicePreference(
                device: saved,
                isEnabled: saved != nil,
                requiresReselection: requiresReselection
            ),
            connected: connected,
            service: USBServiceControls(status: { "USB helper ready." }, isReady: { true }, repair: nil, remove: nil),
            save: { _ in nil },
            didClose: {}
        )
    }

    private func popup(in editor: USBDeviceEditor) throws -> NSPopUpButton {
        try #require(Mirror(reflecting: editor).children.first { $0.label == "devices" }?.value as? NSPopUpButton)
    }
}
