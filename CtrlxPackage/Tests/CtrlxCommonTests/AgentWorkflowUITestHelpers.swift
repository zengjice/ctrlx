#if os(macOS)
    import AppKit

    @MainActor
    enum AgentWorkflowUITestHelpers {
        private static func attribute(_ name: String, from node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }

        static func textField(_ id: String, in root: Any) -> NSTextField? {
            func editableField(from object: NSObject) -> NSTextField? {
                if let field = object as? NSTextField, field.isEditable {
                    return field
                }
                if let cell = object as? NSTextFieldCell, let field = cell.controlView as? NSTextField, field.isEditable {
                    return field
                }
                return nil
            }
            func firstEditableField(in node: Any, seen: inout Set<ObjectIdentifier>) -> NSTextField? {
                guard let object = node as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let field = editableField(from: object) {
                    return field
                }
                for child in attribute("accessibilityChildren", from: object) as? [Any] ?? [] {
                    if let field = firstEditableField(in: child, seen: &seen) {
                        return field
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let field = firstEditableField(in: subview, seen: &seen) {
                            return field
                        }
                    }
                }
                return nil
            }
            var visited = Set<ObjectIdentifier>()
            func search(_ node: Any) -> NSTextField? {
                guard let object = node as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                let matchesID = attribute("accessibilityIdentifier", from: object) as? String == id
                    || ((object as? NSTextField)?.cell.flatMap { attribute("accessibilityIdentifier", from: $0) as? String } == id)
                if matchesID {
                    if let field = editableField(from: object) {
                        return field
                    }
                    var descendantSeen = Set<ObjectIdentifier>()
                    if let field = firstEditableField(in: object, seen: &descendantSeen) {
                        return field
                    }
                    var parent = attribute("accessibilityParent", from: object) as? NSObject
                    var steps = 0
                    while let current = parent, steps < 4 {
                        if let field = editableField(from: current) {
                            return field
                        }
                        parent = attribute("accessibilityParent", from: current) as? NSObject
                        steps += 1
                    }
                }
                if let view = object as? NSView {
                    for subview in view.subviews {
                        if let field = search(subview) {
                            return field
                        }
                    }
                }
                for child in attribute("accessibilityChildren", from: object) as? [Any] ?? [] {
                    if let field = search(child) {
                        return field
                    }
                }
                if let window = object as? NSWindow {
                    if let contentView = window.contentView, let field = search(contentView) {
                        return field
                    }
                    for sheet in window.sheets {
                        if let field = search(sheet) {
                            return field
                        }
                    }
                }
                return nil
            }
            return search(root)
        }
    }
#endif
