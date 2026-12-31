@testable import CtrlxServerFeature
import AppKit
import ConcurrencyExtras
import CtrlxNetworking
import SwiftUI
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

@MainActor
@Suite(.serialized)
struct RoomNoteReminderAppearanceTests {
    @Test("Date cards expose due/future/done states in light and dark appearances", arguments: [false, true])
    func cards(dark: Bool) async throws {
        try await withMainSerialExecutor {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let now = Date(), calendar = Calendar.current
            let today = try #require(RoomNoteDate(now))
            let yesterdayInstant = try #require(calendar.date(byAdding: .day, value: -1, to: now))
            let futureInstant = try #require(calendar.date(byAdding: .day, value: 2, to: now))
            let yesterday = try #require(RoomNoteDate(yesterdayInstant))
            let future = try #require(RoomNoteDate(futureInstant))
            let notes: [RoomNote] = [
                .init(id: UUID(), text: "Due today\nFollow up with the customer.", createdAt: now, updatedAt: now, reminderDate: today),
                .init(id: UUID(), text: "Overdue\nFinish the draft.", createdAt: now, updatedAt: now, reminderDate: yesterday),
                .init(id: UUID(), text: "Later\nPrepare next week's plan.", createdAt: now, updatedAt: now, reminderDate: future),
                .init(id: UUID(), text: "Pending acceptance\nReview the completed work.", createdAt: now, updatedAt: now, pendingAcceptanceAt: now, reminderDate: today),
                .init(id: UUID(), text: "Done\nThis reminder is complete.", createdAt: now, updatedAt: now, completedAt: now, reminderDate: today),
                .init(id: UUID(), text: "No date\nA regular note.", createdAt: now, updatedAt: now),
            ]
            let content = VStack(alignment: .leading, spacing: 22) {
                Text("Room note date reminders").font(.headline)
                ForEach(0..<2) { row in
                    HStack(spacing: 22) {
                        ForEach(0..<3) { column in
                            let index = row * 3 + column
                            AgentNoteCard(note: .init(notes[index]), colorIndex: index == 5 ? 0 : index, thumbnail: { _ in nil })
                        }
                    }
                }
            }
            .padding(28).frame(width: 660, height: 610)
            .background(.background)
            .environment(\.colorScheme, dark ? .dark : .light)
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 660, height: 610), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: content)
            window.contentView = host
            window.orderBack(nil)
            defer { window.contentView = nil
                window.close()
            }
            var labels: [String] = []
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                var visited = Set<ObjectIdentifier>()
                labels = reminderLabels(in: window, visited: &visited)
                if labels.count == 5 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(labels.count == 5)
            #expect(labels.count(where: { $0.contains(", Due") }) == 3)
            if let directory = ProcessInfo.processInfo.environment["CTRLX_NOTE_REMINDER_PREVIEW_DIR"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let file = URL(fileURLWithPath: directory).appendingPathComponent(dark ? "cards-dark.png" : "cards-light.png")
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
            }
        }
    }

    private func reminderLabels(in root: Any, visited: inout Set<ObjectIdentifier>) -> [String] {
        guard let object = root as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return [] }
        let identifier = NSSelectorFromString("accessibilityIdentifier")
        let label = NSSelectorFromString("accessibilityLabel")
        if
            object.responds(to: identifier), object.perform(identifier)?.takeUnretainedValue() as? String == "agent-note-card-reminder",
            object.responds(to: label), let value = object.perform(label)?.takeUnretainedValue() as? String {
            return [value]
        }
        let children = NSSelectorFromString("accessibilityChildren")
        var result: [String] = []
        if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
            for child in values {
                result += reminderLabels(in: child, visited: &visited)
            }
        }
        if let view = object as? NSView {
            for child in view.subviews {
                result += reminderLabels(in: child, visited: &visited)
            }
        }
        return result
    }
}
