#if os(iOS)
    import CtrlxNetworking
    import Testing
    import UIKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor
    @Suite("Remote browser keyboard", .serialized)
    struct RemoteBrowserKeyboardTests {
        private func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(condition(), "Keyboard focus did not settle")
        }

        @Test
        func focusIsDeferredAndFrameUpdatesDoNotReopenADismissedKeyboard() async throws {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let controller = UIViewController()
            window.rootViewController = controller
            let canvas = BrowserCanvasUIView(frame: window.bounds)
            controller.view.addSubview(canvas)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            defer {
                canvas.invalidateKeyboard()
                window.isHidden = true
                window.rootViewController = nil
            }

            canvas.updateKeyboard(requested: true)
            #expect(!canvas.keyboard.isFirstResponder, "SwiftUI updates must not synchronously show the keyboard")
            try await waitUntil { canvas.keyboard.isFirstResponder }
            for height in [400.0, 844.0, 400.0] {
                canvas.frame.size.height = height
                canvas.layoutIfNeeded()
                canvas.updateKeyboard(requested: true)
                #expect(canvas.keyboard.frame == canvas.bounds)
                #expect(canvas.keyboard.isFirstResponder)
                #expect(!canvas.keyboard.point(inside: CGPoint(x: 20, y: 20), with: nil))
            }
            #expect(canvas.keyboard.resignFirstResponder())
            for _ in 0..<10 {
                canvas.updateKeyboard(requested: true)
            }
            await Task.yield()
            #expect(!canvas.keyboard.isFirstResponder, "Frame polling must respect native keyboard dismissal")
            canvas.updateKeyboard(requested: false)
            canvas.updateKeyboard(requested: true)
            try await waitUntil { canvas.keyboard.isFirstResponder }
        }

        @Test
        func closingOrLosingControlCancelsPendingFocus() async throws {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let controller = UIViewController()
            window.rootViewController = controller
            let canvas = BrowserCanvasUIView(frame: window.bounds)
            canvas.updateKeyboard(requested: true)
            #expect(!canvas.keyboard.isFirstResponder)
            controller.view.addSubview(canvas)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            canvas.updateKeyboard(requested: false)
            await Task.yield()
            #expect(!canvas.keyboard.isFirstResponder)
            canvas.updateKeyboard(requested: true)
            try await waitUntil { canvas.keyboard.isFirstResponder }
            canvas.invalidateKeyboard()
            canvas.updateKeyboard(requested: true)
            try await waitUntil { !canvas.keyboard.isFirstResponder }
            #expect(!canvas.keyboard.canBecomeFirstResponder)
            canvas.removeFromSuperview()
            controller.view.addSubview(canvas)
            await Task.yield()
            #expect(!canvas.keyboard.isFirstResponder)
        }

        @Test
        func emptyCallbacksAndCompositionDoNotReenterDocumentReset() {
            let keyboard = BrowserKeyboardInput()
            keyboard.inputEnabled = true
            var operations: [RemoteBrowserOperation] = []
            keyboard.send = { operations.append($0) }
            for _ in 0..<20 {
                keyboard.textViewDidChange(keyboard)
            }
            #expect(operations.isEmpty)
            keyboard.text = ""
            keyboard.textViewDidChange(keyboard)
            #expect(keyboard.text == "\u{200B}" && keyboard.selectedRange == NSRange(location: 1, length: 0))
            #expect(operations.isEmpty)
            keyboard.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
            keyboard.textViewDidChange(keyboard)
            #expect(operations.isEmpty)
            keyboard.unmarkText()
            keyboard.textViewDidChange(keyboard)
            #expect(operations == [.text("ni")])
            keyboard.textViewDidChange(keyboard)
            #expect(operations == [.text("ni")])
            keyboard.deleteBackward()
            #expect(operations.last == .key(.init("Backspace", keyCode: 8)))
            #expect(!keyboard.textView(keyboard, shouldChangeTextIn: keyboard.selectedRange, replacementText: "\n"))
            #expect(operations.last == .key(.init("Enter", keyCode: 13)))
            keyboard.inputEnabled = false
            let count = operations.count
            keyboard.deleteBackward()
            keyboard.text = "late input"
            keyboard.textViewDidChange(keyboard)
            #expect(!keyboard.textView(keyboard, shouldChangeTextIn: keyboard.selectedRange, replacementText: "\n"))
            #expect(operations.count == count)
        }

        @Test
        func disablingDiscardsCompositionAndLateCommits() {
            let keyboard = BrowserKeyboardInput()
            var operations: [RemoteBrowserOperation] = []
            keyboard.send = { operations.append($0) }
            keyboard.inputEnabled = true
            keyboard.setMarkedText("old composition", selectedRange: NSRange(location: 15, length: 0))
            keyboard.inputEnabled = false
            #expect(keyboard.markedTextRange == nil)
            #expect(keyboard.text == "\u{200B}")

            keyboard.setMarkedText("late commit", selectedRange: NSRange(location: 11, length: 0))
            keyboard.unmarkText()
            keyboard.textViewDidChange(keyboard)
            #expect(keyboard.text == "\u{200B}")
            #expect(operations.isEmpty)

            keyboard.inputEnabled = true
            keyboard.text = (keyboard.text ?? "") + "new input"
            keyboard.textViewDidChange(keyboard)
            #expect(operations == [.text("new input")])
        }

        @Test
        func reenablingDiscardsLateTextWithoutAChangeCallback() {
            let keyboard = BrowserKeyboardInput()
            var operations: [RemoteBrowserOperation] = []
            keyboard.send = { operations.append($0) }
            keyboard.inputEnabled = true
            keyboard.inputEnabled = false
            keyboard.text = "late input without a callback"
            keyboard.inputEnabled = true
            #expect(keyboard.text == "\u{200B}")
            #expect(keyboard.selectedRange == NSRange(location: 1, length: 0))
            #expect(operations.isEmpty)

            keyboard.setMarkedText("new composition", selectedRange: NSRange(location: 15, length: 0))
            keyboard.inputEnabled = true
            keyboard.textViewDidChange(keyboard)
            #expect(operations.isEmpty)
            #expect(keyboard.markedTextRange != nil, "Unchanged frame updates must preserve active composition")
            keyboard.unmarkText()
            keyboard.textViewDidChange(keyboard)
            #expect(operations == [.text("new composition")])
        }
    }
#endif
