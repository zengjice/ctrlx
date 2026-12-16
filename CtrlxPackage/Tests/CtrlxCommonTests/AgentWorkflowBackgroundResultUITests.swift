#if os(macOS)
    import AppKit
    import CryptoKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

    @MainActor
    @Suite(.serialized)
    struct AgentWorkflowBackgroundResultUITests {
        @Test(arguments: ["reply", "unverified"])
        func reviewRendersOnlyVerifiedReplyAndNeverConfirmsAutomatically(mode: String) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID(), runID = UUID(), callID = UUID()
            let text = "原任务的实现已完成。\n请核对这份回复后，再决定是否交接下游。"
            var reads = 0, mutations = 0
            let endpoint = AgentWorkflowEndpoint(id: "fixture", name: "Host", connected: { true }, supported: { true }) { request in
                guard case .backgroundResult = request.operation else {
                    mutations += 1
                    throw AgentWorkflowError("Unexpected automatic confirmation")
                }
                reads += 1
                if mode == "unverified" {
                    throw AgentWorkflowError("The original task's reply could not be verified.")
                }
                var response = AgentWorkflowResponse(hostID: hostID)
                response.backgroundResult = .init(invocationID: callID, revision: 7, sha256: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
                response.text = .init(text: text, nextOffset: nil, totalBytes: text.utf8.count)
                return response
            }
            let host = NSHostingView(rootView: NavigationStack {
                AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: callID, openAgent: { }, accepted: { _ in Issue.record("Review alone must not confirm a result") })
            }.environment(\.scenePhase, .active))
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 720), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            let target = mode == "reply" ? "workflow-background-accept" : "workflow-background-error"
            for _ in 0..<100 where element(target, in: window) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(element(target, in: window) != nil)
            #expect((element("workflow-background-reply", in: window) != nil) == (mode == "reply"))
            #expect((element("workflow-background-accept", in: window) != nil) == (mode == "reply"))
            #expect(reads == 1 && mutations == 0)
            if let directory = ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_UI_EVIDENCE"] {
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("background-review-\(mode).png"))
            }
        }

        private func element(_ id: String, in root: Any) -> NSObject? {
            guard let object = root as? NSObject else { return nil }
            let selector = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: selector), object.perform(selector)?.takeUnretainedValue() as? String == id {
                return object
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in values {
                    if let found = element(id, in: child) {
                        return found
                    }
                }
            }
            if let view = object as? NSView {
                for child in view.subviews {
                    if let found = element(id, in: child) {
                        return found
                    }
                }
            }
            return nil
        }
    }
#endif
