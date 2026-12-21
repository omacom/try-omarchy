import AppKit
import Testing
@testable import OmarchyVMHelper

@Suite("Network editor", .serialized)
@MainActor
struct NetworkEditorTests {
    private static let readyService = NetworkServiceControls(
        status: { "Networking helper ready" },
        isReady: { true },
        repair: nil,
        remove: nil
    )

    @Test("Save error alert waits until the sheet completion callback finishes")
    func deferredSaveErrorAlert() async {
        _ = NSApplication.shared
        let window = TestWindow()
        var events: [String] = []
        var presentedAlert: NSAlert?
        var presentedWindow: NSWindow?
        let editor = NetworkEditor(
            preferences: VMNetworkPreferences(),
            interfaces: [],
            service: Self.readyService,
            save: { _ in
                events.append("save")
                return "The preferences file is read-only."
            },
            didClose: {
                events.append("didClose")
            },
            presentSaveError: { alert, targetWindow in
                events.append("present")
                presentedAlert = alert
                presentedWindow = targetWindow
            }
        )

        editor.completeSheet(response: .alertFirstButtonReturn, for: window)

        #expect(events == ["save", "didClose"])
        #expect(presentedAlert == nil)

        await drainMainActor()

        #expect(events == ["save", "didClose", "present"])
        #expect(presentedAlert?.messageText == "Networking could not be saved")
        #expect(presentedAlert?.informativeText == "The preferences file is read-only.")
        #expect(presentedWindow === window)
    }

    @Test("Save error alert is skipped when the window closes before presentation")
    func skipsSaveErrorWhenWindowDismissed() async {
        _ = NSApplication.shared
        let window = TestWindow()
        var events: [String] = []
        let editor = NetworkEditor(
            preferences: VMNetworkPreferences(),
            interfaces: [],
            service: Self.readyService,
            save: { _ in
                events.append("save")
                return "The preferences file is read-only."
            },
            didClose: {
                events.append("didClose")
            },
            presentSaveError: { _, _ in
                events.append("present")
            }
        )

        editor.completeSheet(response: .alertFirstButtonReturn, for: window)
        window.shown = false

        await drainMainActor()

        #expect(events == ["save", "didClose"])
    }

    private func drainMainActor() async {
        await Task.yield()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }
}

private final class TestWindow: NSWindow {
    var shown = true

    override var isVisible: Bool { shown }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        isReleasedWhenClosed = false
    }
}
