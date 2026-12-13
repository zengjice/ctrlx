import AppKit
import Observation
import SwiftUI

// PRODUCTION_CONTENT

@MainActor @Observable final class Model {
    var revision = 0
    var phase = ScenePhase.active
}

@MainActor final class Probe {
    var depth = 0
    var maximumDepth = 0
    var appearances = 0
    var tasks = 0
    var cancellations = 0
    var value = ""
    var increment: (() -> Void)?

    func build<Content: View>(@ViewBuilder content: () -> Content) -> Content {
        depth += 1
        maximumDepth = max(maximumDepth, depth)
        defer { depth -= 1 }
        return content()
    }
}

struct Leaf: View {
    let model: Model
    let probe: Probe
    @State private var count = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Text("\(model.revision):\(count):\(phase == .active)")
            .onChange(of: "\(model.revision):\(count):\(phase == .active)", initial: true) { _, value in
                probe.value = value
            }
            .onAppear {
                probe.appearances += 1
                probe.increment = { count += 1 }
            }
            .task {
                probe.tasks += 1
                do { try await Task.sleep(for: .seconds(3600)) }
                catch { probe.cancellations += 1 }
            }
    }
}

struct Fixture: View {
    let model: Model
    let probe: Probe

    var body: some View {
        probe.build { WindowLayoutContent { lifecycle }.environment(\.scenePhase, model.phase) }
    }

    private var lifecycle: some View {
        probe.build { WindowLayoutContent { presentations }.onChange(of: model.phase) {} }
    }

    private var presentations: some View {
        probe.build { WindowLayoutContent { files }.onChange(of: model.revision) {} }
    }

    private var files: some View {
        probe.build { WindowLayoutContent { content }.padding(2) }
    }

    private var content: some View {
        probe.build { Leaf(model: model, probe: probe) }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        Task { @MainActor in
            do {
                var constructions = 0
                let deferred = WindowLayoutContent { constructions += 1; return Text("Deferred") }
                withExtendedLifetime(deferred) {}
                try require(constructions == 0, "Content was constructed eagerly")
                let model = Model(), probe = Probe()
                let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: Fixture(model: model, probe: probe))
                window.orderFront(nil)
                defer { window.close() }
                try await wait { probe.value == "0:0:true" && probe.tasks == 1 }
                probe.increment?()
                try await wait { probe.value == "0:1:true" }
                for revision in 1 ... 5 {
                    model.revision = revision
                    model.phase = .background
                    try await wait { probe.value == "\(revision):1:false" }
                    model.phase = .active
                    try await wait { probe.value == "\(revision):1:true" }
                }
                try require(probe.maximumDepth == 1, "Content factories nested on the same stack: \(probe.maximumDepth)")
                try require(probe.appearances == 1 && probe.tasks == 1 && probe.cancellations == 0, "A foreground update recreated the child identity")
                window.contentView = nil
                try await wait { probe.cancellations == 1 }
                print("PASS: construction depth 1; state and task identity survive foreground updates")
                NSApplication.shared.terminate(nil)
            } catch {
                print("FAIL: \(error)")
                exit(1)
            }
        }
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw NSError(domain: "LayoutContentProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 200 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(false, "Timed out waiting for SwiftUI")
    }
}

@main struct LayoutContentProbe {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let delegate = Delegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
