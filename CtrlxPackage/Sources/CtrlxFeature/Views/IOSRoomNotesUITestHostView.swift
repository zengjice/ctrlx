#if os(iOS) && DEBUG
    import CtrlxCommon
    import CtrlxCore
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Observation
    import SwiftUI
    import UIKit

    /// Isolated, zero-network debug harness mounted only when `CtrlX.app` is
    /// launched with `--ui-test-room-notes`. Exercises the real production
    /// `RoomNotesView` and `AgentNoteTextEditor` inside a foreground
    /// `UIWindowScene` for `IOSRoomNotesUITests`.
    public struct IOSRoomNotesUITestHostView: View {
        public static let d1ID = UUID(uuidString: "11111111-1111-4111-8111-111111111101")!
        public static let d2ID = UUID(uuidString: "11111111-1111-4111-8111-111111111102")!
        public static let d3ID = UUID(uuidString: "11111111-1111-4111-8111-111111111103")!
        public static let d4ID = UUID(uuidString: "11111111-1111-4111-8111-111111111104")!

        @State private var model = IOSRoomNotesUITestModel()
        @State private var probeSummary = "initializing"
        @State private var keyboardTracker = IOSRoomNotesKeyboardTracker()

        public init() { }

        public static let clipboardWrites = LockIsolated(0)

        public static func prepareTestDependencies() {
            clipboardWrites.setValue(0)
            let live = ClipboardClient.liveValue
            let tracked = ClipboardClient(
                copyRequests: live.copyRequests,
                getString: live.getString,
                setString: { value in
                    clipboardWrites.withValue { $0 += 1 }
                    live.setString(value)
                },
                clear: {
                    clipboardWrites.withValue { $0 += 1 }
                    live.clear()
                },
                setRichText: live.setRichText,
                setFileURL: live.setFileURL,
                hasImage: live.hasImage,
                getImage: live.getImage,
                setImage: { image in
                    clipboardWrites.withValue { $0 += 1 }
                    live.setImage(image)
                },
                hasDataTypes: live.hasDataTypes,
                getData: live.getData,
                setItems: { items in
                    clipboardWrites.withValue { $0 += 1 }
                    try live.setItems(items)
                }
            )
            prepareDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[IOSWorkspaceRecoveryStore.self] = .inMemory()
                $0[ClipboardClient.self] = tracked
            }
        }

        public var body: some View {
            VStack(spacing: 16) {
                Text("Room Notes UI Test Host")
                    .font(.headline)
                Button("Reopen Notes") {
                    model.isSheetPresented = true
                }
                .accessibilityIdentifier("ui-test-reopen-notes")
                Button("Reset Fixture") {
                    model.reset()
                }
                .accessibilityIdentifier("ui-test-reset-notes")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheet(isPresented: $model.isSheetPresented) {
                RoomNotesView(
                    access: model.access,
                    title: "UI Test Room",
                    newNote: false,
                    autoEnterNewWhenEmpty: false,
                    terminalSender: model.terminalSender,
                    close: { model.isSheetPresented = false }
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .overlay(alignment: .topLeading) {
                    probeOverlay
                }
            }
            .overlay(alignment: .topLeading) {
                if !model.isSheetPresented {
                    probeOverlay
                }
            }
            .onAppear {
                keyboardTracker.start()
                model.prepareClipboard()
            }
            .onDisappear {
                keyboardTracker.stop()
            }
            .task {
                while !Task.isCancelled {
                    probeSummary = captureLiveProbe()
                    do {
                        try await Task.sleep(for: .milliseconds(80))
                    } catch {
                        return
                    }
                }
            }
        }

        private var probeOverlay: some View {
            Text("probe")
                .font(.system(size: 2))
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("RoomNotesProbe")
                .accessibilityIdentifier("ui-test-room-notes-probe")
                .accessibilityValue(probeSummary)
        }

        private func captureLiveProbe() -> String {
            let kbH = Int(keyboardTracker.visibleHeight.rounded())
            let pbDelta = Self.clipboardWrites.value - model.initialPasteboardWriteCount
            let base = "sheet=\(model.isSheetPresented);kbH=\(kbH);pbDelta=\(pbDelta);saves=\(model.saveCount);attempts=\(model.saveAttemptCount)"
            guard
                let window = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow),
                let editor = Self.findEditor(in: window.rootViewController?.presentedViewController?.view ?? window) else {
                return "\(base);editor=false"
            }
            let tk2 = editor.textLayoutManager != nil
            let fr = editor.isFirstResponder
            let offY = Int(editor.contentOffset.y.rounded())
            let topY = Int((-editor.adjustedContentInset.top).rounded())
            let botInset = Int(editor.adjustedContentInset.bottom.rounded())
            let csH = Int(editor.contentSize.height.rounded())
            let bH = Int(editor.bounds.height.rounded())
            let maxOffY = Int(max(
                -editor.adjustedContentInset.top,
                editor.contentSize.height - editor.bounds.height + editor.adjustedContentInset.bottom
            ).rounded())
            let sel = "\(editor.selectedRange.location),\(editor.selectedRange.length)"
            let hl = Self.containsSelectionHighlight(in: editor)
            let menu = Self.containsVisibleEditMenu()
            let (imgCount, maxImgW) = Self.attachmentMetrics(in: editor.attributedText)
            let caretAboveKB: Bool = {
                guard let selectedRange = editor.selectedTextRange else { return false }
                let caret = editor.caretRect(for: selectedRange.end)
                let caretInWindow = editor.convert(caret, to: window)
                let kbTop = window.bounds.maxY - keyboardTracker.visibleHeight
                return caret.intersects(editor.bounds) && caretInWindow.maxY <= kbTop + 2
            }()
            let rawText = editor.text ?? ""
            let sanitized = rawText
                .replacingOccurrences(of: "\u{FFFC}", with: "[IMG]")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: ";", with: ",")
                .replacingOccurrences(of: "=", with: ":")
            let rawFirstLine = rawText.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let firstLine = String(
                rawFirstLine
                    .replacingOccurrences(of: "\u{FFFC}", with: "[IMG]")
                    .replacingOccurrences(of: ";", with: ",")
                    .replacingOccurrences(of: "=", with: ":")
                    .prefix(120)
            )
            let prefix = String(sanitized.prefix(48))
            let suffix = String(sanitized.suffix(24))
            return [
                base,
                "editor=true",
                "tk2=\(tk2)",
                "fr=\(fr)",
                "editable=\(editor.isEditable)",
                "offY=\(offY)",
                "topY=\(topY)",
                "botInset=\(botInset)",
                "maxOffY=\(maxOffY)",
                "csH=\(csH)",
                "bH=\(bH)",
                "sel=\(sel)",
                "hl=\(hl)",
                "menu=\(menu)",
                "caretOK=\(caretAboveKB)",
                "imgCount=\(imgCount)",
                "maxImgW=\(maxImgW)",
                "textLen=\(editor.attributedText.length)",
                "firstLine=\(firstLine)",
                "prefix=\(prefix)",
                "suffix=\(suffix)",
            ].joined(separator: ";")
        }

        private static func findEditor(in root: UIView) -> UITextView? {
            if let textView = root as? UITextView, textView.accessibilityIdentifier == "agent-note-editor" {
                return textView
            }
            if let textView = root as? UITextView {
                return textView
            }
            for subview in root.subviews {
                if let match = findEditor(in: subview) {
                    return match
                }
            }
            return nil
        }

        private static func containsSelectionHighlight(in root: UIView) -> Bool {
            let name = String(describing: type(of: root))
            if name.contains("SelectionHighlightView"), !root.isHidden, root.alpha > 0.01 {
                return true
            }
            return root.subviews.contains { containsSelectionHighlight(in: $0) }
        }

        private static func containsVisibleEditMenu() -> Bool {
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for window in scene.windows where scanEditMenu(window) {
                    return true
                }
            }
            return false
        }

        private static func scanEditMenu(_ root: UIView) -> Bool {
            let name = String(describing: type(of: root))
            if
                name.localizedCaseInsensitiveContains("editmenu") || name.localizedCaseInsensitiveContains("callout"),
                !root.isHidden, root.alpha > 0.01, root.frame.width > 10, root.frame.height > 10 {
                return true
            }
            return root.subviews.contains { scanEditMenu($0) }
        }

        private static func attachmentMetrics(in attributed: NSAttributedString) -> (Int, Int) {
            var count = 0
            var maxWidth: CGFloat = 0
            attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
                if let attachment = value as? NSTextAttachment {
                    count += 1
                    maxWidth = max(maxWidth, attachment.bounds.width)
                }
            }
            return (count, Int(maxWidth.rounded()))
        }
    }

    @MainActor
    @Observable
    final private class IOSRoomNotesKeyboardTracker {
        var visibleHeight: CGFloat = 0
        @ObservationIgnored private var observer: (any NSObjectProtocol)?

        func start() {
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: UIResponder.keyboardWillChangeFrameNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                MainActor.assumeIsolated {
                    guard let self, let endFrame else { return }
                    guard
                        let window = UIApplication.shared.connectedScenes
                            .compactMap({ $0 as? UIWindowScene })
                            .flatMap(\.windows)
                            .first(where: \.isKeyWindow) else {
                        self.visibleHeight = 0
                        return
                    }
                    let converted = window.convert(endFrame, from: window.screen.coordinateSpace)
                    let overlap = window.bounds.intersection(converted)
                    self.visibleHeight = overlap.isNull ? 0 : overlap.height
                }
            }
        }

        func stop() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }
    }

    @MainActor
    @Observable
    final private class IOSRoomNotesUITestModel {
        @ObservationIgnored @Dependency(ClipboardClient.self) private var clipboard
        var isSheetPresented = true
        var saveCount = 0
        var saveAttemptCount = 0
        var initialPasteboardWriteCount = 0
        private let failFirstSave = ProcessInfo.processInfo.environment["CTRLX_UITEST_FAIL_FIRST_SAVE"] == "1"
        private let fullToolbar = ProcessInfo.processInfo.environment["CTRLX_UITEST_FULL_TOOLBAR"] == "1"
        private var notes: [RoomNote] = []
        private var revisionID = UUID()

        init() {
            self.notes = Self.makeFixtureNotes(fullToolbar: ProcessInfo.processInfo.environment["CTRLX_UITEST_FULL_TOOLBAR"] == "1")
        }

        var terminalSender: RoomNoteTerminalSender? {
            guard fullToolbar else { return nil }
            return RoomNoteTerminalSender(canSendImages: { true }) {
                RoomNoteTerminalTarget(canSendImages: true) { _ in }
            }
        }

        func reset() {
            notes = Self.makeFixtureNotes(fullToolbar: fullToolbar)
            revisionID = UUID()
            saveCount = 0
            saveAttemptCount = 0
            prepareClipboard()
            isSheetPresented = true
        }

        func prepareClipboard() {
            let env = ProcessInfo.processInfo.environment
            if env["CTRLX_UITEST_CLIPBOARD_MODE"] == "rich" {
                let png = Self.makePNG(color: .systemTeal, label: "CLIP", size: CGSize(width: 240, height: 160))
                let rich = RoomNoteContent(blocks: [
                    .text("CLIP-HEAD "),
                    .image(RoomNoteImage(data: png, format: .png)),
                    .text(" CLIP-TAIL"),
                ])
                if let encoded = try? JSONEncoder().encode(rich) {
                    try? clipboard.setItems([
                        "com.gravtice.ctrlx.room-note-content": encoded,
                        "public.utf8-plain-text": Data(rich.plainText.utf8),
                    ])
                }
            } else {
                let text = env["CTRLX_UITEST_CLIPBOARD_TEXT"] ?? "PASTE-中文-123🙂"
                clipboard.setString(text)
            }
            initialPasteboardWriteCount = IOSRoomNotesUITestHostView.clipboardWrites.value
        }

        var access: RoomNotesAccess {
            RoomNotesAccess(revision: { [weak self] in self?.revisionID }) { [weak self] operation in
                guard let self else { return [] }
                let now = Date()
                switch operation {
                case .list:
                    return notes
                case let .save(id, text, _):
                    saveAttemptCount += 1
                    if failFirstSave, saveAttemptCount == 1 {
                        throw RoomNotesWire.Failure("Isolated save failure")
                    }
                    saveCount += 1
                    let content = RoomNoteContent(text: text)
                    upsert(id: id, content: content, now: now)
                    return notes
                case let .saveContent(id, content, _):
                    saveAttemptCount += 1
                    if failFirstSave, saveAttemptCount == 1 {
                        throw RoomNotesWire.Failure("Isolated save failure")
                    }
                    saveCount += 1
                    upsert(id: id, content: content, now: now)
                    return notes
                case let .delete(id):
                    notes.removeAll { $0.id == id }
                    revisionID = UUID()
                    return notes
                case let .setReminderDate(id, date, _):
                    if let index = notes.firstIndex(where: { $0.id == id }) {
                        notes[index].reminderDate = date
                        revisionID = UUID()
                    }
                    return notes
                case let .setStatus(id, status):
                    if let index = notes.firstIndex(where: { $0.id == id }) {
                        switch status {
                        case .active:
                            notes[index].pendingAcceptanceAt = nil
                            notes[index].completedAt = nil
                        case .pendingAcceptance:
                            notes[index].pendingAcceptanceAt = now
                            notes[index].completedAt = nil
                        case .done:
                            notes[index].completedAt = now
                        }
                        revisionID = UUID()
                    }
                    return notes
                case let .setPinned(id, pinned):
                    if let index = notes.firstIndex(where: { $0.id == id }) {
                        notes[index].pinnedAt = pinned ? now : nil
                        revisionID = UUID()
                    }
                    return notes
                default:
                    return notes
                }
            }
        }

        private func upsert(id: UUID, content: RoomNoteContent, now: Date) {
            let plain = content.plainText
            let rich: RoomNoteContent? = content.images.isEmpty ? nil : content
            if let index = notes.firstIndex(where: { $0.id == id }) {
                notes[index].text = plain
                notes[index].richContent = rich
                notes[index].updatedAt = now
            } else {
                notes.insert(
                    RoomNote(id: id, text: plain, createdAt: now, updatedAt: now, richContent: rich),
                    at: 0
                )
            }
            revisionID = UUID()
        }

        private static func makeFixtureNotes(fullToolbar: Bool) -> [RoomNote] {
            let base = Date(timeIntervalSince1970: 1_750_000_000)

            let d1 = RoomNote(
                id: IOSRoomNotesUITestHostView.d1ID,
                text: "Hello 中文 Note 123",
                createdAt: base,
                updatedAt: base.addingTimeInterval(40)
            )

            let d2Image = RoomNoteImage(
                data: makePNG(color: .systemIndigo, label: "D2 900x1600", size: CGSize(width: 900, height: 1_600)),
                format: .png
            )
            let d2Content = RoomNoteContent(blocks: [
                .text("BEGIN Hello 中文\n"),
                .image(d2Image),
                .text("\nEND"),
            ])
            let d2 = RoomNote(
                id: IOSRoomNotesUITestHostView.d2ID,
                text: d2Content.plainText,
                createdAt: base,
                updatedAt: base.addingTimeInterval(30),
                richContent: d2Content,
                pendingAcceptanceAt: fullToolbar ? base.addingTimeInterval(25) : nil,
                reminderDate: fullToolbar ? RoomNoteDate(year: 2_028, month: 9, day: 27) : nil
            )

            let palette: [UIColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemRed, .systemTeal]
            var d3Blocks: [RoomNoteContent.Block] = [.text("BEGIN\n")]
            for (index, color) in palette.enumerated() {
                let img = RoomNoteImage(
                    data: makePNG(color: color, label: "Image \(index + 1)", size: CGSize(width: 900, height: 1_600)),
                    format: .png
                )
                d3Blocks.append(.image(img))
                if index < palette.count - 1 {
                    d3Blocks.append(.text("\nBetween image \(index + 1) and \(index + 2)\n"))
                } else {
                    d3Blocks.append(.text("\nEND"))
                }
            }
            let d3Content = RoomNoteContent(blocks: d3Blocks)
            let d3 = RoomNote(
                id: IOSRoomNotesUITestHostView.d3ID,
                text: d3Content.plainText,
                createdAt: base,
                updatedAt: base.addingTimeInterval(20),
                richContent: d3Content
            )

            let d4Image = RoomNoteImage(
                data: makePNG(color: .systemMint, label: "S", size: CGSize(width: 120, height: 80)),
                format: .png
            )
            let d4Content = RoomNoteContent(blocks: [
                .text("Small Hello\n"),
                .image(d4Image),
                .text("\nTail"),
            ])
            let d4 = RoomNote(
                id: IOSRoomNotesUITestHostView.d4ID,
                text: d4Content.plainText,
                createdAt: base,
                updatedAt: base.addingTimeInterval(10),
                richContent: d4Content
            )

            return [d1, d2, d3, d4]
        }

        private static func makePNG(color: UIColor, label: String, size: CGSize) -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let image = renderer.image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                let fontSize = max(24, min(size.width, size.height) * 0.1)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: fontSize),
                    .foregroundColor: UIColor.white,
                ]
                (label as NSString).draw(at: CGPoint(x: 24, y: size.height * 0.45), withAttributes: attrs)
            }
            return image.pngData() ?? Data()
        }
    }
#endif
