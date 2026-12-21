import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Start menu presentation")
struct StartMenuPresentationTests {
    @Test("accessibility permission presentation covers all trust states and macOS versions")
    func accessibilityStates() {
        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        let macOS27_1 = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)
        let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)

        let granted = StartMenuPresentation.accessibility(state: .granted, osVersion: macOS27_3)
        #expect(granted.isGranted)
        #expect(granted.action == nil)
        #expect(granted.actionTitle == nil)
        #expect(granted.warning == nil)

        for legacy in [macOS15, macOS26] {
            let notGranted = StartMenuPresentation.accessibility(state: .notGranted, osVersion: legacy)
            #expect(!notGranted.isGranted)
            #expect(notGranted.action == .request)
            #expect(notGranted.actionTitle == "Open Settings")
            #expect(notGranted.warning == nil)
            #expect(!StartMenuPresentation.permissionsFooter(osVersion: legacy).contains("System & App Protection Override"))
        }

        let v27_1 = StartMenuPresentation.accessibility(state: .notGranted, osVersion: macOS27_1)
        #expect(!v27_1.isGranted)
        #expect(v27_1.detail.contains("Device Control and Data Access"))
        #expect(v27_1.warning == nil)

        let v27_3 = StartMenuPresentation.accessibility(state: .notGranted, osVersion: macOS27_3)
        #expect(!v27_3.isGranted)
        #expect(v27_3.actionTitle == "Open Settings")
        #expect(v27_3.detail.contains("Override System Protections"))
        #expect(v27_3.detail.contains("Confirm each row in the sheet to enable Allow."))
        #expect(v27_3.detailLines?.count == 3)
        #expect(v27_3.warning == nil)
        let footer27_3 = StartMenuPresentation.permissionsFooter(osVersion: macOS27_3)
        #expect(footer27_3.contains("System & App Protection Override"))
        #expect(footer27_3.contains("not Accessibility"))

        let perApp = StartMenuPresentation.accessibility(state: .perAppOnly, osVersion: macOS27_3)
        #expect(!perApp.isGranted)
        #expect(perApp.action == .request)
        #expect(perApp.actionTitle == "Open Settings")
        #expect(perApp.warning?.contains("Choose Apps") == true)
        #expect(perApp.detail.contains("Control Your Entire Mac and All Apps"))
        #expect(perApp.detail.contains("Confirm each row in the sheet to enable Allow."))
        #expect(perApp.detailLines?.count == 2)
    }

    @Test("only a failed launch before the VM starts is a startup failure")
    func startupFailure() {
        #expect(VMExitPresentationDecision.make(status: 1, reachedVirtualMachineStart: false, wasStopping: false)
            .showsStartupFailure)
        #expect(!VMExitPresentationDecision.make(status: 0, reachedVirtualMachineStart: false, wasStopping: false)
            .showsStartupFailure)
        #expect(!VMExitPresentationDecision.make(status: 1, reachedVirtualMachineStart: true, wasStopping: false)
            .showsStartupFailure)
        #expect(!VMExitPresentationDecision.make(status: 1, reachedVirtualMachineStart: false, wasStopping: true)
            .showsStartupFailure)
    }

    @Test("microphone permission states offer only valid actions")
    func microphoneStates() {
        let authorized = StartMenuPresentation.microphone(
            state: .authorized,
            requestInFlight: false
        )
        #expect(authorized.isGranted)
        #expect(authorized.action == nil)
        #expect(authorized.actionTitle == nil)

        let undecided = StartMenuPresentation.microphone(
            state: .notDetermined,
            requestInFlight: false
        )
        #expect(!undecided.isGranted)
        #expect(undecided.action == .request)
        #expect(undecided.actionTitle == "Allow…")
        #expect(undecided.detail.contains("Optional"))

        let waiting = StartMenuPresentation.microphone(
            state: .notDetermined,
            requestInFlight: true
        )
        #expect(waiting.action == .request)
        #expect(waiting.actionTitle == "Waiting")

        let denied = StartMenuPresentation.microphone(
            state: .denied,
            requestInFlight: false
        )
        #expect(denied.action == .openSettings)
        #expect(denied.actionTitle == "Open Settings")
        #expect(denied.detail.contains("Speaker playback will still work"))

        let restricted = StartMenuPresentation.microphone(
            state: .restricted,
            requestInFlight: false
        )
        #expect(!restricted.isGranted)
        #expect(restricted.action == nil)
        #expect(restricted.actionTitle == nil)
    }

    @Test("camera permission states keep camera access optional and recoverable")
    func cameraStates() {
        let authorized = StartMenuPresentation.camera(
            state: .authorized,
            requestInFlight: false
        )
        #expect(authorized.isGranted)
        #expect(authorized.action == nil)

        let undecided = StartMenuPresentation.camera(
            state: .notDetermined,
            requestInFlight: false
        )
        #expect(undecided.action == .request)
        #expect(undecided.actionTitle == "Allow…")
        #expect(undecided.detail.contains("Optional"))

        let waiting = StartMenuPresentation.camera(
            state: .notDetermined,
            requestInFlight: true
        )
        #expect(waiting.actionTitle == "Waiting")

        let denied = StartMenuPresentation.camera(
            state: .denied,
            requestInFlight: false
        )
        #expect(denied.action == .openSettings)
        #expect(denied.actionTitle == "Open Settings")

        let restricted = StartMenuPresentation.camera(
            state: .restricted,
            requestInFlight: false
        )
        #expect(!restricted.isGranted)
        #expect(restricted.action == nil)
    }

    @Test("shared folder states distinguish absent, disabled, enabled, and broken shares")
    func sharedFolderStates() {
        let absent = StartMenuPresentation.sharedFolder(state: .disabled)
        #expect(!absent.isGranted)
        #expect(absent.compactDetailLines == nil)
        #expect(absent.toggleActionTitle == nil)

        let disabled = StartMenuPresentation.sharedFolder(
            state: SharedFolderMenuState(
                path: "/Users/test/Projects/demo",
                displayPath: "~/Projects/demo",
                isEnabled: false,
                problem: nil
            )
        )
        #expect(!disabled.isGranted)
        #expect(disabled.compactDetailLines == [
            "Mac folder: ~/Projects/demo",
            "In Omarchy: Off",
        ])
        #expect(disabled.toggleActionTitle == "Turn On")

        let enabled = StartMenuPresentation.sharedFolder(
            state: SharedFolderMenuState(
                path: "/Users/test/Projects/demo",
                displayPath: "~/Projects/demo",
                isEnabled: true,
                problem: nil
            )
        )
        #expect(enabled.isGranted)
        #expect(enabled.compactDetailLines == [
            "Mac folder: ~/Projects/demo",
            "In Omarchy: ~/demo",
        ])
        #expect(enabled.toggleActionTitle == "Turn Off")

        let broken = StartMenuPresentation.sharedFolder(
            state: SharedFolderMenuState(
                path: "/Volumes/Missing/demo",
                displayPath: "/Volumes/Missing/demo",
                isEnabled: true,
                problem: "The selected folder is unavailable."
            )
        )
        #expect(!broken.isGranted)
        #expect(broken.detail == "The selected folder is unavailable.")
        #expect(broken.compactDetailLines == nil)
        #expect(broken.toggleActionTitle == "Turn Off")
    }

    @Test("port summary covers empty, single, and multiple mappings")
    func portForwardingStates() {
        let empty = StartMenuPresentation.portForwarding(mappings: [])
        #expect(!empty.isGranted)
        #expect(empty.compactDetailLines == nil)

        let single = StartMenuPresentation.portForwarding(mappings: [
            PortForwardMapping(hostPort: 2222, guestPort: 22, protocol: .tcp),
        ])
        #expect(single.isGranted)
        #expect(single.grantedStatusLabel == "●  1 Port")
        #expect(single.compactDetailLines == [
            "Mac: localhost:2222",
            "Omarchy: port 22 · TCP",
        ])

        let multiple = StartMenuPresentation.portForwarding(mappings: [
            PortForwardMapping(hostPort: 8080, guestPort: 3000, protocol: .tcp),
            PortForwardMapping(hostPort: 5353, guestPort: 5353, protocol: .udp),
        ])
        #expect(multiple.isGranted)
        #expect(multiple.grantedStatusLabel == "●  2 Ports")
        #expect(multiple.compactDetailLines == [
            "2 localhost mappings",
            "Available only on this Mac",
        ])
    }

    @Test("immersive guidance distinguishes windowed and fullscreen launch")
    func immersiveGuidance() {
        #expect(StartMenuPresentation.immersiveDetail(isEnabled: true)
            == "Omarchy opens Full Screen with the Mac menu bar and Dock hidden.")
        #expect(StartMenuPresentation.immersiveDetail(isEnabled: false)
            == "Omarchy opens in a window with the Mac menu bar and Dock available.")
    }

    @Test("displays guidance says how many displays Full Screen covers")
    func displaysGuidance() {
        #expect(StartMenuPresentation.displaysDetail(isEnabled: true, displaysHaveSeparateSpaces: true)
            == "Full Screen covers every display, arranged as in System Settings.")
        #expect(StartMenuPresentation.displaysDetail(isEnabled: true, displaysHaveSeparateSpaces: false)
            == "Uses one display until “Displays have separate Spaces” is on in macOS Desktop & Dock. Log out to apply.")
        #expect(StartMenuPresentation.displaysDetail(isEnabled: false, displaysHaveSeparateSpaces: true)
            == "Full Screen uses one display.")
        #expect(StartMenuPresentation.displaysDetail(isEnabled: false, displaysHaveSeparateSpaces: false)
            == "Full Screen uses one display.")
    }

    @Test("camera notch guidance says where Full Screen ends")
    func notchGuidance() {
        #expect(StartMenuPresentation.notchDetail(isEnabled: true)
            == "Full Screen fills the area beside the notch, with Omarchy’s bar around it.")
        #expect(StartMenuPresentation.notchDetail(isEnabled: false)
            == "Full Screen stays below the notch, like other Mac apps.")
    }

    @Test("video acceleration guidance distinguishes VideoToolbox and CPU codecs")
    func videoAccelerationGuidance() {
        #expect(StartMenuPresentation.videoAccelerationDetail(isEnabled: true)
            == "Uses macOS VideoToolbox for H.264 and HEVC video decoding and encoding.")
        #expect(StartMenuPresentation.videoAccelerationDetail(isEnabled: false)
            == "Video decoding and encoding use the CPU.")
    }

    @Test("Vulkan GPU guidance distinguishes enabled, disabled, and unsupported hosts")
    func vulkanAccelerationGuidance() {
        #expect(StartMenuPresentation.vulkanAccelerationDetail(isEnabled: true)
            == "Forwards Vulkan graphics and GPU compute to Apple Silicon via KosmicKrisp.")
        #expect(StartMenuPresentation.vulkanAccelerationDetail(isEnabled: false)
            == "Vulkan apps and local GPU compute use the CPU.")
        #expect(StartMenuPresentation.vulkanAccelerationDetail(
            isEnabled: true,
            unavailableReason: "Requires macOS 26 or newer."
        ) == "Requires macOS 26 or newer. Vulkan apps and local GPU compute use the CPU.")
    }

}
