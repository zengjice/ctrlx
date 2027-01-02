#if os(macOS)
    import AppKit

    /// Tracks whether an AppKit view is attached to an unoccluded, non-miniaturized
    /// window and not hidden in its superview hierarchy.
    ///
    /// Lives in `CtrlxCommon` so shared macOS status views can pause CoreAnimation
    /// work when occluded without depending on `CtrlxServerFeature`.
    @MainActor
    final package class MacWindowVisibilityObserver {
        private nonisolated(unsafe) var observers: [any NSObjectProtocol] = []
        private weak var observedWindow: NSWindow?

        package init() { }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        package static func isWindowVisible(_ window: NSWindow) -> Bool {
            window.occlusionState.contains(.visible) && !window.isMiniaturized
        }

        package func observe(
            window: NSWindow?,
            onChange: @escaping @MainActor () -> Void
        ) {
            if observedWindow === window, !observers.isEmpty || window == nil {
                return
            }
            stop()
            observedWindow = window
            guard let window else { return }
            let names: [NSNotification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { _ in
                    Task { @MainActor in
                        onChange()
                    }
                })
            }
        }

        package func stop() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            observedWindow = nil
        }
    }
#endif
