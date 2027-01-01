#if os(macOS)
    import AppKit
    import CtrlxCommon
    import SwiftUI
    import Testing
    @testable import CtrlxFeature

    @MainActor
    @Suite(.serialized)
    struct IOSTabGroupHeaderTests {
        @Test("Tapping the group body selects directly while the chevron toggles expansion, with a separate Ungroup button", arguments: [false, true])
        func splitBodySelectAndChevronToggle(manual: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var expanded = false
            var selected = false
            var ungrouped = false
            let header = IOSTabGroupHeader(
                isExpanded: .init(get: { expanded }, set: { expanded = $0 }),
                progress: .indeterminate,
                onSelect: { selected = true },
                onUngroup: manual ? { ungrouped = true } : nil
            ) {
                HStack {
                    Text("Browser")
                    Spacer()
                    Text("3")
                }
            }
            let hosting = NSHostingView(rootView: header)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 400, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            for _ in 0..<100 {
                if element("tab-group-toggle", in: hosting) != nil, element("tab-group-select", in: hosting) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            hosting.layoutSubtreeIfNeeded()
            let selectBtn = try #require(element("tab-group-select", in: hosting))
            let toggle = try #require(element("tab-group-toggle", in: hosting))
            #expect(attribute("accessibilityValue", from: toggle) as? String == "Collapsed, Terminal progress in progress")
            let selectFrame = try frame(selectBtn)
            let toggleFrame = try frame(toggle)
            let rowFrame = window.convertToScreen(hosting.convert(hosting.bounds, to: nil))
            #expect(abs(selectFrame.minX - rowFrame.minX) < 1)
            #expect(toggleFrame.width >= 44 && toggleFrame.height >= 44)
            #expect(toggleFrame.minX >= selectFrame.maxX - 1)
            #expect((element("tab-group-ungroup", in: hosting) != nil) == manual)
            if let ungroup = element("tab-group-ungroup", in: hosting) {
                let ungroupFrame = try frame(ungroup)
                #expect(ungroupFrame.minX >= toggleFrame.maxX - 1)
            }

            let selector = NSSelectorFromString("accessibilityPerformPress")
            // Pressing body selects directly without expanding
            let selectImpl = try #require(selectBtn.method(for: selector))
            let pressSelect = unsafeBitCast(selectImpl, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            #expect(pressSelect(selectBtn, selector))
            #expect(selected)
            #expect(!expanded)
            #expect(!ungrouped)

            // Pressing chevron toggles expansion without selecting again
            selected = false
            let toggleImpl = try #require(toggle.method(for: selector))
            let pressToggle = unsafeBitCast(toggleImpl, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            #expect(pressToggle(toggle, selector))
            #expect(expanded)
            #expect(!selected)
            #expect(pressToggle(toggle, selector))
            #expect(!expanded)
            #expect(!ungrouped)

            if let ungroup = element("tab-group-ungroup", in: hosting) {
                let implementation = try #require(ungroup.method(for: selector))
                let press = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
                #expect(press(ungroup, selector))
                #expect(ungrouped)
                #expect(!expanded)
            }
        }

        @Test("Selection and group controls keep 44-point touch targets and separate close action", arguments: [false, true])
        func alignedSelectionAndClose(canClose: Bool) async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            var selected = false, closed = false, ungrouped = false
            let view = VStack(spacing: 0) {
                IOSTabGroupHeader(isExpanded: .constant(true), progress: .indeterminate, onUngroup: { ungrouped = true }) {
                    HStack {
                        Text("Group")
                        Spacer()
                        Text("3").frame(width: IOSTabRowMetrics.indicatorWidth)
                    }
                }
                IOSTabSelectionRow(
                    id: "tab-select",
                    isSelected: true,
                    canClose: canClose,
                    select: { selected = true },
                    close: { closed = true }
                ) {
                    Text("Agent")
                }
            }
            let hosting = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 400, height: 88), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<100 {
                if element("tab-select-close", in: hosting) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            hosting.layoutSubtreeIfNeeded()
            let group = try #require(element("tab-group-toggle", in: hosting))
            #expect(attribute("accessibilityValue", from: group) as? String == "Expanded")
            let ungroup = try #require(element("tab-group-ungroup", in: hosting))
            let close = try #require(element("tab-select-close", in: hosting))
            let ungroupFrame = try frame(ungroup), closeFrame = try frame(close)
            #expect(abs(ungroupFrame.midX - closeFrame.midX) < 1)
            #expect(closeFrame.width >= 44 && closeFrame.height >= 44)
            let selector = NSSelectorFromString("accessibilityPerformPress")
            let implementation = try #require(close.method(for: selector))
            let press = unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            _ = press(close, selector)
            #expect(closed == canClose)
            #expect(!selected && !ungrouped)
        }

        private func attribute(_ name: String, from object: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        private func element(_ id: String, in object: NSObject) -> NSObject? {
            if attribute("accessibilityIdentifier", from: object) as? String == id {
                return object
            }
            for child in attribute("accessibilityChildren", from: object) as? [NSObject] ?? [] {
                if let found = element(id, in: child) {
                    return found
                }
            }
            return nil
        }

        private func frame(_ object: NSObject) throws -> CGRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            let implementation = try #require(object.method(for: selector))
            return unsafeBitCast(implementation, to: (@convention(c) (AnyObject, Selector) -> CGRect).self)(object, selector)
        }
    }
#endif
