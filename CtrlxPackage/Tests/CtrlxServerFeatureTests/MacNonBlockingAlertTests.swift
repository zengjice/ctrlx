@testable import CtrlxCore
import AppKit
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite("Mac non-blocking floating alert panel lifecycle", .serialized)
struct MacNonBlockingAlertTests {
    @Test("Primary button, secondary button, and close button each resume once and release the floating panel", arguments: ["primary", "secondary", "close"])
    func floatingPanelResumesOnceAndDeallocates(dismissMode: String) async {
        _ = NSApplication.shared
        weak var weakPanel: NSPanel?
        let accepted: Bool = await MacNonBlockingAlert.presentFloatingPanel(
            title: "Test Alert",
            message: "Verifies single-shot continuation and retain-cycle cleanup.",
            style: .informational,
            primaryButton: "OK",
            secondaryButton: "Cancel",
            activatesApp: false
        ) { panel, finish in
            weakPanel = panel
            switch dismissMode {
            case "primary":
                finish(true)
                // Duplicate completion after dismissal must be ignored without crashing.
                finish(false)
            case "secondary":
                finish(false)
                finish(true)
            default:
                panel.close()
                // Late button callback after windowWillClose must also be ignored.
                finish(true)
            }
        }

        #expect(accepted == (dismissMode == "primary"))
        // Allow AppKit's current run-loop turn to drain panel autoreleases.
        for _ in 0..<20 where weakPanel != nil {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakPanel == nil)
    }
}
