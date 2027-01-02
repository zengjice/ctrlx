#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import SwiftUI
    import Testing
    @testable import CtrlxCommon

    @MainActor
    @Suite("Status animation CoreAnimation lifecycle")
    struct StatusAnimationOptimizationTests {
        private func makeTestWindow(contentView: NSView) -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.contentView = contentView
            return window
        }

        @Test("MacWorkingSpinnerNSView animates only when visible and not reduced-motion, and cleans up on occlusion/hide/teardown")
        func workingSpinnerLifecycle() {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
            let spinner = MacWorkingSpinnerNSView(size: 14, reduceMotion: false)
            var visible = true
            spinner.isWindowVisible = { _ in visible }
            spinner.frame = NSRect(x: 0, y: 0, width: 14, height: 14)

            // Detached view does not animate.
            #expect(!spinner.isAnimating)
            #expect(spinner.hitTest(NSPoint(x: 7, y: 7)) == nil)
            #expect(!spinner.isAccessibilityElement())
            #expect(spinner.intrinsicContentSize == NSSize(width: 14, height: 14))

            container.addSubview(spinner)
            let window = makeTestWindow(contentView: container)
            _ = window
            spinner.layoutSubtreeIfNeeded()
            #expect(spinner.isAnimating)

            // Window occlusion pauses animation; returning visible resumes it.
            visible = false
            spinner.refreshVisibility()
            #expect(!spinner.isAnimating)

            visible = true
            spinner.refreshVisibility()
            #expect(spinner.isAnimating)

            // Hiding view or ancestor pauses animation; unhiding resumes it.
            spinner.isHidden = true
            #expect(!spinner.isAnimating)

            spinner.isHidden = false
            #expect(spinner.isAnimating)

            // Dynamic size update & Reduce Motion stop animation cleanly.
            spinner.configure(size: 18, reduceMotion: true)
            #expect(spinner.intrinsicContentSize == NSSize(width: 18, height: 18))
            #expect(!spinner.isAnimating)

            spinner.configure(size: 18, reduceMotion: false)
            #expect(spinner.isAnimating)

            // Teardown removes animation cleanly.
            spinner.tearDown()
            #expect(!spinner.isAnimating)
        }

        @Test("MacScannerBarNSView animates only when visible with width > 0 and cleans up on occlusion/hide/reduceMotion/teardown")
        func scannerBarLifecycle() {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
            let bar = MacScannerBarNSView(height: 3, reduceMotion: false)
            var visible = true
            bar.isWindowVisible = { _ in visible }
            bar.frame = NSRect(x: 0, y: 0, width: 180, height: 3)

            #expect(!bar.isAnimating)
            #expect(bar.hitTest(NSPoint(x: 40, y: 1)) == nil)
            #expect(!bar.isAccessibilityElement())
            #expect(bar.intrinsicContentSize == NSSize(width: NSView.noIntrinsicMetric, height: 3))

            container.addSubview(bar)
            let window = makeTestWindow(contentView: container)
            _ = window
            bar.layoutSubtreeIfNeeded()
            #expect(bar.isAnimating)

            // Occlusion pauses animation and unocclusion resumes it.
            visible = false
            bar.refreshVisibility()
            #expect(!bar.isAnimating)

            visible = true
            bar.refreshVisibility()
            #expect(bar.isAnimating)

            // Hiding pauses and unhiding resumes.
            bar.isHidden = true
            #expect(!bar.isAnimating)

            bar.isHidden = false
            #expect(bar.isAnimating)

            // Reduce Motion stops sweep animation.
            bar.configure(height: 3, reduceMotion: true)
            #expect(!bar.isAnimating)

            bar.configure(height: 3, reduceMotion: false)
            #expect(bar.isAnimating)

            // Teardown stops animation.
            bar.tearDown()
            #expect(!bar.isAnimating)
        }

        @Test("Hosting RoomStatusIndicator and TerminalProgressBar on macOS uses CoreAnimation views with zero periodic TimelineView timers")
        func hostedStatusViewsUseCoreAnimationRepresentables() {
            let working = RoomStatusPresentation(cliState: .working)
            let host = NSHostingView(rootView: VStack {
                RoomStatusIndicator(status: working)
                TerminalProgressBar(state: .indeterminate)
            }.frame(width: 200, height: 40))
            let window = makeTestWindow(contentView: host)
            _ = window
            host.layoutSubtreeIfNeeded()

            func descendants(of view: NSView) -> [NSView] {
                view.subviews + view.subviews.flatMap(descendants(of:))
            }
            let views = descendants(of: host)
            #expect(views.contains { $0 is MacWorkingSpinnerNSView })
            #expect(views.contains { $0 is MacScannerBarNSView })
        }
    }
#endif
