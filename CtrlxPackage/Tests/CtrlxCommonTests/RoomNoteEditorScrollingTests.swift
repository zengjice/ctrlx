#if os(iOS)
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    import UIKit
    @testable import CtrlxCommon

    @MainActor @Suite(.serialized)
    struct RoomNoteEditorScrollingTests {
        @Test("Long iOS notes retain a visible caret above the keyboard and save through sheet dismissal", arguments: [false, true], [false, true])
        func longContentCanBeEditedAtTheBottom(withImage: Bool, failFirstSave: Bool) async throws {
            var blocks: [RoomNoteContent.Block] = [.text((0..<400).map { "Line \($0): scroll and edit this long note." }.joined(separator: "\n"))]
            if withImage {
                let image = UIGraphicsImageRenderer(size: .init(width: 300, height: 900)).image { _ in
                    UIColor.blue.setFill()
                    UIRectFill(.init(x: 0, y: 0, width: 300, height: 900))
                }
                try blocks.append(.image(.init(data: #require(image.pngData()), format: .png)))
                blocks.append(.text("\nAfter the image"))
            }
            let original = RoomNoteContent(blocks: blocks)
            var saved: RoomNoteContent?
            var closed = false
            var saveAttempts = 0
            try await withDependencies {
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { true }, read: { original }, write: { _ in })
            } operation: {
                let access = RoomNotesAccess(revision: { nil }) { operation in
                    switch operation {
                    case .save,
                         .saveContent:
                        saveAttempts += 1
                        if failFirstSave, saveAttempts == 1 {
                            throw RoomNotesWire.Failure("Isolated save failure")
                        }
                        switch operation {
                        case let .save(_, text, _): saved = .init(text: text)
                        case let .saveContent(_, content, _): saved = content
                        default: break
                        }
                    default: break
                    }
                    return []
                }
                let presentation = SheetPresentation()
                let host = UIHostingController(rootView: SheetFixture(presentation: presentation, access: access, close: { closed = true }))
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previousWindow = scene.keyWindow
                let window = UIWindow(windowScene: scene)
                let keyboard = KeyboardFrame()
                let observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: nil) { notification in
                    let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                    MainActor.assumeIsolated { keyboard.frame = frame }
                }
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer {
                    NotificationCenter.default.removeObserver(observer)
                    window.endEditing(true)
                    host.dismiss(animated: false)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                presentation.isPresented = true
                try await wait("The presented sheet has no Note editor") { host.presentedViewController.map { editor(in: $0.view) != nil } == true }
                let sheet = try #require(host.presentedViewController)
                let text = try #require(editor(in: sheet.view))
                text.paste(nil)
                try await wait("The fixture paste did not load the long note") { text.text.contains("Line 399") }
                #expect(text.becomeFirstResponder())
                try await wait("The sheet keyboard did not appear: \(String(describing: keyboard.frame))") {
                    guard let frame = keyboard.frame else { return false }
                    return frame.height > 100 && frame.minY < window.screen.bounds.maxY
                }
                #expect(text.isScrollEnabled && text.panGestureRecognizer.isEnabled)
                #expect(text.contentSize.height > text.bounds.height * 5)
                let end = NSRange(location: (text.text as NSString).length, length: 0)
                text.selectedRange = end
                text.scrollRangeToVisible(end)
                try await wait("Tail: \(text.convert(text.caretRect(for: text.endOfDocument), to: window)); bounds: \(text.bounds); keyboard: \(String(describing: keyboard.frame))") {
                    let caret = text.caretRect(for: text.endOfDocument)
                    guard let frame = keyboard.frame else { return false }
                    return text.contentOffset.y > 0 && caret.intersects(text.bounds)
                        && text.convert(caret, to: window).maxY <= window.convert(frame, from: window.screen.coordinateSpace).minY + 1
                }
                text.insertText("\nEdited at the bottom")
                try await wait { text.text.hasSuffix("Edited at the bottom") }
                let controller = try #require(sheet.presentationController)
                try await wait("Unexpected sheet delegate: \(String(describing: controller.delegate))") { controller.delegate is RoomNotesSheetDismissal.Controller }
                let delegate = try #require(controller.delegate as? RoomNotesSheetDismissal.Controller)
                #expect(delegate.presentationControllerShouldDismiss(controller) == false)
                delegate.presentationControllerDidAttemptToDismiss(controller)
                if failFirstSave {
                    try await wait { saveAttempts == 1 }
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(!closed && presentation.isPresented && saved == nil)
                    #expect(text.text.hasSuffix("Edited at the bottom"))
                    delegate.presentationControllerDidAttemptToDismiss(controller)
                }
                try await wait("Sheet remained presented after saving; closed=\(closed), attempts=\(saveAttempts)") { closed && host.presentedViewController == nil }
                #expect(saveAttempts == (failFirstSave ? 2 : 1))
                #expect(closed && saved?.plainText.hasSuffix("Edited at the bottom") == true)
                #expect(saved?.images == original.images)
            }
        }

        @Observable
        final class SheetPresentation {
            var isPresented = false
        }

        @MainActor
        final class KeyboardFrame {
            var frame: CGRect?
        }

        private struct SheetFixture: View {
            @Bindable var presentation: SheetPresentation
            let access: RoomNotesAccess
            let close: () -> Void

            var body: some View {
                Color.clear
                    .sheet(isPresented: $presentation.isPresented) {
                        RoomNotesView(access: access, title: "Isolated note", newNote: true) {
                            presentation.isPresented = false
                            close()
                        }
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                        .presentationContentInteraction(.scrolls)
                    }
            }
        }

        private func editor(in view: UIView) -> AgentNoteNativeTextView? {
            if let editor = view as? AgentNoteNativeTextView {
                return editor
            }
            return view.subviews.compactMap { editor(in: $0) }.first
        }

        private func wait(_ failure: @autoclosure () -> String = "The isolated Note editor did not reach the expected layout.", _ predicate: () -> Bool) async throws {
            for _ in 0..<200 {
                if predicate() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw RoomNotesWire.Failure(failure())
        }
    }
#endif
