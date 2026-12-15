import AppKit

/// A SwiftUI List hosts its background and overlay beside its native scroll view.
/// Search nearby ancestors first and match frames to avoid adjacent lists.
@MainActor
enum ListScrollViewLocator {
    static func find(near view: NSView) -> NSScrollView? {
        guard view.window != nil else { return nil }
        let target = view.convert(view.bounds, to: nil)
        var ancestor = view.superview
        while let current = ancestor {
            if let scrollView = firstListScrollView(in: current, overlapping: target) {
                return scrollView
            }
            ancestor = current.superview
        }
        return nil
    }

    private static func firstListScrollView(in root: NSView, overlapping target: NSRect) -> NSScrollView? {
        var queue: [NSView] = [root]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            if
                let scrollView = current as? NSScrollView,
                scrollView.documentView is NSTableView,
                scrollView.convert(scrollView.bounds, to: nil).intersects(target) {
                return scrollView
            }
            queue.append(contentsOf: current.subviews)
        }
        return nil
    }
}
